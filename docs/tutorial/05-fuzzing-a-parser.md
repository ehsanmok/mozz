---
title: 5. Fuzzing a parser
section: Tutorial
order: 5
summary: Write a target, give it a good start, and find what makes it abort or hang.
---

# 5. Fuzzing a parser

`forall` builds valid values. Parsers meet the other kind. `fuzz` starts from a few inputs, changes them a little, and keeps the changed ones that got somewhere new.

![The fuzzing loop: the parent watches a child process that mutates, runs the target and keeps what is new](../diagrams/fuzz-loop.excalidraw.svg)

## A target

This reads a small key-value format: `name=value;name=value`. A value may be a list in brackets.

```mojo
from mozz import FuzzConfig, run_fuzz


def parse_value(text: Span[UInt8, _], start: Int) raises -> Int:
    """Returns the index after the value."""
    var i = start
    if text[i] == UInt8(ord("[")):
        while text[i] != UInt8(ord("]")):
            i += 1
        return i + 1
    while i < len(text) and text[i] != UInt8(ord(";")):
        i += 1
    return i


def parse(data: List[UInt8]) raises:
    var text = Span(data)
    var i = 0
    while i < len(text):
        var start = i
        while i < len(text) and text[i] != UInt8(ord("=")):
            i += 1
        if i == len(text):
            raise Error("expected '='")
        if i == start:
            raise Error("empty name")
        i = parse_value(text, i + 1)
        if i < len(text) and text[i] != UInt8(ord(";")):
            raise Error("expected ';'")
        i += 1


def main() raises:
    var valid: List[UInt8] = List("a=1;b=[2 3];c=4".as_bytes())
    _ = run_fuzz(
        parse,
        FuzzConfig(max_runs=200_000, seed=1, crash_dir=""),
        seeds=[valid^],
    )
```

<!-- output -->
```text
[mozz] ── final report ──────────────────────────────
[mozz]   seed:           1
[mozz]   runs:           3817
[mozz]   ok:             1834
[mozz]   rejections:     1883
[mozz]   corpus:         14 seeds
[mozz]   crashes (hits): 100
[mozz]   crashes (uniq): 2
[mozz]   inputs/second:  5167
[mozz]   stopped early:  max_aborts reached
[mozz]
[mozz] crash 1: aborted: At: main.mojo:8:19: Assert Error: index 3 is out of bounds, valid range is 0 to 2
[mozz]   input:  3 bytes (minimized from 15): "b=["
[mozz]   hits:   75
[mozz]
[mozz] crash 2: aborted: At: main.mojo:7:12: Assert Error: index 2 is out of bounds, valid range is 0 to 1
[mozz]   input:  2 bytes (minimized from 19): "b="
[mozz]   hits:   25
[mozz] ─────────────────────────────────────────────
```

`fuzz` raises if it finds a crash, which is what a test wants. `run_fuzz` returns the report instead.

There are two bugs. A value may be missing at the end of the input, and a bracket may never close.

## What counts as a crash

| The target | Result |
|---|---|
| returns | accepted |
| raises | rejected, unless the message reads like a failed assertion |
| aborts, or is killed by a signal | crash |
| runs longer than `timeout_ms` | hang |

A message reads like a failed assertion if it contains `panic`, `aborted`, `assertion failed`, `AssertionError`, `index out of bounds`, `null pointer`, `use after free` or `stack overflow`, in any case.

Crashes with the same message count as one. They are minimized, and each is saved to `crash_dir`.

To check more than "does not crash", raise an error with one of those phrases:

```mojo
from mozz import FuzzConfig, fuzz


def decode(data: List[UInt8]) raises -> Int:
    if len(data) != 2:
        raise Error("need two bytes")
    return Int(data[0]) * 256 + Int(data[1])


def encode(value: Int) -> List[UInt8]:
    return [UInt8(value // 256), UInt8(value % 256)]


def round_trip(data: List[UInt8]) raises:
    var value = decode(data)
    if encode(value) != data:
        raise Error("assertion failed: ", value, " does not round-trip")


def main() raises:
    fuzz(round_trip, FuzzConfig(max_runs=50_000, crash_dir="", verbose=False))
    print("no crash")
```

<!-- output -->
```text
no crash
```

## Getting further

mozz does not see which branches run. It learns from what the target tells it: a new error message, or an accepted input of a new length, earns an input a place in the corpus. So:

- **Give seeds.** A few valid inputs are worth more than any other setting.
- **Say what went wrong.** `raise Error("bad length")` and `raise Error("bad checksum")` guide the search. A single `"invalid"` for everything does not.
- **Add a dictionary.** Random changes rarely spell a keyword.

```mojo
from mozz import FuzzConfig, run_fuzz


def run_command(data: List[UInt8]) raises:
    var line = String(from_utf8_lossy=data)
    if line.startswith("sleep"):
        while True:
            pass
    raise Error("unknown command")


def main() raises:
    var report = run_fuzz(
        run_command,
        FuzzConfig(
            max_runs=50_000,
            seed=1,
            crash_dir="",
            verbose=False,
            timeout_ms=500,
            max_aborts=1,
            dictionary=["exit", "sleep", "echo"],
        ),
    )
    print(report.crashes[0])
```

<!-- output -->
```text
timed out: no result after 500 ms
[mozz]   input:  5 bytes: "sleep"
[mozz]   hits:   1
```

`max_aborts` ends the run after that many process-ending crashes. Each hang costs its whole timeout, so it pays to stop early while a known one is unfixed.

## Longer runs

```mojo
from mozz import FuzzConfig, fuzz


def target(data: List[UInt8]) raises:
    if len(data) > 100:
        raise Error("too long")


def main() raises:
    fuzz(
        target,
        FuzzConfig(
            max_runs=20_000_000,
            workers=8,
            corpus_dir="fuzz/corpus",
            timeout_ms=1_000,
        ),
    )
```

`workers` splits the runs over processes, each with its own corpus and its own part of the seed. `corpus_dir` keeps what was learned for the next run. Every option is listed under [Configuration](../configuration.md).

Next: [what to do with a crash](06-crashes-and-replay.md).
