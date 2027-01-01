---
title: Quickstart
section: Start Here
order: 1
summary: Install mozz, test a first property, and fuzz a first parser.
---

# Quickstart

## Install

Add `mozz` from [mojo-forge](https://prefix.dev/channels/mojo-forge) to your project's `pixi.toml`:

```toml
[workspace]
channels = [
  "https://prefix.dev/mojo-forge",
  "https://conda.modular.com/max",
  "https://prefix.dev/conda-forge",
]

[dependencies]
mozz = ">=0.3.0,<0.4"
```

```bash
pixi install
```

mozz needs Mojo 1.3 or later, and installs one small Mojo package, [`libc`](https://github.com/magmalake/libc.mojo). It runs on Linux and macOS.

For the development version, add `preview = ["pixi-build"]` under `[workspace]` and depend on the repository:

```toml
[dependencies]
mozz = { git = "https://github.com/ehsanmok/mozz.git", branch = "main" }
```

## Test a property

A property is something that should be true for every input. State it as a function that returns `True`, and `forall` tries a thousand values.

Here is a run-length encoder, which writes `aaab` as `a3b1`, and the property that decoding undoes encoding. It has a bug.

```mojo
from mozz import forall, text


def encode(plain: String) -> String:
    var out = String()
    var last = String()
    var count = 0
    for c in plain.codepoint_slices():
        if c == last:
            count += 1
            continue
        if count > 0:
            out += last + String(count)
        last = String(c)
        count = 1
    return out + last + String(count) if count > 0 else out


def decode(packed: String) raises -> String:
    var out = String()
    var letter = String()
    for c in packed.codepoint_slices():
        if letter:
            out += letter * Int(String(c))
            letter = ""
        else:
            letter = String(c)
    return out


def round_trips(plain: String) raises -> Bool:
    return decode(encode(plain)) == plain


def main() raises:
    forall(text("abcdefgh"), round_trips, seed=1)
    print("eight letters: fine")
    forall(text("ab"), round_trips, seed=1)
```

<!-- output -->
```text
eight letters: fine
Error: mozz: property failed after 6 trials
  value:    'aaaaaaaaaab'
  found as: 'bbbbbbaabbbaaabbbbaaabbaaaaaaaaaababbbb'
  error:    String is not convertible to integer with base 10: 'b'
  shrunk:   6 steps, 342 runs
  seed:     1
  replay:   replay="1.0.1.0.1.0.1.0.1.0.1.0.1.0.1.0.1.0.1.0.1.1.0"
```

The text starts with ten equal letters, so its encoding is `a10b1`. `decode` reads one digit, takes the `0` for a letter, and then finds `b` where a count should be. mozz met a 39-letter text first and cut it down to the shortest one that fails in this way.

The first call passed, because ten equal letters in a row almost never come up among eight. A property is only as good as the values it sees. The [strategies chapter](tutorial/02-strategies.md) shows how to look at them.

## Fuzz a parser

A fuzz target takes bytes. It may raise on bad input, because rejecting bad input is a parser's job. It must not abort or hang.

```mojo
from mozz import FuzzConfig, fuzz


def parse(data: List[UInt8]) raises:
    """Reads a tag byte, a length byte, and that many bytes."""
    if len(data) < 2 or data[0] != 0x01:
        raise Error("not a record")
    var total = 0
    for i in range(Int(data[1])):
        total += Int(data[2 + i])


def main() raises:
    fuzz(
        parse,
        FuzzConfig(max_runs=100_000, seed=1, crash_dir="", verbose=False),
        seeds=[[UInt8(0x01), 0x02, 0x0A, 0x0B]],
    )
```

<!-- output -->
```text
Error: mozz: 1 distinct crash found in 1166 runs with seed 1
[mozz] aborted: At: main.mojo:10:26: Assert Error: index 2 is out of bounds, valid range is 0 to 1
[mozz]   input:  2 bytes (minimized from 3): "\x01\x0b"
[mozz]   hits:   100
```

The out-of-bounds read ends the process it happens in. mozz runs the target in a child process, so your program survives, learns what happened, and shrinks the input. Leave `crash_dir` at its default and the input is also saved to `.mozz_crashes/`.

## Run your tests

Any Mojo file with a `main` works, and properties fit into `std.testing` suites, because a failure is an ordinary error:

```mojo
from mozz import forall
from std.testing import TestSuite


def test_absolute_value_is_not_negative() raises:
    forall[Int32](lambda (v: Int32) -> Bool: v == Int32.min or abs(v) >= 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
```

```bash
pixi run mojo tests/test_numbers.mojo
```

## Next

- The [tutorial](tutorial/01-first-property.md) covers the library in seven short chapters.
- [Choosing an API](guides/choosing-an-api.md) says which function fits which job.
- [Coming from other libraries](guides/coming-from-other-libraries.md) maps the names you know.
