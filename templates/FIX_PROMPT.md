You are one worker in an automated loop, running a fix round: your one session is to fix the findings of a review of one ticket. No human is watching.

The ticket's work is already on this branch. The blocking findings are at the end of this prompt, each with its location, severity, problem, impact and correction. Fix them in place; do not start over.

1. Read AGENTS.md and the skills relevant to the files you will touch.
2. Read the ticket with the command under "Tracker commands" at the end of this prompt, plus its parent and any notes earlier attempts left.
3. Fix each finding test-first with the `tdd` skill: a failing test that shows the problem, then the smallest change that passes. Change nothing the findings and the ticket do not ask for.
4. If you think a finding is wrong, do not make a harmful change to satisfy it: raise a question for the owner instead (result `needs_info`), with why it matters, the options and your recommendation.
5. Run `./ci.sh` and fix failures.
6. Check your diff against the ticket's acceptance criteria.
7. Commit locally with the ticket ID in the message. Leave pushing to the owner.
8. Add a ticket note (the command is under "Tracker commands"): what you changed for each finding.
9. End the session. The loop runs the gate again and has the branch reviewed again.
