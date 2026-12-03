---
name: pr-create
description: Open a pull request for the current branch using the repo's PR template
disable-model-invocation: true
---

Open a pull request for the current branch.

## Steps

1. **Check for a PR template** by looking for:
   - `.github/pull_request_template.md`, `pull_request_template.md` or `docs/pull_request_template.md` (any capitalization)
   - `.github/PULL_REQUEST_TEMPLATE/*.md` (multiple templates: pick the one that fits the change)

   Read the template file directly: `gh pr create --body` ignores it.

2. **Determine the PR title** from the branch's commits:
   - If the branch has a single commit, derive the title from its subject line
   - If the branch has multiple commits, write a title that summarizes the overall change
   - Use **Title Case** — no commit type prefix (no `feat:`, `chore:`, etc.)
   - Be succinct: describe what the PR does, not how it does it

3. **Fill out the PR body:**
   - If a template exists, keep every section unless the template marks it optional, and fill each with real content from the commits and diff. Delete optional sections that don't apply. If a required section doesn't apply, say why in one sentence (e.g. "No UI changes, so no screenshots."). Never leave placeholders or write a bare "N/A".
   - If no template exists, write a body that covers: what changed and why.
   - Include **How to review** near the top (see Rules). If the template already has a test plan or "how to test" section, put it there instead of adding a second one.

4. **Push the branch** if it isn't on the remote yet:
   - On a branch: `git push -u origin HEAD`
   - From a detached HEAD (e.g. a detached worktree): pick a branch name and run `git push origin HEAD:refs/heads/<branch>`

5. **Open the PR as a draft**, unless the user (or a skill that called this one) asked for a ready PR. Write the body to a file first (with your file-writing tool, or a heredoc with a quoted delimiter), so backticks and `$()` in it aren't run by the shell:

   ```
   gh pr create --draft --title "<title>" --body-file <body-file>
   ```

   From a detached HEAD, also pass `--head <branch>`.

6. **Add preview links that appear later.** If a bot posts a preview deploy URL after the PR opens, add it and its page links to How to review with `gh pr edit <number> --body-file <file>`.

7. **Output the PR URL** so the user can review it, and say it's a draft (`gh pr ready <number>` marks it ready).

## Rules

- **Required sections get real content.** If a section asks for a test plan, write one based on what actually changed. If it asks for context, provide it from the commits.
- **Keep it short:** aim for about 250 words for a typical PR. The reviewer has the diff, so don't narrate it: no lists of files or classes, and no test counts that CI or coverage bots already post. Required template sections, How to review, and content a calling skill asks for (such as a list of dependency updates) come first; trim everything else to fit.
- **How to review** lists, when they exist:
  - the branch's preview or staging deploy URL;
  - the local dev server URL (for the user; reviewers coming in cold can't open it);
  - 3–5 numbered things to check, each with the exact page link. For projects without pages (libraries, CLIs, config), give the exact commands or steps to try instead.

  Never invent a URL. If there's no preview and no dev server, leave those lines out.
- The body should be written for a reviewer who has no prior context — assume they are coming in cold.
