"""Building the values a test needs, and finding out what they look like.

Run:
    pixi run run examples/02_strategies.mojo
"""

from mozz import (
    Source,
    distribution,
    find,
    forall,
    from_function,
    integers,
    lists,
    one_of,
    sample,
    sampled_from,
    text,
    tuples,
)


def query(mut src: Source) raises -> String:
    """A query string such as ``user=ab&page=7``."""
    var names: List[String] = ["user", "page", "sort"]
    var out = String()
    for _ in range(src.draw(integers(1, 3))):
        if out:
            out += "&"
        out += src.draw(sampled_from(names.copy()))
        out += "=" + src.draw(text("abc123", max_len=4))
    return out^


def main() raises:
    # Combinators keep shrinking intact.
    var even = integers(0, 100).map(lambda (var v: Int) -> Int: v * 2)
    print("even:   ", sample(even, 5, seed=1))

    var port = one_of(sampled_from([80, 443]), integers(1_024, 65_535))
    print("ports:  ", sample(port, 5, seed=1))

    for q in sample(from_function(query), 3, seed=1):
        print("query:  ", q)

    # The simplest pair of lists whose lengths add up to three.
    var pair = tuples(lists(integers()), lists(integers()))
    var found = find(
        pair,
        lambda (p: Tuple[List[Int], List[Int]]) -> Bool: (
            len(p[0]) + len(p[1]) == 3
        ),
        seed=1,
    )
    print("lengths:", len(found[0]), "and", len(found[1]))

    # Are the interesting cases common enough?
    print(
        distribution(
            lists(integers()),
            lambda (xs: List[Int]) -> String: (
                "empty" if len(xs) == 0 else "a few" if len(xs) < 9 else "many"
            ),
            seed=1,
        )
    )

    forall(
        from_function(query),
        lambda (q: String) -> Bool: q.count("=") == q.count("&") + 1,
    )
    print("every query is well formed")
