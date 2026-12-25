"""Structs, types with invariants, and shrinking your own way.

Run:
    pixi run run examples/03_custom_types.mojo
"""

from mozz import (
    Arbitrary,
    BoundaryShrink,
    NeutralShrink,
    Source,
    compose_shrink,
    forall,
    integers,
)


@fieldwise_init
struct Color(Copyable, Equatable, Writable):
    """Any three bytes are a color, so nothing else is needed."""

    var r: UInt8
    var g: UInt8
    var b: UInt8

    def inverted(self) -> Self:
        return Self(255 - self.r, 255 - self.g, 255 - self.b)

    def is_dark(self) -> Bool:
        return Int(self.r) + Int(self.g) + Int(self.b) < 450


@fieldwise_init
struct Interval(Arbitrary, Copyable, Writable):
    """``low`` must not exceed ``high``, so it says how to build one."""

    var low: Int
    var high: Int

    @staticmethod
    def arbitrary(mut src: Source) raises -> Self:
        var low = src.draw(integers(0, 1_000))
        return Self(low, src.draw(integers(low, 1_000)))


def main() raises:
    forall[Color](lambda (c: Color) -> Bool: c.inverted().inverted() == c)
    forall[Interval](lambda (i: Interval) -> Bool: i.low <= i.high)

    # Wrong: a mid gray and its inverse are both dark.
    def inverse_flips(c: Color) -> Bool:
        return c.is_dark() != c.inverted().is_dark()

    try:
        forall[Color](inverse_flips, seed=1)
    except e:
        print("Built-in shrinking:\n", e, sep="")

    # Prefer limits for red, the usual way for the rest.
    try:
        forall[Color](
            inverse_flips,
            shrink=compose_shrink[Color](
                BoundaryShrink[UInt8](),
                NeutralShrink[UInt8](),
                NeutralShrink[UInt8](),
            ),
            seed=2,
        )
    except e:
        print("\nRed goes to a limit:\n", e, sep="")
