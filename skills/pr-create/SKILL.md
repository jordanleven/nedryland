---
name: pr-create
description: Open a pull request for the current branch using the repo's PR template
disable-model-invocation: true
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
   - Include **How to review** (see Rules): near the top, or, if the template has a test plan or "how to test" section, in that section wherever it sits, rather than adding a second one.

4. **Push the branch,** so the remote has every local commit:
   - On a branch: `git push -u origin HEAD`
   - From a detached HEAD (e.g. a detached worktree): use the branch name you were given, or pick one in the repo's naming style that `git ls-remote --heads origin <branch>` shows is free. Then run `git push origin HEAD:refs/heads/<branch>`.

5. **Open the PR as a draft**, unless the user (or a skill that called this one) asked for a ready PR. Write the body to a file outside the repo first (e.g. from `mktemp`), so backticks and `$()` in it aren't run by the shell and the file can't be committed:

   ```
   gh pr create --draft --title "<title>" --body-file <body-file>
   ```

   From a detached HEAD, also pass `--head <branch>`.

6. **Add preview links that appear later.** If the project has preview deploys, check the PR's comments once (`gh pr view <number> --comments`). If a preview URL is there, add it and its page links to How to review with `gh api repos/{owner}/{repo}/pulls/<number> -X PATCH -F body=@<file>` (`gh pr edit` can exit non-zero on a deprecation warning even when it worked). If it isn't there yet, don't wait: tell the user it can be added later.

7. **Output the PR URL** so the user can review it. If it opened as a draft, say so (`gh pr ready <number>` marks it ready).

## Rules

- **Required sections get real content.** If a section asks for a test plan, write one based on what actually changed. If it asks for context, provide it from the commits.
- **Keep it short:** aim for about 250 words for a typical PR. The reviewer has the diff, so don't narrate it: no lists of files or classes, and no test counts that CI or coverage bots already post. Required template sections, How to review, and content a calling skill asks for (such as a list of dependency updates) come first; trim everything else to fit.
- **How to review** lists, when they exist:
  - the branch's preview or staging deploy URL;
  - the local dev server URL, only if a server for this branch is running now (for the user; reviewers coming in cold can't open it);
  - 3–5 numbered things to check (fewer for a trivial change), each with the exact page link. For projects without pages (libraries, CLIs, config), give the exact commands or steps to try instead.

  Never invent a URL. If there's no preview and no dev server, leave those lines out.
- The body should be written for a reviewer who has no prior context — assume they are coming in cold.
