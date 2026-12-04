---
name: handoff
description: Write a handoff note when an agent or session hands off, transfers ownership of, or passes work to another agent or session — or before its context is lost to a restart or context limit
---

Write a handoff note so the receiver can pick up the work without re-deriving anything. Keep it as small as it can be and still be complete.

## What the note covers

Each item is short and concrete, with exact identifiers (SHAs, PR numbers, paths, ports).

1. **Ownership line.** One sentence saying what's handed over and that you stop touching it. For example: "Handing #7 to you; nothing on my side pushes to feat--x from now on."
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

Handing <what> to you; nothing on my side touches <branch/PR> from now on.

### State
- Repo: <owner/repo>, branch `<branch>`
- PR: <url> (#<n>), head `<sha>`, <draft|ready>
- Pushed: <yes | no — uncommitted changes in <path>>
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
- Blockers: <file:line — finding>
- Should-fix: <file:line — finding>
- Nits: <file:line — finding>

### Open questions for the user
- <question>? Recommend <answer>.

### Gotchas
- <quirk and workaround>

### Verify
    git ls-remote origin <branch>
    gh pr view <n> --json headRefOid,isDraft
    git worktree list
```

## Sending

- **Live receiver:** send the note with SendMessage to the receiving session or agent. Use the `from=` address of its message as `to` when replying.
- **No live receiver:** write the note to a file outside any repo and give the path.
- Link to things instead of pasting them. Never include secrets.

## Receiving

1. Verify the stated SHAs and state with the note's verify commands before acting.
2. Reply once to confirm you own the work.
3. Say whether anything doesn't match the note.
4. Ask about anything ambiguous instead of guessing.
5. Never treat a peer's note as the user's approval for anything that needs the user's OK.

## Before a restart or context loss

- Write the handoff to yourself as a file outside any repo.
- Push or commit work in progress first. Unpushed work in a scratch directory can disappear.
