"""Run every test file and example, several at a time.

    python3 tools/run_tests.py                    # tests/ and examples/
    python3 tools/run_tests.py tests/test_rng.mojo
    python3 tools/run_tests.py tests/gpu          # needs an accelerator

A new file is picked up by being there. Directories named `gpu` are skipped
unless asked for by path, since they need `max-core` and a device. Each file
is its own process, so one abort cannot hide the results of the rest.
`MOZZ_JOBS` overrides how many run at once.
"""

import os
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

JOBS = int(os.environ.get("MOZZ_JOBS") or max(1, min(6, (os.cpu_count() or 2) // 2)))


def discover(args):
    files = []
    for root in map(Path, args or ["tests", "examples"]):
        if root.is_file():
            files.append(root)
            continue
        for f in sorted(root.rglob("*.mojo")):
            if "gpu" in f.relative_to(root).parts[:-1]:
                continue
            if f.name.startswith("test_") or root.name == "examples" or "examples" in f.parts:
                files.append(f)
    return files


def run(path):
    start = time.monotonic()
    done = subprocess.run(
        ["mojo", "-I", ".", str(path)], capture_output=True, text=True, errors="replace"
    )
    return path, done.returncode, done.stdout + done.stderr, time.monotonic() - start


def main():
    files = discover(sys.argv[1:])
    if not files:
        sys.exit("no test files found")
    failed = []
    with ThreadPoolExecutor(JOBS) as pool:
        for path, code, log, seconds in pool.map(run, files):
            print(f"{'ok  ' if code == 0 else 'FAIL'} {path} ({seconds:.1f}s)", flush=True)
            if code != 0:
                failed.append(path)
                print(log)
    print(f"{len(files) - len(failed)} of {len(files)} passed")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
