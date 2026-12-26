# `previews --json`

`previews --json` prints what the `previews` table shows as JSON, for the
project you're in. `previews --json --all` covers every project: each repo
a dev server is running from, plus each folder you list with

```
git config --global --add previews.project <path>
```

A server outside git is left out of `--all`, unless a folder you list
holds it.

The table, `previews --open` and the [Chrome extension](../chrome/previews/README.md)
all read this JSON. Titles, branches and commits are text other people can
write, so escape them before putting them in HTML.

`version` goes up when a field is removed or changes meaning. New fields
don't change it, so ignore any you don't know.

| Field | Meaning |
| --- | --- |
| `version` | `1` |
| `generatedAt` | When it ran, in UTC |
| `projects[]` | By name |

Each project:

| Field | Meaning |
| --- | --- |
| `name`, `repo` | The repo's name and `owner/repo`, `null` when there's none |
| `prs` | `loaded`, `failed` (GitHub didn't answer) or `off` (no repo, or `--no-pr`) |
| `statusError` | Why `pr-status.sh` couldn't say what some or all PRs wait on, or `null` |
| `portError` | Why `serve-prs.sh` gave no review ports, or `null` |
| `servers[]` | Its running dev servers |
| `pullRequests[]` | Its open PRs, including drafts the table leaves out |

Each server:

| Field | Meaning |
| --- | --- |
| `port`, `url` | Where it listens |
| `worktree` | Its checkout's directory name, or `main checkout` |
| `branch` | Its branch, `<sha> (detached)`, or `null` |
| `branchInRepo` | Whether that's a branch of this repo, not a fork's or a bare SHA |
| `sha`, `commit` | Its HEAD, and that commit's subject |
| `pr` | The open PR it shows, by number: the one at its commit, else the one whose branch it's on. `null` when there's none |
| `at` | How its commit stands to that PR's head, below, or `null` when there's no PR or its head couldn't be fetched |
| `mergedPr` | `{number, url, title}` when it's at a merged PR's head, or `null` |
| `rebased` | Whether it has its PR's whole base branch; `null` when unknown |

| `at` | The server has |
| --- | --- |
| `head` | The PR's head |
| `ahead` | The head, with local commits on top that aren't pushed |
| `same` | Other commits with the same change, by `same-diff.sh`, such as a local rebase or curate |
| `behind` | An older commit of the PR |
| `different` | Some other change |

The table shows a server's PR for the first three.

Each PR:

| Field | Meaning |
| --- | --- |
| `number`, `url`, `title`, `branch`, `base`, `sha` | The PR and its head |
| `fork` | Whether it comes from a fork |
| `state` | `draft` or `ready` |
| `checks` | `pass`, `running`, `fail`, or `null` with no checks. Reviews Complete isn't counted |
| `review` | The last review that holds for its head: `approved`, `changes-requested`, `blockers` or `none` |
| `reviewLabel` | Whether it has the `agent-reviewed` label |
| `curated` | `yes`, `no` (it was, and the mark no longer holds) or `none` |
| `next` | Who it waits on: `Agents`, `You (look)`, `Lead (curate)`, `Lead (rebase)`, `Lead (ready)`, `CI`, `You (answer)` or `You (merge)` |
| `worthLook` | Whether the table would list it: ready, or an approved draft |
| `previewable` | Whether it changes anything a dev server shows |
| `server` | `{port, at}` for the server on its head, else on its branch, or `null` |
| `reviewPort` | The port `serve-prs.sh` would serve it on, for a PR worth a look with no server, or `null` |
| `portRefused` | Why `serve-prs.sh` wouldn't serve it, or `null` |

`checks`, `review`, `curated` and `next` come from
`skills/tech-lead/pr-status.sh`, so they always agree with its table.
When it can't run, or fails on a PR, that PR's `review`, `curated` and
`next` are `null` and `statusError` says why. It never runs with `-R` for a
repo that isn't this checkout's `origin`.

Like `pr-status.sh`, `--json` fetches the open PRs' heads and base branches
from `origin`. It also keeps hashes of the changes it compared in
`~/.cache/nedryland/diffs` for a month, so the next run is faster. It
changes nothing else.
