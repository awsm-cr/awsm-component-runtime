#!/usr/bin/env python3
"""Runs the tests that wasm-tools has for components that use the proposal
shared-everything-threads.

They only say which components are valid, and are the only ones there are: neither
the proposal nor the Component Model has any. The last release of wasm-tools has an
older encoding of the built-ins, so awsm reads the files itself. They are pinned.

Every command has to pass, and none may be missing.
"""
import argparse
import collections
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
URL = "https://github.com/bytecodealliance/wasm-tools.git"
REF = "c42b6f1e79b4aa64cc5fa570d4bcaba3139a5f2c"
# Whether the proposal is on, and how many commands the file has.
FILES = {
    "tests/cli/shared-everything-threads/builtins.wast": ("on", 9),
    "tests/cli/component-model/shared-everything-threads/globals.wast": ("on", 3),
    "tests/cli/component-model/shared-everything-threads/not-accepted.wast": ("on", 3),
    "tests/cli/missing-features/component-model/shared-everything-threads-builtins.wast": ("off", 3),
}


def fetch(work):
    directory = os.path.join(work, REF)
    if not os.path.isdir(os.path.join(directory, "tests")):
        def git(*args):
            subprocess.run(["git", "-C", directory, *args], check=True)
        os.makedirs(directory, exist_ok=True)
        git("init", "-q")
        git("sparse-checkout", "set", "--no-cone", *FILES)
        git("fetch", "-q", "--depth", "1", "--filter=blob:none", URL, REF)
        git("-c", f"remote.origin.url={URL}", "-c", "remote.origin.promisor=true", "checkout", "-q", "--force", "FETCH_HEAD")
    return directory


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("runner", help="binary built from conformance/shared_everything.cr")
    parser.add_argument("--work", default=os.path.join(HERE, ".work"), help="cache directory")
    options = parser.parse_args()
    directory = fetch(options.work)
    failed = False
    for name, (mode, expected) in FILES.items():
        process = subprocess.run([os.path.abspath(options.runner), mode, os.path.join(directory, name)], capture_output=True, text=True, timeout=60)
        lines = [line for line in process.stdout.split("\n") if line]
        results = collections.Counter(line.split("\t")[0] for line in lines)
        print(f"{results['ok']}/{expected} {name}")
        for line in lines:
            if not line.startswith("ok\t"):
                print("   ", line)
        if process.returncode or results["ok"] != expected or len(lines) != expected:
            print(process.stderr)
            failed = True
    print("FAILED" if failed else "OK")
    return failed


if __name__ == "__main__":
    sys.exit(main())
