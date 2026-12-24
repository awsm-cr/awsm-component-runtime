#!/usr/bin/env python3
"""Runs the official Component Model test suite against awsm and enforces the result.

Every command in every .wast file is accounted for. Each file runs in its own
process, so a crash or hang fails that file's remaining commands instead of
hiding them. The run fails unless the set of non-passing commands is exactly
what `known_failures.txt` lists: new failures fail the build, and so do stale
entries, so the list can only shrink.

With `--reencode`, every valid component is decoded and encoded again by awsm.
The result must be accepted by `wasm-tools validate --features all`, and it is
what the runner executes.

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
    """Converts every .wast file to JSON and binaries. Returns the JSON paths by name."""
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
        return name, output

    with futures.ThreadPoolExecutor() as pool:
        return dict(pool.map(one, sorted(found.items())))


def run_file(runner, name, path, timeout, reencode, tools):
    """Runs one file. Returns its commands and the failures among them."""
    commands = json.load(open(path))["commands"]
    arguments = [runner, path]
    output_directory = None
    if reencode:
        output_directory = os.path.join(os.path.dirname(path), "reencoded")
        shutil.rmtree(output_directory, ignore_errors=True)
        os.makedirs(output_directory)
        arguments.append(output_directory)
    try:
        process = subprocess.run(arguments, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=timeout)
        output, status = process.stdout, process.returncode
    except subprocess.TimeoutExpired as error:
        output, status = error.stdout or b"", "timeout"

    failures = []
    seen = collections.Counter()
    for line in output.decode("utf8", "replace").split("\n"):
        fields = line.split("\t")
        if len(fields) != 5 or fields[0] != "CMD":
            continue
        key = (fields[2], int(fields[3]))
        seen[key] += 1
        if fields[1] != "ok":
            failures.append((key, fields[1], fields[4]))
    for key, count in collections.Counter((c["type"], c["line"]) for c in commands).items():
        failures += [(key, "NOTRUN", f"process ended early ({status})")] * (count - seen[key])
    if status != 0 and not failures:
        failures.append((("process", 0), "EXIT", str(status)))
    if output_directory:
        failures += invalid_encodings(commands, output_directory, tools)
    return name, commands, failures


def invalid_encodings(commands, directory, tools):
    """The re-encoded components that wasm-tools does not accept."""
    lines = {c["filename"]: c["line"] for c in commands if "filename" in c}
    failures = []
    for file in sorted(os.listdir(directory)):
        result = subprocess.run([tools, "validate", "--features", "all", os.path.join(directory, file)], capture_output=True)
        if result.returncode:
            message = result.stderr.decode("utf8", "replace").replace("\n", " ")
            failures.append((("reencode", lines[file]), "INVALID", message))
    return failures


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("runner", help="binary built from conformance/wast_runner.cr")
    parser.add_argument("--work", default=os.path.join(HERE, ".work"), help="cache directory")
    parser.add_argument("--reencode", action="store_true", help="run re-encoded components")
    parser.add_argument("--filter", default="", help="only files whose name contains this")
    parser.add_argument("--known", default=os.path.join(HERE, "known_failures.txt"))
    parser.add_argument("--update", action="store_true", help="rewrite the known-failures list")
    parser.add_argument("--timeout", type=float, default=30, help="seconds per file")
    parser.add_argument("-j", type=int, default=os.cpu_count(), help="parallel processes")
    parser.add_argument("-v", action="store_true", help="print each failure")
    options = parser.parse_args()
    if options.update and options.filter:
        parser.error("--update needs a complete run")
    tools = os.environ.get("WASM_TOOLS") or shutil.which("wasm-tools") or sys.exit("wasm-tools not found")

    files = convert(fetch(options.work), options.work, tools)
    files = {name: path for name, path in files.items() if options.filter in name}
    total, failed, got = collections.Counter(), collections.Counter(), set()
    runner = os.path.abspath(options.runner)
    with futures.ThreadPoolExecutor(options.j) as pool:
        run = lambda item: run_file(runner, *item, options.timeout, options.reencode, tools)
        for name, commands, failures in pool.map(run, files.items()):
            total.update(command["type"] for command in commands)
            for (kind, line), status, message in failures:
                failed[kind] += 1
                got.add(f"{name}:{line}:{kind}")
                if options.v:
                    print(f"{name}:{line}\t{kind}\t{status}\t{message}")

    for kind in sorted(set(total) | set(failed)):
        print(f"{kind:22}{total[kind] - failed[kind]:7}/{total[kind]}")
    print(f"{'TOTAL':22}{sum(total.values()) - sum(failed.values()):7}/{sum(total.values())}")
    if options.update:
        with open(options.known, "w") as file:
            file.writelines(entry + "\n" for entry in sorted(got))
        return 0
    known = {line.strip() for line in open(options.known)} - {""} if os.path.exists(options.known) else set()
    known = {entry for entry in known if entry.rsplit(":", 2)[0] in files}
    for entry in sorted(got - known):
        print("NEW FAILURE", entry)
    for entry in sorted(known - got):
        print("NOW PASSES (remove from known failures)", entry)
    if got != known:
        return 1
    print(f"OK with {len(known)} known failures" if known else "OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
