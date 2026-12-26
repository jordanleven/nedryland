// Turns the JSON from `previews --json --all` into what the popup shows.
// No DOM and no Chrome APIs here, so node can test it. Everything in the
// JSON is untrusted text: links are built from a checked port, repo and
// number, never taken from it.

export const HOST = 'com.jordanleven.nedryland.previews';
export const VERSION = 1;

export function previewUrl(port) {
  return Number.isInteger(port) && port > 0 && port < 65536 ? `http://localhost:${port}/` : null;
}

export function prUrl(repo, number) {
  const ok = typeof repo === 'string' && /^[\w.-]+\/[\w.-]+$/.test(repo) && Number.isInteger(number) && number > 0;
  return ok ? `https://github.com/${repo}/pull/${number}` : null;
}

// What an open PR is waiting on, in plain words, from its `next`:
// [text, dot colour]. docs/previews-json.md lists the values.
export function prStatus({ next, checks }) {
  switch (next) {
    case 'You (merge)': return ['Ready to merge', 'green'];
    case 'You (look)': return ['Ready for your look', 'blue'];
    case 'You (answer)': return ['Has a question for you', 'blue'];
    case 'Agents':
    case 'Lead (curate)':
    case 'Lead (rebase)':
    case 'Lead (ready)': return ['Being worked on', 'gray'];
    case 'CI':
      if (checks === 'fail') return ['Checks failing', 'red'];
      if (checks === 'running') return ['Checks running', 'orange'];
      return ['Waiting for checks', 'orange'];
    case null: return ["Couldn't check its status", 'gray'];
    default: return forYou({ next }) ? ['Waiting on you', 'blue'] : ['Open pull request', 'gray'];
  }
}

const forYou = (pr) => String(pr.next).startsWith('You');

// A server that's behind the PR, or has some other change, says so before
// anything else. Local commits that aren't pushed yet are normal here.
function servedStatus(pr) {
  switch (pr.server.at) {
    case 'behind': return ['Showing an older version', 'orange'];
    case 'different': return ['Showing a different version', 'orange'];
    default: return prStatus(pr);
  }
}

const details = (project, branch, ports) => [
  project.name,
  branch,
  ports.length ? `${ports.length > 1 ? 'Ports' : 'Port'} ${ports.join(', ')}` : 'Opens the pull request',
].filter(Boolean).join('\n');

function prRow(project, pr, ports) {
  const url = prUrl(project.repo, pr.number);
  const [status, dot] = pr.server ? servedStatus(pr) : prStatus(pr);
  return {
    key: `${project.name}#${pr.number}`,
    title: pr.title,
    status,
    dot,
    tooltip: details(project, pr.branch, ports),
    url: pr.server ? previewUrl(pr.server.port) : url,
    // With no preview the row itself opens the PR.
    pr: pr.server && url ? { url, number: pr.number } : null,
  };
}

function serverRow(project, server, ports) {
  const merged = server.mergedPr;
  const url = merged && prUrl(project.repo, merged.number);
  // Only a lookup that worked can say there's no PR.
  let status = project.prs === 'loaded' ? 'No pull request' : 'Running';
  if (merged) status = 'Already merged';
  else if (project.prs === 'failed') status = "Couldn't check GitHub";
  return {
    key: `${project.name}:${server.port}`,
    // A detached commit or a fork's branch would say less than the folder.
    title: merged?.title ?? ((server.branchInRepo && server.branch) || server.worktree),
    status,
    dot: 'gray',
    tooltip: details(project, server.branch ?? server.worktree, ports),
    url: previewUrl(server.port),
    pr: url ? { url, number: merged.number } : null,
  };
}

// Whether a server shows an open PR. One server can show two, such as one
// branch open on two bases.
function shows(server, pr) {
  return server.pr === pr.number || server.port === pr.server?.port
    || (server.branchInRepo && !pr.fork && pr.branch === server.branch);
}

// The panel's groups, each { name, rows, note }. "For You" is first, with
// every PR waiting on Jordan, served or not. Then each project's other
// previews. An open PR with no preview that isn't waiting on Jordan is left
// out. A PR or a checkout with several servers gets one row, for the server
// the JSON picks or the lowest port, and its tooltip has every port.
export function buildView(data) {
  const yours = [];
  const groups = [];
  for (const project of data.projects) {
    const rows = [];
    const servers = [...project.servers].sort((a, b) => a.port - b.port);
    for (const pr of project.pullRequests) {
      if (!pr.server && !forYou(pr)) continue;
      const ports = servers.filter((server) => shows(server, pr)).map((server) => server.port);
      const row = prRow(project, pr, ports);
      if (forYou(pr)) yours.push({ row, merge: pr.next === 'You (merge)' });
      else rows.push(row);
    }
    const checkouts = new Map();
    for (const server of servers) {
      if (project.pullRequests.some((pr) => shows(server, pr))) continue;
      // Outside git, two folders with one name may be different apps.
      const checkout = server.sha ? JSON.stringify([server.worktree, server.branch, server.sha]) : server.port;
      checkouts.set(checkout, [...(checkouts.get(checkout) ?? []), server]);
    }
    for (const same of checkouts.values()) rows.push(serverRow(project, same[0], same.map((server) => server.port)));
    // With no row to say it, a failed lookup still has to show. Without
    // pr-status.sh, PRs waiting on Jordan may be missing whatever else shows.
    const note = project.statusError || (project.prs === 'failed' && !rows.length) ? "Couldn't check GitHub" : null;
    if (rows.length || note) groups.push({ name: project.name, rows, note });
  }
  yours.sort((a, b) => Number(b.merge) - Number(a.merge));
  return yours.length ? [{ name: 'For You', rows: yours.map(({ row }) => row), note: null }, ...groups] : groups;
}

// What to show for the helper's answer, or for the error Chrome gives when
// there's none: { groups }, or { problem, detail } where the problem is
// 'install', 'version', 'timeout', 'too-large' or 'error'.
export function readAnswer(answer) {
  if (!answer?.ok) return { problem: ['timeout', 'too-large'].includes(answer?.error) ? answer.error : 'error', detail: answer?.message ?? 'The helper sent an empty answer.' };
  if (answer.data?.version !== VERSION) return { problem: 'version', detail: `Expected version ${VERSION} of the JSON.` };
  return { groups: buildView(answer.data) };
}

export function readError(message) {
  // Not registered, registered for another extension, or its file moved.
  const install = /host not found|is forbidden|failed to start/i.test(message);
  return { problem: install ? 'install' : 'error', detail: message };
}
