# agent-factory-kit

A small, stack-agnostic kit for running AI coding agents (Claude Code, OpenCode) unattended on a local repository: one ticket per fresh agent process, a CI script as the only judge, hard stop conditions, active-time tracking per ticket, and layered protection against pushing to remotes.

It is deliberately small. The ideas come from multi-agent orchestrators like Gas Town and the Ralph Wiggum loop, cut down to what one developer can run over a weekend.

## What's in it

| Path                                             | What it does                                                                                                                                                                                                                                                                                                                                 |
| ------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `bin/agent-loop.sh`                              | Claims a ready ticket, runs a fresh agent in its own worktree, gates on `ci.sh`, has a second agent review it, merges locally, repeats until a stop condition.                                                                                                                                                                                                             |
| `bin/ci.sh.example`                              | Template for the single CI script both agents and the loop run. Copy to your repo as `ci.sh`.                                                                                                                                                                                                                                                |
| `bin/lockdown-remote.sh`                         | Removes push paths from a repo: disables push URLs on every remote, adds a `pre-push` hook that refuses everything.                                                                                                                                                                                                                          |
| `bin/backup-bundle.sh` / `bin/backup-bundle.ps1` | Writes a timestamped `git bundle` of all history to a folder (e.g. a synced cloud drive) and prunes old ones.                                                                                                                                                                                                                                |
| `bin/status.py`                                  | Local HTML view of one repo's tickets and progress. Nothing is uploaded.                                                                                                                                                                                                                                                                     |
| `dashboard/`                                     | The live Dashboard: from the kit directory, `py -m dashboard --config repos.json` serves one page on `127.0.0.1:8765` over every repo in a list (beads tickets, GitHub issues and PRs, local PRs). It updates in place, marks a failed source stale with its age, and reuses a running instance. Read-only. See `config/repos.example.json`. |
| `bin/time-rollup.py`                             | Turns hook event logs into active time per ticket and writes it back to the tracker.                                                                                                                                                                                                                                                         |
| `hooks/track.sh`                                 | Claude Code hook: appends one timestamped event per hook call.                                                                                                                                                                                                                                                                               |
| `opencode/plugins/time-tracker.js`               | OpenCode plugin: same event log for OpenCode sessions.                                                                                                                                                                                                                                                                                       |
| `config/claude-settings.example.json`            | Claude Code settings: hooks, deny `git push`, sandbox on.                                                                                                                                                                                                                                                                                    |
| `config/opencode.example.json`                   | OpenCode permissions: deny `git push`.                                                                                                                                                                                                                                                                                                       |
| `templates/AGENTS.md`                            | Rules file for agents. Symlink or copy to `CLAUDE.md` too.                                                                                                                                                                                                                                                                                   |
| `templates/PROMPT.md`                            | The per-ticket prompt the loop feeds each agent.                                                                                                                                                                                                                                                                                             |
| `templates/FIX_PROMPT.md`, `REVIEW_PROMPT.md`  | Prompts for fix and review sessions. The loop does not start fix sessions yet.                                                                                                                                                                                                                                                               |
| `tracker/`                                       | Ticket templates per type, a JSON Schema for frontmatter, Definition of Ready / Done.                                                                                                                                                                                                                                                        |
| `skills/ticket-workflow/`                        | Skill: how an agent claims, works, finishes and hands off a ticket.                                                                                                                                                                                                                                                                          |
| `skills/time-tracking/`                          | Skill: how agents keep the time log accurate.                                                                                                                                                                                                                                                                                                |

## Requirements

- git 2.20+, bash, python3 (3.9+)
- [beads](https://github.com/steveyegge/beads) (`bd`) as the tracker. The loop only uses `bd ready`, `bd update --claim`, `bd update --status`, `bd close` and `bd comments add`, so swapping trackers means editing four functions at the top of `agent-loop.sh`.
- Claude Code and/or OpenCode

## Quick start

```bash
# in your project repo
cp -r agent-factory-kit/templates/AGENTS.md ./AGENTS.md && ln -s AGENTS.md CLAUDE.md
cp agent-factory-kit/bin/ci.sh.example ./ci.sh && chmod +x ci.sh   # then fill it in
mkdir -p .claude && cp agent-factory-kit/config/claude-settings.example.json .claude/settings.json
mkdir -p .agent && cp agent-factory-kit/hooks/track.sh .agent/track.sh && chmod +x .agent/track.sh
cp -r agent-factory-kit/skills/* .claude/skills/   # or your agent's skills folder
printf '.agent/*\n!.agent/track.sh\n.worktrees/\n' >> .gitignore
git add -A && git commit -m "Add agent factory scaffolding"   # worktrees branch from committed main

agent-factory-kit/bin/lockdown-remote.sh .       # no pushes from this repo
./ci.sh                                          # must be green before any agent runs

bd init
# write 10-30 small tickets with acceptance criteria, mark them ready

# watch a supervised run first
MAX_TICKETS=2 agent-factory-kit/bin/agent-loop.sh
```

Then leave it running with limits:

```bash
MAX_TICKETS=10 MAX_HOURS=8 MAX_COST_USD=60 agent-factory-kit/bin/agent-loop.sh
```

## How the loop decides

1. Stop starting work if a limit is hit: ticket count, wall-clock hours, or cumulative cost. Stop when the frontier is empty and nothing is running.
2. Read the **frontier** from the tracker (see Trackers): ready, unblocked tickets carrying the ready label (`READY_LABEL`: `agent-ok` for beads, `ready-for-agent` for GitHub). Independence comes from the ticket graph, so a ticket only appears once its blockers are done. Claim up to `MAX_PARALLEL` (default 2).
3. Each ticket gets its own worktree on a branch named `agent/<id>`, and one fresh agent process. The prompt (`templates/PROMPT.md`) tells it to build test-first with the `tdd` skill and check its diff against the acceptance criteria.
4. The worker merges the latest integration branch into the ticket branch. If that conflicts, a second agent session resolves the conflicts. Then it runs `ci.sh` on the branch. If that passes, a fresh read-only agent reviews the branch (see Review).
5. A ticket with no blocking finding goes on. Only the loop merges into the integration branch (`MAIN_BRANCH`, default `main`), one ticket at a time, then runs `ci.sh` again on the merged result. The merge commit reads `Merge <id>: <ticket title>` with `Ticket:` and `CI:` trailers, and `agent/<id>` is kept, so the history reads like merged PRs. If the integration branch moved while a ticket waited to merge, the ticket is re-queued to re-sync. That is not counted as a failure.
6. A failure reopens the ticket with a note holding the gate output. A gate failure keeps the ticket branch, and the next attempt continues from it with the gate output in its prompt. An attempt that commits nothing starts fresh. Failing `MAX_FAILS` times (default 2) marks the ticket blocked.
7. Close the ticket, roll up time, remove the worktree.

For a long-running feature branch, create it (`git branch factory`) and run with `MAIN_BRANCH=factory`. Every ticket then merges there, and `main` stays untouched until you merge `factory` yourself.

Tickets that edit the same file will conflict when run in parallel. Structure the code so independent tickets touch different files (one file per command, for example), or run with `MAX_PARALLEL=1`.

Agents are given a fixed allow-list of tools on the command line (`ALLOWED_TOOLS`), because Claude Code ignores a project's `permissions.allow` until the folder is trusted. On Windows the sandbox is not active, so the allow-list and the `git push` deny rule are the protection, not a sandbox.

The agent's own claim that tests pass is never trusted.

## Review

The reviewer is a new session in the ticket's worker. It gets the ticket reference, the command for the diff against the integration branch and the repo's rules; it can read, search, view history and diffs, and view the ticket, nothing else. Each finding has a location, a severity (`critical`, `important`, `suggestion`), a kind (`clear_fix`, `judgment`), the problem, its impact and a correction. The loop decides from the findings alone; an approval the reviewer claims counts for nothing.

- No `critical` or `important` finding: the ticket merges, and its closing comment holds the result and any suggestions.
- Any blocking finding, or a review that crashed or returned anything unreadable: the ticket is handed to you at once, without a second attempt. It is not merged. It gets the blocked status (GitHub: `ready-for-human`), a comment with the findings and the branch name, and `agent/<id>` is kept.

A long comment is cut, blocking findings first, and says where the full review is (`.agent/loop/<id>-review-<time>.txt`). Review costs count in the ticket and run totals.

| Setting        | Default           | Effect                                  |
| -------------- | ----------------- | --------------------------------------- |
| `REVIEW`       | `1`               | `0` turns review off.                   |
| `REVIEW_MODEL` | the CLI's default | `--model` for review sessions only.     |

Review needs `AGENT=claude`: with `opencode` the loop refuses to start unless `REVIEW=0`.

## Prompts and results

A repo overrides a prompt with a file of its own; otherwise the kit's template is used.

| Role   | Override (env var, default file)         | Kit template                 |
| ------ | ---------------------------------------- | ---------------------------- |
| build  | `PROMPT_FILE`, `PROMPT.md`               | `templates/PROMPT.md`        |
| fix    | `FIX_PROMPT_FILE`, `FIX_PROMPT.md`       | `templates/FIX_PROMPT.md`    |
| review | `REVIEW_PROMPT_FILE`, `REVIEW_PROMPT.md` | `templates/REVIEW_PROMPT.md` |

The fix prompt is not used by the loop yet.

A Claude build session also returns a structured result (`outcome`: `done` or `needs_info`, a `summary`, optional `questions`). The loop does not act on it yet: whatever comes back, or nothing, the branch is judged by its commits and `ci.sh`.

## Trackers

Each repository has exactly one tracker, chosen per repository: **beads is for the stock project only; every other repo uses GitHub Issues** (see `docs/adr/0001-github-issues-by-default.md`). The loop reads either through `TRACKER=beads|github` (default `beads`).

GitHub Issues backend (`TRACKER=github`, repo from `TRACKER_REPO` or the `origin` remote; needs `gh` signed in):

- **Frontier**: open issues labelled `ready-for-agent` (`READY_LABEL`), not labelled `in-progress`, whose `## Blocked by` lines (`- Blocked by #4`, the format the `to-issues` skill writes) are all closed. An issue that others name under `## Parent` is an epic (a PRD, say) and is never built.
- **Claim** adds `in-progress`. A failed attempt removes it. Failing `MAX_FAILS` times removes `ready-for-agent` and adds `ready-for-human`, with the gate output as a comment. A merged ticket is closed with a comment naming the merge commit; agent notes are comments.
- Loop ids are `gh-<number>` (branch `agent/gh-12`, commit `Merge gh-12: <title>`). Agents may only run `gh issue view` and `gh issue comment`; the loop alone changes labels and state.
- Preflight creates the two labels, then refuses to start if `gh` fails or a ready issue names a blocker that does not exist, is itself, or has no `#number`. Run the same check by hand: `py tracker/gh_tracker.py check --repo owner/name`.
- Time rollup writes into beads only, so it is skipped here.

Moving a repo from beads to GitHub Issues: `py tracker/beads_to_github.py --repo-path <repo> --github owner/name --branch <integration branch>` prints the plan and changes nothing; add `--apply` to create the issues (dependency order, done tickets closed with their merge commit, notes carried over, an id map written to `tracker/github-issue-map.json`). Re-running skips what exists, so an interrupted run resumes. Review the plan first: on a public repo the issues are public.

## Active time

Every hook call appends one JSON line to `.agent/time/<session>.jsonl`. `time-rollup.py` sorts events per session and sums the gaps between them:

- a gap up to `IDLE_SECONDS` (default 300) counts in full;
- a longer gap counts as idle and adds nothing;
- a gap that ends a tool call counts in full, because nothing fires while a long command runs;
- time after a `stop` / `idle` event (the agent is waiting on a person) never counts.

The ticket being worked on comes from `.agent/current-ticket`, which the loop writes and the ticket-workflow skill tells interactive agents to write.

## No-push guardrails, in layers

1. `lockdown-remote.sh`: push URL set to an invalid value on every remote, plus a `pre-push` hook that exits non-zero.
2. Agent permissions deny `git push` (Claude Code `permissions.deny`, OpenCode `permission.bash`).
3. Keep forge credentials out of the environment the loop runs in.
4. Sandbox the agent's shell (Claude Code `sandbox.enabled`), or run everything in a container or VM.

Pushing is a human step, done through whatever review process your team uses.

## Backups without a remote

```bash
bin/backup-bundle.sh /path/to/repo "/path/to/synced/folder/repo-backups" 14
```

Writes `repo-YYYYmmdd-HHMMSS.bundle` and keeps the newest 14. Restore with `git clone repo-....bundle restored-repo`. Schedule it with cron, launchd or Windows Task Scheduler (`backup-bundle.ps1`). The tracker's own data is included if it lives in the repo; for beads, also run `bd export` into the repo before the bundle, which the script does when `bd` is present.

## Things to check against your installed versions

CLI flags move quickly. Before the first unattended run, confirm against `--help`:

- `claude -p` flags used in `agent-loop.sh`. Checked against Claude Code 2.1.329 on 2026-11-20: `--output-format json` (cost is in `total_cost_usd`), `--permission-mode acceptEdits` and `--disallowedTools` work. `--max-turns` is accepted but not listed in `--help`, so recheck it after upgrades.
- `claude -p --output-format json --json-schema '<schema>'` puts the validated object in the top-level field `structured_output` (`result` also holds it as a JSON string). Producing it uses an extra turn, which counts toward the session's turns. Checked against Claude Code 2.1.358 on 2026-12-25.
- The reviewer is kept read-only by `--permission-mode dontAsk --setting-sources user --strict-mcp-config --disable-slash-commands --tools "Read,Grep,Glob,Bash"`, an `--allowedTools` list of reads, `git diff|log|show` and the ticket view command, and `--disallowedTools "Bash(git push:*),Bash(*--output*)"`. The `--output` deny matters: without it `git diff --output=file` writes a file. So does `--setting-sources user`: allow rules in settings widen `dontAsk`, and a ticket branch could change the repo's own. Allow rules in your user settings still apply to the reviewer. Tested against Claude Code 2.1.358 on 2026-12-25; recheck after upgrades.
- `bd update --help` for the metadata flag used by `time-rollup.py --write-bd`. Without it, time goes to a ticket comment instead.
- Claude Code hook input fields (`session_id`, `hook_event_name`, `tool_name`).
- OpenCode plugin event names in `time-tracker.js`.

## License

MIT. See `LICENSE`.
