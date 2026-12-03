---
name: pr-create
description: Open a pull request for the current branch using the repo's PR template
disable-model-invocation: true
---

Open a pull request for the current branch.

## Steps

1. **Check for a PR template** by looking for:
   - `.github/pull_request_template.md`
   - `.github/PULL_REQUEST_TEMPLATE.md`
   - `.github/PULL_REQUEST_TEMPLATE/*.md` (multiple templates)

   Read the template file directly: `gh pr create --body` ignores it.

2. **Determine the PR title** from the branch's commits:
   - If the branch has a single commit, derive the title from its subject line
   - If the branch has multiple commits, write a title that summarizes the overall change
   - Use **Title Case** — no commit type prefix (no `feat:`, `chore:`, etc.)
   - Be succinct: describe what the PR does, not how it does it

3. **Fill out the PR body:**
   - If a template exists, fill out its required sections with real content from the commits and diff. Delete optional sections that don't apply. Never leave placeholders or write "N/A".
   - If no template exists, write a body that covers: what changed, why, and how to verify it.
   - Always include a **How to review** section near the top (see Rules).

4. **Open the PR as a draft** with `gh pr create`, unless the user asked for a ready PR:

   ```
   gh pr create --draft --title "<title>" --body "<body>"
   ```

   From a detached worktree, push first and add `--head <branch>`.

5. **Output the PR URL** so the user can review it.

## Rules

- **Required sections get real content.** If a section asks for a test plan, write one based on what actually changed. If it asks for context, provide it from the commits.
- **Keep it short:** about 250 words for a typical PR. The reviewer has the diff, so don't narrate it: no lists of files or classes, and no test counts that CI or coverage bots already post.
- **How to review** lists:
  - the branch's preview or staging deploy URL, if the project has one;
  - the local dev server URL;
  - 3–5 numbered things to check, each with the exact page link. For projects without pages (libraries, CLIs), give the exact commands or steps to try instead.
- The body should be written for a reviewer who has no prior context — assume they are coming in cold.
