"""Finding the shortest sequence of calls that breaks a data structure.

Run:
    pixi run run examples/06_stateful.mojo
"""

from mozz import Source, StateMachine, integers, run_state_machine


struct Cache(Movable):
    """Keeps the two most recent keys. ``get`` should refresh a key, but
    does not."""

    var keys: List[Int]

    def __init__(out self):
        self.keys = []

    def put(mut self, key: Int) raises:
        if key in self.keys:
            _ = self.keys.pop(self.keys.index(key))
        self.keys.append(key)
        if len(self.keys) > 2:
            _ = self.keys.pop(0)

    def get(self, key: Int) -> Bool:
        return key in self.keys  # should also move the key to the end


struct CacheMachine(StateMachine):
    var cache: Cache
    var model: List[Int]
    """The same keys, least recently used first."""

    def __init__(out self):
        self.cache = Cache()
        self.model = []

    def step(mut self, mut src: Source) raises:
        var is_put = src.choose(1) == 0
        var key = src.draw(integers(0, 5))
        if is_put:
            src.note("put(", key, ")")
            self.cache.put(key)
            self.touch(key)
        else:
            var want = key in self.model
            src.note("get(", key, ") -> ", want)
            if self.cache.get(key) != want:
                raise Error("the cache disagrees with the model")
            if want:
                self.touch(key)

    def touch(mut self, key: Int) raises:
        if key in self.model:
            _ = self.model.pop(self.model.index(key))
        self.model.append(key)
        if len(self.model) > 2:
            _ = self.model.pop(0)


def main() raises:
    try:
        run_state_machine[CacheMachine](seed=1)
    except e:
        print(e)
        return
    raise Error("expected a failure")
