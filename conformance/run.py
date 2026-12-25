#!/usr/bin/env python3
"""Runs the official Component Model test suite against awsm.

Every command in every .wast file is accounted for, and has to pass unless it is
in EXCLUDED, which has to fail. Each file runs in its own process, so a crash or
hang fails that file's remaining commands instead of hiding them.

What runs depends on `--form`:

    binary    the binaries that wasm-tools makes of the suite's components
    reencode  what awsm encodes after decoding those
    source    what awsm encodes after parsing the text in the .wast files
    printed   what awsm encodes after parsing `wasm-tools print` of the binaries
    print     what `wasm-tools parse` makes of awsm's text of the binaries

In all forms but `binary`, `wasm-tools validate` has to accept the components that
are valid according to the suite, and reject those that are not.

Other tools can use the suite with `--transform PROGRAM`. It gets the path of a
file's commands and a directory, and writes equivalent binaries to the directory
that run instead of the original ones.

Needs `wasm-tools` on PATH (or WASM_TOOLS). The suite is pinned in SPEC_REF.
"""
import argparse
import collections
import concurrent.futures as futures
import json
import os
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC_URL = "https://github.com/WebAssembly/component-model.git"
SPEC_REF = "5a1a972d35f3583bc818577cf787ecf21f8bc0a2"
# Everything but future syntax for names, which the suite expects to be rejected.
FEATURES = "all,-cm-nested-names"
FORMS = ["binary", "reencode", "source", "printed", "print"]

# The commands that fail, with the reason.
EXCLUDED = {
    # Expects a validation error for a component with a shared memory. That is
    # part of the threads proposal. Core WebAssembly 3.0, which awsm implements,
    # has no such memories, so that awsm rejects the flag as malformed.
    "validation/instantiation:422:assert_invalid",
}


def git(directory, *args):
    subprocess.run(["git", "-C", directory, *args], check=True)


def fetch(work):
    """Checks out the pinned suite and returns its test directory."""
    directory = os.path.join(work, SPEC_REF, "suite")
    tests = os.path.join(directory, "test")
    if not os.path.isdir(tests):
        os.makedirs(directory, exist_ok=True)
        git(directory, "init", "-q")
        git(directory, "fetch", "-q", "--depth", "1", SPEC_URL, SPEC_REF)
        git(directory, "checkout", "-q", "--force", "FETCH_HEAD")
    return tests


def convert(tests, work, tools):
    """Converts every .wast file to JSON and binaries. Returns the paths of both by name."""
    found = {}
    for root, _, names in os.walk(tests):
        for name in names:
            if name.endswith(".wast"):
                path = os.path.join(root, name)
                found[os.path.relpath(path, tests)[:-5].replace(os.sep, "/")] = path

    def one(item):
        name, path = item
        directory = os.path.join(work, SPEC_REF, "json", name.replace("/", "__"))
        output = os.path.join(directory, "commands.json")
        if not os.path.exists(output):
            os.makedirs(directory, exist_ok=True)
            subprocess.run([tools, "json-from-wast", path, "-o", output + ".tmp", "--wasm-dir", directory], check=True)
            os.rename(output + ".tmp", output)
        return name, (path, output)

    with futures.ThreadPoolExecutor() as pool:
        return dict(pool.map(one, sorted(found.items())))


def fresh(path, name):
    """An empty directory next to the JSON file."""
    directory = os.path.join(os.path.dirname(path), name)
    shutil.rmtree(directory, ignore_errors=True)
    os.makedirs(directory)
    return directory


def error_of(process):
    return process.stderr.decode("utf8", "replace").strip().replace("\n", " ")


class File:
    """Runs one file of the suite in one form."""

    def __init__(self, options, tools, name, source, path):
        self.runner = os.path.abspath(options.runner)
        self.form = options.form
        self.transform = options.transform
        self.timeout = options.timeout
        self.tools = tools
        self.name = name
        self.source = source
        self.path = path
        self.commands = json.load(open(path))["commands"]
        self.failures = []
        # How many components were given to awsm, or taken from it, as text.
        self.texts = 0
        self.replaced = 0

    def command(self, *arguments):
        return subprocess.run(arguments, capture_output=True, timeout=self.timeout)

    def fail(self, command, status, message):
        self.failures.append(((command["type"], command["line"]), status, message))

    def components(self):
        return [c for c in self.commands if "filename" in c]

    def run(self):
        replacements = ""
        try:
            if self.transform:
                replacements = self.replace()
            elif self.form == "source":
                replacements = self.split()
            elif self.form == "printed":
                replacements = self.print_with_tools()
            elif self.form == "print":
                replacements = self.print_with_awsm()
        except subprocess.TimeoutExpired as error:
            self.failures.append((("process", 0), "TIMEOUT", str(error)))
        encoded = "" if self.form == "binary" and not self.transform else fresh(self.path, "encoded")
        self.execute(replacements, encoded)
        if encoded:
            self.validate(encoded)
        return self

    def replace(self):
        directory = fresh(self.path, "replaced")
        process = self.command(self.transform, self.path, directory)
        if process.returncode:
            self.failures.append((("transform", 0), "ERROR", error_of(process)))
        self.replaced = len(os.listdir(directory))
        return directory

    def split(self):
        directory = fresh(self.path, "source")
        process = self.command(self.runner, "split", self.path, self.source, directory)
        if process.returncode:
            self.failures.append((("split", 0), "ERROR", error_of(process)))
        self.texts = len(os.listdir(directory))
        return directory

    def print_with_tools(self):
        directory = fresh(self.path, "printed")
        for command in self.components():
            binary = os.path.join(os.path.dirname(self.path), command["filename"])
            if command["type"] == "assert_malformed":
                continue
            output = os.path.join(directory, command["filename"] + ".wat")
            process = self.command(self.tools, "print", binary, "-o", output)
            if process.returncode:
                self.fail(command, "UNPRINTABLE", error_of(process))
            else:
                self.texts += 1
        return directory

    def print_with_awsm(self):
        directory = fresh(self.path, "texts")
        process = self.command(self.runner, "print", self.path, directory)
        if process.returncode:
            self.failures.append((("print", 0), "ERROR", error_of(process)))
        parsed = fresh(self.path, "parsed")
        for command in self.components():
            text = os.path.join(directory, command["filename"] + ".wat")
            if not os.path.exists(text):
                continue
            self.texts += 1
            process = self.command(self.tools, "parse", text, "-o", os.path.join(parsed, command["filename"]))
            if process.returncode:
                self.fail(command, "UNPARSABLE", error_of(process))
        return parsed

    def execute(self, replacements, encoded):
        arguments = [self.runner, "run", self.path, replacements, *([encoded] if encoded else [])]
        try:
            process = subprocess.run(arguments, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=self.timeout)
            output, status = process.stdout, process.returncode
        except subprocess.TimeoutExpired as error:
            output, status = error.stdout or b"", "timeout"
        seen = collections.Counter()
        for line in output.decode("utf8", "replace").split("\n"):
            fields = line.split("\t")
            if len(fields) != 5 or fields[0] != "CMD":
                continue
            key = (fields[2], int(fields[3]))
            seen[key] += 1
            if fields[1] != "ok":
                self.failures.append((key, fields[1], fields[4]))
        for key, count in collections.Counter((c["type"], c["line"]) for c in self.commands).items():
            self.failures += [(key, "NOTRUN", f"process ended early ({status})")] * (count - seen[key])
        if status != 0 and not self.failures:
            self.failures.append((("process", 0), "EXIT", str(status)))

    def validate(self, directory):
        """Compares the verdicts of wasm-tools on what awsm encoded to the suite's."""
        for command in self.components():
            path = os.path.join(directory, command["filename"])
            if command["type"] == "assert_malformed" or not os.path.exists(path):
                continue
            process = self.command(self.tools, "validate", "--features", FEATURES, path)
            if (process.returncode != 0) != (command["type"] == "assert_invalid"):
                self.fail(command, "VALIDITY", error_of(process) or "wasm-tools accepts the encoded component")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("runner", help="binary built from conformance/wast_runner.cr")
    parser.add_argument("--work", default=os.path.join(HERE, ".work"), help="cache directory")
    parser.add_argument("--form", choices=FORMS, default="binary", help="what to run")
    parser.add_argument("--transform", type=os.path.abspath, help="program that makes replacements of the binaries")
    parser.add_argument("--filter", default="", help="only files whose name contains this")
    parser.add_argument("--timeout", type=float, default=30, help="seconds per file")
    parser.add_argument("-j", type=int, default=os.cpu_count(), help="parallel processes")
    parser.add_argument("-v", action="store_true", help="print each failure")
    options = parser.parse_args()
    tools = os.environ.get("WASM_TOOLS") or shutil.which("wasm-tools") or sys.exit("wasm-tools not found")

    files = convert(fetch(options.work), options.work, tools)
    files = {name: path for name, path in files.items() if options.filter in name}
    total, failed, got, texts = collections.Counter(), collections.Counter(), set(), 0
    replaced = 0
    with futures.ThreadPoolExecutor(options.j) as pool:
        run = lambda item: File(options, tools, item[0], *item[1]).run()
        for file in pool.map(run, files.items()):
            texts += file.texts
            replaced += file.replaced
            total.update(command["type"] for command in file.commands)
            failed.update(kind for kind, _ in {key for key, _, _ in file.failures})
            for (kind, line), status, message in file.failures:
                got.add(f"{file.name}:{line}:{kind}")
                if options.v:
                    print(f"{file.name}:{line}\t{kind}\t{status}\t{message}")

    for kind in sorted(set(total) | set(failed)):
        print(f"{kind:22}{total[kind] - failed[kind]:7}/{total[kind]}")
    print(f"{'TOTAL':22}{sum(total.values()) - sum(failed.values()):7}/{sum(total.values())}")
    if texts:
        print(f"{texts} components as text")
    if options.transform:
        print(f"{replaced} components replaced")
    excluded = {entry for entry in EXCLUDED if entry.rsplit(":", 2)[0] in files}
    for entry in sorted(got - excluded):
        print("FAILURE", entry)
    for entry in sorted(excluded - got):
        print("PASSES (remove from EXCLUDED)", entry)
    if got != excluded:
        return 1
    print(f"OK, with {len(excluded)} documented exclusion" if excluded else "OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
