---
title: CI and regressions
section: Guides
order: 2
summary: Run mozz on every commit, remember what it found, and fuzz for longer at night.
---

# CI and regressions

## Fixed seed or fresh seed?

Leave `seed` out and every run tries new values, so the suite keeps looking. The cost is that a commit can fail over an old bug. Set `seed` and a run is repeatable, but it never learns anything new.

A good split is a fixed seed for pull requests and fresh ones on a schedule. Either way, the report has the seed and a replay line, so a failure on a server can be repeated at your desk.

## Remember failures

Give `forall` a file name, and it writes each failure there and tests it first from then on. Check the file in.

```mojo
from mozz import forall, integers


def below_1000(v: Int) -> Bool:
    return v < 1_000


def main() raises:
    for _ in range(2):
        try:
            forall(
                integers(0, 1_000_000),
                below_1000,
                regressions="below.txt",
                seed=1,
            )
        except e:
            print(String(e).splitlines()[0])
    with open("below.txt", "r") as f:
        print(f.read())
```

<!-- output -->
```text
mozz: property failed after 1 trial
mozz: property failed after 1 trial
# Failures found by mozz, tested first on every run.
3e8
```

The second run failed on its first trial. Delete a line once you no longer care about it. Lines record the choices behind a value, so changing the strategy changes what they mean. For a value that must be tested forever, use `examples=`.

## Remember crashes

Copy a file from `.mozz_crashes/` next to the tests along with the fix, and replay the directory:

```mojo
from mozz import replay
from std.testing import TestSuite


def parse(data: List[UInt8]) raises:
    if len(data) == 0:
        raise Error("empty")


def test_old_crashes_stay_fixed() raises:
    replay(parse, "tests/crashes", timeout_ms=1_000)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
```

Add `.mozz_crashes/` to `.gitignore`.

## A GitHub workflow

```yaml
name: Fuzz
on:
  schedule: [{ cron: "0 3 * * *" }]
  workflow_dispatch:

jobs:
  fuzz:
    runs-on: ubuntu-22.04
    steps:
      - uses: actions/checkout@v5
      - uses: prefix-dev/setup-pixi@v0.11.2
      - uses: actions/cache@v4
        with:
          path: fuzz/corpus
          key: corpus-${{ github.run_id }}
          restore-keys: corpus-
      - run: pixi run mojo build fuzz/fuzz_parser.mojo -o fuzz_parser && ./fuzz_parser
      - if: failure()
        uses: actions/upload-artifact@v4
        with:
          name: crashes
          path: .mozz_crashes
          include-hidden-files: true
```

With `corpus_dir="fuzz/corpus"` in the config, each night starts from what earlier nights learned. Build the program instead of running it with `mojo`: a target that aborts a lot runs several times faster that way.

## How long to run

`fuzz` runs millions of inputs a second when the target is fast, so 100,000 runs, the default, take well under a second. For a pull request, pick `max_runs` to spend a few seconds. At night, raise it a thousandfold and set `workers` to the number of cores.
