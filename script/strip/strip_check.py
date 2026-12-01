import sys, re
allow = {}
for raw in open(sys.argv[1]):
    raw = raw.rstrip("\n")
    if not raw.strip() or raw.startswith("#"):
        continue
    f, _, line = raw.partition("\t")
    allow[(f.strip(), line.strip())] = 0
cur = None
added = removed = comment = listed = 0
bad = []
in_block = False
for l in sys.stdin:
    l = l.rstrip("\n")
    if l.startswith("+++ "):
        cur = l[6:] if l.startswith("+++ b/") else None
        in_block = False
        continue
    if l.startswith("--- ") or l.startswith("diff ") or l.startswith("index ") or l.startswith("@@"):
        continue
    if l.startswith("-"):
        removed += 1
        continue
    if not l.startswith("+"):
        continue
    added += 1
    s = l[1:].strip()
    # comments: //, ///, or a line of a /* */ block (only single-line forms are recognised: block comments are not used in src)
    if s == "" or s.startswith("//") or (s.startswith("/*") and s.endswith("*/")):
        comment += 1
        continue
    if cur is None:  # a deleted file adds nothing
        continue
    k = (cur, s)
    if k in allow:
        allow[k] += 1
        listed += 1
    else:
        bad.append(f"{cur}\t{s}")
stale = [k for k, n in allow.items() if n == 0]
print(f"src diff vs pre-strip: {removed} lines removed, {added} added ({comment} blank/comment, {listed} allowlisted of {len(allow)} entries, {len(bad)} NOT allowed)")
for k in stale:
    print("STALE allowlist entry:", k[0], "|", k[1])
if bad:
    print("ADDED LINES NOT IN THE ALLOWLIST:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
