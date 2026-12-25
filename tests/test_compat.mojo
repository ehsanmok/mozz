"""Calls written for mozz 0.2 must keep compiling and working.

The shapes here are the ones sqlite, flare and json use.
"""

from std.testing import TestSuite, assert_equal, assert_raises, assert_true

from mozz import (
    Corpus,
    Fuzzable,
    FuzzableBool,
    FuzzableBytes,
    FuzzableInt,
    FuzzableString,
    FuzzableUInt8,
    FuzzableUInt16,
    FuzzableUInt32,
    FuzzableUInt64,
    FuzzConfig,
    FuzzTarget,
    Gen,
    MutatorChain,
    Splice,
    default_mutator,
    forall,
    forall_bytes,
    fuzz,
    minimize_bytes,
)
from mozz.rng import Xoshiro256


def _gen_string(mut rng: Xoshiro256) -> String:
    return FuzzableString.generate(rng)


def _minimize_string(v: String) -> List[String]:
    return FuzzableString.minimize(v)


def _gen_int(mut rng: Xoshiro256) -> Int:
    return FuzzableInt.generate(rng)


def _minimize_int(v: Int) -> List[Int]:
    return FuzzableInt.minimize(v)


def _text_holds(v: String) raises -> Bool:
    return v.byte_length() >= 0


def _bytes_hold(data: List[UInt8]) -> Bool:
    return len(data) >= 0


def _target(data: List[UInt8]) raises:
    if len(data) > 0 and data[0] == 0xFF:
        raise Error("invalid header")


def test_forall_with_functions() raises:
    forall[String](
        _text_holds, _gen_string, _minimize_string, trials=200, seed=42
    )
    forall[Int](lambda (v: Int) -> Bool: True, _gen_int, _minimize_int, 100, 7)
    with assert_raises(contains="mozz: property failed"):
        forall[Int](lambda (v: Int) -> Bool: False, _gen_int, _minimize_int)


def test_forall_bytes() raises:
    forall_bytes(_bytes_hold, max_len=64, trials=100, seed=1)
    forall_bytes(_bytes_hold, 64, 100, 1)


def test_fuzz() raises:
    var seeds = List[List[UInt8]]()
    seeds.append([1, 2, 3])
    fuzz(
        _target,
        FuzzConfig(
            max_runs=500,
            max_input_len=128,
            seed=1,
            corpus_dir="",
            crash_dir="",
            verbose=False,
            report_file="",
            timeout_ms=0,
        ),
        seeds,
    )
    # Held in a variable, a function is a pointer rather than its own type.
    var stored: FuzzTarget = _target
    fuzz(stored, FuzzConfig(max_runs=100, crash_dir="", verbose=False))


def _short(data: List[UInt8]) raises -> Bool:
    return len(data) >= 2


def test_functions_held_in_variables() raises:
    var condition: def(List[UInt8]) raises thin -> Bool = _short
    assert_equal(len(minimize_bytes([1, 2, 3, 4], condition)), 2)
    with assert_raises(contains="forall_bytes failed"):
        forall_bytes(condition, 64, 100, 1)


def test_config_defaults() raises:
    var c = FuzzConfig()
    assert_equal(c.max_runs, 100_000)
    assert_equal(c.max_input_len, 65_540)
    assert_equal(c.seed, 0)
    assert_equal(c.crash_dir, ".mozz_crashes")
    assert_true(c.verbose)


def test_pieces() raises:
    var rng = Xoshiro256(seed=3)
    _ = FuzzableBool.generate(rng)
    _ = FuzzableUInt8.minimize(FuzzableUInt8.generate(rng))
    _ = FuzzableUInt16.minimize(FuzzableUInt16.generate(rng))
    _ = FuzzableUInt32.minimize(FuzzableUInt32.generate(rng))
    _ = FuzzableUInt64.minimize(FuzzableUInt64.generate(rng))
    _ = FuzzableBytes.minimize(FuzzableBytes.generate(rng))
    _ = Gen[UInt16].minimize(Gen[UInt16].generate(rng))
    var corpus = Corpus.default()
    corpus.add([1, 2, 3])
    var chain = default_mutator()
    chain.update_corpus([[UInt8(1)], [UInt8(2)]])
    _ = chain.mutate(corpus.pick(rng), rng)

    def has_two(data: List[UInt8]) raises -> Bool:
        return 2 in data

    assert_equal(minimize_bytes([UInt8(1), 2, 3], has_two), [UInt8(2)])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
