---
title: 2. Strategies
section: Tutorial
order: 2
summary: Describe exactly which values to generate, and check that the interesting ones come up.
---

# 2. Strategies

A strategy describes a set of values and how to pick one. `sample` shows what a strategy produces, which is the quickest way to learn them.

```mojo
from mozz import (
    booleans,
    floats,
    integers,
    lists,
    optionals,
    sample,
    sampled_from,
    text,
    tuples,
)


def main() raises:
    print(sample(integers(0, 100), 6, seed=1))
    print(sample(floats(-1, 1), 3, seed=1))
    print(sample(text("abc", max_len=5), 4, seed=2))
    print(sample(lists(booleans(), max_len=3), 3, seed=3))
    print(sample(sampled_from([80, 443, 8080]), 4, seed=1))
    print(sample(optionals(integers(1, 9)), 4, seed=1))
    print(sample(tuples(integers(1, 6), text("xyz", min_len=1)), 2, seed=1))
```

<!-- output -->
```text
[75, 100, 11, 7, 0, 14]
[-0.10015090353378375, -1.0, -0.131]
[bab, cb, ccc, bbbaa]
[[True, True], [], [True, False]]
[8080, 8080, 80, 8080]
[7, None, 2, 9]
[(5, z), (2, yxxzyxyxx)]
```

| Strategy | Values |
|---|---|
| `integers(low, high)` | `Int`, both ends included |
| `scalars[DType.uint16](low, high)` | Any integer type |
| `floats(low, high)` | `Float64`; pass a dtype for others, and `allow_nan`, `allow_infinity` to include those |
| `booleans()` | `False`, `True` |
| `text(alphabet, min_len, max_len)` | `String`; all of Unicode if no alphabet is given |
| `binary(min_len, max_len)` | `List[UInt8]` |
| `lists(element, min_len, max_len)` | `List` |
| `dicts(keys, values, min_len, max_len)` | `Dict` with distinct keys |
| `optionals(inner)` | `Optional` |
| `tuples(a, b, ...)` | `Tuple` |
| `just(value)` | Always that value |
| `sampled_from([a, b, c])` | One of a list |
| `one_of(a, b, ...)` | A value from one of several strategies |
| `arbitrary[T]()` | Any `T`, from its fields; see [the next chapter](03-custom-types.md) |

Numbers near zero and at both ends of a range come up far more often than chance would have it, because that is where bugs are.

## Changing values

`map` transforms, `filter` rejects, and `flat_map` picks a second strategy from the first value.

```mojo
from mozz import integers, lists, sample
from mozz.strategy import Lists, Scalars


def main() raises:
    var even = integers(0, 50).map(lambda (var v: Int) -> Int: v * 2)
    print(sample(even, 5, seed=1))

    var odd = integers(0, 100).filter(lambda (v: Int) -> Bool: v % 2 == 1)
    print(sample(odd, 5, seed=1))

    # Rows that all have the same width.
    var grid = integers(1, 3).flat_map(
        lambda (var width: Int) raises -> Lists[Lists[Scalars[DType.int]]]: lists(
            lists(integers(0, 9), min_len=width, max_len=width),
            min_len=2,
            max_len=2,
        )
    )
    print(sample(grid, 3, seed=1))
```

<!-- output -->
```text
[76, 100, 22, 6, 2]
[75, 11, 7, 9, 9]
[[[7, 1, 7], [1, 5, 9]], [[0, 1], [9, 3]], [[3], [0]]]
```

Prefer `map` to `filter` when either would do. Every value that a filter rejects is work thrown away, and `forall` gives up if nearly all of them are.

## Writing a generator

For anything longer, write a function that takes a `Source` and draws what it needs. `from_function` turns it into a strategy.

```mojo
from mozz import Source, from_function, integers, sample, sampled_from, text


def url(mut src: Source) raises -> String:
    var schemes: List[String] = ["http", "https"]
    var out = src.draw(sampled_from(schemes^)) + "://"
    out += src.draw(text("abc", min_len=1, max_len=6)) + ".com"
    if src.choose(1) == 1:
        out += ":" + String(src.draw(integers(1, 65_535)))
    for _ in range(src.draw(integers(0, 3))):
        out += "/" + src.draw(text("xyz", min_len=1, max_len=3))
    return out^


def main() raises:
    for u in sample(from_function(url), 5, seed=1):
        print(u)
```

<!-- output -->
```text
https://c.com/xx/xy
http://bcba.com:27097
https://bcbbbb.com:14/yyy/yy
http://c.com:10175/x
http://bc.com/zxy/zx
```

`src.choose(n)` returns a number from 0 to `n`. Shrinking lowers it, so give the simplest outcome the number 0. That is all a generator has to do to shrink well.

## Are the values any good?

In the [quickstart](../quickstart.md) a property passed because the case that broke it never came up. `distribution` counts what a strategy produces.

```mojo
from mozz import distribution, integers, lists


def has_duplicates(xs: List[Int]) -> String:
    for i in range(len(xs)):
        for j in range(i):
            if xs[i] == xs[j]:
                return "has duplicates"
    return "all different"


def main() raises:
    print(distribution(lists(integers()), has_duplicates, seed=1))
    print(distribution(lists(integers(0, 9)), has_duplicates, seed=1))
```

<!-- output -->
```text
 95.0%  all different
  5.0%  has duplicates

 56.8%  has duplicates
 43.2%  all different
```

A test of code that removes duplicates needs the second strategy. mozz repeats elements on purpose, but a smaller range helps more.

## Skipping values

`assume` skips a trial from inside the property. It suits conditions that rarely fail.

```mojo
from mozz import assume, forall, integers, tuples


def division_undoes_multiplication(pair: Tuple[Int, Int]) raises -> Bool:
    assume(pair[1] != 0)
    return pair[0] * pair[1] // pair[1] == pair[0]


def main() raises:
    forall(
        tuples(integers(-10_000, 10_000), integers(-10_000, 10_000)),
        division_undoes_multiplication,
    )
    print("holds")
```

<!-- output -->
```text
holds
```

Next: [strategies for your own types](03-custom-types.md).
