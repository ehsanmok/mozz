"""Tests code with state by running random sequences of operations.

Describe the operations once. ``run_state_machine`` tries many sequences, and
when one breaks it reduces it to the shortest sequence that still does.

Example:
    ```mojo
    from mozz import Source, StateMachine, integers, run_state_machine

    struct StackMachine(StateMachine):
        var real: List[Int]  # the code under test
        var size: Int        # the model: what we expect

        def __init__(out self):
            self.real = []
            self.size = 0

        def step(mut self, mut src: Source) raises:
            if self.size == 0 or src.choose(1) == 0:
                var item = src.draw(integers(0, 9))
                src.note("push(", item, ")")
                self.real.append(item)
                self.size += 1
            else:
                src.note("pop()")
                _ = self.real.pop()
                self.size -= 1

        def check(self) raises:
            if len(self.real) != self.size:
                raise Error("wrong size")

    def main() raises:
        run_state_machine[StackMachine]()
    ```
"""

from .property import run_trials
from .source import REJECTED, Source


trait StateMachine(Deinitable, Movable):
    """A system under test together with a simple model of it."""

    def __init__(out self):
        """Set up the initial state. Called at the start of each sequence."""
        ...

    def step(mut self, mut src: Source) raises:
        """Pick one operation, run it, and compare the result with the model.

        Use ``src.choose`` to pick, with the simplest operation first, and
        ``src.note`` to name the operation before running it. ``assume`` skips
        the step if the operation does not apply; call it before changing
        anything.

        Args:
            src: Where to take random choices from.

        Raises:
            Error: If the system misbehaves.
        """
        ...

    def check(self) raises:
        """Check what must hold after every step. Does nothing by default.

        Raises:
            Error: If it does not hold.
        """
        pass


def run_state_machine[
    M: StateMachine
](
    *,
    max_steps: Int = 50,
    trials: Int = 1_000,
    seed: UInt64 = 0,
    max_shrinks: Int = 5_000,
    replay: String = "",
    regressions: String = "",
    isolate: Bool = False,
) raises:
    """Run random sequences of steps and report the shortest failing one.

    Parameters:
        M: The machine to test.

    Args:
        max_steps:   Longest sequence.
        trials:      How many sequences to run.
        seed:        PRNG seed; 0 picks one, which a failure report shows.
        max_shrinks: Most sequences to run while simplifying a failure.
        replay:      Run only the sequence given by a failure report.
        regressions: File that remembers failures and tests them first.
        isolate:     Run in a forked child, so that an abort is a failure.

    Raises:
        Error: If a step or a check fails, listing the steps that lead there.
    """

    def trial(mut src: Source) raises {var max_steps} -> Bool:
        var machine = M()
        machine.check()
        var length = src.choose_length(1, max_steps)
        var done = 0
        while True:
            var start = src.checkpoint()
            src.begin()
            if not src.more(length, done, 0, max_steps):
                src.end()
                return True
            done += 1
            try:
                machine.step(src)
            except e:
                if String(e) != REJECTED:
                    raise e^
                src.end()
                src.forget_since(start)
                continue
            src.end()
            machine.check()

    run_trials(
        trial,
        trial,
        trials=trials,
        seed=seed,
        max_shrinks=max_shrinks,
        replay=replay,
        regressions=regressions,
        isolate=isolate,
        label="steps",
    )
