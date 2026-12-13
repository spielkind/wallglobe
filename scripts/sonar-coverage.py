#!/usr/bin/env python3
"""LCOV (`llvm-cov export -format=lcov`) on stdin → SonarQube's generic coverage XML on stdout.

Paths are made relative to the current directory (the repository root); files outside it are left out.
"""

import os
import sys
from xml.sax.saxutils import quoteattr

root = os.getcwd() + os.sep
files: dict[str, dict[int, bool]] = {}
current = None
for line in sys.stdin:
    line = line.strip()
    if line.startswith("SF:"):
        path = line[3:]
        current = files.setdefault(path[len(root):], {}) if path.startswith(root) else None
    elif line.startswith("DA:") and current is not None:
        number, hits = line[3:].split(",")[:2]
        current[int(number)] = current.get(int(number), False) or int(hits) > 0
    elif line == "end_of_record":
        current = None

print('<coverage version="1">')
for path, lines in sorted(files.items()):
    print(f"  <file path={quoteattr(path)}>")
    for number, covered in sorted(lines.items()):
        print(f'    <lineToCover lineNumber="{number}" covered="{str(covered).lower()}"/>')
    print("  </file>")
print("</coverage>")
