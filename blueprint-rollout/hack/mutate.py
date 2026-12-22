#!/usr/bin/env python3
"""usage: mutate.py <in> <out> <old> <new>: writes <in> with every occurrence of the literal <old> replaced by <new>.
Exits 1 when <old> does not occur (a mutation that changes nothing proves nothing)."""
import sys
src, dst, old, new = sys.argv[1:5]
text = open(src).read()
if old not in text:
    sys.exit(1)
open(dst, "w").write(text.replace(old, new))
