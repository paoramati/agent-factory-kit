#!/usr/bin/env bash
# loop-test-github.sh: run agent-loop.sh with TRACKER=github against a throwaway repo, a fake agent and a
# fake gh. Same scenarios as loop-test.sh (parallel tickets, a conflict, a dependency, a retry), plus an
# epic that must be skipped, a ticket that keeps failing (handed to a human), a bad blocker, and the review
# that decides whether a ticket merges.
set -euo pipefail
KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PYBIN=""; for c in python3 python; do $c -c 'import sys' >/dev/null 2>&1 && { PYBIN="$c"; break; }; done
[[ -n "$PYBIN" ]] || { echo "No working Python found" >&2; exit 1; }
win() { cygpath -m "$1" 2>/dev/null || echo "$1"; }   # forward-slash native path (identity off Windows)

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
source "$KIT/tests/stubs.sh"; stub_agents "$T"
cd "$T"
git init -q -b factory; git config user.email test@example.com; git config user.name test; git config core.autocrlf false
printf '#!/usr/bin/env bash\n[[ ! -e BAD ]]\n' > ci.sh; chmod +x ci.sh
echo base > shared.txt; printf '.worktrees/\n.agent/\n' > .gitignore
git add -A; git commit -qm base

export FAKE_GH_STATE="$(win "$T")/gh-state.json"
export GH_BIN="$PYBIN $(win "$KIT")/tests/fake-gh.py"
export TRACKER=github TRACKER_REPO=o/r

mkstate() {  # $1 = python expression building the issue list
  $PYBIN - "$FAKE_GH_STATE" <<EOF
import json, sys
def iss(n, title, labels=("ready-for-agent",), parent=None, blocked=None):
    body = ("## Parent\n\n#%d\n\n" % parent if parent else "") + "## Blocked by\n\n" + (
        "\n".join("- Blocked by #%d" % b for b in blocked) if blocked else "None - can start immediately") + "\n"
    return {"number": n, "title": title, "state": "OPEN", "labels": list(labels), "body": body, "comments": []}
issues = $1
json.dump({"issues": issues, "labels": []}, open(sys.argv[1], "w"))
EOF
}
fail() { cat "${LOOPOUT:-/dev/null}" 2>/dev/null; echo "FAIL: $*"; exit 1; }
state() { PYTHONIOENCODING=utf-8 $PYBIN -c "import json,sys; st=json.load(open(sys.argv[1])); i=next(i for i in st['issues'] if i['number']==int(sys.argv[2])); print($1)" "$FAKE_GH_STATE" "$2" | tr -d '\r'; }

export CLAUDE_BIN="$KIT/tests/fake-claude.sh" MAIN_BRANCH=factory FAKE_ARGS_LOG="$T/agent-args.txt"
export MAX_PARALLEL=2 MAX_TICKETS=10 MAX_COST_USD=5 ALLOW_REMOTE=1

# ---- 1. preflight refuses a ready issue with a blocker that does not exist ------------------------------
mkstate 'iss(1, "Bad blocker", blocked=[404]),'
echo "gh-1 gh-2 gh-3 gh-4 gh-6" > "$T/roles.txt"; export FAKE_ROLES="$T/roles.txt"
LOOPOUT="$T/bad.out"
if "$KIT/bin/agent-loop.sh" > "$LOOPOUT" 2>&1; then fail "loop ran despite a bad blocker"; fi
grep -q "404" "$LOOPOUT" || fail "preflight did not name the bad blocker"
[[ "$(state "i['state']" 1)" == OPEN && "$(git branch --list 'agent/*' | wc -l | tr -d ' ')" == 0 ]] || fail "work started despite the bad blocker"
# nor does it run in a repo that can push, unless told to
git remote add off DISABLED; git remote add origin https://example.invalid/r.git
if ALLOW_REMOTE=0 "$KIT/bin/agent-loop.sh" > "$LOOPOUT" 2>&1; then fail "loop ran in a repo that can push"; fi
grep -q "live push URL" "$LOOPOUT" || fail "the refusal does not mention the push URL"
git remote remove origin
if ALLOW_REMOTE=0 "$KIT/bin/agent-loop.sh" > "$LOOPOUT" 2>&1; then fail "loop ran despite a bad blocker"; fi
grep -q "404" "$LOOPOUT" || fail "a repo whose only push URL is DISABLED was refused for pushing"
git remote remove off
rm -rf .agent

# ---- 2. the full loop ---------------------------------------------------------------------------------------
mkstate '[iss(5, "Epic PRD"), iss(1, "Ticket A", parent=5), iss(2, "Ticket B", parent=5),
          iss(3, "Ticket C needs A and B", parent=5, blocked=[1, 2]), iss(4, "Ticket E gate fails once", parent=5),
          iss(6, "Ticket F always fails", parent=5)]'
LOOPOUT="$T/loop.out"
"$KIT/bin/agent-loop.sh" > "$LOOPOUT" 2>&1 || fail "loop exited non-zero"

for n in 1 2 3 4; do
  [[ "$(state "i['state']" $n)" == CLOSED ]] || fail "issue #$n was not closed"
  [[ "$(state "'in-progress' in i['labels']" $n)" == False ]] || fail "issue #$n still in-progress"
  # captured, not piped: grep -q closes a pipe early, and pipefail then fails this at random (SIGPIPE)
  grep -q "^Merge gh-$n: " <<< "$(git log factory --merges --format=%s)" || fail "no 'Merge gh-$n: <title>' commit on factory"
  [[ "$(state "any('Merged into factory' in c for c in i['comments'])" $n)" == True ]] || fail "issue #$n has no merge comment"
done
[[ "$(state "i['state']" 5)" == OPEN && ! -e file-gh-5.txt && -z "$(git branch --list agent/gh-5)" ]] || fail "the epic was treated as a ticket"
[[ "$(cat shared.txt)" == *"line from A"* && "$(cat shared.txt)" == *"line from B"* ]] || fail "shared.txt lost a side of the conflict"
[[ -f file-gh-3.txt ]] || fail "dependent ticket gh-3 was not built"
grep -q "attempt 2" "$LOOPOUT" || fail "ticket gh-4 never got a second attempt"
[[ "$(state "i['state']" 6)" == OPEN ]] || fail "failing ticket was closed"
[[ "$(state "'ready-for-human' in i['labels'] and 'ready-for-agent' not in i['labels'] and 'in-progress' not in i['labels']" 6)" == True ]] \
  || fail "ticket that failed twice was not handed to a human"
[[ "$(state "len(i['comments'])" 6)" -ge 2 ]] || fail "failure notes were not posted on issue #6"
[[ -z "$(git worktree list | grep '.worktrees')" ]] || fail "worktrees were left behind"

# agents may only view and comment on issues
tools="$(grep -o -- '--allowedTools.*' "$FAKE_ARGS_LOG" | head -1)"
[[ "$tools" == *"Bash(gh issue view:*)"* && "$tools" == *"Bash(gh issue comment:*)"* ]] || fail "allow-list lacks gh issue view/comment"
[[ "$tools" != *"Bash(gh:*)"* && "$tools" != *"Bash(bd:*)"* && "$tools" != *"gh issue close"* && "$tools" != *"gh issue edit"* ]] || fail "allow-list is too wide: $tools"
grep -q 'gh issue view 1 --comments' "$FAKE_ARGS_LOG" || fail "the prompt does not tell the agent how to read the issue"

# ---- 3. builder results: whatever a session returns, the branch is judged by its commits and the gate ---------
export PREFLIGHT=0 FAKE_SCRIPT="$T/script"; mkdir -p "$FAKE_SCRIPT"
run_loop() { "$KIT/bin/agent-loop.sh" > "$LOOPOUT" 2>&1 || fail "loop exited non-zero"; }
script() { echo "$2" > "$FAKE_SCRIPT/$1"; }   # $1 = <ticket>.<role>.<session number>, $2 = its structured result
script gh-7.build.1 '{"outcome":"needs_info","summary":"asking","questions":[{"question":"q","why":"w","options":["a","b"],"recommendation":"a"}]}'
script gh-8.build.1 'not json'
script gh-9.build.1 '{"outcome":"done","summary":"first session"}'
script gh-9.build.2 '{"outcome":"banana","summary":"second session"}'
echo "x x x x gh-9" > "$T/roles.txt"   # gh-9 never passes the gate
mkstate 'iss(7, "Returns needs_info"), iss(8, "Returns garbage"), iss(9, "Always fails")'
: > "$FAKE_ARGS_LOG"
echo "A repo's own build prompt." > "$T/own-prompt.txt"
PROMPT_FILE="$T/own-prompt.txt" run_loop
[[ "$(grep -c "A repo's own build prompt." "$FAKE_ARGS_LOG")" == 4 ]] || fail "PROMPT_FILE did not override the build prompt in all 4 build sessions"
[[ "$(state "i['state']" 7)" == CLOSED && "$(state "i['state']" 8)" == CLOSED ]] || fail "a needs_info or invalid result stopped a branch that passes the gate from merging"
[[ "$(state "i['state']" 9)" == OPEN ]] || fail "a result got a branch that fails the gate merged"
grep -q 'agent said:.*first session' "$LOOPOUT" && grep -q 'agent said:.*second session' "$LOOPOUT" || fail "successive sessions did not get their own scripted results"
[[ "$(grep -c -- '--json-schema .*needs_info' "$FAKE_ARGS_LOG")" == "$(grep -c -- '--allowedTools' "$FAKE_ARGS_LOG")" ]] || fail "builder sessions were not given the result schema"

# ---- 4. a kept ticket branch is continued when the loop is restarted ----------------------------------------
CONTINUE="This is a continuation. Your previous attempt is already committed on this branch and failed the gate. Fix it; do not start over. The gate output (last 60 lines):"
echo "x x x gh-10" > "$T/roles.txt"   # gh-10 fails the gate once
mkstate '[iss(10, "Gate fails once")]'
MAX_TICKETS=1 run_loop
[[ "$(state "i['state']" 10)" == OPEN ]] || fail "gh-10 should still be open after its one allowed attempt"
# an older version of the loop left an empty .keep file: that branch was kept for a gate failure
git checkout -q -b agent/gh-11; echo old > old-gh-11.txt; git add old-gh-11.txt; git commit -qm "gh-11: earlier work"; git checkout -q factory
: > .agent/loop/state/gh-11.keep
mkstate 'iss(10, "Gate fails once"), iss(11, "Kept by an older loop")'
: > "$FAKE_ARGS_LOG"
run_loop
[[ "$(state "i['state']" 10)" == CLOSED && "$(state "i['state']" 11)" == CLOSED ]] || fail "the restarted loop did not finish the kept tickets"
[[ "$(grep -cF -- "$CONTINUE" "$FAKE_ARGS_LOG")" == 2 ]] || fail "restarted loop did not give both kept tickets the continuation prompt"
[[ -f old-gh-11.txt ]] || fail "the kept branch of gh-11 was thrown away"

# ---- 5. the fake agent can be scripted as fixer or reviewer too (the loop does not start fixers yet) -------
ask() {  # $1 = prompt template, $2 = ticket; runs the fake as the loop would and prints what it returns
  "$CLAUDE_BIN" -p "$(cat "$KIT/templates/$1")"$'\n\n'"Ticket: $2"
}
script gh-12.review.1 '{"findings":["first review"]}'
script gh-12.fix.1 '{"outcome":"done","summary":"the fix"}'
script gh-12.review.2 '{"findings":["second review"]}'
head="$(git rev-parse HEAD)"
[[ "$(ask REVIEW_PROMPT.md gh-12)" == *'"structured_output":{"findings":["first review"]}'* ]] || fail "first scripted review not returned"
[[ "$(git rev-parse HEAD)" == "$head" && ! -e file-gh-12.txt ]] || fail "the fake reviewer changed the repo"
[[ "$(ask FIX_PROMPT.md gh-12)" == *'"structured_output":{"outcome":"done","summary":"the fix"}'* ]] || fail "scripted fix result not returned"
[[ "$(ask REVIEW_PROMPT.md gh-12)" == *'"structured_output":{"findings":["second review"]}'* ]] || fail "second scripted review not returned"

# ---- 6. an independent review decides whether a ticket merges -----------------------------------------------
finding() {  # $1 severity, $2 kind, $3 problem
  printf '{"location":"file.sh:1","severity":"%s","kind":"%s","problem":"%s","impact":"some impact","correction":"some correction"}' "$1" "$2" "$3"
}
comments() { state "chr(10).join(i['comments'])" "$1"; }
git reset -q "$head"; rm -f file-gh-12.txt   # undo what the fake fixer committed above (it took the logs with it)
merged() { grep -q "^Merge gh-$1: " <<< "$(git log factory --merges --format=%s)"; }

handed_over() {  # $1 = issue: with the owner after one attempt, unmerged, branch kept and named
  [[ "$(state "i['state']" $1)" == OPEN ]] && ! merged $1 && ! git cat-file -e "factory:file-gh-$1.txt" 2>/dev/null \
    || fail "#$1 was merged"
  [[ "$(state "i['labels'] == ['ready-for-human']" $1)" == True ]] || fail "#$1 was not handed to the owner"
  git cat-file -e "agent/gh-$1:file-gh-$1.txt" 2>/dev/null || fail "#$1: the ticket branch was not kept"
  grep -q "agent/gh-$1" <<< "$(comments $1)" || fail "#$1: the comment does not name the branch"
  [[ "$(state "len(i['comments'])" $1)" == 1 && "$(grep -c "\[gh-$1\] claimed" "$LOOPOUT")" == 1 ]] \
    || fail "#$1 was not handed over after exactly one attempt"
}

mkstate '[iss(20, "Clean review"), iss(21, "Suggestions only"), iss(22, "Clear fix"), iss(23, "Judgment"),
         iss(24, "Claims approval"), iss(25, "Unreadable review"), iss(26, "Silent reviewer"),
         iss(27, "Review errors out"), iss(28, "Reviewer exits non-zero"), iss(29, "Unknown severity"),
         iss(30, "Unknown kind"), iss(31, "Finding with a field missing"), iss(32, "No findings list"),
         iss(33, "Huge and hostile findings"), iss(34, "Gate never passes")]'
script gh-25.review.1 'not json'
script gh-26.review.1.raw ''
script gh-27.review.1.raw '{"total_cost_usd":0.01,"is_error":true,"structured_output":{"findings":[]}}'
script gh-28.review.1.raw '{"total_cost_usd":0.01,"structured_output":{"findings":[]}}'
script gh-28.review.1.exit 1
script gh-29.review.1 "{\"findings\":[$(finding blocker clear_fix 'odd severity')]}"
script gh-30.review.1 "{\"findings\":[$(finding suggestion maybe 'odd kind')]}"
script gh-31.review.1 '{"findings":[{"location":"file.sh:1","severity":"suggestion","kind":"clear_fix","problem":"p","impact":"i"}]}'
script gh-32.review.1 '{"approved":true}'
long="$(printf '%040000d' 0)"   # longer than a Windows command line can carry
script gh-33.review.1 "{\"findings\":[$(finding suggestion clear_fix "$long"),$(finding critical judgment 'keep `touch PWNED` and $(touch PWNED) as text')]}"
script gh-22.review.1 "{\"findings\":[$(finding suggestion clear_fix 'minor thing'),$(finding important clear_fix 'quoting is broken')]}"
script gh-23.review.1 "{\"findings\":[$(finding important judgment 'which behaviour is wanted, @octocat')]}"
script gh-24.review.1 "{\"approved\":true,\"verdict\":\"approve\",\"findings\":[$(finding critical clear_fix 'backups race')]}"
script gh-21.review.1 "{\"findings\":[$(finding suggestion judgment 'a name could be clearer')]}"
echo "x x x x gh-34" > "$T/roles.txt"
: > "$FAKE_ARGS_LOG"; : > "$FAKE_ARGS_LOG.review"
MAX_TICKETS=20 run_loop
for n in 20 21; do
  [[ "$(state "i['state']" $n)" == CLOSED ]] && merged $n || fail "#$n has no blocking finding but did not merge"
  grep -q "^Merged into factory (.*): " <<< "$(comments $n)" || fail "#$n: the closing comment lost its opening text"
done
grep -q "Review: no blocking findings" <<< "$(comments 20)" || fail "#20: the closing comment lacks the review result"
grep -q "a name could be clearer" <<< "$(comments 21)" || fail "#21: the suggestion is not in the closing comment"
for n in 22 23 24; do handed_over $n; done
grep -q "quoting is broken" <<< "$(comments 22)" && grep -q "minor thing" <<< "$(comments 22)" || fail "#22: not all findings posted"
grep -q "which behaviour is wanted" <<< "$(comments 23)" || fail "#23: the finding was not posted"
! grep -q "@octocat" <<< "$(comments 23)" && grep -q "octocat" <<< "$(comments 23)" || fail "#23: a finding would notify a GitHub user"
grep -qF '.agent/loop/gh-23-review-*.txt' "$LOOPOUT" || fail "#23: the log does not say where the full review is"
grep -q "backups race" <<< "$(comments 24)" || fail "#24: the finding was not posted"
for n in 25 26 27 28 29 30 31 32; do
  handed_over $n
  grep -q "no review completed" <<< "$(comments $n)" || fail "#$n: the comment does not say the review failed"
done
handed_over 33
c="$(comments 33)"
[[ ${#c} -lt 20000 ]] || fail "#33: the comment was not cut (${#c} characters)"
grep -qF 'keep `touch PWNED` and $(touch PWNED) as text' <<< "$c" || fail "#33: the blocking finding, listed second, is not in the cut comment"
grep -q "Cut to fit.*\.agent/loop/gh-33-review-.*\.txt" <<< "$c" || fail "#33: the comment does not say where the full review is"
grep -q "$long" .agent/loop/gh-33-review-*.txt || fail "#33: the full review is incomplete"
[[ -z "$(find . -name PWNED)" ]] || fail "a finding was run by the shell"
! grep -q '^Ticket: gh-34$' "$FAKE_ARGS_LOG.review" || fail "a branch that failed the gate was reviewed"
grep -q "git diff factory...HEAD" "$FAKE_ARGS_LOG.review" || fail "the reviewer was not told which diff to read"
[[ "$(grep -c '^Ticket: gh-2[01]$' "$FAKE_ARGS_LOG.review")" == 2 ]] || fail "expected one review session per ticket"

grep -qF '[gh-20] agent finished (ok), cost $0.02,' "$LOOPOUT" || fail "the review's cost is not counted with the ticket's"
# the reviewer can read, search, look at history and view the issue; not edit, commit, push or comment
flags="$(grep -- '--permission-mode' "$FAKE_ARGS_LOG.review" | head -1)"
[[ "$flags" == *"--permission-mode dontAsk --setting-sources user --strict-mcp-config --disable-slash-commands --tools Read,Grep,Glob,Bash --allowedTools Read Grep Glob Bash(git diff:*) Bash(git log:*) Bash(git show:*) Bash(gh issue view:*) --disallowedTools Bash(git push:*),Bash(*--output*)" ]] \
  || fail "the reviewer's tools are not read-only: $flags"
! grep -q 'gh issue comment' "$FAKE_ARGS_LOG.review" || fail "the reviewer was told how to comment"
! grep -q -- '--model' "$FAKE_ARGS_LOG" "$FAKE_ARGS_LOG.review" || fail "a model was passed though none was set"

mkstate 'iss(40, "Reviewed by a chosen model"),'
: > "$FAKE_ARGS_LOG"; : > "$FAKE_ARGS_LOG.review"
REVIEW_MODEL=review-model run_loop
grep -q -- '--model review-model ' "$FAKE_ARGS_LOG.review" || fail "REVIEW_MODEL was not passed to the reviewer"
! grep -q -- '--model' "$FAKE_ARGS_LOG" || fail "REVIEW_MODEL was passed to a builder"

mkstate 'iss(41, "Review switched off"),'
script gh-41.review.1 "{\"findings\":[$(finding critical clear_fix 'never asked')]}"
: > "$FAKE_ARGS_LOG.review"
REVIEW=0 run_loop
[[ "$(state "i['state']" 41)" == CLOSED && ! -s "$FAKE_ARGS_LOG.review" ]] || fail "REVIEW=0 still reviewed"
! grep -q 'Review:' <<< "$(comments 41)" || fail "REVIEW=0 claims a review in the closing comment"

mkstate 'iss(42, "OpenCode cannot review"),'
if AGENT=opencode "$KIT/bin/agent-loop.sh" > "$LOOPOUT" 2>&1; then fail "OpenCode was accepted with review on"; fi
grep -q 'REVIEW=0' "$LOOPOUT" || fail "the refusal does not say how to switch review off"
[[ "$(state "i['labels'] == ['ready-for-agent'] and not i['comments']" 42)" == True ]] || fail "work started before the refusal"
no_real_agents "$T" || fail "the test tried to start a real agent: $(cat "$T/real-agent-called")"

echo "loop-test-github: ok (4 closed, epic skipped, conflict resolved, retry from branch, failing ticket handed to a human)"
