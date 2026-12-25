---
title: GPU
section: Guides
order: 4
summary: Test kernels on the device itself, over a billion values a second, and check that device and host agree.
---

# GPU

`mozz.gpu` compiles a property or a fuzz target for the device and runs it there. That serves two purposes. Code meant for a GPU gets tested on a GPU, and a search can cover far more values.

## Turning it on

Add `max-core` to your own dependencies:

```toml
[dependencies]
mozz     = ">=0.3.0,<0.4"
max-core = "==26.8"
```

`max-core` is governed by the [MAX License](https://www.modular.com/legal/max-license), which is not an open-source license. mozz itself is MIT, and depending on it alone installs nothing from MAX. See [`LICENSE-GPU.md`](https://github.com/ehsanmok/mozz/blob/main/mozz/gpu/LICENSE-GPU.md).

## Properties

```mojo
from mozz.gpu import forall


def average_is_between(v: SIMD[DType.uint32, 2]) -> Bool:
    var middle = (v[0] + v[1]) / 2
    return min(v[0], v[1]) <= middle and middle <= max(v[0], v[1])


def main() raises:
    forall[average_is_between](trials=1 << 26, seed=1)
```

<!-- output -->
```text
Error: mozz: property failed after 3 trials
  value:    [1, 4294967295]
  found as: [626499946, 4263023187]
  error:    the property returned False
  shrunk:   20 steps, 152 runs
  seed:     1
  replay:   replay="1.ffffffff"
```

The property is a parameter, in square brackets, because it has to be compiled for the device. Its argument can be a number, a `Bool`, a `SIMD` vector, or a struct of these. It cannot raise or allocate.

Each trial computes its value from the seed and the trial number. The device reports the first number that failed, the host rebuilds that value, and shrinking tests each candidate on the device again. So the result is a failure of the device code.

A struct with rules implements `DeviceArbitrary`:

```mojo
from mozz.gpu import Chooser, DeviceArbitrary, draw_integer, forall


@fieldwise_init
struct Range(DeviceArbitrary, ImplicitlyCopyable, RegisterPassable, Writable):
    var low: Int32
    var high: Int32

    @staticmethod
    def arbitrary[C: Chooser](mut src: C) -> Self:
        var low = draw_integer[DType.int32](src, 0, 1_000)
        return Self(low, draw_integer[DType.int32](src, low, 1_000))


def width_is_not_negative(r: Range) -> Bool:
    return r.high - r.low >= 0


def main() raises:
    forall[width_is_not_negative](trials=1 << 24)
    print("holds for 16 million ranges")
```

<!-- output -->
```text
holds for 16 million ranges
```

## Does the device agree with the host?

`agree` runs a function on both and compares. It is meant for kernels with a CPU fallback.

```mojo
from mozz.gpu import agree


def is_positive(v: Float32) -> Bool:
    return v > 0


def main() raises:
    agree[is_positive](seed=1)
```

<!-- output -->
```text
Error: mozz: property failed after 418 trials
  value:    1e-45
  found as: 1.044685e-39
  error:    results differ: False on the device, True on the host
  shrunk:   19 steps, 67 runs
  seed:     1
  replay:   replay="0.2.1.0"
```

That is a real difference. Apple GPUs treat the smallest floating-point numbers as zero. This output is from an M3 Pro, and other devices may agree with the host here.

## Fuzzing

The target returns a number. A negative one is a failure. Any other says how far the input got, and an input that produces a new number joins the corpus.

```mojo
from mozz import FuzzConfig
from mozz.gpu import fuzz


def decode(data: Span[UInt8, ImmAnyOrigin]) -> Int:
    comptime magic = "MOZZ".as_bytes()
    comptime for i in range(4):
        comptime want = magic[i]
        if len(data) <= i or data[i] != want:
            return i  # stopped at byte i
    if len(data) > 4 and data[4] == 0:
        return -1
    return 4


def main() raises:
    fuzz[decode](
        FuzzConfig(max_runs=1 << 24, seed=1, crash_dir="", verbose=False)
    )
```

<!-- output -->
```text
Error: mozz: 1 distinct failure found on the device in 16777216 runs with seed 1
[mozz] failed on the device: the target returned -1
[mozz]   input:  5 bytes: "MOZZ\x00"
[mozz]   hits:   5264
```

Guessing four exact bytes takes about four billion tries. The numbers returned along the way lead there in a few steps. This is the whole trick to a good GPU target: return a different number for each stage.

Inputs are at most `size` bytes, 64 by default. Each thread keeps one in private memory, so choose the smallest size that fits.

## When not to use it

Compiling the kernel and starting the device take longer than a thousand trials on the CPU. Use the CPU for ordinary tests, for code that raises or allocates, and for strategies such as `lists` and `text`. Failures inside the kernel other than a returned value, such as a bounds check, are up to the driver and may go unnoticed.

Tested on Apple GPUs. The code has nothing specific to one vendor and compiles for CUDA, but it has not been run on NVIDIA or AMD hardware.
