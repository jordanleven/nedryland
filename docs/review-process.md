# The review process

How every PR Jordan's agents open gets to master. The tech-lead skill
(`skills/tech-lead/SKILL.md`) runs it; this page covers what a repo needs
to take part.

1. **Agents review.** The lead runs one `/code-review` and checks the fixes.
2. **Jordan looks, once.** The lead asks for his OK in one batched Orca
   message. His OK covers the PR's diff, not a commit.
3. **Agents curate, push and mark it ready,** with no further ask. CI runs.
4. **Jordan merges,** from one batched "ready to merge" message, once
   **Reviews Complete** is green.

## The marks

Each mark is a line in the PR body's `## Status` section that names who
gave it and the commit it covers. Only the lead writes them:

```
- /code-review: <approved | changes requested | blockers> on <sha>
- lead: fixes checked on <sha>
- Jordan: OK on <sha> (Orca item <n>)
```

The curated mark is the curate-commits marker comment (`<!-- curate-commits -->`).

## Needs your call

Questions for Jordan live in the PR body's `## Needs your call` section,
above `## Status`, one checkbox each. Agents write them; when Jordan
answers, the lead ticks the box and appends his answer:

```
## Needs your call

- [ ] Keep the old flag for one release?
- [x] Ship behind the beta toggle? Jordan: yes, beta only
```

With nothing open, the section says `None.`. Reviews Complete fails while
any `- [ ]` box in it is unticked, and names the open questions. A box at
any depth counts, as does one in a numbered list or a blockquote; plain
sub-bullets, ticked boxes, boxes in other sections (such as Validation
steps), and anything in a code fence or HTML comment don't. So a near
miss can't hide a question, the heading counts at any level and with
text after it (`### Needs your call (2)`). A PR without the section has
no open questions. Unlike Status lines, boxes count whoever last
edited the body: a box can only hold the check back.

**Same-diff rule.** A mark on commit X holds for head H when their diffs
against the base are the same: `tree(X) == tree(H)` with the same merge
base, or the same text of `git diff -U3 --full-index --binary
$(git merge-base <base> X) X`, with the `index` lines and hunk line
numbers stripped (plus file modes and binary blobs). Whitespace and
position count, so re-indenting or moving a line drops the mark. A rebase
or squash keeps it, unless the base changed lines within three lines of
the PR's hunks: then it errs towards asking again. `git patch-id` isn't
used, since it ignores whitespace and position. The curated mark holds across a plain rebase (the
same commits, replayed), but not a reshaped history.
`skills/curate-commits/same-diff.sh` implements both rules.

**Stacked PRs.** When a PR's base is force-pushed, or the PR moves to
another base, X no longer shares the old base's commits with the new one,
and its diff would seem to include them. So X is measured from the latest
commit it shares with the base, or with any tip the PR's base had by the
time X was pushed. H is always measured from the base as it is now, since
that's what merging it adds. What follows from that:

| What happened | Do the marks hold? |
| --- | --- |
| The base was curated or restacked, and the PR rebased onto it | Yes, if its own change is the same |
| The base merged, and the PR was retargeted and rebased onto the new base | Yes, if its own change is the same |
| The base was rewritten or replaced, and the PR isn't rebased yet | No, until it is |
| The branch gained a commit | No |
| A commit fell out of the base and is now part of the PR | No, even if the head never changed |
| Part of the approved change reached the base after X, then left it | No: rebase and review again |
| GitHub can't name or serve one of the old tips | No, whatever the head: open a new PR for the branch |

The old tips and their times come from GitHub's own record: the PR's
timeline says whether its base was ever rewritten or changed, and the
repository's activity log says what each base held. They're never guessed
from the shape of the history or from commit dates, which whoever pushes
controls. Status lines don't change.

Two things to know. Commits that were in the base before X was pushed
count as the base's even if it had already dropped them, so a PR reviewed
before its restack keeps its marks after it. And the record starts when
the PR opens, so a base rewritten before that isn't seen. To take a
dropped base's commits into the PR on purpose, give them new SHAs (`git
rebase --force-rebase`), then have the PR reviewed again.

Labels mirror the marks: `agent-reviewed`, `jordan-reviewed` and `curated`.

## Reviews Complete

`.github/workflows/review-marks.yml` is a reusable workflow. Each repo
calls it from a thin caller on `pull_request_target` (and on push to the
default branch, to recheck the open PRs that were green). Its job, **Reviews
Complete**:

- never checks out PR code: it fetches commits into a bare repo only to
  compare them;
- works out the three marks from Status and the marker comment, with the
  same-diff rule, and syncs the labels to them;
- passes only when the head is agent-approved, Jordan-OK'd, curated and 0
  commits behind the base, and no question under `## Needs your call` is
  unticked;
- fails closed on any API or git error, and drops the mark labels;
- counts Status lines only when the body was last edited by a trusted user
  (the repo owner by default; the `trusted-users` input adds more, e.g. a
  future bot account) and the PR isn't from a fork;
- passes Dependabot PRs untouched (the `exempt-authors` input).

**When it runs.** GitHub bills each job in a private repo as at least a
minute, so both jobs use `ubuntu-slim`, the cheapest runner. In a private
repo, an event that can't change the marks skips the job, which costs
nothing, as this table shows. In a public repo runs are free, and every
pull request event the caller lists runs the job (see **Where the check
is required**).

| Event | Runs? |
| --- | --- |
| Opened, reopened, new commit, new base | Always |
| Body edit | Only if the old or new body has a mark line or an unticked `[ ]` box anywhere |
| Title edit | No |
| Label added or removed | Only `agent-reviewed`, `jordan-reviewed` or `curated` |
| Marked ready, or back to draft | No: drafts are checked the same way |
| Push to a base the caller lists | One recheck job, which re-runs each open PR's newest run unless its last result was a failure (a forced push re-runs them all) |
| A re-run by hand | Always |

Labels the workflow sets itself start nothing: GitHub doesn't trigger
workflows for changes made with `GITHUB_TOKEN`. A job's `if` can't pick
out a section of the body, so once a body holds a mark or a box, every
edit to it runs. The PR template's comments hold examples of both and
count too, so delete them from the body.

A push to a branch the caller doesn't list, such as another PR's, starts
no recheck. A PR stacked on that branch keeps its last result until its
own next event, so re-run its Reviews Complete by hand before merging it
into such a branch.

GitHub counts a skipped check as passed, so a skipped job never reports
as Reviews Complete. It shows on the PR as skipped, under its unevaluated
name (`(inputs.relevant || ...) && 'Reviews Complete' || 'Not Needed'`).
Don't put an `if:` or a `concurrency:` in the caller.

**Where the check is required.** GitHub reads a required check only from
the workflow's [newest run for the
commit](https://docs.github.com/en/pull-requests/collaborating-with-pull-requests/collaborating-on-repositories-with-code-quality-features/troubleshooting-required-status-checks).
If that run skipped the job or was cancelled, the last real result is
hidden and the PR is blocked with "Expected, waiting for status to be
reported". So with the `required` input on:

- every pull request event runs the job;
- a PR's runs queue, and none cancels another;
- after a push to the base, the recheck goes by each PR's newest run. If
  that one is still going after three minutes, the recheck fails and names
  the PR, so re-run it by hand.

`required` is on by default in a public repo, whether or not the check is
required there. A private repo that requires the check must pass
`required: true` in its caller, and pays a minute for each event; the
setup script won't require the check there without it.

To unblock a PR by hand, re-run its newest Review Marks run. Re-running
an older one doesn't help, even if it passes.

One case is left: a PR whose own head branch is a base the caller lists,
such as `release--1.2` into master. A push to it also starts a recheck
run on the same commit, which reports no Reviews Complete and may be the
newest. If that blocks the PR, any later event on it, such as adding a
label, reports the check again.

Run the tests with `bash .github/review-marks/test.sh`, and the filter's
with `.github/review-marks/relevant.test.mjs` (its header says how).

## Opting a repo in

```
scripts/setup-review-process.sh <owner/repo>
```

1. It creates the three labels.
2. It opens a draft PR on branch `review-process` that adds
   `.github/workflows/review-marks.yml` (the caller, from
   `docs/review-marks-caller.yml`), adds `## Needs your call` and
   `## Status` sections to the PR template (or creates a template with
   both), and removes `drop-curated-label.yml`,
   which Reviews Complete replaces. The caller rechecks open PRs on a
   push to the default branch and to every base in the `branches:`
   filters of the repo's `pull_request` and `pull_request_target`
   triggers, such as `release--*`.
   It reads the filters with Ruby's YAML parser (macOS and GitHub's
   runners ship it). It leaves a few things for a hand edit, warns about
   them and lists them in the PR (or on its own output, when there's no
   PR to open): a template whose `## Status` section doesn't name the
   `lead:` and `Jordan:` marks (its other lines are the repo's own), a
   template with a `## Status` section but no `## Needs your call` one
   (the new section goes above Status, among the repo's own), any
   other workflow that checks a `/code-review: approved` mark itself,
   and an existing caller that misses a base.
3. Review and merge that PR like any other.
4. Run the script again. On a public repo, or a private one on a paid
   plan, it offers to make **Review Marks / Reviews Complete** a required
   check (`--require` or `--no-require` answer without asking). A private
   repo's caller must pass `required: true` first. Admins
   aren't enforced, so Jordan can still bypass it.

Every step checks first, so running it again is safe.

**GitHub Free and private repos.** Free has no branch protection or
rulesets for private repos (the API answers 403), so Reviews Complete
can't be required on jordanleven.com. It still runs and still shows red
or green on every PR; the lead checks it before each "ready to merge"
batch.

**Calling from private repos.** Nedryland is public, so any repo can call
its workflow; nothing in Nedryland's Actions settings needs to change. If
Nedryland ever goes private, other private repos can call its workflows
only after Nedryland's Settings > Actions > General > Access is set to
"Accessible from repositories owned by the user 'jordanleven'". A caller
repo must also allow actions and reusable workflows from outside it
(jordanleven.com and force-refresh allow all today).

**Pinning.** The caller uses `@main`, so a change merged here reaches
every repo on its next run. To pin, use a SHA in the `uses:` line and pass
the same SHA as the `nedryland-ref` input.
