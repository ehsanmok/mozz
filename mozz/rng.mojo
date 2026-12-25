"""Xoshiro256++ — fast, seedable, non-cryptographic PRNG.

Implementation of the xoshiro256++ algorithm by Vigna & Blackman (2018).
Period: 2^256 − 1.  Speed: ~1 ns/sample on ARM64.

State is four ``UInt64`` words initialized by running ``splitmix64`` on
the user-supplied seed.  This avoids the degenerate all-zero state.

Example:
    ```mojo
    var rng = Xoshiro256(seed=42)
    var byte = rng.next_byte()          # uniform random UInt8
    var n = rng.next_below(100)         # uniform in [0, 100)
    var buf = List[UInt8](capacity=32)
    for _ in range(32):
        buf.append(0)
    rng.fill(buf)                       # fill with random bytes
    ```
"""

from std.memory import Pointer
from std.time import perf_counter_ns

comptime _GAMMA: UInt64 = 0x9E3779B97F4A7C15
comptime _LANES = 8
comptime _WIDE_FILL_MIN = 192
"""Buffer size from which `fill` seeds and runs eight generators at once."""


@always_inline
def _mix64[
    width: Int
](x: SIMD[DType.uint64, width]) -> SIMD[DType.uint64, width]:
    """The splitmix64 finalizer, lane by lane.

    Parameters:
        width: Number of lanes.

    Args:
        x: Values to mix.

    Returns:
        Well-mixed values, one per lane.
    """
    var z = x
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
    z = (z ^ (z >> 27)) * 0x94D049BB133111EB
    return z ^ (z >> 31)


@always_inline
def _splitmix64(mut state: UInt64) -> UInt64:
    """Single step of splitmix64, used for seeding.

    Args:
        state: Mutable splitmix64 state; advanced in-place.

    Returns:
        A well-mixed 64-bit value derived from the new state.
    """
    state += _GAMMA
    return _mix64[1](state)


@always_inline
def _rotl64(x: UInt64, k: Int) -> UInt64:
    """Left-rotate ``x`` by ``k`` bits.

    Args:
        x: Value to rotate.
        k: Rotation amount (0–63).

    Returns:
        ``x`` rotated left by ``k`` bits.
    """
    return (x << UInt64(k)) | (x >> UInt64(64 - k))


def resolve_seed(seed: UInt64) -> UInt64:
    """Return ``seed``, or a fresh nonzero seed when it is 0.

    Callers print the resolved value, so a run started without a seed can
    still be repeated.

    Args:
        seed: Requested seed; 0 asks for a new one.

    Returns:
        A nonzero seed.
    """
    if seed != 0:
        return seed
    # The clock separates runs; the stack address separates processes that
    # start in the same tick.
    var x: UInt64 = 0
    var address = UInt64(Int(Pointer(to=x)))
    # 32 bits is plenty to vary runs and short enough to retype.
    var fresh = _mix64[1](UInt64(perf_counter_ns()) ^ (address << 20)) >> 32
    return fresh if fresh != 0 else 1


struct Xoshiro256(ImplicitlyCopyable):
    """Xoshiro256++ PRNG.

    Deterministic when constructed with an explicit nonzero ``seed``.
    Passing ``seed=0`` picks a fresh seed from the clock.

    All internal state is ``UInt64``; no heap allocation.

    Fields:
        s0, s1, s2, s3: The four 64-bit state words.
    """

    var s0: UInt64
    """State word 0."""
    var s1: UInt64
    """State word 1."""
    var s2: UInt64
    """State word 2."""
    var s3: UInt64
    """State word 3."""

    def __init__(out self, seed: UInt64 = 0):
        """Initialize the PRNG from a 64-bit seed.

        If ``seed`` is 0 a non-deterministic seed is derived from the clock
        (enough for fuzzing, not cryptographic).

        Args:
            seed: Seed value.  Pass the same value to replay a run.
        """
        var s = resolve_seed(seed)
        self.s0 = _splitmix64(s)
        self.s1 = _splitmix64(s)
        self.s2 = _splitmix64(s)
        self.s3 = _splitmix64(s)

    @always_inline
    def next_u64(mut self) -> UInt64:
        """Return the next uniformly random ``UInt64``.

        Advances the internal state by one step.

        Returns:
            A pseudo-random ``UInt64`` in ``[0, 2^64)``.
        """
        var result = _rotl64(self.s0 + self.s3, 23) + self.s0
        var t = self.s1 << 17
        self.s2 ^= self.s0
        self.s3 ^= self.s1
        self.s1 ^= self.s2
        self.s0 ^= self.s3
        self.s2 ^= t
        self.s3 = _rotl64(self.s3, 45)
        return result

    @always_inline
    def next_u32(mut self) -> UInt32:
        """Return the next uniformly random ``UInt32``.

        Returns:
            High 32 bits of ``next_u64()``.
        """
        return UInt32(self.next_u64() >> 32)

    @always_inline
    def next_byte(mut self) -> UInt8:
        """Return a uniformly random byte in ``[0, 255]``.

        Returns:
            A pseudo-random ``UInt8``.
        """
        return UInt8(self.next_u64() & 0xFF)

    @always_inline
    def next_below(mut self, n: UInt64) -> UInt64:
        """Return a uniformly random value in ``[0, n)``.

        Unbiased. Uses Lemire's multiply-shift, which needs a division only
        in the rare case that a draw has to be checked for rejection.

        Args:
            n: Upper bound (exclusive).  Must be > 0.

        Returns:
            A pseudo-random ``UInt64`` in ``[0, n)``.
        """
        if n <= 1:
            return 0
        var product = UInt128(self.next_u64()) * UInt128(n)
        if UInt64(product & 0xFFFFFFFFFFFFFFFF) < n:
            var threshold = (0 - n) % n  # (2^64 - n) mod n
            while UInt64(product & 0xFFFFFFFFFFFFFFFF) < threshold:
                product = UInt128(self.next_u64()) * UInt128(n)
        return UInt64(product >> 64)

    @always_inline
    def next_bool(mut self) -> Bool:
        """Return a uniformly random boolean (50 % each side).

        Returns:
            ``True`` or ``False`` with equal probability.
        """
        return (self.next_u64() & 1) == 1

    def fill(mut self, mut buf: List[UInt8]):
        """Fill ``buf`` with uniformly random bytes.

        Short buffers take one 8-byte store per PRNG call. Longer ones seed
        eight independent generators from this one and step them together.

        Args:
            buf: Destination byte list (modified in-place).
        """
        var n = len(buf)
        var ptr = buf.unsafe_ptr()
        var i = 0
        if n >= _WIDE_FILL_MIN:
            var base = self.next_u64()
            var lane = SIMD[DType.uint64, _LANES](0, 1, 2, 3, 4, 5, 6, 7)
            var s0 = _mix64[_LANES](base + lane * _GAMMA)
            var s1 = _mix64[_LANES](base + (lane + 8) * _GAMMA)
            var s2 = _mix64[_LANES](base + (lane + 16) * _GAMMA)
            var s3 = _mix64[_LANES](base + (lane + 24) * _GAMMA)
            while i + 64 <= n:
                var sum = s0 + s3
                var result = ((sum << 23) | (sum >> 41)) + s0
                ptr.unsafe_offset(i).unsafe_bitcast[UInt64]().unsafe_store(
                    result
                )
                var t = s1 << 17
                s2 ^= s0
                s3 ^= s1
                s1 ^= s2
                s0 ^= s3
                s2 ^= t
                s3 = (s3 << 45) | (s3 >> 19)
                i += 64
        while i + 8 <= n:
            ptr.unsafe_offset(i).unsafe_bitcast[UInt64]().unsafe_store(
                self.next_u64()
            )
            i += 8
        if i < n:
            var v = self.next_u64()
            while i < n:
                ptr.unsafe_offset(i).unsafe_store(UInt8(v & 0xFF))
                v >>= 8
                i += 1
