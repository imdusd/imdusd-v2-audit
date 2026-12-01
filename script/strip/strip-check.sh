#!/bin/bash
# Deletion-only proof for the core strip (section 5 step 4).
# For `git diff $BASE..HEAD -- src` (the house mirror src/house excluded), every ADDED line must be
#   (a) blank or a comment, or
#   (b) listed in script/strip/strip-allowlist.txt as "<file><TAB><line, leading/trailing space trimmed>".
# Fails on any other added line. Prints the counts. An allowlist entry no diff line uses is reported (stale).
# usage: script/strip/strip-check.sh [base-ref]    (default: the house-mirror commit, where src/ == the pre-strip tree)
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
BASE="${1:-$(git log --format=%H --grep='^House mirror: the pre-strip system' -1)}"
[ -n "$BASE" ] || { echo "no base"; exit 2; }
git diff -U0 --no-color "$BASE" -- src ':(exclude)src/house' | python3 script/strip/strip_check.py script/strip/strip-allowlist.txt
