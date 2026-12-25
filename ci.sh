#!/usr/bin/env bash
# ci.sh: the gate for the kit itself. Exit non-zero on any failure.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
step() { printf '\n== %s ==\n' "$*"; }

step "Syntax"
for f in bin/*.sh hooks/*.sh tests/*.sh ci.sh; do bash -n "$f" || { echo "bash syntax error in $f"; exit 1; }; done
PYBIN=""; for c in python3 python; do $c -c 'import sys' >/dev/null 2>&1 && { PYBIN="$c"; break; }; done
[[ -n "$PYBIN" ]] || { echo "No working Python found"; exit 1; }
for f in bin/*.py tracker/*.py tracker/tests/*.py tests/*.py dashboard/*.py dashboard/tests/*.py; do $PYBIN -m py_compile "$f" || exit 1; done
echo ok

step "Windows pitfalls"
# The Windows Store python3 stub exists but fails; bare python3 invocations must go through py().
bad=$(grep -nE 'python3( -| "| <<|$)' bin/*.sh hooks/*.sh 2>/dev/null | grep -v 'for c in' || true)
[[ -z "$bad" ]] || { echo "bare python3 invocation (use the detected interpreter):"; echo "$bad"; exit 1; }
# Windows Python cannot launch an npm shim like bd by bare name.
bad=$(grep -nE 'subprocess\.[a-z]+\(\["(bd|npx|npm)"' bin/*.py tracker/*.py dashboard/*.py 2>/dev/null || true)
[[ -z "$bad" ]] || { echo "subprocess launches a shim by bare name (use shutil.which):"; echo "$bad"; exit 1; }
echo ok

step "Repo hygiene"
# grep -q closes the pipe at its first match; the writer can then die of SIGPIPE, and pipefail reports a failure.
bad=$(grep -nE '[^|]\| *grep +(-[a-zA-Z]+ +)*(-[a-zA-Z]*q|--quiet)' bin/*.sh hooks/*.sh tests/*.sh || true)
[[ -z "$bad" ]] || { echo "piping into grep -q fails at random (use: grep -q pattern <<< \"\$(command)\"):"; echo "$bad"; exit 1; }
# Tracked caches change whenever Python runs, and the loop refuses to start on a dirty tree.
bad=$(git ls-files | grep -E '(^|/)__pycache__/|\.pyc$' || true)
[[ -z "$bad" ]] || { echo "Python cache files are tracked (git rm --cached them):"; echo "$bad"; exit 1; }
echo ok

step "Dashboard tests"
$PYBIN -m unittest discover -s dashboard/tests -t .

step "Tracker tests"
$PYBIN -m unittest discover -s tracker/tests -t .

step "Loop test (beads)"
tests/loop-test.sh

step "Loop test (GitHub)"
tests/loop-test-github.sh

printf '\nci.sh: all checks passed\n'
