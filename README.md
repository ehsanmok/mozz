<h1 align="center">
  <img src="docs/logo.png" alt="mozz" width="220">
  <br>mozz
</h1>

<p align="center">
  <a href="https://prefix.dev/channels/mojo-forge/packages/mozz"><img src="https://img.shields.io/badge/mojo--forge-v0.3.0-d97706?style=flat-square" alt="mojo-forge v0.3.0"></a>
  <a href="https://github.com/ehsanmok/mozz/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/ehsanmok/mozz/ci.yml?branch=main&label=CI&style=flat-square" alt="CI"></a>
  <a href="https://ehsanmok.github.io/mozz/"><img src="https://img.shields.io/github/actions/workflow/status/ehsanmok/mozz/docs.yaml?branch=main&label=docs&style=flat-square" alt="Docs"></a>
  <a href="https://mojolang.org"><img src="https://img.shields.io/badge/Mojo-1.3%2B-f97316?style=flat-square" alt="Mojo 1.3+"></a>
  <a href="docs/guides/gpu.md"><img src="https://img.shields.io/badge/GPU-opt--in%2C%20MAX%2026.8-7c5cff?style=flat-square" alt="GPU: opt-in, MAX 26.8"></a>
  <a href="pixi.toml"><img src="https://img.shields.io/badge/dependencies-none-16a34a?style=flat-square" alt="No dependencies"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-eab308?style=flat-square" alt="License: MIT"></a>
  <a href="mozz/gpu/LICENSE-GPU.md"><img src="https://img.shields.io/badge/MAX%20binaries-MAX%20License-22d3ee?style=flat-square" alt="MAX binaries: MAX License"></a>
</p>

<p align="center"><em>Property-based testing and fuzzing for Mojo. Finds the input that breaks your code, and hands back the smallest one.</em></p>

<p align="center">
  <a href="https://ehsanmok.github.io/mozz/"><strong>Documentation</strong></a> ·
  <a href="https://ehsanmok.github.io/mozz/docs/quickstart/index.html">Quickstart</a> ·
  <a href="https://ehsanmok.github.io/mozz/docs/tutorial/01-first-property/index.html">Tutorial</a> ·
  <a href="https://ehsanmok.github.io/mozz/docs/guides/coming-from-other-libraries/index.html">Coming from Hypothesis &amp; proptest</a> ·
  <a href="https://ehsanmok.github.io/mozz/mozz/index.html">API Reference</a>
</p>

## What mozz is

mozz tests Mojo code with inputs you did not think of. You state a property and mozz looks for a value that breaks it, or you hand it a function that reads bytes and mozz looks for bytes that crash it.

Both run on one engine. It records every random choice behind a value, so it can simplify a failure by editing the choices and generating again. That works for structs, for `map` and `filter`, and for generators you write yourself, with no shrinking code from you. The same recording is the one-line `replay` in each report.

Aborts, failed bounds checks and hangs end a Mojo process, so `fuzz` runs its target in a child process and keeps going. `mozz.gpu` compiles properties and fuzz targets for a GPU and tests millions of values per dispatch, with no code specific to one vendor.

## State what should be true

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

`UInt8` wraps around, and 216 is the first red where 40 more does. There is no generator and no shrinking code to write: mozz reads the fields of `Color`. Paste the `replay` line into the call to test that one value again.

## Or throw bytes at a parser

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
        FuzzConfig(seed=1, crash_dir="", verbose=False),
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

A failed bounds check ends a Mojo process, and `try` cannot catch it. mozz runs the target in a child process, so aborts, segfaults and hangs become results: grouped, minimized and, with a `crash_dir`, saved for `replay`.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/diagrams/architecture.dark.excalidraw.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/diagrams/architecture.excalidraw.svg">
    <img src="docs/diagrams/architecture.excalidraw.svg" alt="What you call, the engine behind it, and what you get back" width="80%">
  </picture>
</p>

## What is in it

| | |
|---|---|
| **[Strategies](docs/tutorial/02-strategies.md)** | `integers`, `floats`, `text`, `lists`, `dicts`, `one_of` and more, with `map`, `filter` and `flat_map` |
| **[Your own types](docs/tutorial/03-custom-types.md)** | Generators derived from struct fields; `Arbitrary` for types with rules |
| **[Shrinking](docs/tutorial/04-shrinking.md)** | Works through any generator; `ShrinkStrategy` and `compose_shrink` to steer it |
| **[Fuzzing](docs/tutorial/05-fuzzing-a-parser.md)** | Isolation, timeouts, dictionaries, custom mutators, several processes |
| **[Replay](docs/tutorial/06-crashes-and-replay.md)** | Replay lines, regression files, and directories of saved crashes |
| **[Stateful testing](docs/tutorial/07-stateful-testing.md)** | The shortest sequence of calls that breaks a data structure |
| **[GPU](docs/guides/gpu.md)** | Properties and fuzz targets compiled for the device; `agree` compares it with the host |

No libFuzzer and no compiler flags. [Why mozz](docs/why.md) compares it with other tools and lists what it leaves out.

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

Requires [pixi](https://pixi.sh), on Linux or macOS. For the development version, add `preview = ["pixi-build"]` under `[workspace]`:

```toml
[dependencies]
mozz = { git = "https://github.com/ehsanmok/mozz.git", branch = "main" }
```

For `mozz.gpu`, also add `max-core = "==26.8"`. That package has [its own license](mozz/gpu/LICENSE-GPU.md), and mozz never installs it for you.

Upgrading from 0.2? Most code runs unchanged; see [Migrating to 0.3](docs/migrating-to-0.3.md).

## Documentation

The documentation site is built with [mojodoc](https://github.com/ehsanmok/mojodoc) and published at **[ehsanmok.github.io/mozz](https://ehsanmok.github.io/mozz/)** (preview it locally with `pixi run -e dev docs`):

- Start here: [Quickstart](https://ehsanmok.github.io/mozz/docs/quickstart/index.html) and [Why mozz](https://ehsanmok.github.io/mozz/docs/why/index.html)
- Tutorial: [First property](https://ehsanmok.github.io/mozz/docs/tutorial/01-first-property/index.html), [Strategies](https://ehsanmok.github.io/mozz/docs/tutorial/02-strategies/index.html), [Your own types](https://ehsanmok.github.io/mozz/docs/tutorial/03-custom-types/index.html), [Shrinking](https://ehsanmok.github.io/mozz/docs/tutorial/04-shrinking/index.html), [Fuzzing a parser](https://ehsanmok.github.io/mozz/docs/tutorial/05-fuzzing-a-parser/index.html), [Crashes and replay](https://ehsanmok.github.io/mozz/docs/tutorial/06-crashes-and-replay/index.html), and [Stateful testing](https://ehsanmok.github.io/mozz/docs/tutorial/07-stateful-testing/index.html)
- Guides: [Choosing an API](https://ehsanmok.github.io/mozz/docs/guides/choosing-an-api/index.html), [CI and regressions](https://ehsanmok.github.io/mozz/docs/guides/ci-and-regressions/index.html), [Coming from Hypothesis, fast-check or proptest](https://ehsanmok.github.io/mozz/docs/guides/coming-from-other-libraries/index.html), and [Testing on a GPU](https://ehsanmok.github.io/mozz/docs/guides/gpu/index.html)
- Reference: [Architecture](https://ehsanmok.github.io/mozz/docs/architecture/index.html), [Configuration](https://ehsanmok.github.io/mozz/docs/configuration/index.html), [Performance](https://ehsanmok.github.io/mozz/docs/performance/index.html), [Migrating to 0.3](https://ehsanmok.github.io/mozz/docs/migrating-to-0.3/index.html), [Examples](https://ehsanmok.github.io/mozz/docs/examples/index.html), and the [API](https://ehsanmok.github.io/mozz/mozz/index.html)

## Performance

Cost of mozz per input on one core of an Apple M3 Pro:

| Work | 0.2.3 | 0.3.0 | Faster |
|---|---|---|---|
| `fuzz`, 1,000 seeds of 256 bytes | 2,488 ns | 78 ns | 32x |
| `fuzz`, 1,000 seeds of 4 KB | 8,014 ns | 611 ns | 13x |
| `forall_bytes`, up to 1 KB | 495 ns | 41 ns | 12x |
| `fuzz`, the small default corpus | 156 ns | 77 ns | 2.0x |
| `forall[Int]`, the 0.2 form | 3.5 ns | 3.0 ns | 1.2x |

On the same laptop's GPU, `mozz.gpu.forall` tests 1.45 billion `UInt32` values a second, 13 times one CPU core. [Performance](docs/performance.md) has every row and how it was measured.

## Development

```bash
git clone https://github.com/ehsanmok/mozz.git && cd mozz
pixi run tests                  # tests and examples
pixi run -e gpu tests-gpu       # needs an accelerator
pixi run -e dev doc-check       # compiles the docs' code and compares its output
pixi run -e dev docs            # serves the docs at localhost:3000
```

## Status and scope

mozz is young, so APIs may change between minor versions. Fuzzing is guided by the target's error messages and accepted lengths, not by code coverage, because Mojo has no coverage instrumentation to read. Inputs differ from those 0.2 made for the same seed. The GPU path is tested on Metal; for CUDA it is only known to compile, and AMD is untested. [Why mozz](docs/why.md) has the full list of what it leaves out.

## License

[MIT](LICENSE). `mozz.gpu` uses `max-core`, which is governed by the [MAX License](https://www.modular.com/legal/max-license).
