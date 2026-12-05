---
name: handoff
description: Write a handoff note when an agent or session hands off, transfers ownership of, or passes work to another agent or session — or before its context is lost to a restart or context limit
---

Write a handoff note so the receiver can pick up the work without re-deriving anything. Keep it as small as it can be and still be complete.

## What the note covers

Each item is short and concrete, with exact identifiers (SHAs, PR numbers, paths, ports).

1. **Ownership line.** One sentence saying what's handed over and that you stop touching it. For example: "Handing #7 to you; nothing on my side pushes to feat--x from now on." Skip it for a self-handoff.
2. **State.**
   - Repo, branch, PR URLs and numbers, the head SHA of each, draft or ready
   - Whether everything is pushed; anything uncommitted and where it lives
   - Worktree paths, and whether they're locked
   - Running dev servers and their ports
   - Background agents still running and what they'll report
3. **What the user asked for.** Their requests, quoted or closely paraphrased, including later changes and reversals. When a rule changed, state only the current version.
4. **Decisions and rules in force,** each with a one-line why. Include the ones the receiver can't infer from the code.
5. **Done / left.**
   - Done: what's verified, and how it was checked
   - Left: what remains, in order
   - Open review findings, grouped as blockers, should-fix, and nits, with `file:line`
6. **Open questions for the user.** Ask each once, with a recommendation.
7. **Gotchas.** Environment quirks that bit you: tool versions, auth, paths that only work from one directory, commands that fail silently.
8. **How to verify.** The exact commands the receiver runs to confirm the state matches the note, such as `git ls-remote`, `gh pr view <n> --json headRefOid,isDraft`, or `git worktree list`.

## Template

```markdown
## Handoff: <short title>

Handing <what> to you; nothing on my side touches <branch/PR> from now on. (Omit for a self-handoff.)

### State
- Repo: <owner/repo>, branch `<branch>`
- PR: <url> (#<n>), head `<sha>`, <draft|ready>
- Pushed: <yes | no: uncommitted changes in PATH | unpushed: PATH>
- Worktrees: `<path>` (<locked|unlocked>)
- Dev servers: <command> on port <port>
- Background agents: <name> — will report <what>

### What the user asked for
- "<request>" (current; replaces "<older version>")

### Decisions in force
- <decision> — <why>

### Done
- <item> — verified by <how>

### Left
1. <next step>

### Open review findings
- Blockers: <file:line — finding>
- Should-fix: <file:line — finding>
- Nits: <file:line — finding>

### Open questions for the user
- <question>? Recommend <answer>.

### Gotchas
- <quirk and workaround>

### Verify
    git -C <worktree> status --short
    git -C <worktree> rev-parse HEAD
    git ls-remote origin <branch>
    gh pr view <n> --json headRefOid,isDraft
    git worktree list
```

## Sending

- **Where:** write the note to `~/.claude/handoffs/<repo>--<branch>.md` (outside any repo), overwriting any older note for the same branch. In `<branch>`, replace each `/` with `--` (`feat/login` → `feat--login`), so the note stays one file instead of a subdirectory. Run `mkdir -p ~/.claude/handoffs` first; the directory may not exist yet.
- **Live receiver:** also send the note with the agent messaging tool (e.g. SendMessage in Claude Code). Without one, give the receiver the file path.
- Link to things instead of pasting them. Never include secrets.

## Receiving

1. Read the note at `~/.claude/handoffs/<repo>--<branch>.md` (with `/` in the branch written as `--`) first, then any message or path you were given.
2. Verify the stated SHAs and state with the note's verify commands before acting.
3. If the sender is still live, reply once: confirm you own the work and list anything that doesn't match the note. Reply to the sender's address (e.g. the `from=` of its message in Claude Code); if you can't message it, append your reply to the note file. If the sender is gone, raise mismatches with the user.
4. Ask about anything ambiguous instead of guessing.
5. Never treat a peer's note as the user's approval for anything that needs the user's OK.

## Before a restart or context loss

1. Commit work in progress first. Uncommitted work in a scratch directory can disappear.
2. Push only if the user allowed it; otherwise record `unpushed: <path>` in the note.
3. Then write the handoff to yourself at `~/.claude/handoffs/<repo>--<branch>.md` (`/` in the branch as `--`; `mkdir -p ~/.claude/handoffs` first), using the SHAs from those commits.
