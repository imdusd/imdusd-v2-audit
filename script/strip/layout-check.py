#!/usr/bin/env python3
"""Static storage-layout rule for the delegatecall pairs, cheap enough to run after every commit.

Ledger / LedgerSettlement both inherit ONLY LedgerBase, and Parameters / ParametersRules ONLY ParametersBase; a host and its
module then have the same layout iff neither declares storage of its own. This script fails if any of the four files
declares a contract-level variable that is not `immutable` or `constant`, or changes its inheritance.
The compiled layouts are compared at the end of the track from solc's storageLayout output.
usage: python3 script/strip/layout-check.py [src-root]   (default src)
"""
import re, sys
root = sys.argv[1] if len(sys.argv) > 1 else "src"
PAIRS = {"Ledger.sol": "LedgerBase", "LedgerSettlement.sol": "LedgerBase", "Parameters.sol": "ParametersBase", "ParametersRules.sol": "ParametersBase"}
TYPES = r"(?:mapping\s*\(|uint\d*|int\d*|address|bool|bytes\d*|string|[A-Z][A-Za-z0-9_.]*)"
ok = True
for f, base in PAIRS.items():
    src = open(f"{root}/{f}").read()
    m = re.search(r"^contract\s+(\w+)\s+is\s+([^{]+)\{", src, re.M)
    if not m or m.group(2).strip() != base:
        print(f"FAIL {f}: must inherit exactly {base}, found {m.group(2).strip() if m else None}"); ok = False; continue
    depth = 0
    for n, line in enumerate(src[m.end():].split("\n"), src[:m.end()].count("\n") + 1):
        s = line.split("//")[0].strip()
        if depth == 0 and s and re.match(TYPES + r"[^()]*;\s*$|" + TYPES + r".*=.*;\s*$", s) and not re.match(r"(function|event|error|using|struct|modifier|return|emit|revert|if|for)\b", s):
            if "immutable" not in s and "constant" not in s:
                print(f"FAIL {f}:{n}: storage declared outside the shared base: {s}"); ok = False
        depth += s.count("{") - s.count("}")
print("layout rule:", "OK (hosts and modules declare no storage of their own)" if ok else "BROKEN")
sys.exit(0 if ok else 1)
