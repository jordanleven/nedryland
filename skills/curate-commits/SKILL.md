---
name: curate-commits
description: Curate the commit history of the current branch — either as a reviewer-friendly narrative or collapsed into clean atomic commits ready for main
disable-model-invocation: true
---

Start by asking the user which mode to use, unless your brief already names one:

> **How would you like to curate the commits?**
> 1. **Regular curation** — reorganize into a reviewer-friendly narrative (best for PR review)
> 2. **Curate for main** — collapse into clean, atomic commits ready to land on main

Wait for the user's answer, then follow the instructions for that mode below.

**When the PR has the `jordan-reviewed` label,** the user may already have OK'd its diff. First check that the OK covers the current head: take the SHA from the newest `- Jordan: OK on <sha> (Orca item <n>)` line in the PR body's `## Status` section, and run `~/.claude/skills/curate-commits/same-diff.sh --pr <number> origin/<base> <that sha> HEAD` (fetch the SHA first if you don't have it; `--pr` looks up commits the base has dropped, which matters for a stacked PR). Only if it exits 0 does the OK cover this diff: then, in Mode 2, curate and push straight away, without waiting for approval of the plan or the commit messages (see [With jordan-reviewed](#with-jordan-reviewed)). If there's no such line, or it exits non-zero, the label is stale: ask, as if it weren't there. Without the label, every approval below still applies.

Both modes use scripts bundled with this skill in `~/.claude/skills/curate-commits/`. Run them from the repo being curated. If HEAD is detached, pass the branch being curated as `--branch <name>` to `lease.sh`, `push.sh` and `mark-curated.sh` (see [Pushing safely](#pushing-safely)).

---

## Mode 1: Regular curation

Reorganize commits on the current branch so the history reads like a story for a reviewer — not a chronological record of how the work was done, but a logical narrative that guides the reviewer through the thought process and evolution of the change.

### Philosophy

A reviewer cannot fully understand a large PR by jumping straight to the end and viewing all file changes at once. They need to be onboarded through the commits in an order that progressively builds context. The commit history should make the thought process behind the PR immediately clear.

The order commits were *made* is rarely the order they should be *reviewed*. Like an essay — readers don't see it in the order it was written. Reorder, reshape, and rename commits so the history serves the reader.

### Steps

#### 1. Survey the current branch

```
~/.claude/skills/curate-commits/survey.sh [<base>]
```

Pass the PR's base when you know it (e.g. `origin/main`, or `origin/<baseRefName>` for a stacked PR). Without it, the script uses `origin/HEAD`, then `origin/main` (or trunk, mainline, default, master), before any local branch, since a stale local `main` would list main's own commits as the branch's. It prints the base it used on the first line — use exactly that for `<main-branch>` in the commands below (e.g. `git rebase -i <main-branch>`).

Review all commits on the branch relative to main. Identify:
- Commits that cover multiple ideas and should be split
- Commits that cover the same idea and should be squashed or fixed up
- Commits that are out of logical order
- WIP, temp, or debug commits that are candidates for dropping
- Commits with poor messages that should be reworded
- Unrelated housekeeping (dep updates, chore, docs) that should be grouped and repositioned

#### 2. Present the curation plan

**Do not begin the interactive rebase yet.** Present a plan to the user first and wait for explicit approval before proceeding.

The plan must list every commit currently on the branch and the proposed action for each one, in the proposed final order. Present it as a table:

| # | SHA | Action | Current message | New message | Notes |
|---|-----|--------|-----------------|-------------|-------|
| 1 | `abc1234` | pick | chore: Update dependencies | — | Moving to front; foundation for the rest |
| 2 | `def5678` | reword | feat: Add data service | feat: Add UserDataService for fetching profile data | Subject was too vague |
| 3 | `ghi9012` + `jkl3456` | fixup | feat: Wire data service into profile page | — | Folding in "forgot to stage this" commit |
| 4 | `mno7890` | edit (split) | feat: Add profile page and fix unrelated bug | feat: Add profile page / fix: ... | Two ideas in one commit |

- Use `—` in the "New message" column when the message is unchanged.
- For drops, add a row with action `drop` and explain in the Notes column.
- End with: **Proceed with this plan?**

**Never drop a commit without listing it explicitly in the plan and explaining why.** Always wait for the user to approve before executing any drops.

#### 3. Execute after approval

Once the user approves the plan, record the lease for the push in step 7, then rebase:

```
~/.claude/skills/curate-commits/lease.sh
git rebase -i <main-branch>
```

`lease.sh` prints one line on stdout: the remote branch's SHA, or `none` if the remote has no such branch yet. Note it for step 7. If `lease.sh` fails, stop and tell the user why. See [Pushing safely](#pushing-safely) for what it checks.

Apply the approved operations. When resolving merge conflicts during rebase, ask: *"How would I have made this change had the preceding commits already been in place?"*

#### 4. Design the narrative order

Plan the commit sequence that best onboards a reviewer. A good ordering usually follows this pattern:

1. **Foundation first** — chores, dependency updates, infrastructure changes, or scaffolding that the rest of the work builds on
2. **Core logic** — the primary feature or fix in a logical build-up, where each commit makes sense given the previous one
3. **Integration** — wiring things together, consuming the new code
4. **Polish** — tests, documentation, style, cleanup

Ask: *"If a reviewer read these commits one by one, would each commit make sense given what came before it?"* If not, reorder.

Ask: *"If a reviewer checked out any individual commit, would the code make sense?"* If not, a commit may need to be split or reordered.

#### 5. Available operations

| Operation | When to use |
|-----------|-------------|
| **reorder** (pick) | Related commits are not grouped together; commits that depend on each other are out of order |
| **squash (s)** | Two commits express the same idea; preserve both commit messages |
| **fixup (f)** | A commit is a trivial addendum to the previous one (forgot a file, minor fix); discard the extra message. Also use fixup when a later commit only tunes or adjusts something introduced by an earlier commit (e.g. changing a delay value, expanding a pool size, tweaking a parameter) — these belong in the original commit even if they aren't adjacent |

**When combining commits with fixup or squash:** always place the earlier commit first. Reordering so that a later commit precedes the one it's being folded into causes merge conflicts, because git applies patches in sequence — if a later commit touching file A comes before the earlier commit that also touched file A, the patch won't apply cleanly.

Example: commits 1 (file A), 2 (file B), 3 (file A) — to fold 3 into 1, order them `1, 3, 2` (fixup), not `3, 1, 2`.

**`package-lock.json` is especially conflict-prone.** Lock files are large and auto-generated, so any reordering that moves a dep-related commit across other commits that also touch `package-lock.json` will almost always produce a conflict that cannot be cleanly resolved. If a fixup candidate sits chronologically between other commits that also modified the lock file, leave it in its natural position as a standalone pick rather than trying to move it into a dep group elsewhere in the sequence.
| **edit (e)** | A single commit encompasses too many ideas and needs to be split |
| **reword (r)** | The message is vague, has a typo, or lacks context |
| **drop (d)** | WIP commits, debug/temp commits, or accidental commits — **requires explicit user approval** |

#### 6. Write commit messages that explain *why*

Use the Conventional Commits format:

```
<type>: <subject> (50 chars or less)

<body — explain why, not what. Git already shows what changed.>

<footer — ticket references, breaking change notices>
```

- **Types:** `feat`, `fix`, `refactor`, `chore`, `docs`, `style`, `test`
- **No scopes** — never use `type(scope):` format (e.g. `chore(deps):` is wrong; use `chore:`)
- **Subject:** imperative mood, sentence case, no trailing period, **50 characters or less** (count them)
- **Body lines:** 72 characters or less
- **Body:** the *why* and the *context* — what would be valuable to know when reading this commit 6 months from now? What problem does this solve? What was the reasoning behind this approach?
- **`fix:` vs `chore:`** — use `fix:` only for bugs in application behavior. Use `chore:` for anything in the build, tooling, or transpilation pipeline — even if it resolves a warning or error. Suppressing a Sass deprecation warning is `chore:`, not `fix:`.

#### 7. Push the rewritten history

**Do not push unless the user explicitly asks you to.** When asked, push with the line `lease.sh` printed in step 3 (a SHA, or `none`):

```
~/.claude/skills/curate-commits/push.sh <recorded-lease>
```

Do not push any other way. See [Pushing safely](#pushing-safely).

This mode only pushes. It never comments on the PR or labels it: the `curated` mark is for history that is ready for main, which only Mode 2 produces.

#### 8. Summarize the result

After curating, output a summary of the final commit list (one line per commit) and a brief explanation of what was changed and why the resulting order best serves a reviewer.

---

## Mode 2: Curate for main

Collapse the commit history of the current branch into a small set of clean, stable, atomic commits that represent complete ideas — not the step-by-step record of how the work was done.

### Philosophy

A PR review values narrative: many commits that build context incrementally. Main's history values clarity: a compact record where each commit represents one complete, self-contained idea that can be understood, bisected, or reverted in isolation.

The bar here is higher than for PR curation. If multiple commits all belong to the same feature, fix, or theme, they become one commit. Dependency updates across multiple packages become one commit. Housekeeping and chore work gets consolidated. When in doubt, squash.

**The only reason to keep two commits separate is if they represent genuinely distinct, independently revertable ideas.**

### Steps

#### 1. Survey the branch

```
~/.claude/skills/curate-commits/survey.sh [<base>]
```

Pass the PR's base when you know it (e.g. `origin/main`, or `origin/<baseRefName>` for a stacked PR). Without it, the script uses `origin/HEAD`, then `origin/main` (or trunk, mainline, default, master), before any local branch, since a stale local `main` would list main's own commits as the branch's. It prints the base it used on the first line — use exactly that for `<main-branch>` in the commands below (e.g. `git rebase -i <main-branch>`).

Group every commit by idea. Common groupings:
- All commits for a single feature or fix → one commit
- All dependency updates → one commit, always titled exactly `chore: Update dependencies`
- All chore/housekeeping (config, docs, style) → one commit, unless unrelated

#### 2. Present the consolidation plan

**Do not begin the rebase yet.** Present a plan to the user first and wait for explicit approval.

The plan must list every commit currently on the branch, grouped by the proposed final commit, in the proposed final order:

| # | SHAs | Action | Current messages | New message | Notes |
|---|------|--------|------------------|-------------|-------|
| 1 | `abc1234` | pick | chore: Update deps | — | Keeping as-is; one dep update |
| 2 | `def5678` + `ghi9012` + `jkl3456` | squash | feat: Add login page / feat: Add form validation / fix: Fix form submit | feat: Add login page with form validation | Three commits, one idea |
| 3 | `mno7890` | pick | fix: Fix unrelated bug | — | Distinct and independently revertable |

- List **every** current SHA — none may be silently omitted.
- Use `—` in the "New message" column when the message is unchanged.
- For drops, add a row with action `drop` and explain why.
- End with: **Proceed with this plan?**

**Never drop a commit without listing it explicitly in the plan and explaining why.** Always wait for the user to approve, unless the PR has `jordan-reviewed`: then report the plan and go on.

#### 3. Execute after approval

Once the user approves (or straight away, with `jordan-reviewed`), note the head you started from (`git rev-parse HEAD`), record the lease for the push in step 5, then rebase:

```
~/.claude/skills/curate-commits/lease.sh
git rebase -i <main-branch>
```

`lease.sh` prints one line on stdout: the remote branch's SHA, or `none` if the remote has no such branch yet. Note it for step 5. If `lease.sh` fails, stop and tell the user why. See [Pushing safely](#pushing-safely) for what it checks.

Apply the approved operations. When resolving merge conflicts during rebase, ask: *"How would I have made this change had the preceding commits already been in place?"*

**When combining commits with squash or fixup:** always place the earlier commit first. If a later commit touching file A needs to come before an earlier commit also touching file A, the patch won't apply cleanly.

Example: commits 1 (file A), 2 (file B), 3 (file A) — to fold 3 into 1, order them `1, 3, 2` (fixup), not `3, 1, 2`.

**`package-lock.json` is especially conflict-prone.** Lock files are large and auto-generated, so any reordering that moves a dep-related commit across other commits that also touch `package-lock.json` will almost always produce a conflict that cannot be cleanly resolved. If a fixup candidate (e.g. "restore a dependency that was accidentally pruned") sits chronologically between other commits that also modified the lock file, it is safer to leave it in its natural position as a standalone pick rather than trying to move it into a dep group earlier in the sequence.

#### 4. Write commit messages that explain *why*

Use the Conventional Commits format:

```
<type>: <subject> (50 chars or less)

<body — explain why, not what. Git already shows what changed.>

<footer — ticket references, breaking change notices>
```

- **Types:** `feat`, `fix`, `refactor`, `chore`, `docs`, `style`, `test`
- **No scopes** — never use `type(scope):` format (e.g. `chore(deps):` is wrong; use `chore:`)
- **Subject:** imperative mood, sentence case, no trailing period
- **Body:** the *why* and the *context* — what would be valuable to know when reading this commit 6 months from now?

When squashing multiple commits into one, write a unified message that captures the full scope of the idea — do not just concatenate the original messages.

**Dependency updates always use a fixed subject.** If two or more commits are dependency updates (e.g. individual Dependabot bumps), squash them all into a single commit with the subject `chore: Update dependencies` — no package names, no version numbers in the subject. The individual packages updated are already visible in the diff.

#### 5. Push the rewritten history

**Push when the user asks you to, or when the PR has `jordan-reviewed` and the diff is unchanged.** Otherwise do not push. With `jordan-reviewed`, first check the curated history makes the same change as the head you started from, against the base `survey.sh` printed:

```
~/.claude/skills/curate-commits/same-diff.sh --pr <number> <main-branch> <starting-head> HEAD
```

If the PR's base merged, retarget the PR first, so `--pr` can see the old base.

Exit 0 means the same diff: push. Anything else means the curation changed the diff (a conflict resolved differently, a dropped commit): don't push; report it, because the user's OK no longer covers it.

Push and mark the PR with the line `lease.sh` printed in step 3 (a SHA, or `none`):

```
~/.claude/skills/curate-commits/mark-curated.sh <recorded-lease>
```

Do not push any other way in this mode, and do not split the push from the marking. See [Pushing safely](#pushing-safely) and [Mark the PR as curated](#mark-the-pr-as-curated).

#### 6. Summarize the result

After curating, output a summary of the final commit list (one line per commit) and a brief explanation of what was consolidated and why the resulting history is the right shape for main.

---

### With jordan-reviewed

The tech lead adds `jordan-reviewed` only after the user OK'd the PR's diff. That OK is for the change, not the commits, so in Mode 2:

- check the label first: `same-diff.sh --pr <number>` must say the `Jordan: OK` line's SHA has the same diff as the head you start from; otherwise ask as usual;
- then skip the questions: don't ask for the mode (it's Mode 2), the plan, or the commit messages;
- still list every commit and what happened to it in your summary (step 6), and still never drop a commit silently;
- push only if `same-diff.sh --pr <number>` says the diff is unchanged (step 5);
- the same goes for a later rebase of a curated PR that fell behind: rebase onto the fresh base, check `same-diff.sh --pr <number>`, then push with `mark-curated.sh`.

Mode 1 is unchanged: it still waits for the user.

## Pushing safely

Both modes push through `push.sh`, which `mark-curated.sh` also calls. `lease.sh`, `push.sh` and `mark-curated.sh` all source `destination.sh`, so they agree on where the push goes.

- **The destination is the branch's push destination, not its upstream.** It is `@{push}`, which follows `branch.<name>.pushRemote`, `remote.pushDefault` and `push.default`. A branch made with `git checkout -b feat origin/main` has `origin/main` as its upstream, and pushing there would rewrite main. If `@{push}` does not resolve, the destination is a branch of the same name on `branch.<name>.pushRemote`, `remote.pushDefault` or `origin`, unless `push.default` is `nothing`: then the scripts refuse and ask for `--branch`. Whether the destination exists is asked of the remote with `git ls-remote`, never read from the local tracking ref, which can be stale or, in a single-branch clone, missing.
- **The destination must have the branch's own name.** If `@{push}` names another branch (with `push.default=upstream`, a branch made from `origin/release` pushes to `release`), the scripts refuse unless `--branch` names that branch explicitly.
- **`--branch <name>` names the destination explicitly.** It is required when HEAD is detached, and must come first: `lease.sh --branch <name>`, `push.sh --branch <name> [<lease>]`, `mark-curated.sh --branch <name> [<lease> | --mark-only]`. The destination is then `<remote>/<name>`, where the remote is `branch.<name>.pushRemote`, `remote.pushDefault` or `origin`, and the push is `HEAD:refs/heads/<name>`. Pass the same `--branch` to every script in one curation. Without it, a detached HEAD stops the script with a message that mentions `--branch`.
- **The default branch is never a destination.** The scripts refuse, and push nothing, if the destination is the branch GitHub reports as default (`gh repo view HOST/OWNER/REPO`) or the branch the remote's `HEAD` points at. If neither is known, they refuse `main`, `master`, `trunk`, `mainline` and `default`.
- **Neither is the PR's base.** If the destination repo has an open PR from the branch being curated whose base is the destination, the scripts refuse. If `gh` cannot answer, this check is skipped and the others still apply.
- **`lease.sh` runs before the rebase** and prints one line on stdout. If the remote has the destination branch, it fetches it into the tracking ref (creating the ref if needed) and prints its SHA, but only if that SHA is in the branch's history or in the branch's reflog (the `HEAD` reflog when detached). The reflog case covers curating again after an earlier curation that was never pushed, the same check `--force-if-includes` makes. It fails if the fetch fails or the remote has commits the branch never had; the user must bring them in before curating. If the remote has no such branch yet, it prints `none` (and a note on stderr): pass `none`, or nothing, and the push creates it.
- **With a destination,** `push.sh` pushes there explicitly, with `--force-with-lease=refs/heads/<branch>:<recorded SHA>`. The push is rejected if anyone has pushed since `lease.sh` ran, and the lease never covers a commit the rebase dropped. Passing `none` when the branch now exists stops the push: run `lease.sh` again.
- **Without one,** `push.sh` runs `git push <remote> HEAD:refs/heads/<branch>`, adding `-u` only if HEAD is on a branch with no upstream, so a triangular setup keeps tracking its base. It does not force, so git rejects it if someone created that branch first.
- **The SHA must be a full object name,** 40 hex characters, or 64 in a SHA-256 repo.
- **Never use `--force` alone, or a bare `--force-with-lease`.** A background fetch can move what a bare lease compares against, so it can overwrite a collaborator's work.
- **The commands do not use `--force-if-includes`.** The pinned lease already gives the protection it adds, and git before 2.30 rejects it as an unknown option and pushes nothing.
- **Errors are explicit.** A detached HEAD without `--branch`, a remote with no URL or a missing SHA stops the script with a message, never silently.

## Mark the PR as curated

Only Mode 2 does this. `mark-curated.sh` runs these steps in order:

1. **Checks for `jq` and `gh` auth.** If either is missing, the script stops before pushing.
2. **Pushes** through `push.sh`. If the push fails, nothing else runs.
3. **Finds the open PR whose head is exactly where it pushed:** the destination branch name, from a head repo owned by the push remote's owner. That matches fork PRs pushed through a triangular setup, and skips someone else's fork PR with the same branch name. Merged or closed PRs are never marked. If there is no match, it prints `No open PR for <owner>:<branch>; pushed but not marked.` and exits 0. Tell the user.
4. **Posts the marker comment** with the new head SHA. It reads every page of comments. If the PR already has marker comments from this account, it edits the newest one and deletes the rest, so exactly one remains.
5. **Adds the `curated` label** last. It creates the label only when `repos/{owner}/{repo}/labels/curated` returns 404, so a repo's own color and description are kept.

The order matters because of a race. In repos with a drop-label Action, such as jordanleven.com's Drop Curated Label or the shared Reviews Complete check, every push triggers the Action, which waits up to 60 seconds for a marker comment naming the new head before it removes the `curated` label. The push and the comment share one script so the comment lands inside that window, and the comment goes before the label, so the Action finds a matching marker and the label survives.

If any GitHub call fails after the push (auth, network, rate limits), the script prints an error and exits non-zero. Tell the user the push succeeded but the PR is not marked. Once the problem is fixed, mark the PR without pushing again:

```
~/.claude/skills/curate-commits/mark-curated.sh --mark-only
```

`--mark-only` checks gh auth, then marks the current head, but only if HEAD is exactly the tip of the remote branch, as `git ls-remote` reports it. Otherwise it stops without marking anything. If the push used `--branch <name>`, pass it here too.

### Rules

- **Use the user's own `gh` auth.** Never set `GH_TOKEN` or `GITHUB_TOKEN` or use any other token. The Actions (Drop Curated Label, and the shared Reviews Complete check) only trust marker comments from the `jordanleven` account.
- **Keep the marker out of history.** Never put it in the PR body or in commit messages, where squash merges would carry it into main.
- **Do not change the marker's wording.** Other tools match the first line `<!-- curate-commits -->` and the second line `Curated for main at <full SHA>.` exactly.

### When the mark goes stale

The mark names one SHA, so any later push makes it stale. In repos with a drop-label Action, such as jordanleven.com, that Action removes the `curated` label on the next push. Reviews Complete keeps the label across a plain rebase of the same commits onto a newer base, and drops it for anything else. Repos without either keep the label until someone curates again, so there a stale label can stay on the PR. After pushing review fixes, curate for main again: the new push refreshes the comment with the new SHA and puts the label back.
