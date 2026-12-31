"""Keep the source notices and the port register in sync."""
from pathlib import Path
import re
import sys

root = Path(__file__).resolve().parents[1]
headers = set()
for folder in ("Zig", "Sources"):
    for path in (root / folder).rglob("*"):
        if not path.is_file():
            continue
        for line in path.read_bytes().splitlines():
            if b"Ported from " in line:
                source = line.split(b"Ported from ", 1)[1].decode().strip()
                headers.add((path.relative_to(root).as_posix(), source))

rows = set()
for line in (root / "docs/ported.md").read_text().splitlines():
    if not line.startswith("| `"):
        continue
    _, upstream, files, *_ = line.split("|")
    source = upstream.strip().strip("`")
    paths = re.findall(r"`([^`]+)`", files)
    if not paths or not re.fullmatch(r".+ .+ [0-9a-f]{40}", source):
        sys.exit(f"Invalid port entry: {line}")
    for path in paths:
        rows.add((path, source))

for path, source in sorted(headers - rows):
    print(f"{path}: add {source} to docs/ported.md")
for path, source in sorted(rows - headers):
    print(f"{path}: missing notice for {source}")
sys.exit(int(headers != rows))
