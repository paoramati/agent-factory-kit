#!/usr/bin/env bash
# stubs.sh: sourced by the loop tests, so that no test can start a real, paid agent.

# Puts a claude and an opencode first on PATH that only record the call and fail. $1 = the test's temp folder.
stub_agents() {
  local name
  mkdir -p "$1/stub"
  for name in claude opencode; do
    printf '#!/usr/bin/env bash\necho "%s" >> "%s/real-agent-called"\nexit 97\n' "$name" "$1" > "$1/stub/$name"
    chmod +x "$1/stub/$name"
  done
  export PATH="$1/stub:$PATH"
}

# True if nothing tried to start a real agent. $1 = the test's temp folder.
no_real_agents() { [[ ! -e "$1/real-agent-called" ]]; }
