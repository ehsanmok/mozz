---
title: Migrating to 0.3
section: Reference
order: 4
summary: What changes when you upgrade from 0.2, and what the new forms look like.
---

# Migrating to 0.3

Most 0.2 code compiles and runs unchanged. Raise the version in `pixi.toml` to `mozz = ">=0.3.0,<0.4"` and run your tests.

## What may need a change

**A target held in a variable.** Passing a function by name works as before. A value of type `FuzzTarget` needs a wrapper:

```mojo
from mozz import FuzzConfig, FuzzTarget, fuzz


def parse(data: List[UInt8]) raises:
    if len(data) == 0:
        raise Error("empty")


def main() raises:
    var target: FuzzTarget = parse
    fuzz(
        lambda (data: List[UInt8]) raises {var target} -> None: target(data),
        FuzzConfig(crash_dir="", verbose=False),
    )
```

**Targets run in a child process.** Their output is hidden, and changes they make to your variables are lost. Set `isolate=False` to get the old behavior.

**The same seed gives different inputs.** The generators and mutators changed. Saved crash files still work.

**`timeout_ms` does something.** It was accepted and ignored. A value you set long ago now takes effect.

## What was fixed

- An abort ended the fuzzer before the input was saved. It is now caught, saved and minimized.
- `fuzz` did not minimize crashes, though the documentation said so.
- `forall` did not show the failing value.
- With `seed=0`, the report said 0 rather than the seed in use.
- Integers stopped shrinking before the boundary. 1,000 could end at 125 for a bug that starts at 100.
- Random strings contained bytes that were encoded twice.
- Saving a corpus could overwrite files.

## Simpler forms

A generator and a minimizer for each type are no longer needed. In place of `forall[T](prop, gen, minimize)`:

```mojo
from mozz import forall, integers


def no_overflow(v: UInt16) -> Bool:
    return Int(v) + 1 > Int(v)


def main() raises:
    forall[UInt16](no_overflow, trials=5_000)
```

| 0.2 | 0.3 |
|---|---|
| `Gen[T].generate` and `.minimize` | `forall[T](prop)` |
| A `FuzzableMyType` companion struct | Nothing, or `Arbitrary` for types with rules |
| `Corpus.list_crashes`, `load_crash`, a loop | `replay(target, dir)` |
| Checking error text for "panic" | The crash is already minimized |

The old names all still work.
