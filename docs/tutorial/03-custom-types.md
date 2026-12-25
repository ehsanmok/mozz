---
title: 3. Your own types
section: Tutorial
order: 3
summary: Generate structs from their fields, and teach mozz about types with rules.
---

# 3. Your own types

## Nothing to write

`forall[T]` reads the fields of `T` at compile time and generates each one.

```mojo
from mozz import forall


@fieldwise_init
struct Color(Copyable, Equatable, Writable):
    var r: UInt8
    var g: UInt8
    var b: UInt8


def lighter(c: Color) -> Color:
    return Color(c.r + 40, c.g + 40, c.b + 40)


def never_gets_darker(c: Color) -> Bool:
    var after = lighter(c)
    return after.r >= c.r and after.g >= c.g and after.b >= c.b


def main() raises:
    forall[Color](never_gets_darker, seed=1)
```

<!-- output -->
```text
Error: mozz: property failed after 1 trial
  value:    Color(r=0, g=0, b=216)
  found as: Color(r=191, g=255, b=0)
  error:    the property returned False
  shrunk:   6 steps, 44 runs
  seed:     1
  replay:   replay="0.0.d8"
```

`UInt8` wraps around, and 216 is the first value where 40 more does.

Supported fields are numbers of every width, `SIMD` vectors, `Bool`, `String`, `List`, `Optional`, `Dict`, `Set`, `Tuple`, and structs made of these. The struct needs `Copyable`. With `Writable` you choose how it looks in reports; `@fieldwise_init` is not required.

Fields shrink in the order they are declared, so put the one you most want to see small first.

## Types with rules

Any three bytes make a color. Not any two integers make an interval, and a test full of backwards intervals finds only its own mistakes. A type like that implements `Arbitrary`.

```mojo
from mozz import Arbitrary, Source, forall, integers


@fieldwise_init
struct Interval(Arbitrary, Copyable, Writable):
    """All numbers from ``low`` to ``high``, both included."""

    var low: Int
    var high: Int

    @staticmethod
    def arbitrary(mut src: Source) raises -> Self:
        var low = src.draw(integers(0, 100))
        return Self(low, src.draw(integers(low, 100)))

    def overlaps(self, other: Self) -> Bool:
        return self.low < other.high and other.low < self.high


def touching_intervals_overlap(pair: Tuple[Interval, Interval]) -> Bool:
    ref a = pair[0]
    ref b = pair[1]
    var shared = max(a.low, b.low) <= min(a.high, b.high)
    return a.overlaps(b) == shared


def main() raises:
    forall[Tuple[Interval, Interval]](touching_intervals_overlap, seed=1)
```

<!-- output -->
```text
Error: mozz: property failed after 21 trials
  value:    (Interval(low=0, high=0), Interval(low=0, high=0))
  found as: (Interval(low=0, high=0), Interval(low=0, high=29))
  error:    the property returned False
  shrunk:   1 step, 3 runs
  seed:     1
  replay:   replay="0.0.0.0"
```

Two intervals that hold only the number 0 share it, and `overlaps` says they do not: it needs `<=`. The method applies wherever the type appears, here inside a tuple.

## One type, several strategies

`Arbitrary` gives a type its usual values. When one test needs special ones, build a strategy for that test and leave the type alone. `arbitrary[T]()` is the derived strategy as a value, so it composes with the rest.

```mojo
from mozz import arbitrary, lists, sample


@fieldwise_init
struct User(Copyable, Writable):
    var id: UInt16
    var admin: Bool


def main() raises:
    var admins = arbitrary[User]().filter(lambda (u: User) -> Bool: u.admin)
    print(sample(lists(admins^, min_len=1, max_len=2), 2, seed=4))
```

<!-- output -->
```text
[[User(id=514, admin=True), User(id=12488, admin=True)], [User(id=19, admin=True), User(id=65534, admin=True)]]
```

Next: [how failing values get simple](04-shrinking.md).
