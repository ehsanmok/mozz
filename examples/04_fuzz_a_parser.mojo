"""Fuzzing a parser that aborts, then replaying what was saved.

Run:
    pixi run run examples/04_fuzz_a_parser.mojo
"""

from std.tempfile import TemporaryDirectory

from mozz import FuzzConfig, replay, run_fuzz


def parse_record(data: List[UInt8]) raises:
    """Reads ``[tag][length][value...]`` and forgets one check."""
    if len(data) < 2:
        raise Error("too short")
    if data[0] != 0x01:
        raise Error("unknown tag ", data[0])
    var length = Int(data[1])
    var total = 0
    for i in range(length):
        total += Int(data[2 + i])  # aborts when the value is cut short


def parse_record_fixed(data: List[UInt8]) raises:
    if len(data) < 2 or len(data) < 2 + Int(data[1]):
        raise Error("too short")


def main() raises:
    with TemporaryDirectory() as crashes:
        # A valid record gives the mutations something to work from.
        var report = run_fuzz(
            parse_record,
            FuzzConfig(max_runs=20_000, seed=1, crash_dir=crashes),
            seeds=[[UInt8(0x01), 0x02, 0x0A, 0x0B]],
        )
        if len(report.crashes) == 0:
            raise Error("expected a crash")

        # Later, or in CI: the saved inputs are a regression suite.
        replay(parse_record_fixed, crashes)
        print("the fixed parser passes on every saved input")
