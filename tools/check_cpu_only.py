"""Check that using mozz without a GPU involves nothing from MAX.

`max-core` has a proprietary license, so it must stay a choice. Two things
could break that: the default environment pulling it in, or a module outside
`mozz/gpu` importing from there.
"""

import json
import re
import subprocess
import sys
from pathlib import Path

root = Path(__file__).resolve().parent.parent
problems = []

listed = subprocess.run(
    ["pixi", "list", "--json", "-e", "default"], cwd=root, check=True, capture_output=True
)
for package in json.loads(listed.stdout):
    if package["name"] in ("max", "max-core"):
        problems.append(f"the default environment contains {package['name']}")

for path in sorted((root / "mozz").glob("*.mojo")):
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if re.match(r"\s*(from|import)\s+(\.gpu|mozz\.gpu|max)\b", line):
            problems.append(f"{path.relative_to(root)}:{number} imports GPU code")

if problems:
    sys.exit("\n".join(problems))
print("The CPU path is free of MAX packages.")
