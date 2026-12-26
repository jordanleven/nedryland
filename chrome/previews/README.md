# Previews for Chrome

A small toolbar panel with your local previews and what each one needs. It
only reads. It can't start or stop a preview.

- **For You** comes first: every PR waiting on you, with or without a
  preview. The other previews are grouped by project.
- Click a row to open its preview, or its PR when nothing serves it. The
  button at the end of a row opens the PR.
- A row's tooltip has its project, branch and port. A PR or checkout with
  several servers gets one row, and its tooltip lists every port.
- Open PRs with no preview that aren't waiting on you are left out. Run
  `previews` to see more.

| A row says | When |
| --- | --- |
| Ready to merge | `next` is `You (merge)` |
| Ready for your look | `next` is `You (look)` |
| Has a question for you | `next` is `You (answer)` |
| Checks failing, Checks running, Waiting for checks | `next` is `CI`, by `checks` |
| Being worked on | `next` is `Agents` or one of the `Lead` steps |
| Showing an older version | The server is behind the PR. This wins over the rows above |
| Showing a different version | The server has some other change. Local commits on top of the PR, or the same change rebased, don't count |
| Already merged, No pull request | The server has no open PR |
| Running | There's no GitHub repo to look in |
| Couldn't check its status | `pr-status.sh` couldn't run |
| Couldn't check GitHub | The PR lookup failed |

## Install

You need `gh` (signed in), `jq` and Google Chrome on macOS.

1. Register the helper: run `scripts/previews-extension.sh install`, or
   say yes to it in `nedryland update`.
2. Open `chrome://extensions` and turn on **Developer mode**.
3. Click **Load unpacked** and pick this folder's `extension` folder.
4. Pin **Nedryland Previews** from the puzzle-piece menu.

It covers every git project with a dev server running. To always include
one, or a folder outside git, run
`git config --global --add previews.project <path>`.

Run step 1 again if your checkout moves. After pulling a change to the
extension, click its reload button in `chrome://extensions`.

## Remove

Run `scripts/previews-extension.sh remove`, then remove the extension in
`chrome://extensions`.

## How it works

- `extension/` asks Chrome to start the helper when the popup opens, and
  on Refresh. Its only permission is `nativeMessaging`.
- `host/previews-host` runs one fixed command, `previews --json --all`,
  and returns [its JSON](../../docs/previews-json.md). It ignores what
  it's sent, answers only this extension's ID and opens no port.
- The `key` in `extension/manifest.json` is a public key. It keeps the
  extension's ID the same in every checkout. The private key was thrown
  away; it's only needed to publish.
- The helper doesn't read `~/.zshrc`, so a token set there isn't seen.
  `gh auth login` is.

## Test

```
bash tests/previews/test.sh
node --test tests/previews/model.test.mjs
node tests/previews/chrome.mjs   # real Chrome, in a temporary profile
```
