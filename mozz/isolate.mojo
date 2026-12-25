"""Run code in a forked child so an abort does not end the caller.

`raises` covers errors a function chooses to report. A failed bounds check,
`abort()` or a segfault ends the whole process instead, and an infinite loop
never ends it. `run_isolated` turns all of these into a value to inspect.

Only the calling thread exists in a forked child. Code that depends on worker
threads, or on a GPU driver, started before the call can hang there.

```mojo
from mozz import run_isolated
from std.os import abort

def risky() raises:
    abort("boom")

def main() raises:
    var outcome = run_isolated(risky, timeout_ms=1000)
    print(outcome)  # aborted: ... boom
```
"""

from std.atomic import Atomic
from std.ffi import c_int, external_call
from std.memory import unsafe_memcpy
from std.os import setenv
from std.sys import CompilationTarget
from std.time import perf_counter_ns, sleep

comptime SharedPointer = Pointer[UInt8, MutUntrackedOrigin]
"""An address in memory that a parent and its forked children share."""

comptime _SIGKILL = 9
comptime _SIGALRM = 14
comptime _WNOHANG = 1


# ── Shared memory ─────────────────────────────────────────────────────────────


struct SharedMemory(Movable):
    """Anonymous memory that stays shared across `fork()`.

    Pages are committed on first touch, so a large size costs nothing until
    it is used.
    """

    var ptr: SharedPointer
    """Start of the mapping."""
    var size: Int
    """Length in bytes."""

    def __init__(out self, size: Int) raises:
        """Map `size` zeroed bytes.

        Args:
            size: Number of bytes.

        Raises:
            Error: If the system refuses the mapping.
        """
        comptime ANONYMOUS = 0x1000 if CompilationTarget.is_macos() else 0x20
        comptime SHARED = 1
        comptime READ_WRITE = 3
        var address = external_call["mmap", Int](
            Int(0),
            size,
            c_int(READ_WRITE),
            c_int(SHARED | ANONYMOUS),
            c_int(-1),
            Int(0),
        )
        if address == -1 or address == 0:
            raise Error("mozz: could not map ", size, " bytes of shared memory")
        self.ptr = SharedPointer(unsafe_from_address=address)
        self.size = size

    def __deinit__(deinit self):
        """Unmap the memory."""
        _ = external_call["munmap", c_int](Int(self.ptr), self.size)

    @always_inline
    def load(self, word: Int) -> UInt64:
        """Read a 64-bit word, seeing everything written before it was stored.

        Args:
            word: Index in units of eight bytes.

        Returns:
            Its value.
        """
        return Atomic[UInt64].load[ordering=.acquire](
            self.ptr.unsafe_offset(word * 8).unsafe_bitcast[UInt64]()
        )

    @always_inline
    def store(self, word: Int, value: UInt64):
        """Publish a 64-bit word and every write made before it.

        Args:
            word:  Index in units of eight bytes.
            value: Value to store.
        """
        Atomic[UInt64].store[ordering=.release](
            self.ptr.unsafe_offset(word * 8).unsafe_bitcast[UInt64](), value
        )

    @always_inline
    def write(self, offset: Int, data: ImmSpan[UInt8, _]):
        """Copy `data` in at `offset`.

        Args:
            offset: Byte offset; the caller keeps `offset + len(data)`
                within `size`.
            data:   Bytes to copy.
        """
        unsafe_memcpy(
            dest=self.ptr.unsafe_offset(offset),
            src=data.unsafe_ptr(),
            count=len(data),
        )

    def read(self, offset: Int, length: Int) -> List[UInt8]:
        """Copy `length` bytes out from `offset`.

        Args:
            offset: Byte offset.
            length: Number of bytes.

        Returns:
            The bytes as a new list.
        """
        var out = List[UInt8](length=length, fill=0)
        unsafe_memcpy(
            dest=out.unsafe_ptr(),
            src=self.ptr.unsafe_offset(offset),
            count=length,
        )
        return out^


# ── Process calls ─────────────────────────────────────────────────────────────


@fieldwise_init
struct _WaitStatus(ImplicitlyCopyable):
    """A decoded `waitpid` status."""

    var done: Bool
    var raw: Int

    def signal(self) -> Int:
        """The signal that killed the child, or 0 if it exited."""
        return self.raw & 0x7F

    def code(self) -> Int:
        """The exit code of a child that was not killed."""
        return (self.raw >> 8) & 0xFF


def _fork() raises -> Int:
    """Fork; returns 0 in the child and the child's pid in the parent."""
    var pid = Int(external_call["fork", c_int]())
    if pid < 0:
        raise Error("mozz: fork() failed; is the process limit reached?")
    if pid == 0:
        _skip_crash_reports()
    return pid


def _skip_crash_reports():
    """Keep the system from writing a report or core file for this process.

    A child that aborts is an expected result here. On macOS each report takes
    about 25 ms and fills the user's log folder; on Linux a core file can be
    as large as the process.
    """
    # Read by the crash handler, which otherwise spends 8 ms naming the frames
    # of a stack trace nobody sees.
    _ = setenv("LLVM_DISABLE_SYMBOLIZATION", "1")
    # Linux takes a limit of 1 to mean "none", even for piped core handlers.
    comptime CORE_FILE_SIZE = 4
    var limit: Array[UInt64, 2] = [1, 1]
    _ = external_call["setrlimit", c_int](
        c_int(CORE_FILE_SIZE), limit.unsafe_ptr()
    )
    comptime if CompilationTarget.is_macos():
        comptime CRASH_MASK = 1 << 10
        comptime EXCEPTION_DEFAULT = 1
        _ = external_call["task_set_exception_ports", c_int](
            external_call["task_self_trap", UInt32](),
            UInt32(CRASH_MASK),
            UInt32(0),
            c_int(EXCEPTION_DEFAULT),
            c_int(0),
        )


def _exit_child(code: Int):
    """End a child at once, without the parent's exit handlers."""
    external_call["_exit", NoneType](c_int(code))


def _poll_child(pid: Int) raises -> _WaitStatus:
    """Check on a child without waiting for it."""
    var status = c_int(0)
    var got = Int(
        external_call["waitpid", c_int](
            c_int(pid), Pointer(to=status), c_int(_WNOHANG)
        )
    )
    if got == pid:
        return _WaitStatus(True, Int(status))
    if got < 0:
        raise Error(
            "mozz: lost track of a child process; is SIGCHLD being ignored?"
        )
    return _WaitStatus(False, 0)


def _wait_child(pid: Int) raises -> _WaitStatus:
    """Wait for a child that is known to be ending."""
    var nap = 0.00002
    while True:
        var status = _poll_child(pid)
        if status.done:
            return status
        sleep(nap)
        nap = min(nap * 2, 0.002)


def _kill_child(pid: Int) raises -> _WaitStatus:
    """Kill a child and collect it."""
    _ = external_call["kill", c_int](c_int(pid), c_int(_SIGKILL))
    return _wait_child(pid)


def _pause_child(pid: Int) raises -> _WaitStatus:
    """Stop a child so that what it shares can be read at rest.

    Returns:
        A status that is `done` if the child ended before it could be stopped.
    """
    comptime WUNTRACED = 2
    comptime STOPPED = 0x7F
    comptime SIGSTOP = 17 if CompilationTarget.is_macos() else 19
    _ = external_call["kill", c_int](c_int(pid), c_int(SIGSTOP))
    while True:
        var status = c_int(0)
        var got = Int(
            external_call["waitpid", c_int](
                c_int(pid), Pointer(to=status), c_int(_WNOHANG | WUNTRACED)
            )
        )
        if got == pid:
            return _WaitStatus(Int(status) & 0xFF != STOPPED, Int(status))
        if got < 0:
            raise Error("mozz: lost track of a child process")
        sleep(0.00002)


def _resume_child(pid: Int):
    """Continue a child stopped by `_pause_child`."""
    comptime SIGCONT = 19 if CompilationTarget.is_macos() else 18
    _ = external_call["kill", c_int](c_int(pid), c_int(SIGCONT))


def _silence_output():
    """Point stdout and stderr at /dev/null.

    Every abort prints its message and a stack trace. The report shows them
    once per distinct crash instead.
    """
    # creat() rather than open(), whose variadic signature differs by caller.
    var path: Array[UInt8, 10] = [47, 100, 101, 118, 47, 110, 117, 108, 108, 0]
    var fd = external_call["creat", c_int](path.unsafe_ptr(), c_int(0o644))
    if fd >= 0:
        _ = external_call["dup2", c_int](fd, c_int(1))
        _ = external_call["dup2", c_int](fd, c_int(2))
        _ = external_call["close", c_int](fd)


def _signal_name(signal: Int) -> String:
    """Name a fatal signal, covering the ones a crash produces."""
    if signal == 11:
        return "segmentation fault (signal 11)"
    if signal == 6:
        return "abort (signal 6)"
    if signal == 5:
        return "trap (signal 5)"
    if signal == 8:
        return "arithmetic exception (signal 8)"
    if signal == 4:
        return "illegal instruction (signal 4)"
    if signal == 10 or signal == 7:
        return String("bus error (signal ", signal, ")")
    return String("signal ", signal)


# ── Outcomes ──────────────────────────────────────────────────────────────────


struct OutcomeKind(Equatable, ImplicitlyCopyable, Writable):
    """How an isolated call ended."""

    var _value: Int

    comptime RETURNED = Self(0)
    """The call returned."""
    comptime RAISED = Self(1)
    """The call raised an error."""
    comptime ABORTED = Self(2)
    """The call ended its process."""
    comptime TIMED_OUT = Self(3)
    """The call ran past its timeout and was killed."""
    comptime DEVICE = Self(4)
    """Code on a GPU reported a failure; see `mozz.gpu`."""

    @doc_hidden
    def __init__(out self, value: Int):
        self._value = value

    def __eq__(self, other: Self) -> Bool:
        """Compare two kinds.

        Args:
            other: Kind to compare with.

        Returns:
            Whether they are the same.
        """
        return self._value == other._value

    def write_to(self, mut writer: Some[Writer]):
        """Write the kind in lowercase.

        Args:
            writer: Destination.
        """
        if self._value == 0:
            writer.write("returned")
        elif self._value == 1:
            writer.write("raised")
        elif self._value == 2:
            writer.write("aborted")
        elif self._value == 3:
            writer.write("timed out")
        else:
            writer.write("failed on the device")


@fieldwise_init
struct Outcome(Copyable, Writable):
    """What happened to a call made with `run_isolated`."""

    var kind: OutcomeKind
    """How the call ended."""
    var message: String
    """The error, or the abort message; empty if the call returned."""
    var output: String
    """Everything the call printed to stdout and stderr."""

    def write_to(self, mut writer: Some[Writer]):
        """Write the kind and message.

        Args:
            writer: Destination.
        """
        writer.write(self.kind)
        if self.message:
            writer.write(": ", self.message)


comptime _MESSAGE_CAP = 1 << 16


def _ends_with_mojo(text: Span[UInt8, _], end: Int) -> Bool:
    """Return `True` if `.mojo` comes right before index `end`."""
    comptime suffix = ".mojo".as_bytes()
    if end < len(suffix):
        return False
    for i in range(len(suffix)):
        if text[end - len(suffix) + i] != suffix[i]:
            return False
    return True


def _abort_message(output: String, signal: Int) -> String:
    """Pick the line that explains a crash out of what the child printed.

    Args:
        output: Captured stdout and stderr.
        signal: Signal that ended the child.

    Returns:
        The runtime's own message if it printed one, else the signal's name.
    """
    for line in output.split("\n"):
        var text = String(line.strip())
        if text.startswith("ABORT:") or "Assert Error" in text:
            return text^
    return _signal_name(signal)


def run_isolated(
    f: Some[def() raises], *, timeout_ms: Int = 0
) raises -> Outcome:
    """Call `f` in a forked child and report how it ended.

    Changes `f` makes to memory stay in the child.

    Args:
        f:          Function or closure to call.
        timeout_ms: Kill the child after this long; 0 waits forever.

    Returns:
        How the call ended, with its message and captured output.

    Raises:
        Error: If the child could not be created.
    """
    var shared = SharedMemory(_MESSAGE_CAP + 16)
    var ends = Array[c_int, 2](fill=0)
    if external_call["pipe", c_int](ends.unsafe_ptr()) != 0:
        raise Error("mozz: could not create a pipe")
    var pid = _fork()
    if pid == 0:
        _ = external_call["dup2", c_int](ends[1], c_int(1))
        _ = external_call["dup2", c_int](ends[1], c_int(2))
        _ = external_call["close", c_int](ends[0])
        _ = external_call["close", c_int](ends[1])
        try:
            f()
            shared.store(0, 1)
        except e:
            var text = String(e)
            var length = min(text.byte_length(), _MESSAGE_CAP)
            shared.write(16, text.as_bytes()[:length])
            shared.store(1, UInt64(length))
            shared.store(0, 2)
        _exit_child(0)

    _ = external_call["close", c_int](ends[1])
    var captured = List[UInt8]()
    var ended = _wait_for_result(ends[0], pid, timeout_ms, captured)
    _ = external_call["close", c_int](ends[0])
    var status = ended[0]
    var timed_out = ended[1]
    var output = String(from_utf8_lossy=captured)

    if shared.load(0) == 1:
        return Outcome(.RETURNED, "", output^)
    if shared.load(0) == 2:
        var text = shared.read(16, Int(shared.load(1)))
        return Outcome(.RAISED, String(from_utf8_lossy=text), output^)
    if timed_out:
        var limit = String("still running after ", timeout_ms, " ms")
        return Outcome(.TIMED_OUT, limit^, output^)
    if status.signal() == 0:
        var exited = String("called exit(", status.code(), ")")
        return Outcome(.ABORTED, exited^, output^)
    var message = _abort_message(output, status.signal())
    return Outcome(.ABORTED, message^, output^)


def _wait_for_result(
    fd: c_int, pid: Int, timeout_ms: Int, mut captured: List[UInt8]
) raises -> Tuple[_WaitStatus, Bool]:
    """Read what a child prints until it ends, killing it if it is late.

    Reading has to keep pace with the child: one that fills the pipe blocks.
    The end of the pipe and the end of the child are separate events. A child
    may close its output and go on, or leave behind a process that holds the
    pipe open.

    Args:
        fd:         Read end of the pipe.
        pid:        Child process.
        timeout_ms: Time limit; 0 for none.
        captured:   Receives up to 1 MB of output.

    Returns:
        How the child ended, and whether it was killed for running late.
    """
    comptime CHECK_NS = 50_000_000
    var start = Int(perf_counter_ns())
    var deadline = start + timeout_ms * 1_000_000 if timeout_ms > 0 else Int.max
    var next_check = start + CHECK_NS
    var chunk = List[UInt8](length=4096, fill=0)
    var is_open = True
    var nap = 0.00002
    while True:
        var now = Int(perf_counter_ns())
        if now >= deadline:
            var status = _kill_child(pid)
            _read_rest(fd, chunk, captured)
            return (status, True)
        if not is_open or now >= next_check:
            var status = _poll_child(pid)
            if status.done:
                _read_rest(fd, chunk, captured)
                return (status, False)
            next_check = now + CHECK_NS
        if not is_open:
            sleep(nap)
            nap = min(nap * 2, 0.002)
            continue
        var wait_ns = min(deadline, next_check) - now
        if _poll_pipe(fd, (wait_ns + 999_999) // 1_000_000):
            is_open = _read_chunk(fd, chunk, captured)


def _poll_pipe(fd: c_int, wait_ms: Int) -> Bool:
    """Wait until a pipe has data or is closed."""
    comptime POLL_IN = 1
    # struct pollfd { int fd; short events; short revents; }
    var request = UInt64(UInt32(fd)) | (UInt64(POLL_IN) << 32)
    var ready = external_call["poll", c_int](
        Pointer(to=request), UInt(1), c_int(wait_ms)
    )
    return ready > 0


def _read_chunk(
    fd: c_int, mut chunk: List[UInt8], mut captured: List[UInt8]
) -> Bool:
    """Read once from a pipe; returns whether it is still open."""
    var got = external_call["read", Int](fd, chunk.unsafe_ptr(), len(chunk))
    if got <= 0:
        return False
    if len(captured) < (1 << 20):
        captured.extend(Span(chunk)[:got])
    return True


def _read_rest(fd: c_int, mut chunk: List[UInt8], mut captured: List[UInt8]):
    """Read what a finished child left in the pipe, without waiting for other
    processes that may hold it open."""
    # Bounded, because such a process may also keep writing.
    for _ in range(256):
        if not _poll_pipe(fd, 0) or not _read_chunk(fd, chunk, captured):
            return
