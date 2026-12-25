"""Property-based testing and fuzzing.

State what should always be true, and ``forall`` looks for a value that breaks
it. Give ``fuzz`` a function that takes bytes, and it looks for an input that
makes it abort or hang. Both reduce what they find to the simplest input that
still fails, and print how to repeat it.

```mojo
from mozz import FuzzConfig, forall, fuzz, integers, lists

def reversing_twice_changes_nothing(xs: List[Int]) -> Bool:
    var ys = xs.copy()
    ys.reverse()
    ys.reverse()
    return ys == xs

def parse(data: List[UInt8]) raises:
    if len(data) < 4:
        raise Error("too short")

def main() raises:
    forall(lists(integers()), reversing_twice_changes_nothing)
    fuzz(parse, FuzzConfig(max_runs=100_000))
```

| To test | Use |
|---|---|
| Values | ``forall`` with a type or a strategy such as ``integers`` or ``lists`` |
| Types with rules | ``Arbitrary`` |
| Sequences of calls | ``StateMachine`` and ``run_state_machine`` |
| Parsers | ``fuzz``, ``run_fuzz`` and ``replay`` |
| One risky call | ``run_isolated`` |
| Code on a GPU | ``mozz.gpu``, which needs ``max-core`` |

The [tutorial](https://ehsanmok.github.io/mozz/) covers all of these.
"""

from .rng import Xoshiro256
from .mutator import (
    MutatorChain,
    MutatorId,
    BitFlip,
    ByteSubstitution,
    ByteInsertion,
    ByteDeletion,
    BlockDuplication,
    Splice,
    BoundaryInt,
    DictionaryToken,
    default_mutator,
)
from .corpus import Corpus
from .arbitrary import (
    Fuzzable,
    FuzzableBool,
    FuzzableUInt8,
    FuzzableUInt16,
    FuzzableUInt32,
    FuzzableUInt64,
    FuzzableInt,
    FuzzableString,
    FuzzableBytes,
    Gen,
)
from .minimize import minimize_bytes
from .property import (
    distribution,
    find,
    forall,
    forall_bytes,
    run_trials,
    sample,
)
from .derive import Arbitrary, arbitrary
from .isolate import Outcome, OutcomeKind, run_isolated
from .runner import (
    Crash,
    FuzzConfig,
    FuzzReport,
    FuzzTarget,
    fuzz,
    replay,
    run_fuzz,
)
from .show import show_value
from .simplify import (
    BoundaryShrink,
    NeutralShrink,
    RemoveElement,
    ShrinkStrategy,
    compose_shrink,
    minimize_value,
)
from .source import Source, assume
from .stateful import StateMachine, run_state_machine
from .strategy import (
    Generable,
    Strategy,
    binary,
    booleans,
    dicts,
    floats,
    from_function,
    integers,
    just,
    lists,
    one_of,
    optionals,
    sampled_from,
    scalars,
    text,
    tuples,
)
