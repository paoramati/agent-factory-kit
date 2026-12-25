#!/usr/bin/env bash
# Stand-in for `claude -p` used by loop-test.sh. Reads the ticket id from the prompt and acts by role.
# FAKE_ROLES is a file holding four ticket ids: A B C E.
#   A and B both rewrite shared.txt (a guaranteed conflict); C builds on both; E fails the gate once.
# FAKE_SCRIPT (optional) is a directory of scripted structured results, one file per session, named
#   <ticket>.<role>.<n>: role is build|resolve|fix|review, n counts that ticket's sessions in that role
#   from 1. The file is returned verbatim as structured_output. <ticket>.<role>.<n>.raw, if present, is
#   instead the whole of what the CLI prints. A reviewer never touches the branch, and an unscripted
#   review finds nothing. <ticket>.<role>.<n>.exit, if present, is the exit code.
prompt="$2"
id=$(printf '%s' "$prompt" | grep -o 'Ticket: [a-z0-9-]*' | head -1 | cut -d' ' -f2)
read -r ia ib ic ie iff < "$FAKE_ROLES"   # optional 5th id: a ticket that never passes the gate
case "${prompt%%$'\n'*}" in   # first line only: gate output further down may contain any words
  *"left conflicts"*)       role=resolve ;;
  *"independent reviewer"*) role=review ;;
  *"fix round"*)            role=fix ;;
  *)                        role=build ;;
esac
# lets a test inspect the flags and prompt; review sessions are logged apart, in <log>.review
if [[ -n "${FAKE_ARGS_LOG:-}" ]]; then
  log="$FAKE_ARGS_LOG"; [[ "$role" != review ]] || log+=".review"
  printf '%s\n' "$*" >> "$log"
fi
{
  if [[ "$role" == review ]]; then :
  elif [[ "$role" == resolve ]]; then
    printf 'line from A\nline from B\n' > shared.txt
    git add -A && git commit -qm "$id: resolve merge"
  else
    echo "work for $id" > "file-$id.txt"
    [[ "$id" == "$ia" ]] && echo "line from A" > shared.txt
    [[ "$id" == "$ib" ]] && echo "line from B" > shared.txt
    if [[ "$id" == "$ie" ]]; then
      if [[ "$prompt" == *"This is a continuation"* ]]; then rm -f BAD; else touch BAD; fi
    fi
    [[ -n "$iff" && "$id" == "$iff" ]] && touch BAD
    git add -A && git commit -qm "$id: work"
  fi
} >/dev/null 2>&1
scripted=""
if [[ -n "${FAKE_SCRIPT:-}" ]]; then
  count="$FAKE_SCRIPT/$id.$role.count"
  n=$(( $(cat "$count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$count"
  scripted="$FAKE_SCRIPT/$id.$role.$n"
fi
if [[ -f "$scripted.raw" ]]; then
  cat "$scripted.raw"
elif [[ -f "$scripted" ]]; then   # like the real CLI, `result` repeats the structured output as a string
  out="$(tr -d '\r\n' < "$scripted")"
  text="$(printf '%s' "$out" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  printf '{"total_cost_usd":0.01,"result":"%s","structured_output":%s}\n' "$text" "$out"
elif [[ "$role" == review ]]; then
  echo '{"total_cost_usd":0.01,"result":"{}","structured_output":{"findings":[]}}'
else
  echo '{"total_cost_usd":0.01,"result":"fake agent done"}'
fi
[[ ! -f "$scripted.exit" ]] || exit "$(cat "$scripted.exit")"
