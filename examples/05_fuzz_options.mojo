"""Hangs, a dictionary, your own mutator mix, and several processes.

Run:
    pixi run run examples/05_fuzz_options.mojo
"""

from mozz import FuzzConfig, MutatorChain, MutatorId, run_fuzz


def shell(data: List[UInt8]) raises:
    """Loops forever on one keyword."""
    var line = String(from_utf8_lossy=data)
    if "while" in line:
        while True:
            pass
    if len(data) > 64:
        raise Error("line too long")


def main() raises:
    var report = run_fuzz(
        shell,
        FuzzConfig(
            max_runs=20_000,
            seed=1,
            crash_dir="",
            timeout_ms=50,  # an input that takes longer is a hang
            max_aborts=3,  # stop after three; each one costs its timeout
            dictionary=["if", "while", "done"],
        ),
    )
    if len(report.crashes) != 1:
        raise Error("expected one hang")

    # Four processes, and mutations that never change the length.
    _ = run_fuzz(
        lambda (data: List[UInt8]) raises -> None: check_length(data),
        FuzzConfig(
            max_runs=1_000_000,
            seed=1,
            crash_dir="",
            workers=4,
            mutator=MutatorChain(
                [MutatorId.BIT_FLIP, MutatorId.BOUNDARY_INT], [3, 1]
            ),
        ),
        seeds=[List[UInt8](length=16, fill=0)],
    )


def check_length(data: List[UInt8]) raises:
    if len(data) != 16:
        raise Error("not a block")
