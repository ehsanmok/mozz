"""Tests that mozz shares a program with other callers of the same C functions.

Mojo accepts one signature per C function in a program, so a declaration in
mozz that differs from the standard library's or `libc`'s makes this file fail
to build.
"""

import libc
from std.ffi import c_int
from std.subprocess import run
from std.sys import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_true

from mozz.isolate import OutcomeKind, SharedMemory, run_isolated


def test_mapping_next_to_libc() raises:
    """`SharedMemory` and `libc` both map memory."""
    var shared = SharedMemory(4096)
    shared.store(0, 7)
    var size = UInt(libc.getpagesize())
    comptime ANONYMOUS = 0x1000 if CompilationTarget.is_macos() else 0x20
    comptime PRIVATE = 2
    comptime READ_WRITE = 3
    var mapping = libc.mmap(size, READ_WRITE, c_int(PRIVATE | ANONYMOUS), -1, 0)
    assert_true(Int(mapping) != -1)
    assert_equal(libc.munmap(mapping, size), 0)
    assert_equal(shared.load(0), 7)


def test_children_next_to_std() raises:
    """`run_isolated` and `std.subprocess` both start and collect children."""

    def body() raises:
        print("from the child")

    assert_equal(run("echo hello"), "hello")
    var outcome = run_isolated(body)
    assert_true(outcome.kind == OutcomeKind.RETURNED)
    assert_true("from the child" in outcome.output)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
