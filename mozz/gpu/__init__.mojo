"""Property testing and fuzzing on a GPU. Opt-in; needs ``max-core``.

Nothing in ``mozz`` imports this package, so depending on mozz installs no MAX
component. To use it, add ``max-core = "==26.8"`` yourself. That package has
its own license; see ``LICENSE-GPU.md`` next to this file.

Example:
    ```mojo
    from mozz.gpu import forall

    def average_is_between(v: SIMD[DType.uint32, 2]) -> Bool:
        var a = min(v[0], v[1])
        var b = max(v[0], v[1])
        var middle = a + (b - a) / 2
        return a <= middle and middle <= b

    def main() raises:
        forall[average_is_between](trials=1 << 28)
    ```
"""

from .draws import (
    Chooser,
    DeviceArbitrary,
    DeviceValue,
    Draws,
    draw_integer,
    draw_value,
)
from .fuzz import DeviceTarget, fuzz, replay, run_fuzz
from .property import agree, forall
