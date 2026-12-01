#!/usr/bin/env python3
"""One-time tool (core strip, commit 0): mirror the PRE-STRIP system into src/house, script/house and test/house.

Every file is copied byte for byte except its import paths (and "path:Contract" artifact strings), which are rewritten so
the mirror compiles beside the core tree. Files in SHARED are not copied: both trees import the one copy in src/.
Run once from the repository root on the pre-strip commit; rerunning after the strip would mirror the stripped code.
"""
import os, re, sys, shutil

SHARED = {"src/ImdUSD.sol", "src/Migrator.sol", "src/Governed.sol", "src/GovernedByKind.sol", "src/TransientReentrancyGuard.sol"}
SHARED_DIRS = ("src/hub/", "src/bridge/")
TOPS = ("src", "script", "test")

def shared(p):
    return p in SHARED or p.startswith(SHARED_DIRS)

def mirrored(p):
    top = p.split("/", 1)[0]
    if top not in TOPS or p.startswith(tuple(t + "/house/" for t in TOPS)) or p.startswith("script/strip/"):
        return False
    return not shared(p)

def new(p):
    if not mirrored(p):
        return p
    top, rest = p.split("/", 1)
    return f"{top}/house/{rest}"

files = []
for top in TOPS:
    for d, _, fs in os.walk(top):
        for f in fs:
            p = os.path.join(d, f)
            if mirrored(p):
                files.append(p)

IMPORT = re.compile(r'((?:from|import)\s+")([^"]+\.sol)(")')
ARTIFACT = re.compile(r'"((?:src|test|script)/[^":]+\.sol):')
BARE = re.compile(r'"(Mocks\.sol|SwarmFeed\.t\.sol):')
BARE_AT = {"Mocks.sol": "test/utils/Mocks.sol", "SwarmFeed.t.sol": "test/unit/SwarmFeed.t.sol"}

def rewrite(src_path, text):
    here = os.path.dirname(src_path)
    there = os.path.dirname(new(src_path))
    def imp(m):
        path = m.group(2)
        if path.startswith("."):
            target = os.path.normpath(os.path.join(here, path))
            rel = os.path.relpath(new(target), there)
            if not rel.startswith("."):
                rel = "./" + rel
            return m.group(1) + rel + m.group(3)
        if path.split("/", 1)[0] in TOPS:
            return m.group(1) + new(path) + m.group(3)
        return m.group(0)
    text = IMPORT.sub(imp, text)
    text = ARTIFACT.sub(lambda m: '"' + new(m.group(1)) + ":", text)
    text = BARE.sub(lambda m: '"' + new(BARE_AT[m.group(1)]) + ":", text)
    return text

for p in files:
    q = new(p)
    os.makedirs(os.path.dirname(q), exist_ok=True)
    if p.endswith(".sol"):
        with open(p) as f:
            t = f.read()
        with open(q, "w") as f:
            f.write(rewrite(p, t))
    else:
        shutil.copy2(p, q)
print(len(files), "files mirrored")
