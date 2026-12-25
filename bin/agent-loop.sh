#!/usr/bin/env bash
# agent-loop.sh: run fresh agents over the ready tickets, gated by ci.sh, until a limit is hit.
#
# Run from the root of the project repo.
#
# How it works
#   * The frontier (ready, unblocked, agent-ok tickets) is read from the tracker. Up to MAX_PARALLEL
#     tickets run at once, each in its own worktree on its own branch agent/<id>.
#   * Independence comes from the ticket graph: a ticket is only ready when its blockers are done.
#   * Each worker: agent builds the ticket -> merges the latest integration branch into its branch
#     (an agent resolves any conflicts) -> runs the gate -> a fresh read-only agent reviews the branch.
#     Only this process merges into the integration branch, one ticket at a time, and runs the gate
#     again on the result. A blocking finding, or no usable review, hands the ticket to the owner.
#   * A gate failure with commits keeps the ticket branch; the next attempt continues from it with the
#     gate output in its prompt. An attempt that commits nothing starts fresh.
#
# Environment (all optional):
#   MAX_TICKETS=5        stop after this many ticket attempts started
#   MAX_PARALLEL=2       tickets worked at once
#   MAX_HOURS=4          stop starting work after this much wall-clock time
#   MAX_COST_USD=30      stop starting work when cumulative reported cost reaches this
#                        (tickets already running finish, so the total can overshoot)
#   PER_RUN_TURNS=80     --max-turns for each agent session
#   MAX_FAILS=2          failures on one ticket before it is marked blocked
#   AGENT=claude         claude | opencode
#   MAIN_BRANCH=main     the long-running integration branch (e.g. MAIN_BRANCH=factory)
#   CI_CMD=./ci.sh       the gate
#   PROMPT_FILE=PROMPT.md  build prompt (falls back to the kit's templates/PROMPT.md)
#   REVIEW_PROMPT_FILE=REVIEW_PROMPT.md
#                        the same for review sessions
#   FIX_PROMPT_FILE=FIX_PROMPT.md
#                        the same for fix sessions, which the loop does not start yet
#   REVIEW=1             an independent read-only review must pass before a ticket merges; 0 turns it
#                        off. Needs AGENT=claude
#   REVIEW_MODEL         model for review sessions (unset: the CLI's default)
#   WORKTREE_DIR=.worktrees
#   ALLOWED_TOOLS="..."  tools the agent may use without prompting (see the default below)
#   TRACKER=beads        beads | github. Where tickets live. github reads issues of TRACKER_REPO.
#   TRACKER_REPO         owner/name for TRACKER=github (default: from the origin remote)
#   READY_LABEL          only tickets with this label are picked up. Default agent-ok (beads) or
#                        ready-for-agent (github)
#   ALLOW_REMOTE=1       run in a repo with a live push remote (agents still cannot push)
#   CLAUDE_BIN=claude    the agent command (override for testing)
#   KIT_DIR              path to agent-factory-kit (auto-detected)
set -euo pipefail

# Find a working Python. The Windows Store "python3" stub exists but fails, so test each candidate.
PYCMD=()
for c in python3 python "py -3"; do
  # shellcheck disable=SC2086
  if $c -c 'import sys' >/dev/null 2>&1; then read -r -a PYCMD <<<"$c"; break; fi
done
[[ ${#PYCMD[@]} -gt 0 ]] || { echo "No working Python found (tried python3, python, py -3)." >&2; exit 1; }
py() { "${PYCMD[@]}" "$@"; }

MAX_TICKETS="${MAX_TICKETS:-5}"
MAX_PARALLEL="${MAX_PARALLEL:-2}"
MAX_HOURS="${MAX_HOURS:-4}"
MAX_COST_USD="${MAX_COST_USD:-30}"
PER_RUN_TURNS="${PER_RUN_TURNS:-80}"
MAX_FAILS="${MAX_FAILS:-2}"
AGENT="${AGENT:-claude}"
REVIEW="${REVIEW:-1}"
MAIN_BRANCH="${MAIN_BRANCH:-main}"
CLAUDE_BIN="${CLAUDE_BIN:-claude}"
# Passed on the command line because Claude Code ignores a project's permissions.allow until the
# folder is trusted. Deliberately no "Bash(bash:*)": that would let the agent run anything.
TRACKER="${TRACKER:-beads}"
case "$TRACKER" in
  beads)  TRACKER_TOOLS="Bash(bd:*)" ;;
  # Read and comment only: the loop alone labels, closes and reopens issues.
  github) TRACKER_TOOLS="Bash(gh issue view:*) Bash(gh issue comment:*)" ;;
  *) echo "Unknown TRACKER=$TRACKER (use beads or github)." >&2; exit 1 ;;
esac
ALLOWED_TOOLS="${ALLOWED_TOOLS:-Skill Bash(./ci.sh:*) Bash(git add:*) Bash(git commit:*) Bash(git merge:*) Bash(git status:*) Bash(git diff:*) Bash(git log:*) $TRACKER_TOOLS Bash(ls:*) Bash(cat:*) Bash(mkdir:*)}"
CI_CMD="${CI_CMD:-./ci.sh}"
WORKTREE_DIR="${WORKTREE_DIR:-.worktrees}"
KIT_DIR="${KIT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# A role's prompt is the named file, else the kit's template for that role.
prompt_file() { if [[ -f "$1" ]]; then printf '%s' "$1"; else printf '%s' "$KIT_DIR/templates/$2"; fi; }
PROMPT_FILE="$(prompt_file "${PROMPT_FILE:-PROMPT.md}" PROMPT.md)"
FIX_PROMPT_FILE="$(prompt_file "${FIX_PROMPT_FILE:-FIX_PROMPT.md}" FIX_PROMPT.md)"
REVIEW_PROMPT_FILE="$(prompt_file "${REVIEW_PROMPT_FILE:-REVIEW_PROMPT.md}" REVIEW_PROMPT.md)"

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"
git rev-parse --verify -q "$MAIN_BRANCH" >/dev/null || { echo "Branch $MAIN_BRANCH does not exist. Create it first (git branch $MAIN_BRANCH)." >&2; exit 1; }
LOG_DIR=".agent/loop"
STATE_DIR="$LOG_DIR/state"
mkdir -p "$LOG_DIR" "$STATE_DIR" ".agent/time" "$WORKTREE_DIR"
rm -f "$STATE_DIR"/*.result "$STATE_DIR"/*.cost "$STATE_DIR"/*.review 2>/dev/null || true
# Worktrees do not contain the git-ignored .beads store, so point bd at the main repo's.
[[ "$TRACKER" == beads && -d "$REPO_ROOT/.beads" ]] && export BEADS_DIR="$REPO_ROOT/.beads"
RUN_LOG="$LOG_DIR/run-$(date +%Y%m%d-%H%M%S).log"

log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$RUN_LOG"; }

# ---- tracker adapter. Both backends offer: ready (ids, one per line), claim, note, status
# (open|blocked), close (optional comment), title, help (the commands a builder uses), read (the
# command that shows a ticket) and view_tool (the permission for that command alone). ----------------
if [[ "$TRACKER" == beads ]]; then
tracker_ready()   { bd ready --label "${READY_LABEL:-agent-ok}" --json 2>/dev/null | py -c 'import json,sys
d=json.load(sys.stdin)
items=d if isinstance(d,list) else d.get("issues",d.get("items",[]))
print("\n".join(i["id"] for i in items))' | tr -d '\r' || true; }
tracker_claim()   { bd update "$1" --claim >/dev/null; }
tracker_note()    { bd comments add "$1" "$2" >/dev/null 2>&1 || true; }
tracker_status()  { bd update "$1" --status "$2" >/dev/null; }
tracker_close()   { [[ -z "${2:-}" ]] || tracker_note "$1" "$2"; bd close "$1" >/dev/null; }
tracker_title()   { bd show "$1" --json 2>/dev/null | py -c 'import json,sys
d=json.load(sys.stdin); d=d[0] if isinstance(d,list) else d
print(d.get("title",""))' | tr -d '\r' || true; }
tracker_read()    { echo "bd show $1"; }
tracker_view_tool() { echo "Bash(bd show:*)"; }
tracker_help()    { echo "Read the ticket with \`bd show $1\`. Add your note with \`bd comments add $1 \"<text>\"\`."; }
else
# GitHub Issues. Loop ids are gh-<number>. All logic lives in tracker/gh_tracker.py.
if [[ -z "${TRACKER_REPO:-}" ]]; then
  TRACKER_REPO="$(git remote get-url origin 2>/dev/null | sed -E 's#^.*github\.com[:/]##; s#\.git$##' | tr -d '\r' || true)"
fi
[[ "$TRACKER_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "TRACKER=github needs TRACKER_REPO=owner/name (could not read it from the origin remote)." >&2; exit 1; }
ght()             { py "$KIT_DIR/tracker/gh_tracker.py" "$@" --repo "$TRACKER_REPO" --ready-label "${READY_LABEL:-ready-for-agent}"; }
tracker_ready()   { ght ready | tr -d '\r' | sed 's/^/gh-/'; }
tracker_claim()   { ght claim "$1" >/dev/null; }
tracker_note()    { ght note "$1" "--body=$2" >/dev/null 2>&1 || true; }
tracker_status()  { ght status "$1" "$2" >/dev/null; }
tracker_close()   { ght close "$1" ${2:+"--comment=$2"} >/dev/null; }
tracker_title()   { ght title "$1" 2>/dev/null | tr -d '\r' || true; }
tracker_read()    { echo "gh issue view ${1#gh-} --comments"; }
tracker_view_tool() { echo "Bash(gh issue view:*)"; }
tracker_help()    { echo "Read the ticket with \`gh issue view ${1#gh-} --comments\`. Add your note with \`gh issue comment ${1#gh-} --body \"<text>\"\`. Do not edit labels or close the issue; the loop does that."; }
fi
# ---------------------------------------------------------------------------

# Review needs the Claude CLI's tool limits. Said first, so nothing is spent or claimed.
if [[ "$AGENT" == opencode && "$REVIEW" != 0 ]]; then
  log "Preflight: review works with AGENT=claude only. Run with REVIEW=0 to use OpenCode without review."
  exit 1
fi
# Refuse to run if this repo can push anywhere.
if [[ "${ALLOW_REMOTE:-0}" != 1 && -n "$(git remote -v | grep '(push)' | grep -v 'DISABLED')" ]]; then
  log "Refusing to run: a remote has a live push URL. Run $KIT_DIR/bin/lockdown-remote.sh first, or set ALLOW_REMOTE=1 for a repo you intend to push."
  exit 1
fi
[[ -x "${CI_CMD%% *}" ]] || { log "CI command not found or not executable: $CI_CMD"; exit 1; }
git diff --quiet && git diff --cached --quiet || { log "Working tree is dirty. Commit or stash first."; exit 1; }
git checkout -q "$MAIN_BRANCH"

# Preflight: prove the setup works before any agent spends money. PREFLIGHT=0 skips the gate run.
export GATE_STRICT=1   # a gate that skips a step it cannot run must fail, not pass quietly
if [[ "$TRACKER" == beads ]]; then
  bd list --limit 1 >/dev/null 2>&1 || { log "Preflight: bd cannot read the tracker here (BEADS_DIR=${BEADS_DIR:-unset}). Run bd init or fix the store."; exit 1; }
else
  ght setup >"$LOG_DIR/preflight-tracker.log" 2>&1 || { log "Preflight: cannot set up GitHub labels on $TRACKER_REPO (is gh installed and signed in?):"; tee -a "$RUN_LOG" < "$LOG_DIR/preflight-tracker.log"; exit 1; }
  ght ready >"$LOG_DIR/preflight-tracker.log" 2>&1 || { log "Preflight: cannot read the issues of $TRACKER_REPO:"; tee -a "$RUN_LOG" < "$LOG_DIR/preflight-tracker.log"; exit 1; }
  if ! ght check >"$LOG_DIR/preflight-tracker.log" 2>&1; then
    log "Preflight: ready issues of $TRACKER_REPO have bad Blocked by lines. Fix them first:"; tee -a "$RUN_LOG" < "$LOG_DIR/preflight-tracker.log"; exit 1
  fi
fi
if [[ "${PREFLIGHT:-1}" != 0 ]]; then
  log "Preflight: running the gate on $MAIN_BRANCH"
  if ! $CI_CMD > "$LOG_DIR/preflight.log" 2>&1; then
    log "Preflight: the gate is red on $MAIN_BRANCH. Fix it before running agents. Last lines:"; tail -n 15 "$LOG_DIR/preflight.log" | tee -a "$RUN_LOG"; exit 1
  fi
fi
if [[ "$AGENT" == claude ]]; then
  trusted="$(py -c 'import json,os,sys
try:
    p=json.load(open(os.path.expanduser("~/.claude.json"))).get("projects",{})
    r=sys.argv[1].replace(chr(92),"/")
    print(1 if any(k.replace(chr(92),"/")==r and v.get("hasTrustDialogAccepted") for k,v in p.items()) else 0)
except Exception: print(0)' "$REPO_ROOT" | tr -d '\r')"
  [[ "$trusted" == 1 ]] || log "Preflight: $REPO_ROOT is not trusted by Claude Code, so project settings (allow rules, hooks, time tracking) are ignored; ALLOWED_TOOLS still applies. Run claude there once and accept the trust prompt."
fi

declare -A PIDS=() FAILS=() REQUEUES=()

# Whether the next attempt on a ticket continues from its branch, and why the branch was kept (gate,
# question or review), is recorded in a file, so it survives a restart of the loop.
keep_get() { [[ -f "$STATE_DIR/$1.keep" ]]; }
keep_why() { local why; why="$(cat "$STATE_DIR/$1.keep")"; printf '%s' "${why:-gate}"; }   # older loops left it empty
keep_set() { if [[ -n "$2" ]]; then printf '%s\n' "$2" > "$STATE_DIR/$1.keep"; else rm -f "$STATE_DIR/$1.keep"; fi; }  # $2 reason, "" to drop

# What a builder session may return, as in the spec. Nothing reads it yet: whatever comes back, even
# nothing, the branch is judged by its commits and the gate. `result` then holds this JSON, so `summary`
# keeps the agent's own words in the failure log.
BUILD_SCHEMA='{"type":"object","required":["outcome","summary"],"properties":{"outcome":{"enum":["done","needs_info"]},"summary":{"type":"string","description":"One or two sentences: what you did, or why you stopped."},"questions":{"type":"array","minItems":1,"items":{"type":"object","required":["question","why","options","recommendation"],"properties":{"question":{"type":"string"},"why":{"type":"string","description":"Why it matters"},"options":{"type":"array","items":{"type":"string"}},"recommendation":{"type":"string"}}}}}}'

REVIEW_SCHEMA='{"type":"object","required":["findings"],"properties":{"findings":{"type":"array","items":{"type":"object","required":["location","severity","kind","problem","impact","correction"],"properties":{"location":{"type":"string"},"severity":{"enum":["critical","important","suggestion"]},"kind":{"enum":["clear_fix","judgment"]},"problem":{"type":"string"},"impact":{"type":"string"},"correction":{"type":"string"}}}}}}'

build_prompt() {  # $1 ticket, $2 work|resolve, $3 worktree
  local id="$1" kind="$2" wt="$3" out
  case "$kind" in
    work)
      out="$(cat "$PROMPT_FILE")"$'\n\n'"Ticket: $id"$'\n'"Tracker commands: $(tracker_help "$id")"
      if keep_get "$id" && [[ "$(keep_why "$id")" == gate ]]; then
        out+=$'\n\n'"This is a continuation. Your previous attempt is already committed on this branch and failed the gate. Fix it; do not start over. The gate output (last 60 lines):"$'\n'"$(tail -n 60 "$STATE_DIR/$id.gate.log" 2>/dev/null || true)"
      fi ;;
    resolve)
      out="Ticket: $id. Merging the latest $MAIN_BRANCH into this branch left conflicts. Resolve every conflict keeping the intent of both sides, run $CI_CMD until it passes, then commit the merge. Do not push. Conflicted files:"$'\n'"$(git -C "$wt" diff --name-only --diff-filter=U)" ;;
  esac
  printf '%s' "$out"
}

# The reviewer may read, search, look at history and diffs, and view the ticket. Nothing else: --tools
# limits what exists, dontAsk refuses whatever is not allowed, and `git diff --output=f` would write f.
# The repo's own settings are ignored: allow rules there widen dontAsk, and the branch could change them.
run_review() {  # $1 ticket, $2 worktree; leaves the CLI's output in REVIEW_OUT and its exit code in REVIEW_RC
  local id="$1" wt="$2" prompt model=()
  REVIEW_OUT="$LOG_DIR/$id-review-$(date +%H%M%S).json"; REVIEW_RC=0
  [[ -z "${REVIEW_MODEL:-}" ]] || model=(--model "$REVIEW_MODEL")
  prompt="$(cat "$REVIEW_PROMPT_FILE")"$'\n\n'"Ticket: $id"$'\n'"Tracker commands: Read the ticket with \`$(tracker_read "$id")\`."$'\n'"Diff command: \`git diff $MAIN_BRANCH...HEAD\`"
  ( cd "$wt" && "$CLAUDE_BIN" -p "$prompt" \
      --output-format json \
      --max-turns "$PER_RUN_TURNS" \
      --json-schema "$REVIEW_SCHEMA" \
      ${model[@]+"${model[@]}"} \
      --permission-mode dontAsk \
      --setting-sources user \
      --strict-mcp-config \
      --disable-slash-commands \
      --tools "Read,Grep,Glob,Bash" \
      --allowedTools "Read Grep Glob Bash(git diff:*) Bash(git log:*) Bash(git show:*) $(tracker_view_tool)" \
      --disallowedTools "Bash(git push:*),Bash(*--output*)" < /dev/null ) > "$REVIEW_OUT" 2>>"$RUN_LOG" || REVIEW_RC=$?
  add_cost "$id" "$REVIEW_OUT"
}

add_cost() {  # $1 ticket, $2 a session's JSON output
  py -c 'import json,sys
try: print(json.load(open(sys.argv[1])).get("total_cost_usd",0) or 0)
except Exception: print(0)' "$2" >> "$STATE_DIR/$1.cost"
}

# Decides a review from its findings alone. Fails closed: whatever is not a well-formed result is
# invalid, and the CLI is not trusted to have enforced the schema. Writes every finding to $3 and, for
# the ticket comment, a copy short enough for a command-line argument to $4 (Windows allows about 32k).
# Prints clean, blocked or invalid.
review_verdict() {  # $1 CLI output, $2 CLI exit code, $3 full report, $4 comment
  py - "$@" <<'PY' | tr -d '\r'
import json
import sys

LIMIT = 12000
out, rc, full, comment = sys.argv[1:5]


def text_of(value):
    if not isinstance(value, str) or not value.strip():
        raise ValueError("a finding lacks a field")
    # a NUL cannot be passed as an argument, and a lone surrogate cannot be written
    return value.replace(chr(0), "").encode("utf-8", "replace").decode("utf-8")


def read_findings():
    if rc != "0":
        raise ValueError("the reviewer exited with code " + rc)
    with open(out, encoding="utf-8") as f:
        d = json.load(f)
    if d.get("is_error") or d.get("subtype", "success") != "success":
        raise ValueError("the reviewer session ended in an error")
    findings = d["structured_output"]["findings"]
    if not isinstance(findings, list):
        raise ValueError("findings is not a list")
    found = []
    for x in findings:
        f = {k: text_of(x.get(k)) for k in ("location", "severity", "kind", "problem", "impact", "correction")}
        if f["severity"] not in ("critical", "important", "suggestion"):
            raise ValueError("unknown severity")
        if f["kind"] not in ("clear_fix", "judgment"):
            raise ValueError("unknown kind")
        found.append(f)
    return found


try:
    findings = read_findings()
except Exception as e:  # any surprise at all means no review
    verdict = "invalid"
    text = "Review: no usable result (%s: %s). Reviewer output: %s" % (type(e).__name__, str(e)[:200], out)
else:
    blocking = [f for f in findings if f["severity"] != "suggestion"]
    verdict = "blocked" if blocking else "clean"
    text = "Review: %s blocking findings, %d suggestions." % (len(blocking) or "no", len(findings) - len(blocking))
    for f in blocking + [f for f in findings if f["severity"] == "suggestion"]:
        text += "\n\n- [%(severity)s/%(kind)s] %(location)s\n  Problem: %(problem)s\n  Impact: %(impact)s\n  Correction: %(correction)s" % f

short = text.replace("@", "@" + chr(0x200B))  # an invisible space, so the comment notifies nobody
if len(short) > LIMIT:
    short = short[:LIMIT] + "\n\n[Cut to fit. The full review, with every finding, is in " + full + "]"
for path, body in ((full, text), (comment, short)):
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(body + "\n")
print(verdict)
PY
}

run_agent() {  # $1 ticket, $2 worktree, $3 work|resolve; appends the run cost (USD) to the ticket's cost file
  local id="$1" wt="$2" kind="$3" out="$LOG_DIR/$1-$3-$(date +%H%M%S).json" prompt schema=()
  [[ "$kind" != work ]] || schema=(--json-schema "$BUILD_SCHEMA")
  prompt="$(build_prompt "$id" "$kind" "$wt")"
  mkdir -p "$wt/.agent" && echo "$id" > "$wt/.agent/current-ticket"
  case "$AGENT" in
    claude)
      ( cd "$wt" && "$CLAUDE_BIN" -p "$prompt" \
          --output-format json \
          --max-turns "$PER_RUN_TURNS" \
          ${schema[@]+"${schema[@]}"} \
          --permission-mode acceptEdits \
          --allowedTools "$ALLOWED_TOOLS" \
          --disallowedTools "Bash(git push:*)" < /dev/null ) > "$out" 2>>"$RUN_LOG" || true
      add_cost "$id" "$out"
      ;;
    opencode)
      ( cd "$wt" && opencode run "$prompt" < /dev/null ) > "$out" 2>>"$RUN_LOG" || true
      echo 0 >> "$STATE_DIR/$id.cost"   # OpenCode cost is not parsed; rely on MAX_TICKETS / MAX_HOURS
      ;;
    *) log "Unknown AGENT=$AGENT"; exit 1 ;;
  esac
}

# Runs in a background subshell. Leaves its verdict in $STATE_DIR/<id>.result:
# ok | noop | unresolved | cifail | review | noreview | error
worker() {
  local id="$1" wt="$WORKTREE_DIR/$1" branch="agent/$1" res="$STATE_DIR/$1.result"
  set +e
  rm -f "$res" "$STATE_DIR/$id.review"   # an earlier attempt's verdict must never be reused
  : > "$STATE_DIR/$id.cost"
  git worktree remove --force "$wt" 2>/dev/null
  if keep_get "$id" && git rev-parse --verify -q "$branch" >/dev/null; then
    git worktree add -q "$wt" "$branch" >>"$RUN_LOG" 2>&1 || { echo error > "$res"; return; }
  else
    git branch -D "$branch" 2>/dev/null
    git worktree add -q -b "$branch" "$wt" "$MAIN_BRANCH" >>"$RUN_LOG" 2>&1 || { echo error > "$res"; return; }
  fi

  run_agent "$id" "$wt" work

  # Commit anything the agent left uncommitted.
  ( cd "$wt" && git add -A && { git diff --cached --quiet || git commit -qm "$id: agent work (auto-commit)"; } ) >>"$RUN_LOG" 2>&1
  if [[ "$(git -C "$wt" rev-list --count "$MAIN_BRANCH..HEAD")" == 0 ]]; then echo noop > "$res"; return; fi

  # Bring the latest integration branch in; an agent resolves conflicts.
  if ! git -C "$wt" merge -q --no-edit "$MAIN_BRANCH" >>"$RUN_LOG" 2>&1; then
    run_agent "$id" "$wt" resolve
    if [[ -n "$(git -C "$wt" diff --name-only --diff-filter=U)" || -f "$(git -C "$wt" rev-parse --git-path MERGE_HEAD)" ]]; then
      git -C "$wt" merge --abort 2>/dev/null
      echo unresolved > "$res"; return
    fi
  fi

  if ! ( cd "$wt" && $CI_CMD ) > "$STATE_DIR/$id.gate.log" 2>&1; then echo cifail > "$res"; return; fi
  if [[ "$REVIEW" == 0 ]]; then echo ok > "$res"; return; fi

  run_review "$id" "$wt"
  case "$(review_verdict "$REVIEW_OUT" "$REVIEW_RC" "${REVIEW_OUT%.json}.txt" "$STATE_DIR/$id.review" 2>>"$RUN_LOG")" in
    clean)   echo ok > "$res" ;;
    blocked) echo review > "$res" ;;
    *)       echo noreview > "$res" ;;
  esac
}

fail() {  # $1 ticket, $2 message, $3 why the branch is kept for the next attempt ("" to start fresh)
  local id="$1" msg="$2" keep="${3:-}"
  FAILS[$id]=$(( ${FAILS[$id]:-0} + 1 )); keep_set "$id" "$keep"
  tracker_note "$id" "agent-loop: $msg (failure ${FAILS[$id]}/$MAX_FAILS). Log: $RUN_LOG"$'\n'"$(tail -n 30 "$STATE_DIR/$id.gate.log" 2>/dev/null || true)"
  if (( FAILS[$id] >= MAX_FAILS )); then tracker_status "$id" blocked; log "[$id] blocked: $msg"
  else tracker_status "$id" open; log "[$id] reopened: $msg"; fi
}

handover() {  # $1 ticket, $2 why. To the owner at once: no second attempt, the branch kept for them
  local id="$1" report=""
  [[ ! -f "$STATE_DIR/$id.review" ]] || report="$(cat "$STATE_DIR/$id.review")"
  keep_set "$id" review
  tracker_note "$id" "agent-loop: $2. Not merged. Branch kept: agent/$id. Log: $RUN_LOG"$'\n\n'"$report"
  tracker_status "$id" blocked; log "[$id] handed to the owner: $2. Full review: $LOG_DIR/$id-review-*.txt"
}

integrate() {  # merge a ticket that passed the gate on its branch into the integration branch
  local id="$1" branch="agent/$1" pre title
  pre="$(git rev-parse HEAD)"; title="$(tracker_title "$id")"
  if ! git merge -q --no-ff "$branch" -m "Merge $id: ${title:-ticket}" -m "Ticket: $id"$'\n'"CI: ci.sh passed on branch and after merge" >>"$RUN_LOG" 2>&1; then
    git merge --abort 2>/dev/null || true
    REQUEUES[$id]=$(( ${REQUEUES[$id]:-0} + 1 )); keep_set "$id" gate   # a re-queue gets the same continuation as a failed gate
    if (( REQUEUES[$id] > 3 )); then fail "$id" "could not merge into $MAIN_BRANCH after 3 re-syncs" gate; return; fi
    attempted=$((attempted-1)); tracker_status "$id" open
    log "[$id] $MAIN_BRANCH moved while it was merging; re-queued to re-sync (not a failure)"
  elif ! $CI_CMD > "$STATE_DIR/$id.gate.log" 2>&1; then
    git reset -q --hard "$pre"
    fail "$id" "ci.sh failed after merge" gate
  else
    local review=""
    [[ ! -f "$STATE_DIR/$id.review" ]] || review=$'\n\n'"$(cat "$STATE_DIR/$id.review")"
    tracker_close "$id" "Merged into $MAIN_BRANCH ($(git rev-parse --short HEAD)): ${title:-ticket}$review"; keep_set "$id" ""; done_count=$((done_count+1))
    log "[$id] merged and closed"
  fi
}

finish() {  # a worker has exited: read its verdict and act on it
  local id="$1" res cost
  res="$(cat "$STATE_DIR/$id.result" 2>/dev/null || echo error)"
  cost="$(py -c 'import sys
t=0.0
for l in open(sys.argv[1]):
    try: t+=float(l)
    except ValueError: pass
print(round(t,4))' "$STATE_DIR/$id.cost" 2>/dev/null || echo 0)"
  cost_total="$(py -c "print(round($cost_total + ${cost:-0}, 4))")"
  log "[$id] agent finished ($res), cost \$${cost:-0}, total \$$cost_total"
  if [[ "$res" != ok && "$res" != review ]]; then  # say why: the agent's own words and any denied tools
    py -c 'import glob,json,os,sys
fs=sorted(glob.glob(os.path.join(sys.argv[1], sys.argv[2]+"-*.json")), key=os.path.getmtime)
if fs:
    try:
        d=json.load(open(fs[-1]))
        den=[x.get("tool_name","?")+": "+str(x.get("tool_input",{}).get("command",""))[:80] for x in d.get("permission_denials",[])]
        print("  agent said: "+str(d.get("result",""))[:300].replace("\n"," "))
        if den: print("  denied tools: "+"; ".join(den[:3]))
    except Exception: pass' "$LOG_DIR" "$id" 2>/dev/null | tr -d '\r' | tee -a "$RUN_LOG" || true
  fi
  case "$res" in
    ok)         integrate "$id" ;;
    review)     handover "$id" "review found blocking findings" ;;
    noreview)   handover "$id" "the gate passed but no review completed" ;;
    noop)       fail "$id" "agent made no commits (see $LOG_DIR/)" ;;
    unresolved) fail "$id" "merge conflicts with $MAIN_BRANCH were not resolved" gate ;;
    cifail)     fail "$id" "ci.sh failed on branch" gate ;;
    *)          fail "$id" "worker error: $res" ;;
  esac
  if [[ "$TRACKER" == beads ]]; then  # time is written back into beads only
    py "$KIT_DIR/bin/time-rollup.py" --time-dir "$WORKTREE_DIR/$id/.agent/time" --ticket "$id" --write-bd >>"$RUN_LOG" 2>&1 || true
  fi
  git worktree remove --force "$WORKTREE_DIR/$id" 2>/dev/null || true
}

cleanup() { local p; for p in "${PIDS[@]:-}"; do [[ -n "$p" ]] && kill "$p" 2>/dev/null || true; done; }
trap cleanup INT TERM

start=$(date +%s); attempted=0; done_count=0; cost_total=0; stop=""
log "Loop start: integration branch $MAIN_BRANCH, up to $MAX_PARALLEL at once, limits $MAX_TICKETS tickets / ${MAX_HOURS}h / \$$MAX_COST_USD"

while :; do
  if [[ -z "$stop" ]]; then
    elapsed_h=$(py -c "print(($(date +%s)-$start)/3600)")
    if py -c "import sys; sys.exit(0 if $elapsed_h >= $MAX_HOURS else 1)"; then stop="time limit (${MAX_HOURS}h)"
    elif py -c "import sys; sys.exit(0 if $cost_total >= $MAX_COST_USD else 1)"; then stop="cost limit (\$$MAX_COST_USD)"
    fi
  fi

  # Start workers for the frontier, up to the parallel cap and the ticket limit.
  if [[ -z "$stop" ]]; then
    while (( ${#PIDS[@]} < MAX_PARALLEL && attempted < MAX_TICKETS )); do
      id=""
      while IFS= read -r cand; do
        [[ -n "$cand" && -z "${PIDS[$cand]:-}" ]] && { id="$cand"; break; }
      done < <(tracker_ready)
      [[ -z "$id" ]] && break
      attempted=$((attempted+1))
      tracker_claim "$id"
      log "[$id] claimed (attempt $(( ${FAILS[$id]:-0} + 1 )), $(( ${#PIDS[@]} + 1 )) running)"
      worker "$id" &
      PIDS[$id]=$!
    done
    if (( ${#PIDS[@]} == 0 )); then
      if (( attempted >= MAX_TICKETS )); then stop="ticket limit ($MAX_TICKETS)"; else stop="no ready tickets"; fi
    fi
  fi

  (( ${#PIDS[@]} == 0 )) && break
  wait -n 2>/dev/null || true
  for id in "${!PIDS[@]}"; do
    if ! kill -0 "${PIDS[$id]}" 2>/dev/null; then
      unset "PIDS[$id]"
      finish "$id"
    fi
  done
done

log "Stop: ${stop:-done}."
log "Summary: $done_count closed, $attempted attempts started, \$$cost_total spent. Log: $RUN_LOG"
