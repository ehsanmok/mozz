"""Byte-level mutation operators for fuzzing.

Eight mutators, and a weighted ``MutatorChain`` that picks one per call.

Every mutator has two methods. ``mutate`` returns a new ``List[UInt8]``.
``apply`` writes into a list the caller reuses, which is what ``fuzz()`` calls:
once the list has grown to the working size, a mutation allocates nothing.

Use ``default_mutator()`` to get the standard weighted chain.

Example:
    ```mojo
    from mozz import Xoshiro256, default_mutator

    var rng = Xoshiro256(seed=1)
    var chain = default_mutator()
    var input: List[UInt8] = [0x48, 0x65, 0x6C, 0x6C, 0x6F]  # "Hello"
    var mutated = chain.mutate(input, rng)
    ```
"""

from std.memory import unsafe_memcpy

from .corpus import Corpus
from .rng import Xoshiro256

comptime _BOUNDARY_BYTES: Array[UInt8, 7] = [
    0x00,
    0x01,
    0x7E,
    0x7F,
    0x80,
    0xFE,
    0xFF,
]
"""Byte values that parsers tend to mishandle."""

comptime _BOUNDARY_U16: Array[UInt16, 11] = [
    0x0000,
    0x0001,
    0x007F,
    0x0080,
    0x00FF,
    0x0100,
    0x7FFE,
    0x7FFF,
    0x8000,
    0xFFFE,
    0xFFFF,
]
"""16-bit values that parsers tend to mishandle."""


# ── Buffer helpers ────────────────────────────────────────────────────────────


@always_inline
def _boundary_byte(mut rng: Xoshiro256) -> UInt8:
    """Draw one boundary byte.

    Args:
        rng: PRNG state (advanced in-place).

    Returns:
        A member of ``_BOUNDARY_BYTES``.
    """
    var table = materialize[_BOUNDARY_BYTES]()
    return table[Int(rng.next_below(7))]


@always_inline
def _copy_to(input: ImmSpan[UInt8, _], mut dst: List[UInt8]):
    """Make ``dst`` a copy of ``input``, reusing its allocation.

    Args:
        input: Bytes to copy.
        dst:   Destination, resized to match.
    """
    var n = len(input)
    dst.resize(unsafe_uninit_length=n)
    unsafe_memcpy(dest=dst.unsafe_ptr(), src=input.unsafe_ptr(), count=n)


@always_inline
def _replace(
    input: ImmSpan[UInt8, _],
    start: Int,
    end: Int,
    middle: ImmSpan[UInt8, _],
    mut dst: List[UInt8],
):
    """Set ``dst`` to ``input[:start] + middle + input[end:]``.

    Args:
        input:  Source bytes.
        start:  First index replaced.
        end:    One past the last index replaced.
        middle: Bytes that take their place.
        dst:    Destination, resized to match.
    """
    var n = len(input)
    var m = len(middle)
    dst.resize(unsafe_uninit_length=start + m + n - end)
    var out = dst.unsafe_ptr()
    unsafe_memcpy(dest=out, src=input.unsafe_ptr(), count=start)
    unsafe_memcpy(
        dest=out.unsafe_offset(start), src=middle.unsafe_ptr(), count=m
    )
    unsafe_memcpy(
        dest=out.unsafe_offset(start + m),
        src=input.unsafe_ptr().unsafe_offset(end),
        count=n - end,
    )


@always_inline
def _word_bytes(word: UInt64) -> Array[UInt8, 8]:
    """Split a 64-bit draw into its eight bytes.

    Args:
        word: Value to split.

    Returns:
        The bytes, lowest first.
    """
    var bytes = Array[UInt8, 8](fill=0)
    for i in range(8):
        bytes[i] = UInt8((word >> UInt64(8 * i)) & 0xFF)
    return bytes^


# ── Mutator IDs ───────────────────────────────────────────────────────────────


struct MutatorId:
    """Integer IDs for each built-in mutator (used by ``MutatorChain``)."""

    comptime BIT_FLIP: Int = 0
    """``BitFlip``."""
    comptime BYTE_SUBSTITUTION: Int = 1
    """``ByteSubstitution``."""
    comptime BYTE_INSERTION: Int = 2
    """``ByteInsertion``."""
    comptime BYTE_DELETION: Int = 3
    """``ByteDeletion``."""
    comptime BLOCK_DUPLICATION: Int = 4
    """``BlockDuplication``."""
    comptime SPLICE: Int = 5
    """``Splice``."""
    comptime BOUNDARY_INT: Int = 6
    """``BoundaryInt``."""
    comptime DICTIONARY: Int = 7
    """``DictionaryToken``; needs tokens, see ``with_dictionary``."""


# ── Concrete mutators ─────────────────────────────────────────────────────────


struct BitFlip:
    """Flip 1–4 random bits at random positions.

    Finds off-by-one errors and flag-dependent branches.
    """

    def __init__(out self):
        """Create a BitFlip mutator."""
        pass

    @always_inline
    def apply(
        self,
        input: ImmSpan[UInt8, _],
        mut rng: Xoshiro256,
        mut dst: List[UInt8],
    ):
        """Flip 1–4 random bits.

        Args:
            input: The input bytes to mutate.
            rng:   PRNG state (advanced in-place).
            dst:   Receives the result; its allocation is reused.
        """
        _copy_to(input, dst)
        var n = len(dst)
        if n == 0:
            return
        for _ in range(Int(rng.next_below(4)) + 1):
            var at = Int(rng.next_below(UInt64(n)))
            dst[at] ^= UInt8(1) << UInt8(rng.next_below(8))

    def mutate(self, input: Span[UInt8, _], mut rng: Xoshiro256) -> List[UInt8]:
        """Flip 1–4 random bits.

        Args:
            input: The input bytes to mutate.
            rng:   PRNG state (advanced in-place).

        Returns:
            The mutated bytes as a new list.
        """
        var dst = List[UInt8]()
        self.apply(input, rng, dst)
        return dst^


struct ByteSubstitution:
    """Replace 1–4 bytes with random or boundary values.

    Boundary values (0x00, 0x7F, 0x80, 0xFF, ...) are chosen 30% of the time.
    """

    def __init__(out self):
        """Create a ByteSubstitution mutator."""
        pass

    @always_inline
    def apply(
        self,
        input: ImmSpan[UInt8, _],
        mut rng: Xoshiro256,
        mut dst: List[UInt8],
    ):
        """Replace 1–4 bytes with random or boundary values.

        Args:
            input: The input bytes to mutate.
            rng:   PRNG state (advanced in-place).
            dst:   Receives the result; its allocation is reused.
        """
        _copy_to(input, dst)
        var n = len(dst)
        if n == 0:
            return
        for _ in range(Int(rng.next_below(4)) + 1):
            var at = Int(rng.next_below(UInt64(n)))
            if rng.next_below(10) < 3:
                dst[at] = _boundary_byte(rng)
            else:
                dst[at] = rng.next_byte()

    def mutate(self, input: Span[UInt8, _], mut rng: Xoshiro256) -> List[UInt8]:
        """Replace 1–4 bytes with random or boundary values.

        Args:
            input: The input bytes to mutate.
            rng:   PRNG state (advanced in-place).

        Returns:
            The mutated bytes as a new list.
        """
        var dst = List[UInt8]()
        self.apply(input, rng, dst)
        return dst^


struct ByteInsertion:
    """Insert 1–8 random bytes at a random position.

    Exercises length parsing that assumes fixed-size fields.
    """

    def __init__(out self):
        """Create a ByteInsertion mutator."""
        pass

    @always_inline
    def apply(
        self,
        input: ImmSpan[UInt8, _],
        mut rng: Xoshiro256,
        mut dst: List[UInt8],
    ):
        """Insert 1–8 random bytes at a random position.

        Args:
            input: The input bytes to mutate.
            rng:   PRNG state (advanced in-place).
            dst:   Receives the result; its allocation is reused.
        """
        var count = Int(rng.next_below(8)) + 1
        var at = Int(rng.next_below(UInt64(len(input) + 1)))
        var fresh = _word_bytes(rng.next_u64())
        _replace(input, at, at, Span(fresh)[:count], dst)

    def mutate(self, input: Span[UInt8, _], mut rng: Xoshiro256) -> List[UInt8]:
        """Insert 1–8 random bytes at a random position.

        Args:
            input: The input bytes to mutate.
            rng:   PRNG state (advanced in-place).

        Returns:
            The mutated bytes as a new list.
        """
        var dst = List[UInt8]()
        self.apply(input, rng, dst)
        return dst^


struct ByteDeletion:
    """Delete 1–8 bytes at a random position.

    Exercises length checks and under-read recovery.
    """

    def __init__(out self):
        """Create a ByteDeletion mutator."""
        pass

    @always_inline
    def apply(
        self,
        input: ImmSpan[UInt8, _],
        mut rng: Xoshiro256,
        mut dst: List[UInt8],
    ):
        """Delete 1–8 bytes starting at a random position.

        Args:
            input: The input bytes to mutate.
            rng:   PRNG state (advanced in-place).
            dst:   Receives the result; its allocation is reused.
        """
        var n = len(input)
        if n == 0:
            dst.clear()
            return
        var count = Int(rng.next_below(UInt64(min(8, n)))) + 1
        var at = Int(rng.next_below(UInt64(n)))
        _replace(input, at, min(at + count, n), input[:0], dst)

    def mutate(self, input: Span[UInt8, _], mut rng: Xoshiro256) -> List[UInt8]:
        """Delete 1–8 bytes starting at a random position.

        Args:
            input: The input bytes to mutate.
            rng:   PRNG state (advanced in-place).

        Returns:
            The mutated bytes as a new list.
        """
        var dst = List[UInt8]()
        self.apply(input, rng, dst)
        return dst^


struct BlockDuplication:
    """Duplicate a random 1–32 byte slice and insert it elsewhere.

    Exercises repeated-field parsers and length-prefix bugs.
    """

    def __init__(out self):
        """Create a BlockDuplication mutator."""
        pass

    @always_inline
    def apply(
        self,
        input: ImmSpan[UInt8, _],
        mut rng: Xoshiro256,
        mut dst: List[UInt8],
    ):
        """Copy a random block and insert it at a random position.

        Args:
            input: The input bytes to mutate.
            rng:   PRNG state (advanced in-place).
            dst:   Receives the result; its allocation is reused.
        """
        var n = len(input)
        if n == 0:
            dst.clear()
            return
        var size = Int(rng.next_below(UInt64(min(32, n)))) + 1
        var source = Int(rng.next_below(UInt64(n - size + 1)))
        var at = Int(rng.next_below(UInt64(n + 1)))
        _replace(input, at, at, input[source : source + size], dst)

    def mutate(self, input: Span[UInt8, _], mut rng: Xoshiro256) -> List[UInt8]:
        """Copy a random block and insert it at a random position.

        Args:
            input: The input bytes to mutate.
            rng:   PRNG state (advanced in-place).

        Returns:
            The mutated bytes as a new list.
        """
        var dst = List[UInt8]()
        self.apply(input, rng, dst)
        return dst^


struct Splice:
    """Join a prefix of the input to a suffix of another corpus entry.

    Finds bugs that need features from two seeds at once. With fewer than two
    seeds the input is returned unchanged.
    """

    var _pool: Corpus

    def __init__(out self, corpus: List[List[UInt8]]):
        """Create a Splice mutator with its own copy of the seeds.

        Args:
            corpus: Current corpus seeds.
        """
        self._pool = Corpus(corpus)

    @staticmethod
    @always_inline
    def apply(
        input: ImmSpan[UInt8, _],
        pool: Corpus,
        mut rng: Xoshiro256,
        mut dst: List[UInt8],
    ):
        """Splice ``input`` with an entry of ``pool``, borrowing both.

        Args:
            input: The primary input bytes.
            pool:  Corpus to take the suffix from.
            rng:   PRNG state (advanced in-place).
            dst:   Receives the result; its allocation is reused.
        """
        var n = len(input)
        if pool.size() < 2 or n == 0:
            _copy_to(input, dst)
            return
        var other = pool.view(Int(rng.next_below(UInt64(pool.size()))))
        var head = Int(rng.next_below(UInt64(n + 1)))
        var tail = Int(rng.next_below(UInt64(len(other) + 1)))
        _replace(input[:head], head, head, other[tail:], dst)

    def mutate(self, input: Span[UInt8, _], mut rng: Xoshiro256) -> List[UInt8]:
        """Splice ``input`` with one of the seeds given at construction.

        Args:
            input: The primary input bytes.
            rng:   PRNG state (advanced in-place).

        Returns:
            A prefix of ``input`` followed by a suffix of another seed.
        """
        var dst = List[UInt8]()
        Self.apply(input, self._pool, rng, dst)
        return dst^


struct BoundaryInt:
    """Overwrite 1–2 bytes with an interesting integer.

    Targets off-by-one errors in payload-length fields. Two-byte values are
    written big-endian, as network formats do.
    """

    def __init__(out self):
        """Create a BoundaryInt mutator."""
        pass

    @always_inline
    def apply(
        self,
        input: ImmSpan[UInt8, _],
        mut rng: Xoshiro256,
        mut dst: List[UInt8],
    ):
        """Overwrite 1 or 2 bytes at a random position with a boundary value.

        Args:
            input: The input bytes to mutate.
            rng:   PRNG state (advanced in-place).
            dst:   Receives the result; its allocation is reused.
        """
        _copy_to(input, dst)
        var n = len(dst)
        if n == 0:
            return
        if rng.next_bool() or n < 2:
            dst[Int(rng.next_below(UInt64(n)))] = _boundary_byte(rng)
            return
        var table = materialize[_BOUNDARY_U16]()
        var at = Int(rng.next_below(UInt64(n - 1)))
        var value = table[Int(rng.next_below(11))]
        dst[at] = UInt8(value >> 8)
        dst[at + 1] = UInt8(value & 0xFF)

    def mutate(self, input: Span[UInt8, _], mut rng: Xoshiro256) -> List[UInt8]:
        """Overwrite 1 or 2 bytes at a random position with a boundary value.

        Args:
            input: The input bytes to mutate.
            rng:   PRNG state (advanced in-place).

        Returns:
            The mutated bytes as a new list.
        """
        var dst = List[UInt8]()
        self.apply(input, rng, dst)
        return dst^


struct DictionaryToken:
    """Insert a known token, or overwrite bytes with it.

    Random bytes almost never spell ``"Content-Length"`` or ``"null"``. Giving
    the fuzzer the words of a format gets it past the first keyword check.
    """

    @staticmethod
    @always_inline
    def apply(
        input: ImmSpan[UInt8, _],
        tokens: List[List[UInt8]],
        mut rng: Xoshiro256,
        mut dst: List[UInt8],
    ):
        """Place one of ``tokens`` at a random position.

        Args:
            input:  The input bytes to mutate.
            tokens: Tokens to choose from; if empty, ``input`` is copied.
            rng:    PRNG state (advanced in-place).
            dst:    Receives the result; its allocation is reused.
        """
        if len(tokens) == 0:
            _copy_to(input, dst)
            return
        ref token = tokens[Int(rng.next_below(UInt64(len(tokens))))]
        var n = len(input)
        var at = Int(rng.next_below(UInt64(n + 1)))
        var end = at if rng.next_bool() else min(n, at + len(token))
        _replace(input, at, end, Span(token), dst)


# ── MutatorChain ──────────────────────────────────────────────────────────────


struct MutatorChain(Copyable):
    """Picks one mutator per call by weight and applies it.

    Example:
        ```mojo
        from mozz import MutatorChain, MutatorId

        # Only ever flip bits or delete, three flips to each deletion.
        var chain = MutatorChain(
            [MutatorId.BIT_FLIP, MutatorId.BYTE_DELETION], [3, 1]
        )
        ```
    """

    var _ids: List[Int]
    var _weights: List[UInt32]
    var _total: UInt64
    var _snapshot: Corpus
    var _tokens: List[List[UInt8]]

    def __init__(
        out self,
        ids: List[Int],
        weights: List[UInt32],
        corpus: List[List[UInt8]] = List[List[UInt8]](),
    ):
        """Construct a chain with the given mutator IDs and weights.

        Args:
            ids:     List of ``MutatorId.*`` constants.
            weights: Parallel list of integer weights, not all zero.
            corpus:  Seeds for ``Splice`` when calling ``mutate`` directly.
                ``fuzz()`` supplies its own corpus.
        """
        debug_assert(
            len(ids) == len(weights), "MutatorChain: one weight per mutator"
        )
        self._ids = ids.copy()
        self._weights = weights.copy()
        self._snapshot = Corpus(corpus)
        self._tokens = List[List[UInt8]]()
        self._total = 0
        for weight in weights:
            self._total += UInt64(weight)
        debug_assert(self._total > 0, "MutatorChain: weights sum to zero")

    def with_dictionary(
        var self, tokens: List[String], weight: UInt32 = 20
    ) -> Self:
        """Return this chain with a dictionary mutator added.

        Args:
            tokens: Words of the input format, such as ``"GET "``.
            weight: How often to use one, relative to the other mutators.

        Returns:
            The extended chain.
        """
        for token in tokens:
            if token.byte_length() > 0:
                self._tokens.append(List[UInt8](token.as_bytes()))
        if len(self._tokens) > 0 and MutatorId.DICTIONARY not in self._ids:
            self._ids.append(MutatorId.DICTIONARY)
            self._weights.append(weight)
            self._total += UInt64(weight)
        return self^

    def update_corpus(mut self, corpus: List[List[UInt8]]):
        """Replace the seeds ``mutate`` splices from.

        Args:
            corpus: Updated corpus seeds.
        """
        self._snapshot = Corpus(corpus)

    @always_inline
    def apply(
        self,
        input: ImmSpan[UInt8, _],
        pool: Corpus,
        mut rng: Xoshiro256,
        mut dst: List[UInt8],
    ):
        """Pick a mutator by weighted draw and write its result to ``dst``.

        Args:
            input: Input bytes to mutate.
            pool:  Corpus that ``Splice`` borrows from.
            rng:   PRNG state (advanced in-place).
            dst:   Receives the result; its allocation is reused.
        """
        var pick = rng.next_below(self._total)
        var chosen = self._ids[0]
        for i in range(len(self._ids)):
            var weight = UInt64(self._weights[i])
            if pick < weight:
                chosen = self._ids[i]
                break
            pick -= weight

        if chosen == MutatorId.BIT_FLIP:
            BitFlip().apply(input, rng, dst)
        elif chosen == MutatorId.BYTE_SUBSTITUTION:
            ByteSubstitution().apply(input, rng, dst)
        elif chosen == MutatorId.BYTE_INSERTION:
            ByteInsertion().apply(input, rng, dst)
        elif chosen == MutatorId.BYTE_DELETION:
            ByteDeletion().apply(input, rng, dst)
        elif chosen == MutatorId.BLOCK_DUPLICATION:
            BlockDuplication().apply(input, rng, dst)
        elif chosen == MutatorId.SPLICE:
            Splice.apply(input, pool, rng, dst)
        elif chosen == MutatorId.DICTIONARY:
            DictionaryToken.apply(input, self._tokens, rng, dst)
        else:  # BOUNDARY_INT
            BoundaryInt().apply(input, rng, dst)

    def mutate(self, input: Span[UInt8, _], mut rng: Xoshiro256) -> List[UInt8]:
        """Pick a mutator by weighted random draw and apply it.

        Args:
            input: Input bytes to mutate.
            rng:   PRNG state (advanced in-place).

        Returns:
            Mutated bytes as a new ``List[UInt8]``.
        """
        var dst = List[UInt8]()
        self.apply(input, self._snapshot, rng, dst)
        return dst^


def default_mutator() -> MutatorChain:
    """Return the standard weighted mutator chain used by ``fuzz()``.

    Default weights:
    - ``BitFlip``: 30
    - ``ByteSubstitution``: 25
    - ``ByteInsertion``: 15
    - ``ByteDeletion``: 10
    - ``BlockDuplication``: 10
    - ``Splice``: 5
    - ``BoundaryInt``: 5

    Returns:
        A ``MutatorChain`` with the standard weights.
    """
    var ids: List[Int] = [
        MutatorId.BIT_FLIP,
        MutatorId.BYTE_SUBSTITUTION,
        MutatorId.BYTE_INSERTION,
        MutatorId.BYTE_DELETION,
        MutatorId.BLOCK_DUPLICATION,
        MutatorId.SPLICE,
        MutatorId.BOUNDARY_INT,
    ]
    var weights: List[UInt32] = [30, 25, 15, 10, 10, 5, 5]
    return MutatorChain(ids, weights)
