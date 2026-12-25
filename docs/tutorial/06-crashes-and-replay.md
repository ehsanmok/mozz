---
title: 6. Crashes and replay
section: Tutorial
order: 6
summary: Reproduce a saved crash, turn it into a regression test, and isolate any risky call.
---

# 6. Crashes and replay

## From crash to regression test

`fuzz` saves each distinct crash as `crash_0001.bin`, or `hang_0001.bin` for a hang. The file holds the minimized input and nothing else. `replay` runs a target on one file, or on every file in a directory.

```mojo
from mozz import FuzzConfig, replay, run_fuzz
from std.tempfile import TemporaryDirectory


def first_word(data: List[UInt8]) raises -> Int:
    var i = 0
    while data[i] != UInt8(ord(" ")):
        i += 1
    return i


def broken(data: List[UInt8]) raises:
    _ = first_word(data)


def fixed(data: List[UInt8]) raises:
    if UInt8(ord(" ")) not in data:
        raise Error("one word only")
    _ = first_word(data)


def main() raises:
    with TemporaryDirectory() as crashes:
        var report = run_fuzz(
            broken,
            FuzzConfig(
                max_runs=10_000, seed=1, crash_dir=crashes, verbose=False
            ),
        )
        print("found:", report.crashes[0].message)

        try:
            replay(broken, crashes)
        except e:
            print("before the fix: still crashes")

        replay(fixed, crashes)
        print("after the fix:  fine")
```

<!-- output -->
```text
found: At: main.mojo:7:15: Assert Error: index 0 is out of bounds, valid range is 0 to -1
before the fix: still crashes
after the fix:  fine
```

A useful habit is to copy each crash file to `tests/crashes/` with the fix, and let the test suite call `replay(target, "tests/crashes")`.

![From a fuzz crash to a regression test that replays the saved input](../diagrams/crash-to-test.excalidraw.svg)

The saved file is what carries the bug from the fuzzer to the test suite. Once it is in `tests/crashes/`, every run replays it, and the test fails again if the bug comes back.

Each input runs in a process of its own, so one that still aborts does not hide the rest. The error lists all that fail.

## Looking at a crash yourself

`Crash` has the parts of the report as fields: `kind`, `message`, `input`, `original`, `hits`, `path`. To shrink an input against a condition of your own, use `minimize_bytes`:

```mojo
from mozz import minimize_bytes


def main() raises:
    var input: List[UInt8] = List("GET /a%zz?b=1 HTTP/1.1".as_bytes())
    var smallest = minimize_bytes(
        input,
        lambda (data: List[UInt8]) raises -> Bool: (
            "%z" in String(from_utf8_lossy=data)
        ),
    )
    print(String(from_utf8_lossy=smallest))
```

<!-- output -->
```text
%z
```

## Properties that abort

`forall` runs in your process, which is fastest. An abort then ends the program before anything can be printed. With `isolate=True`, it is one more way to fail:

```mojo
from mozz import forall


def last_is_max(xs: List[UInt8]) -> Bool:
    return xs[len(xs) - 1] <= 255


def main() raises:
    forall[List[UInt8]](last_is_max, isolate=True, seed=1)
```

<!-- output -->
```text
Error: mozz: property failed after 2 trials
  value:    []
  error:    At: main.mojo:5:14: Assert Error: index -1 is out of bounds, valid range is 0 to -1
  seed:     1
  replay:   replay="0"
```

## Any other risky call

`run_isolated` is the piece underneath, and useful alone. It tests that something *does* abort:

```mojo
from mozz import OutcomeKind, run_isolated
from std.testing import assert_equal


def main() raises:
    var empty: List[Int] = []
    var outcome = run_isolated(
        lambda () raises {imm empty} -> None: print(empty[0])
    )
    assert_equal(outcome.kind, OutcomeKind.ABORTED)

    var slow = run_isolated(spin, timeout_ms=20)
    print(slow)


def spin() raises:
    while True:
        pass
```

<!-- output -->
```text
timed out: still running after 20 ms
```

## When isolation gets in the way

A child process starts with one thread. A target that uses worker threads, or a GPU driver, started before `fuzz()` can hang there. The child's prints are hidden as well, and changes it makes to memory are lost. Pass `isolate=False` for such a target. An abort then ends the program, as it would without mozz.

Next: [code with state](07-stateful-testing.md).
