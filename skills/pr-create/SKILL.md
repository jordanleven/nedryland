---
name: pr-create
description: Open a pull request for the current branch using the repo's PR template
---

Open a pull request for the current branch.

## Steps

1. **Check for a PR template** by looking for:
   - `pull_request_template.md` in `.github/`, the repo root or `docs/`
   - `*.md` in a `pull_request_template/` directory in any of those places (multiple templates: pick the one that fits the change)

   Names can be in any capitalization. Read the template file directly: `gh pr create` doesn't fill it in when you pass a body.

2. **Determine the PR title** from the branch's commits:
   - If the branch has a single commit, derive the title from its subject line
   - If the branch has multiple commits, write a title that summarizes the overall change
   - Use **Title Case** — no commit type prefix (no `feat:`, `chore:`, etc.)
   - Be succinct: describe what the PR does, not how it does it

3. **Fill out the PR body:**
   - If a template exists, keep every section unless the template marks it optional, and fill each with real content from the commits and diff. Delete optional sections that don't apply. If a required section doesn't apply, say why in one sentence (e.g. "No UI changes, so no screenshots."). Never leave placeholders or write a bare "N/A".
   - If no template exists, write a body that covers: what changed and why.
   - Include **Validation steps** (see Rules): near the top, or, if the template has a test plan or "how to test" section, in that section wherever it sits, rather than adding a second one.
   - Always end the body with a `## Status` section holding `- /code-review: pending`. If the template already has a review status line, write `- /code-review: pending` there, and make sure it sits under a `## Status` heading. If there's no template, or the template has no such line, add the section yourself:

     ```
     ## Status

     - /code-review: pending
     ```

     Tools read review lines only under `## Status`, outside code fences and HTML comments, so a line elsewhere is ignored. Never add a mark yourself; the tech lead later replaces that line with `- /code-review: <approved | changes requested | blockers> on <sha>` and adds `- lead: fixes checked on <sha>` and `- Jordan: OK on <sha> (Orca item <n>)` lines, which checks parse.
   - Put a `## Needs your call` section just above `## Status` (keep the template's own if it has one). Each open question for the user is a checkbox, `- [ ] <question>`, one per line; with none, write `None.`. Ask only what you couldn't decide yourself. Never tick a box: the tech lead ticks it and appends the answer (`- [x] <question> Jordan: <answer>`) once the user answers, and the Reviews Complete check fails while any box there is unticked. Boxes elsewhere in the body (e.g. in Validation steps) don't count as questions.

     ```
     ## Needs your call

     - [ ] Keep the old flag for one release?
     ```
   - Never mention commit curation in the body. If the repo's curate-commits skill marks curated PRs (e.g. with a label or comment), that's where it's tracked.

4. **Push the branch,** so the remote has every local commit. If you're on the default branch, stop and ask: a PR needs its own branch.
   - On a branch: `git push -u origin HEAD`
   - From a detached HEAD (e.g. a detached worktree): use the branch name you were given, or pick one in the repo's naming style. Before pushing, check it:
     - `git ls-remote --heads origin <branch>`: if it exists, run `git fetch origin <branch>` then `git merge-base --is-ancestor FETCH_HEAD HEAD`; a non-zero exit means the remote branch has commits HEAD lacks, so stop and ask.
     - `gh pr list --head <branch> --state all`: if it lists any PR, stop and ask.

     Then run `git push origin HEAD:refs/heads/<branch>`.
   - In a fork, push to the remote for your fork instead of `origin` (use that remote in the checks above too). The base repo is the upstream one `gh` targets; note both its `<owner>/<repo>` and your fork's owner for steps 5–6.

5. **Open the PR as a draft by default.** A caller gets a ready (non-draft) PR by saying so: if the user, or a skill that invoked this one, asks for a "ready" or "non-draft" PR, drop `--draft` below. Write the body to a file outside the repo first (e.g. from `mktemp`) and keep it, so backticks and `$()` in it aren't run by the shell and the file can't be committed. Pass the title in single quotes for the same reason (write a `'` in it as `'\''`):

   ```
   gh pr create --draft --title '<title>' --body-file <body-file>
   ```

   From a detached HEAD, also pass `--head <branch>`; from a fork, pass `--head <fork-owner>:<branch>` (and `--repo <owner>/<repo>` for the base repo if `gh` isn't already targeting it). If the repo doesn't support drafts, open it without `--draft` and tell the user. Note the PR number from the URL gh prints.

6. **Add preview links that appear later.** Check the PR's comments (`gh pr view <number> --comments`) once now, but expect nothing: preview deploys typically appear only after the PR is marked ready, so for a draft tell the user to check for a preview link later rather than waiting. To add one, edit the full body file from step 5 and send the whole body to the base repo with `gh api repos/<owner>/<repo>/pulls/<number> -X PATCH -F body=@<file>` (use the base repo's `<owner>/<repo>` explicitly, not your fork's), which replaces the body (`gh pr edit` can exit non-zero on a deprecation warning even when it worked).

7. **Output the PR URL** so the user can review it. If it opened as a draft, say so (`gh pr ready <number>` marks it ready).

## Rules

- **Required sections get real content.** If a section asks for a test plan, write one based on what actually changed. If it asks for context, provide it from the commits.
- **Keep it short:** aim for about 250 words for a typical PR. The reviewer has the diff, so don't narrate it: no lists of files or classes, and no test counts that CI or coverage bots already post. Required template sections, Validation steps, and content a calling skill asks for (such as a list of dependency updates) come first; trim everything else to fit.
- **Validation steps** are 3–5 numbered, imperative steps for the reviewer (fewer for a trivial change). Each gives the full link to the exact page and what they should see there.
  - Local links always use the project's default dev server port (e.g. `http://localhost:3000/<path>`): the user checks the branch out and runs it there. Never link an agent's dev server port.
  - If the branch has a preview or staging deploy, list its URL above the steps.
  - For projects without pages (libraries, CLIs, config), each step gives the exact command or action to try and what should happen.

  Never invent a URL.
- The body should be written for a reviewer who has no prior context — assume they are coming in cold.
