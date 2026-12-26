// Checks what the popup makes of the helper's answers.
// Usage: node --test tests/previews/model.test.mjs
import assert from 'node:assert/strict';
import test from 'node:test';
import { buildView, previewUrl, prStatus, prUrl, readAnswer, readError } from '../../chrome/previews/extension/model.js';

const pr = (number, more = {}) => ({
  number, title: `PR ${number}`, state: 'ready', branch: `feat--${number}`, fork: false, checks: 'pass', review: 'approved',
  reviewLabel: false, curated: 'none', next: 'You (look)', worthLook: true, previewable: true, reviewPort: null, portRefused: null, ...more,
});
const server = (port, more = {}) => ({ port, worktree: 'w', commit: 'feat: Work', sha: 'a1b2c3d', branch: 'main', branchInRepo: true, pr: null, mergedPr: null, ...more });
const project = (more = {}) => ({ name: 'park', repo: 'example/park', prs: 'loaded', portError: null, servers: [], pullRequests: [], ...more });

test('links come only from a checked port, repo and number', () => {
  assert.equal(previewUrl(3112), 'http://localhost:3112/');
  for (const port of [0, 65536, '3112', '1@evil.example', null]) assert.equal(previewUrl(port), null);
  assert.equal(prUrl('example/park', 3), 'https://github.com/example/park/pull/3');
  for (const repo of [null, 'example', 'a/b/c', 'javascript:alert(1)', 'a/b?x']) assert.equal(prUrl(repo, 3), null);
  assert.equal(prUrl('example/park', '3/../..'), null);
});

const view = (...projects) => buildView({ projects });
const head = (port) => ({ server: { port, at: 'head' } });
// Each group as [name, [title, status]...].
const seen = (groups) => groups.map(({ name, rows }) => [name, ...rows.map((row) => [row.title, row.status])]);

test('each `next` value reads as plain words', () => {
  const words = (next, checks = 'pass') => prStatus({ next, checks })[0];
  assert.equal(words('You (merge)'), 'Ready to merge');
  assert.equal(words('You (merge)', null), 'Ready to merge');
  assert.equal(words('You (look)'), 'Ready for your look');
  assert.equal(words('You (look)', 'fail'), 'Ready for your look');
  assert.equal(words('You (answer)'), 'Has a question for you');
  for (const step of ['curate', 'rebase', 'ready']) assert.equal(words(`Lead (${step})`), 'Being worked on');
  assert.equal(words('Agents'), 'Being worked on');
  assert.equal(words('Agents', 'fail'), 'Being worked on');
  assert.equal(words('CI', 'fail'), 'Checks failing');
  assert.equal(words('CI', 'running'), 'Checks running');
  assert.equal(words('CI', null), 'Waiting for checks');
  // Values this version doesn't know yet.
  assert.equal(words('You (sign)'), 'Waiting on you');
  assert.equal(words('Someone else'), 'Open pull request');
  // pr-status.sh couldn't run.
  assert.equal(words(null), "Couldn't check its status");
});

test('PRs waiting on Jordan come first, merges on top, and nowhere else', () => {
  const groups = view(
    project({
      servers: [server(3001), server(3002, { pr: 2 }), server(3003, { pr: 3 })],
      pullRequests: [pr(2, { next: 'You (look)', ...head(3002) }), pr(3, { next: 'CI', checks: 'running', ...head(3003) }), pr(4)],
    }),
    project({ name: 'dock', repo: 'example/dock', servers: [server(3005, { pr: 5 })], pullRequests: [pr(5, { next: 'You (merge)', ...head(3005) })] }),
  );
  assert.deepEqual(seen(groups), [
    ['For You', ['PR 5', 'Ready to merge'], ['PR 2', 'Ready for your look'], ['PR 4', 'Ready for your look']],
    ['park', ['PR 3', 'Checks running'], ['main', 'No pull request']],
  ]);
});

test('a row opens its preview, or the PR when there is none', () => {
  const [{ rows: [served, idle] }] = view(project({
    servers: [server(3001, { pr: 1 })], pullRequests: [pr(1, head(3001)), pr(2)],
  }));
  assert.deepEqual([served.url, served.pr], ['http://localhost:3001/', { url: 'https://github.com/example/park/pull/1', number: 1 }]);
  assert.deepEqual([idle.url, idle.pr], ['https://github.com/example/park/pull/2', null]);
});

test('open PRs with no preview show only when they wait on Jordan', () => {
  assert.deepEqual(view(project({ pullRequests: [pr(1, { next: 'Agents' }), pr(2, { next: 'CI', checks: 'fail' })] })), []);
});

test('only a server behind the PR, or with another change, says so', () => {
  const at = (where) => view(project({
    servers: [server(3002, { branch: 'feat--2' })], pullRequests: [pr(2, { next: 'You (merge)', server: { port: 3002, at: where } })],
  }))[0].rows[0].status;
  assert.equal(at('behind'), 'Showing an older version');
  assert.equal(at('different'), 'Showing a different version');
  for (const where of ['head', 'ahead', 'same']) assert.equal(at(where), 'Ready to merge');
});

test('a server with no open PR is named by its branch, else its folder', () => {
  const groups = view(project({ servers: [
    server(3001, { branch: 'feat--new' }),
    server(3002, { branch: '1cd718b (detached)', branchInRepo: false, worktree: 'lab' }),
    server(3003, { branch: null, branchInRepo: false, worktree: 'shed' }),
    server(3004, { mergedPr: { number: 9, title: 'Old Work' } }),
  ] }));
  assert.deepEqual(seen(groups), [['park', ['feat--new', 'No pull request'], ['lab', 'No pull request'], ['shed', 'No pull request'], ['Old Work', 'Already merged']]]);
  assert.equal(groups[0].rows[3].pr.url, 'https://github.com/example/park/pull/9');
});

test('several servers for one PR or checkout share a row', () => {
  const [yours, rest] = view(project({
    servers: [server(3001), server(3002, { pr: 1 }), server(3003, { branch: 'feat--1' }), server(8000)], pullRequests: [pr(1, head(3002))],
  }));
  assert.deepEqual([yours.rows.length, yours.rows[0].url], [1, 'http://localhost:3002/']);
  assert.match(yours.rows[0].tooltip, /Ports 3002, 3003$/);
  assert.equal(rest.rows.length, 1);
  assert.match(rest.rows[0].tooltip, /Ports 3001, 8000$/);
});

test('two folders with one name outside git keep a row each', () => {
  const away = { worktree: 'app', branch: null, branchInRepo: false, sha: null };
  const [{ rows }] = view(project({ name: 'code', repo: null, prs: 'off', servers: [server(3000, away), server(4000, away)] }));
  assert.deepEqual(rows.map((row) => [row.title, row.status, row.url]), [
    ['app', 'Running', 'http://localhost:3000/'], ['app', 'Running', 'http://localhost:4000/'],
  ]);
});

test('two PRs from one branch both list every port', () => {
  const [{ rows }] = view(project({
    servers: [server(3001, { pr: 1, branch: 'feat--x' }), server(3002, { pr: 1, branch: 'feat--x' })],
    pullRequests: [pr(1, { branch: 'feat--x', ...head(3001) }), pr(2, { branch: 'feat--x', ...head(3001) })],
  }));
  assert.deepEqual(rows.map((row) => row.tooltip.split('\n').at(-1)), ['Ports 3001, 3002', 'Ports 3001, 3002']);
});

test('two PRs on one server both show', () => {
  const [{ rows }] = view(project({ servers: [server(3001, { pr: 1 })], pullRequests: [pr(1, head(3001)), pr(2, head(3001))] }));
  assert.deepEqual(rows.map((row) => [row.title, row.url]), [['PR 1', 'http://localhost:3001/'], ['PR 2', 'http://localhost:3001/']]);
});

test("a fork PR's branch name never matches a local branch", () => {
  const groups = view(project({ servers: [server(3001)], pullRequests: [pr(4, { branch: 'main', fork: true, next: 'Agents' })] }));
  assert.deepEqual(seen(groups), [['park', ['main', 'No pull request']]]);
});

test('a failed lookup never claims there is no PR', () => {
  assert.deepEqual(seen(view(project({ prs: 'failed', servers: [server(3001)] }))), [['park', ['main', "Couldn't check GitHub"]]]);
  assert.deepEqual(view(project({ prs: 'failed' })), [{ name: 'park', rows: [], note: "Couldn't check GitHub" }]);
  assert.equal(view(project({ statusError: 'no luck', pullRequests: [pr(1, { next: null })] }))[0].note, "Couldn't check GitHub");
  // Whatever else shows, PRs waiting on Jordan may be missing.
  const [group] = view(project({ statusError: 'no luck', servers: [server(3001)] }));
  assert.deepEqual([group.note, group.rows.length], ["Couldn't check GitHub", 1]);
});

test('nothing to show is no groups', () => {
  assert.deepEqual(view(project()), []);
});

test('problems are told apart', () => {
  assert.equal(readError('Specified native messaging host not found.').problem, 'install');
  assert.equal(readError('Access to the specified native messaging host is forbidden.').problem, 'install');
  assert.equal(readError('Native host has exited.').problem, 'error');
  assert.equal(readAnswer({ ok: false, message: 'no' }).detail, 'no');
  assert.equal(readAnswer({ ok: false, error: 'timeout' }).problem, 'timeout');
  assert.equal(readAnswer({ ok: false, error: 'too-large' }).problem, 'too-large');
  assert.equal(readAnswer({ ok: false, error: 'failed' }).problem, 'error');
  assert.equal(readAnswer(undefined).problem, 'error');
  assert.equal(readAnswer({ ok: true, data: { version: 2, projects: [] } }).problem, 'version');
  assert.deepEqual(readAnswer({ ok: true, data: { version: 1, projects: [] } }), { groups: [] });
});
