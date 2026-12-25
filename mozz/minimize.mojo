"""Delta-debugging input minimizer (Andreas Zeller's ddmin algorithm).

Reduces a crashing input to a small reproduction by removing pieces that the
crash does not need, large pieces first.

```mojo
from mozz import minimize_bytes

def crashes(data: List[UInt8]) raises -> Bool:
    return 0xFF in data

def main() raises:
    var input: List[UInt8] = [1, 2, 0xFF, 3]
    print(minimize_bytes(input, crashes))  # [255]
```
"""

from std.memory import unsafe_memcpy


def minimize_bytes(
    input: List[UInt8],
    is_crash: Some[def(List[UInt8]) raises -> Bool],
) raises -> List[UInt8]:
    """Minimize `input` to a subsequence that still crashes.

    The result is 1-minimal: removing any single byte of it makes the crash
    go away.

    Args:
        input:    The crashing input to minimize.
        is_crash: A predicate that returns `True` if the given bytes trigger
                  the crash. An error raised by the predicate also counts as a
                  crash.

    Returns:
        The smallest crashing input found.

    Raises:
        Error: If the initial input does not pass `is_crash`.
    """

    def fails(data: List[UInt8]) raises {imm is_crash} -> Bool:
        try:
            return is_crash(data)
        except:
            return True

    if not fails(input):
        raise Error(
            "mozz/minimize: initial input does not trigger the crash predicate"
        )
    return ddmin(input, fails)


def minimize_bytes(
    input: List[UInt8],
    is_crash: def(List[UInt8]) raises thin -> Bool,
) raises -> List[UInt8]:
    """Minimize with a function held in a variable; see the other overload.

    Args:
        input:    The crashing input to minimize.
        is_crash: Function that returns `True` if the bytes trigger the crash.

    Returns:
        The smallest crashing input found.

    Raises:
        Error: If the initial input does not pass `is_crash`.
    """

    def call(data: List[UInt8]) raises {var is_crash} -> Bool:
        return is_crash(data)

    return minimize_bytes(input, call)


def ddmin(
    input: List[UInt8],
    fails: Some[def(List[UInt8]) raises -> Bool],
    max_checks: Int = Int.max,
) raises -> List[UInt8]:
    """Remove every byte that `fails` does not need.

    Tries the empty input, then removes chunks of half the length, a quarter,
    and so on down to single bytes, until no single byte can go.

    Args:
        input:      An input for which `fails` holds.
        fails:      Whether a candidate still shows the failure.
        max_checks: Stop after this many calls to `fails`.

    Returns:
        The smallest failing input found.

    Raises:
        Error: Whatever `fails` raises.
    """
    var current = input.copy()
    if len(current) == 0:
        return current^
    var checks = 1
    if max_checks < 1 or fails(List[UInt8]()):
        return List[UInt8]()

    var candidate = List[UInt8](capacity=len(current))
    var chunk = max(1, len(current) // 2)
    while True:
        var removed = False
        var start = 0
        while start < len(current):
            if checks >= max_checks:
                return current^
            var end = min(start + chunk, len(current))
            if end - start == len(current):
                break  # that is the empty input, already tried
            _without(current, start, end, candidate)
            checks += 1
            if fails(candidate):
                swap(current, candidate)
                removed = True
            else:
                start = end
        if chunk > 1:
            chunk = min(chunk // 2, max(1, len(current) // 2))
        elif not removed:
            return current^


def _without(data: List[UInt8], start: Int, end: Int, mut dst: List[UInt8]):
    """Set `dst` to `data` with bytes `[start, end)` removed.

    Args:
        data:  Source bytes.
        start: First index to remove (inclusive).
        end:   Last index to remove (exclusive).
        dst:   Destination; its allocation is reused.
    """
    var n = len(data)
    dst.resize(unsafe_uninit_length=n - (end - start))
    unsafe_memcpy(dest=dst.unsafe_ptr(), src=data.unsafe_ptr(), count=start)
    unsafe_memcpy(
        dest=dst.unsafe_ptr().unsafe_offset(start),
        src=data.unsafe_ptr().unsafe_offset(end),
        count=n - end,
    )
