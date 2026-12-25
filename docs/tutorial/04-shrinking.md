---
title: 4. Shrinking
section: Tutorial
order: 4
summary: How mozz simplifies a failure, how to steer it, and how to choose your own idea of simple.
---

# 4. Shrinking

## What happens after a failure

![A failing trial is recorded as a tape of numbers; shrinking edits the tape and runs the generator again](../diagrams/shrinking.excalidraw.svg)

A generator turns numbers into a value. When a trial fails, mozz writes those numbers down. The list is called the *tape*. Then it edits the tape: drop a part, set a number to zero, lower it. Each edited tape goes back through the generator and the property. If the property still fails, the edit stays.

The generator is always in between, so a simplified value obeys every rule the generator has. Here is a list of even numbers, built with `map` and `filter`:

```mojo
from mozz import forall, integers, lists


def total_is_small(xs: List[Int]) -> Bool:
    var total = 0
    for x in xs:
        total += x
    return total < 100


def main() raises:
    var even = integers(0, 1_000).map(lambda (var v: Int) -> Int: v * 2)
    var pairs = lists(even^).filter(
        lambda (xs: List[Int]) -> Bool: len(xs) % 2 == 0
    )
    forall(pairs, total_is_small, seed=1)
```

<!-- output -->
```text
Error: mozz: property failed after 1 trial
  value:    [0, 100]
  found as: [2000, 0, 62, 0, 116, 148]
  error:    the property returned False
  shrunk:   4 steps, 105 runs
  seed:     1
  replay:   replay="1.0.1.32.0"
```

Two elements, because an odd count is not allowed. Even, because `map` made them so. And exactly 100.

## The replay line is a tape

`replay="..."` in a report is the tape itself. It survives a changed seed or trial count. It stops meaning the same thing when you change the generator, so once a bug is fixed, keep the *value* as an example:

```mojo
from mozz import forall, integers, lists


def sorting_keeps_the_length(xs: List[Int]) -> Bool:
    var ys = xs.copy()
    sort(ys)
    return len(ys) == len(xs)


def main() raises:
    forall(
        lists(integers(0, 1_000)),
        sorting_keeps_the_length,
        examples=[[], [0, 100], [7, 7, 7]],
    )
    print("holds")
```

<!-- output -->
```text
holds
```

`examples` run first, every time. For failures you do not want to type in, see [regression files](../guides/ci-and-regressions.md).

## Your own idea of simple

The built-in shrinker looks for small. Sometimes another kind of value says more. Here a length overflows. The smallest one that does is 65,528, which takes a moment to recognize; 65,535 is the largest 16-bit number, and most people know it on sight. Pass a `ShrinkStrategy` to change what mozz looks for.

| Strategy | Moves toward |
|---|---|
| `NeutralShrink[T]()` | 0, `False`, empty, `None` |
| `BoundaryShrink[T]()` | 0, 1, -1, the limits of the type, powers of two and their neighbors |
| `RemoveElement[E]()` | Fewer elements, each left as it is |
| `compose_shrink[T](a, b, ...)` | One strategy for each field of a struct |

```mojo
from mozz import BoundaryShrink, NeutralShrink, compose_shrink, forall


@fieldwise_init
struct Packet(Copyable, Writable):
    var length: UInt16
    var channel: UInt8


def header_adds_eight(p: Packet) -> Bool:
    return p.length + 8 > p.length


def main() raises:
    try:
        forall[Packet](header_adds_eight, seed=1)
    except e:
        print(e, "\n")

    forall[Packet](
        header_adds_eight,
        shrink=compose_shrink[Packet](
            BoundaryShrink[UInt16](), NeutralShrink[UInt8]()
        ),
        seed=1,
    )
```

<!-- output -->
```text
mozz: property failed after 31 trials
  value:    Packet(length=65528, channel=0)
  found as: Packet(length=65535, channel=49)
  error:    the property returned False
  shrunk:   4 steps, 63 runs
  seed:     1
  replay:   replay="fff8.0"

Error: mozz: property failed after 31 trials
  value:    Packet(length=65535, channel=0)
  found as: Packet(length=65535, channel=49)
  error:    the property returned False
  shrunk:   1 step, 5 runs
  seed:     1
  replay:   replay="ffff.31"
```

The replay line of the second report leads to the value as it was found, and shrinks it again from there: a value made by a `ShrinkStrategy` has no tape of its own.

To write one, implement `shrink`, which lists simpler candidates for a value with the best first. mozz decides which of them still fail.

```mojo
from mozz import ShrinkStrategy, forall, text


struct Capitals(ShrinkStrategy):
    """Replaces one letter at a time with ``A``, and keeps the length."""

    comptime Value = String

    def __init__(out self):
        pass

    def shrink(self, value: String) raises -> List[String]:
        var out: List[String] = []
        var letters = value.as_bytes()
        for i in range(len(letters)):
            if letters[i] != UInt8(ord("A")):
                out.append(
                    String(value[byte=:i]) + "A" + String(value[byte = i + 1 :])
                )
        return out^


def has_no_q(s: String) -> Bool:
    return "Q" not in s


def main() raises:
    forall(
        text("ABCDEFGHIJKLMNOPQRSTUVWXYZ", min_len=8, max_len=8),
        has_no_q,
        shrink=Capitals(),
        seed=1,
    )
```

<!-- output -->
```text
Error: mozz: property failed after 3 trials
  value:    'AAAQAAAA'
  found as: 'OMYQGUEK'
  error:    the property returned False
  shrunk:   7 steps, 12 runs
  seed:     1
  replay:   replay="e.c.18.10.6.14.4.a"
```

## Finding instead of testing

`find` uses the same machinery to answer "what is the simplest value such that...". Here, another word with the same checksum as `mozz`:

```mojo
from mozz import find, text


def checksum(s: String) -> Int:
    var sum = 0
    for b in s.as_bytes():
        sum += Int(b)
    return sum % 256


def main() raises:
    var word = find(
        text("abcdefghijklmnopqrstuvwxyz", max_len=8),
        lambda (s: String) -> Bool: (
            s != "mozz" and checksum(s) == checksum("mozz")
        ),
        seed=1,
    )
    print(word)
```

<!-- output -->
```text
ao
```

## Limits

Shrinking is a search, and it stops at a value where no single edit helps. That is usually the simplest failure, though nothing guarantees it. It also stops after 20 seconds or `max_shrinks` candidates, and the report shows the best value so far.

Next: [fuzzing](05-fuzzing-a-parser.md).
