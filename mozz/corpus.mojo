"""Corpus management for fuzzing.

Manages the set of seed inputs fed to the mutators. Duplicate inputs, found
by a 64-bit content hash, are stored once. Past ``MAX_CORPUS_SIZE`` seeds the
oldest is replaced.

Example:
    ```mojo
    var corpus = Corpus.default()
    var seed_bytes: List[UInt8] = [0x01, 0x02, 0x03]
    corpus.add(seed_bytes)
    var seed = corpus.pick(rng)   # a copy
    print(corpus.size())
    ```
"""

from std.collections import Set
from std.os import listdir, makedirs
from std.os.path import exists, isdir

from .rng import Xoshiro256

comptime MAX_CORPUS_SIZE: Int = 10_000
"""Seeds a corpus holds before it drops the oldest."""


def _fnv1a64(data: Span[UInt8, _]) -> UInt64:
    """FNV-1a 64-bit hash of ``data``.

    Args:
        data: Bytes to hash.

    Returns:
        64-bit FNV-1a hash value.
    """
    var h: UInt64 = 0xCBF29CE484222325
    for b in data:
        h ^= UInt64(b)
        h *= 0x100000001B3
    return h


@always_inline
def _hash_bytes(data: Span[UInt8, _]) -> UInt64:
    """A fast 64-bit content hash: multiply-fold over 8-byte words.

    Args:
        data: Bytes to hash.

    Returns:
        64-bit hash; stable across runs and platforms of one endianness.
    """
    comptime K0: UInt64 = 0xA0761D6478BD642F
    comptime K1: UInt64 = 0xE7037ED1A0B428DB
    var n = len(data)
    var ptr = data.unsafe_ptr()
    var h = K0 ^ UInt64(n)
    var i = 0
    while i + 8 <= n:
        var word = ptr.unsafe_offset(i).unsafe_bitcast[UInt64]()
        h = _fold(h ^ word.unsafe_load(), K1)
        i += 8
    var tail: UInt64 = 0
    while i < n:
        tail = (tail << 8) | UInt64(ptr.unsafe_offset(i).unsafe_load())
        i += 1
    return _fold(h ^ tail, K0)


@always_inline
def _fold(a: UInt64, b: UInt64) -> UInt64:
    """Multiply to 128 bits and xor the halves together.

    Args:
        a: First factor.
        b: Second factor.

    Returns:
        The folded product.
    """
    var product = UInt128(a) * UInt128(b)
    return UInt64(product >> 64) ^ UInt64(product & 0xFFFFFFFFFFFFFFFF)


struct Corpus(Copyable, Sized):
    """A deduplicated, bounded set of fuzzing seed inputs.

    At most ``MAX_CORPUS_SIZE`` seeds are kept; inserting beyond the limit
    replaces the oldest. Index 0 is always the oldest seed.
    """

    var _seeds: List[List[UInt8]]
    var _hashes: List[UInt64]
    var _known: Set[UInt64]
    var _head: Int
    """Position of the oldest seed once the ring is full."""

    def __init__(out self, seeds: List[List[UInt8]]):
        """Create a corpus pre-populated with ``seeds``.

        Duplicate seeds (by content hash) are silently dropped.

        Args:
            seeds: Initial seed list.
        """
        self._seeds = List[List[UInt8]](capacity=len(seeds))
        self._hashes = List[UInt64](capacity=len(seeds))
        self._known = Set[UInt64]()
        self._head = 0
        for i in range(len(seeds)):
            _ = self.insert(Span(seeds[i]))

    @staticmethod
    def default() -> Corpus:
        """Return a corpus with the four minimal default seeds.

        Default seeds: ``[]``, ``[0x00]``, ``[0xFF]``, ``[0x00, 0x00]``.

        Returns:
            A ``Corpus`` with four entries.
        """
        var seeds: List[List[UInt8]] = [[], [0x00], [0xFF], [0x00, 0x00]]
        return Corpus(seeds)

    def insert(mut self, data: Span[UInt8, _]) -> Bool:
        """Insert ``data`` unless present; replace the oldest at capacity.

        Args:
            data: Seed to copy in.

        Returns:
            ``True`` if the seed was new.
        """
        var h = _hash_bytes(data)
        if h in self._known:
            return False
        self._known.add(h)
        if len(self._seeds) < MAX_CORPUS_SIZE:
            self._seeds.append(List[UInt8](data))
            self._hashes.append(h)
            return True
        self._known.discard(self._hashes[self._head])
        self._seeds[self._head] = List[UInt8](data)
        self._hashes[self._head] = h
        self._head = (self._head + 1) % MAX_CORPUS_SIZE
        return True

    def add(mut self, input: List[UInt8]):
        """Add ``input`` to the corpus (deduplication applied).

        Args:
            input: The bytes to add.
        """
        _ = self.insert(Span(input))

    @always_inline
    def _slot(self, i: Int) -> Int:
        """Map an age-ordered index to a storage slot.

        Args:
            i: Index, 0 being the oldest.

        Returns:
            Position in ``_seeds``.
        """
        if self._head == 0:
            return i
        return (self._head + i) % len(self._seeds)

    @always_inline
    def pick_index(self, mut rng: Xoshiro256) -> Int:
        """Choose a seed index, favoring recent seeds.

        With more than 10 entries, 40% of picks come from the newest 20%.

        Args:
            rng: PRNG state (advanced in-place).

        Returns:
            An index for ``view`` or ``get``; -1 if the corpus is empty.
        """
        var n = len(self._seeds)
        if n == 0:
            return -1
        if n > 10 and rng.next_below(10) < 4:
            var recent = max(1, n // 5)
            return n - recent + Int(rng.next_below(UInt64(recent)))
        return Int(rng.next_below(UInt64(n)))

    def pick(self, mut rng: Xoshiro256) -> List[UInt8]:
        """Return a copy of a randomly selected seed.

        Args:
            rng: PRNG state (advanced in-place).

        Returns:
            A copy of the selected seed bytes; empty for an empty corpus.
        """
        var i = self.pick_index(rng)
        if i < 0:
            return List[UInt8]()
        return self.get(i)

    def size(self) -> Int:
        """Return the current number of seeds in the corpus.

        Returns:
            Seed count.
        """
        return len(self._seeds)

    def __len__(self) -> Int:
        """Return the current number of seeds in the corpus.

        Returns:
            Seed count.
        """
        return len(self._seeds)

    @always_inline
    def view(self, i: Int) -> ImmSpan[UInt8, origin_of(self)]:
        """Borrow the seed at index ``i`` without copying it.

        Args:
            i: Zero-based seed index; must be in ``[0, size())``.

        Returns:
            The seed bytes at position ``i``.
        """
        # Every seed lives as long as `self` does and only a `mut` method can
        # replace one, so the span can carry the origin of the whole corpus.
        ref seed = self._seeds[self._slot(i)]
        return ImmSpan[UInt8, origin_of(self)](
            unsafe_ptr=seed.unsafe_ptr().unsafe_origin_cast[origin_of(self)](),
            length=len(seed),
        )

    def get(self, i: Int) -> List[UInt8]:
        """Return a copy of the seed at index ``i``.

        Args:
            i: Zero-based seed index; must be in ``[0, size())``.

        Returns:
            A copy of the seed bytes at position ``i``.
        """
        return self._seeds[self._slot(i)].copy()

    @staticmethod
    def load(dir: String) raises -> Corpus:
        """Load every non-empty ``*.bin`` file in ``dir``, in name order.

        Args:
            dir: Path to the directory containing ``.bin`` seed files. One
                that does not exist yet gives an empty corpus.

        Returns:
            A new ``Corpus`` populated with the loaded seeds.

        Raises:
            Error: If ``dir`` or a seed in it cannot be read.
        """
        var seeds = List[List[UInt8]]()
        for path in _list_bin_files(dir):
            var data = _read_file(path)
            if len(data) > 0:
                seeds.append(data^)
        return Corpus(seeds)

    @staticmethod
    def list_crashes(crash_dir: String) raises -> List[String]:
        """Return sorted paths of all saved inputs in ``crash_dir``.

        Args:
            crash_dir: Directory written by ``fuzz()``'s ``crash_dir`` option.

        Returns:
            List of file paths (e.g. ``".mozz_crashes/crash_0001.bin"``),
            sorted by name, which is also numeric order. Empty if the
            directory does not exist.

        Raises:
            Error: If the directory cannot be listed.
        """
        return _list_bin_files(crash_dir)

    @staticmethod
    def load_crash(path: String) raises -> List[UInt8]:
        """Read a single crash input from ``path``.

        Args:
            path: Path to a ``crash_NNNN.bin`` file produced by ``fuzz()``.

        Returns:
            Raw bytes of the crashing input.

        Raises:
            Error: If the file cannot be opened or read.
        """
        return _read_file(path)

    def save(self, dir: String) raises:
        """Save every seed to ``dir`` as ``seed_<content hash>.bin``.

        A name depends only on the bytes, so saving again adds the new seeds
        and rewrites nothing that is already there.

        Args:
            dir: Destination directory (created if absent).

        Raises:
            Error: If the directory cannot be created or a file cannot be
                   written.
        """
        _mkdir(dir)
        for i in range(len(self._seeds)):
            var path = dir + "/seed_" + _hex64(self._hashes[i]) + ".bin"
            if not exists(path):
                _write_file(path, self._seeds[i])


# ── File I/O helpers ──────────────────────────────────────────────────────────


def _hex64(value: UInt64) -> String:
    """Format ``value`` as 16 lowercase hex digits.

    Args:
        value: Number to format.

    Returns:
        A fixed-width hex string.
    """
    comptime DIGITS = "0123456789abcdef"
    var text = String(capacity_bytes=16)
    for i in range(16):
        text += DIGITS[byte=Int((value >> UInt64(60 - 4 * i)) & 0xF)]
    return text^


def _zero_pad(n: Int, width: Int) -> String:
    """Return ``n`` as a zero-padded decimal string of ``width`` digits.

    Args:
        n:     Non-negative integer.
        width: Minimum digit count.

    Returns:
        Zero-padded string representation.
    """
    var digits = String(n)
    return "0" * max(0, width - digits.byte_length()) + digits


def _mkdir(path: String) raises:
    """Create ``path`` directory (and parents) if it does not exist.

    Args:
        path: Directory path to create.

    Raises:
        Error: If the directory cannot be created.
    """
    makedirs(path, exist_ok=True)


def _read_file(path: String) raises -> List[UInt8]:
    """Read the entire contents of a binary file.

    Args:
        path: File path.

    Returns:
        File contents as ``List[UInt8]``.

    Raises:
        Error: If the file cannot be opened or read.
    """
    with open(path, "r") as f:
        return f.read_bytes()


def _write_file(path: String, data: List[UInt8]) raises:
    """Write ``data`` bytes to a binary file (creates or truncates).

    Args:
        path: Destination file path.
        data: Bytes to write.

    Raises:
        Error: If the file cannot be opened or written.
    """
    with open(path, "w") as f:
        _ = f.write_bytes(data)


def _list_bin_files(dir: String) raises -> List[String]:
    """Return the ``*.bin`` file paths in ``dir``, sorted by name.

    Args:
        dir: Directory to search.

    Returns:
        Paths starting with ``dir``; empty if the directory does not exist.

    Raises:
        Error: If the directory exists but cannot be listed.
    """
    var paths = List[String]()
    if not isdir(dir):
        return paths^
    for name in listdir(dir):
        if String(name).endswith(".bin"):
            paths.append(dir + "/" + String(name))
    sort(paths)
    return paths^
