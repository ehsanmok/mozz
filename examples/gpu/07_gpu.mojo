"""The same ideas on a GPU: properties, agreement with the host, fuzzing.

Needs an accelerator and ``max-core``; see ``mozz/gpu/LICENSE-GPU.md``.

Run:
    pixi run -e gpu run examples/gpu/07_gpu.mojo
"""

from mozz import FuzzConfig
from mozz.gpu import agree, forall, run_fuzz


def average(a: UInt32, b: UInt32) -> UInt32:
    return (a + b) / 2  # overflows


def average_is_between(v: SIMD[DType.uint32, 2]) -> Bool:
    var middle = average(v[0], v[1])
    return min(v[0], v[1]) <= middle and middle <= max(v[0], v[1])


def is_positive(v: Float32) -> Bool:
    return v > 0


def decode(data: Span[UInt8, ImmAnyOrigin]) -> Int:
    """Returns how far it got, or a negative number for a bug."""
    comptime magic = "MOZZ".as_bytes()
    comptime for i in range(4):
        comptime want = magic[i]
        if len(data) <= i or data[i] != want:
            return i
    if len(data) > 4 and data[4] == 0:
        return -1
    return 4


def main() raises:
    try:
        forall[average_is_between](trials=1 << 26, seed=1)
    except e:
        print(e, "\n")

    # Apple GPUs treat the smallest floats as zero, so this differs there.
    try:
        agree[is_positive](seed=1)
        print("this device agrees with the host\n")
    except e:
        print(e)

    # Four magic bytes are 1 in 4 billion by luck; the results guide it there.
    var report = run_fuzz[decode](
        FuzzConfig(max_runs=1 << 24, seed=1, crash_dir="")
    )
    if len(report.crashes) != 1:
        raise Error("expected a failure")
