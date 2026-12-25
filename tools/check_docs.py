"""Compile every `mojo` block in the docs and check the output they show.

    python3 tools/check_docs.py docs README.md            # check
    python3 tools/check_docs.py --update docs README.md   # rewrite the outputs

A block with a `def main` is compiled as written. One that only declares gets
an empty `main`, and a list of statements becomes the body of one. These
comments, on the line before a fence, say more:

    <!-- continues -->   this block extends the program of the one above it
    <!-- output -->      the fence that follows is what that program prints

Programs with an `output` are run and compared; the rest are only compiled,
all the way to machine-independent code, so that generics are checked too.
Speeds are ignored in the comparison. Blocks that import
`mozz.gpu` need `max-core` and are skipped without it. Their output needs an
Apple GPU like the one it was recorded on, so elsewhere they are compiled only.
"""

import os
import platform
import re
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
JOBS = int(os.environ.get("MOZZ_JOBS") or max(1, min(6, (os.cpu_count() or 2) // 2)))
FENCE = re.compile(r"(?ms)^```(\w*)\n(.*?)^```$")
# What `mojo` adds when a program ends with an error, and the progress lines a
# slower machine has time to print.
NOISE = re.compile(
    r"stack trace was not collected|mojo: error: execution exited|\[mozz\] crashes: \d+ \| runs"
)
APPLE = platform.system() == "Darwin" and platform.machine() == "arm64"
HAS_MAX = any(Path(os.environ.get("CONDA_PREFIX", "/nowhere")).glob("conda-meta/max-core-*"))


class Block:
    def __init__(self, path, line, code):
        self.path, self.line, self.code = path, line, code
        self.span = None  # of the text of the expected output, in the page
        self.expected = self.actual = None
        self.errors = []
        self.gpu = "mozz.gpu" in code or "max.gpu" in code


def blocks(path, page):
    found, previous = [], None
    for m in FENCE.finditer(page):
        before = page[: m.start()].rstrip()
        if m.group(1) == "mojo":
            code = m.group(2)
            if before.endswith("<!-- continues -->"):
                code = previous.code + "\n\n" + code
            previous = Block(path, page[: m.start()].count("\n") + 1, code)
            found.append(previous)
        elif before.endswith("<!-- output -->"):
            previous.span, previous.expected = m.span(2), m.group(2)
    return found


def program(code):
    if re.search(r"(?m)^def main\(", code):
        return code
    if re.search(r"(?m)^(def|struct|trait|comptime|@\w+) ?", code):
        return code + "\n\ndef main():\n    pass\n"
    imports, body, inside = [], [], False
    for line in code.split("\n"):
        inside = inside or bool(re.match(r"(from|import) ", line))
        (imports if inside else body).append(line)
        if inside and ("(" not in "\n".join(imports).rsplit("import", 1)[-1] or ")" in line):
            inside = False
    lines = ["    " + l if l.strip() else "" for l in body]
    return "\n".join(imports) + "\n\n\ndef main() raises:\n" + "\n".join(lines) + "\n    pass\n"


def normal(text):
    """The parts of an output that should be the same on every run."""
    text = re.sub(r"(inputs/second:\s+)\d+", r"\1N", text)
    return "\n".join(l.rstrip() for l in text.strip("\n").split("\n"))


def check(block, scratch):
    if block.gpu and not HAS_MAX:
        return
    folder = Path(tempfile.mkdtemp(dir=scratch)).resolve()
    source = folder / "main.mojo"
    source.write_text(program(block.code))
    run = block.span is not None and (APPLE or not block.gpu)
    if run:
        command = ["mojo", "-I", str(REPO), "main.mojo"]
    else:
        command = ["mojo", "build", "--Werror", "--emit", "llvm", "-I", str(REPO)]
        command += ["main.mojo", "-o", "main.ll"]
        if block.gpu and not APPLE:
            # Without a device to look at, the compiler has to be told of one.
            command[2:2] = ["--target-accelerator", "sm_80"]
    done = subprocess.run(
        command, cwd=folder, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
    )
    # Not just `folder`: a program that `mojo` has cached names the one it was
    # first compiled in.
    log = re.sub(r"/[^\s\"]*/main\.mojo", "main.mojo", done.stdout)
    if re.search(r"\.mojo:\d+:\d+: error:", log):
        block.errors = [l for l in log.split("\n") if "error:" in l]
    elif not run:
        if done.returncode != 0:
            block.errors = [log[-2000:]]
    else:
        # A failed property ends the program with an error; that is the point.
        log = log.replace("Unhandled exception caught during execution: ", "Error: ")
        lines = [l.rstrip() for l in log.strip("\n").split("\n") if not NOISE.match(l)]
        block.actual = "\n".join(lines).strip("\n") + "\n"
        if "warning:" in log:
            block.errors = [l for l in log.split("\n") if "warning:" in l]


def main():
    update = "--update" in sys.argv
    paths = []
    for arg in map(Path, [a for a in sys.argv[1:] if not a.startswith("--")]):
        paths += sorted(arg.rglob("*.md")) if arg.is_dir() else [arg]
    pages = {p: p.read_text() for p in paths}
    work = [b for p in paths for b in blocks(p, pages[p])]
    if not work:
        sys.exit("no `mojo` blocks found")
    with tempfile.TemporaryDirectory() as scratch, ThreadPoolExecutor(JOBS) as pool:
        list(pool.map(lambda b: check(b, scratch), work))

    failures = 0
    for path in paths:
        page = pages[path]
        for b in reversed([b for b in work if b.path == path]):
            if b.actual is None or b.errors or normal(b.actual) == normal(b.expected):
                continue
            if update:
                page = page[: b.span[0]] + b.actual + page[b.span[1] :]
                print(f"new output for {path}:{b.line}")
            else:
                b.errors = ["prints something else now:", *b.actual.rstrip().split("\n")]
        if page != pages[path]:
            path.write_text(page)
    for b in work:
        if b.errors:
            failures += 1
            print(f"FAIL {b.path}:{b.line}")
            print("\n".join("    " + l for l in b.errors[:40]))
    ran = sum(b.actual is not None for b in work)
    skipped = sum(b.gpu and not HAS_MAX for b in work)
    print(f"{len(work) - failures - skipped} of {len(work)} blocks are right; {ran} ran, {skipped} skipped")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
