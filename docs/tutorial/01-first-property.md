---
title: 1. A first property
section: Tutorial
order: 1
summary: State something that should always be true, let mozz break it, and read the report.
---

# 1. A first property

A test usually names an input and the answer it expects. A property names a fact that holds for every input, and leaves choosing the inputs to the library.

## Something that should always hold

The average of two numbers lies between them.

```mojo
from mozz import forall


def average(a: Int32, b: Int32) -> Int32:
    return (a + b) // 2


def average_is_between(pair: Tuple[Int32, Int32]) -> Bool:
    var low = min(pair[0], pair[1])
    var high = max(pair[0], pair[1])
    var middle = average(low, high)
    return low <= middle and middle <= high


def main() raises:
    forall[Tuple[Int32, Int32]](average_is_between, seed=1)
```

<!-- output -->
```text
Error: mozz: property failed after 5 trials
  value:    (1, 2147483647)
  found as: (2147483646, 156)
  error:    the property returned False
  shrunk:   8 steps, 175 runs
  seed:     1
  replay:   replay="0.1.0.7fffffff"
```

`a + b` overflows. The formula has been wrong in published binary searches for decades, because nobody writes a test with two billion in it.

## Reading the report

| Line | Meaning |
|---|---|
| `value` | The simplest failing value mozz could reach |
| `found as` | The value that failed first |
| `error` | What the property raised, or that it returned `False` |
| `shrunk` | How many times the value got simpler, and how many candidates were run |
| `seed` | Pass `seed=` to repeat the whole run |
| `replay` | Pass `replay=` to test only this value |

The value explains the bug: 1 plus the largest `Int32`. That is the point of shrinking. The pair it started from fails for the same reason, but does not show it.

## Fixing it

```mojo
from mozz import forall


def average(a: Int32, b: Int32) -> Int32:
    var low = min(a, b)
    var gap = UInt32(max(a, b)) - UInt32(low)  # wraps to the right distance
    return Int32(UInt32(low) + gap / 2)


def average_is_between(pair: Tuple[Int32, Int32]) -> Bool:
    var middle = average(pair[0], pair[1])
    return min(pair[0], pair[1]) <= middle and middle <= max(pair[0], pair[1])


def main() raises:
    # The old failure first, then new values.
    forall[Tuple[Int32, Int32]](average_is_between, replay="0.1.0.7fffffff")
    forall[Tuple[Int32, Int32]](average_is_between)
    print("holds")
```

<!-- output -->
```text
holds
```

Without a `seed`, every run tries different values. A failure prints the seed it used, so nothing is lost.

## Raising is failing too

A property may return nothing useful and raise instead, which gives a better error line. `std.testing` assertions work as they are.

```mojo
from mozz import forall, integers
from std.testing import assert_equal


def digits_add_up(n: Int) raises -> Bool:
    var sum = 0
    for c in String(n).codepoint_slices():
        sum += Int(String(c))
    assert_equal(sum % 9, n % 9)
    return True


def main() raises:
    forall(integers(0, 1_000_000), digits_add_up)
    print("casting out nines works")
```

<!-- output -->
```text
casting out nines works
```

`integers(0, 1_000_000)` replaced the type here. It is a *strategy*, which is the subject of the [next chapter](02-strategies.md).

## Finding properties

Four shapes cover most code:

- **There and back.** `decode(encode(x)) == x`. Parsers, serializers, compression.
- **Twice is once.** `sort(sort(x)) == sort(x)`. Anything that normalizes.
- **Two ways, one answer.** A fast version against a slow, obvious one.
- **Something survives.** Sorting keeps the length; a balanced tree stays balanced.
