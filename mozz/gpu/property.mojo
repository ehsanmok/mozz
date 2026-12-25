"""Property tests that run on a GPU.

The property is compiled for the device and tried on millions of values per
dispatch. Generated values never leave the device: it reports only the number
of the first failing trial. The host rebuilds that value, then shrinks it by
testing candidates on the device again, so the result is a failure of the
device code and not of the host's version of it.
"""

from max.gpu import global_idx
from max.gpu.host import DeviceBuffer, DeviceContext
from std.atomic import Atomic
from std.sys import size_of

from ..property import _report, _Search
from ..rng import resolve_seed
from ..show import show_value
from ..shrink import Attempt, Shrinker, attempt
from ..source import Source, parse_tape
from .draws import (
    DeviceValue,
    Draws,
    SourceChooser,
    TapeWriter,
    draw_value,
)


comptime _BLOCK = 256
"""Threads per group."""
comptime _BATCH = 1 << 22
"""Most trials per dispatch. Short dispatches keep a desktop responsive."""


def forall[
    T: DeviceValue, //, prop: def(T) thin -> Bool
](
    ctx: Optional[DeviceContext[]] = None,
    *,
    trials: Int = 1 << 24,
    seed: UInt64 = 0,
    max_shrinks: Int = 2_000,
    replay: String = "",
) raises:
    """Test a property on a GPU, on values generated from their type.

    ```mojo
    from mozz.gpu import forall

    def half_is_smaller(v: UInt32) -> Bool:
        return v / 2 <= v

    def main() raises:
        forall[half_is_smaller](trials=1 << 26)
    ```

    Parameters:
        T:    Type of the value: numbers, ``Bool``, ``SIMD`` and structs of
            these. Implement ``DeviceArbitrary`` for types with invariants.
        prop: The property. It runs on the device, so it cannot raise,
            allocate, or use types the device lacks, such as ``Float64`` on
            Apple GPUs.

    Args:
        ctx:         Device to use; the default accelerator if omitted.
        trials:      How many values to test, rounded up to a multiple of 256.
        seed:        PRNG seed; 0 picks one, which a failure report shows.
        max_shrinks: Most candidates to run while simplifying. Each is one
            dispatch.
        replay:      Run only this one value, given by a failure report.

    Raises:
        Error: If the property fails, with the simplest failing value, or if
            there is no device.
    """
    var device = ctx.value() if ctx else DeviceContext()
    var probe = _Probe[T](device)

    def trial(mut src: Source) raises {mut probe} -> Bool:
        var chooser = SourceChooser(src)
        return probe.passes[prop](draw_value[T](chooser))

    def failing_trial(used: UInt64) raises {imm} -> Optional[UInt64]:
        return _first_failure[_forall_kernel[prop]](device, trials, used)

    var error = _find_and_shrink[T](
        trial, failing_trial, seed, max_shrinks, replay
    )
    if not error:
        return
    var report = String(error.value().report)
    if prop(error.value().value):
        report += (
            "\n  note:     the same value passes on the host, so the device"
            " computes something different"
        )
    raise Error(report)


def agree[
    T: DeviceValue, U: DeviceValue & Equatable, //, f: def(T) thin -> U
](
    ctx: Optional[DeviceContext[]] = None,
    *,
    trials: Int = 1 << 20,
    seed: UInt64 = 0,
    max_shrinks: Int = 2_000,
    replay: String = "",
) raises:
    """Check that a function returns the same on the GPU and on the host.

    For code that must behave alike on both, such as a kernel with a CPU
    fallback. Every result is compared, so this runs at the host's speed. Two
    NaNs count as the same.

    ```mojo
    from mozz.gpu import agree

    def scaled(v: Float32) -> Int32:
        return Int32(max(min(v, 1000), -1000) * 8)

    def main() raises:
        agree[scaled]()
    ```

    Parameters:
        T: Type of the argument.
        U: Type of the result.
        f: The function to compare.

    Args:
        ctx:         Device to use; the default accelerator if omitted.
        trials:      How many values to test, rounded up to a multiple of 256.
        seed:        PRNG seed; 0 picks one, which a failure report shows.
        max_shrinks: Most candidates to run while simplifying.
        replay:      Run only this one value.

    Raises:
        Error: If any result differs, with the simplest such argument.
    """
    var device = ctx.value() if ctx else DeviceContext()
    var probe = _Probe[T](device)

    def trial(mut src: Source) raises {mut probe} -> Bool:
        var chooser = SourceChooser(src)
        var value = draw_value[T](chooser)
        var there = probe.call[f](value)
        var here = f(value)
        if _same(there, here):
            return True
        raise Error(
            "results differ: ",
            show_value(there),
            " on the device, ",
            show_value(here),
            " on the host",
        )

    def failing_trial(used: UInt64) raises {imm} -> Optional[UInt64]:
        return _first_difference[f](device, trials, used)

    var error = _find_and_shrink[T](
        trial, failing_trial, seed, max_shrinks, replay
    )
    if error:
        raise Error(error.value().report)


def _same[U: DeviceValue & Equatable](a: U, b: U) -> Bool:
    """Compare by value, then by bits so that equal NaNs match."""
    if a == b:
        return True
    var x = Pointer(to=a).unsafe_bitcast[UInt8]()
    var y = Pointer(to=b).unsafe_bitcast[UInt8]()
    for i in range(size_of[U]()):
        if x.unsafe_offset(i)[] != y.unsafe_offset(i)[]:
            return a != a and b != b
    return True


# ── Finding a failure ─────────────────────────────────────────────────────────


@fieldwise_init
struct _DeviceFailure[T: DeviceValue](Copyable):
    var report: String
    var value: Self.T


def _find_and_shrink[
    T: DeviceValue
](
    trial: Some[def(mut Source) raises -> Bool],
    failing_trial: Some[def(UInt64) raises -> Optional[UInt64]],
    seed: UInt64,
    max_shrinks: Int,
    replay: String,
) raises -> Optional[_DeviceFailure[T]]:
    """Run the search on the device and everything else on the host."""

    def show(mut src: Source) raises -> Bool:
        var chooser = SourceChooser(src)
        src.note(show_value(draw_value[T](chooser)))
        return True

    var found = _Search(resolve_seed(seed))
    var tape: List[UInt64]
    if replay:
        tape = parse_tape(replay)
        found.trials = 1
    else:
        var number = failing_trial(found.seed)
        if not number:
            return None
        found.trials = Int(number.value()) + 1
        var writer = TapeWriter(Draws(found.seed, number.value()))
        _ = draw_value[T](writer)
        tape = writer.tape.copy()

    var first = attempt(trial, Source(replay=tape^), None)
    found.original = first.src.tape.copy()
    if not first.failed:
        if replay:
            return None
        found.flaky = "the property returned False on the device"
        found.best = first^
    else:
        var shrinker = Shrinker(first^, 0 if replay else max_shrinks, None)
        shrinker.run(trial)
        found.steps = shrinker.steps
        found.runs = shrinker.runs
        swap(found.best, shrinker.best)
    var src = Source(replay=found.best.src.tape.copy())
    var chooser = SourceChooser(src)
    var value = draw_value[T](chooser)
    return Optional(
        _DeviceFailure[T](_report(found, show, False, "value"), value)
    )


def _forall_kernel[
    T: DeviceValue, //, prop: def(T) thin -> Bool
](first: Pointer[UInt32, MutAnyOrigin], seed: UInt64, start: UInt64,):
    var draws = Draws(seed, start + UInt64(global_idx.x))
    if not prop(draw_value[T](draws)):
        Atomic[UInt32].min(first, UInt32(global_idx.x))


def _first_failure[
    kernel: def(Pointer[UInt32, MutAnyOrigin], UInt64, UInt64) thin -> None
](ctx: DeviceContext[], trials: Int, seed: UInt64) raises -> Optional[UInt64]:
    """Run trials in batches and return the lowest failing number."""
    var first = ctx.enqueue_create_buffer[DType.uint32](1)
    first.enqueue_fill(UInt32.max)
    var done = 0
    while done < trials:
        var groups = (min(trials - done, _BATCH) + _BLOCK - 1) // _BLOCK
        ctx.enqueue_function[kernel](
            first.unsafe_ptr(),
            seed,
            UInt64(done),
            grid_dim=groups,
            block_dim=_BLOCK,
        )
        with first.map_to_host() as host:
            if host[0] != UInt32.max:
                return Optional(UInt64(done) + UInt64(host[0]))
        done += groups * _BLOCK
    return None


def _call_kernel[
    T: DeviceValue, U: DeviceValue, //, f: def(T) thin -> U
](results: Pointer[UInt8, MutAnyOrigin], seed: UInt64, start: UInt64):
    var i = Int(global_idx.x)
    var draws = Draws(seed, start + UInt64(i))
    results.unsafe_offset(i * size_of[U]()).unsafe_bitcast[U]().unsafe_write(
        f(draw_value[T](draws))
    )


def _first_difference[
    T: DeviceValue, U: DeviceValue & Equatable, //, f: def(T) thin -> U
](ctx: DeviceContext[], trials: Int, seed: UInt64) raises -> Optional[UInt64]:
    """Compare every result and return the lowest differing number."""
    comptime BATCH = 1 << 18
    var results = ctx.enqueue_create_buffer[DType.uint8](BATCH * size_of[U]())
    var done = 0
    while done < trials:
        var groups = (min(trials - done, BATCH) + _BLOCK - 1) // _BLOCK
        ctx.enqueue_function[_call_kernel[f]](
            results.unsafe_ptr(),
            seed,
            UInt64(done),
            grid_dim=groups,
            block_dim=_BLOCK,
        )
        with results.map_to_host() as host:
            var there = host.unsafe_ptr().unsafe_bitcast[U]()
            for i in range(groups * _BLOCK):
                var draws = Draws(seed, UInt64(done + i))
                if not _same(there.unsafe_offset(i)[], f(draw_value[T](draws))):
                    return Optional(UInt64(done + i))
        done += groups * _BLOCK
    return None


# ── Testing one value ─────────────────────────────────────────────────────────


def _probe_kernel[
    T: DeviceValue, U: DeviceValue, //, f: def(T) thin -> U
](value: Pointer[UInt8, MutAnyOrigin], result: Pointer[UInt8, MutAnyOrigin]):
    if global_idx.x == 0:
        result.unsafe_bitcast[U]().unsafe_write(f(value.unsafe_bitcast[T]()[]))


struct _Probe[T: DeviceValue](Movable):
    """Runs a function on the device for a single argument."""

    comptime _RESULT = 256
    """Room for the largest result, in bytes."""
    var ctx: DeviceContext[]
    var value: DeviceBuffer[DType.uint8]
    var result: DeviceBuffer[DType.uint8]

    def __init__(out self, ctx: DeviceContext[]) raises:
        self.ctx = ctx
        self.value = ctx.enqueue_create_buffer[DType.uint8](
            max(1, size_of[Self.T]())
        )
        self.result = ctx.enqueue_create_buffer[DType.uint8](Self._RESULT)

    def call[
        U: DeviceValue, //, f: def(Self.T) thin -> U
    ](mut self, value: Self.T) raises -> U:
        """Call ``f(value)`` on the device."""
        comptime assert (
            size_of[U]() <= Self._RESULT
        ), "mozz.gpu: results are limited to 256 bytes"
        with self.value.map_to_host() as host:
            host.unsafe_ptr().unsafe_bitcast[Self.T]().unsafe_write(value)
        self.ctx.enqueue_function[_probe_kernel[f]](
            self.value.unsafe_ptr(),
            self.result.unsafe_ptr(),
            grid_dim=1,
            block_dim=1,
        )
        with self.result.map_to_host() as host:
            return host.unsafe_ptr().unsafe_bitcast[U]()[]

    def passes[
        prop: def(Self.T) thin -> Bool
    ](mut self, value: Self.T) raises -> Bool:
        """Test one value on the device."""
        return self.call[prop](value)
