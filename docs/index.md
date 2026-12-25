---
title: Overview
section: Start Here
order: 0
summary: Property-based testing and fuzzing for Mojo, with automatic shrinking, crash isolation and an opt-in GPU engine.
---

# mozz documentation

mozz finds inputs that break your code and hands back the smallest one. State what should always be true, or give it a function that takes bytes, and it does the rest: it generates inputs, catches errors, aborts and hangs, simplifies the failure, and prints a line that repeats it.

```mojo
from mozz import forall


@fieldwise_init
struct Color(Copyable, Equatable, Writable):
    var r: UInt8
    var g: UInt8
    var b: UInt8

    def lighter(self) -> Self:
        return Self(self.r + 40, self.g + 40, self.b + 40)


def main() raises:
    forall[Color](lambda (c: Color) -> Bool: c.lighter().r >= c.r, seed=1)
```

<!-- output -->
```text
Error: mozz: property failed after 12 trials
  value:    Color(r=216, g=0, b=0)
  found as: Color(r=222, g=172, b=17)
  error:    the property returned False
  shrunk:   3 steps, 47 runs
  seed:     1
  replay:   replay="d8.0.0"
```

There is no generator and no shrinking code here. mozz read the fields of `Color`.

![What you call, the engine behind it, and what you get back](diagrams/architecture.excalidraw.svg)

## Choose your starting point

| If you want to... | Start here |
|---|---|
| Install mozz and find a first bug | [Quickstart](quickstart.md) |
| Learn the library in order | [Tutorial](tutorial/01-first-property.md) |
| Decide which function fits your test | [Choosing an API](guides/choosing-an-api.md) |
| Translate from Hypothesis, proptest or fast-check | [Coming from other libraries](guides/coming-from-other-libraries.md) |
| Run it on every commit | [CI and regressions](guides/ci-and-regressions.md) |
| Test GPU kernels | [GPU](guides/gpu.md) |
| Upgrade from 0.2 | [Migrating to 0.3](migrating-to-0.3.md) |
| Look up a signature | [API reference](mozz/index.html) |

## Tutorial

Seven short chapters of complete programs, each with the output it prints.

1. [A first property](tutorial/01-first-property.md)
2. [Strategies](tutorial/02-strategies.md): which values to generate
3. [Your own types](tutorial/03-custom-types.md)
4. [Shrinking](tutorial/04-shrinking.md): how failures get simple
5. [Fuzzing a parser](tutorial/05-fuzzing-a-parser.md)
6. [Crashes and replay](tutorial/06-crashes-and-replay.md)
7. [Stateful testing](tutorial/07-stateful-testing.md)

## Reference

- [Why mozz](why.md) compares it with other tools and lists what it leaves out.
- [Architecture](architecture.md) explains the engine and its files.
- [Configuration](configuration.md) lists every option and its default.
- [Performance](performance.md) has the measurements, including the ones that fell short.
- [Examples](examples.md) are runnable programs in the repository.

Every program in these pages is compiled, and its output compared, by `pixi run -e dev doc-check`.
