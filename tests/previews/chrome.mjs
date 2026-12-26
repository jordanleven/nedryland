// Runs the extension in a real, headless Chrome against the made-up world:
// the real installer, helper and `previews`, with a temporary home folder
// and browser profile, so nothing of yours is read or changed.
//
// Usage: node tests/previews/chrome.mjs [screenshot-dir]
//
// CHROME is the browser to run, by default the macOS Google Chrome. This
// isn't in CI; run it when the popup, helper or installer changes.
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const repo = join(here, '../..');
const shots = process.argv[2];
const world = realpathSync(mkdtempSync(join(tmpdir(), 'previews-chrome-')));
execFileSync(join(here, 'world.sh'), [world], { stdio: 'inherit' });
const profile = join(world, 'home/Library/Application Support/Google/Chrome');
mkdirSync(profile, { recursive: true });
const env = { ...process.env, HOME: join(world, 'home'), FAKE_WORLD: world, PATH: `${join(world, 'bin')}:${join(here, 'bin')}:${process.env.PATH}` };
const git = (...args) => execFileSync('git', args, { env });
git('config', '--global', '--add', 'previews.project', join(world, 'code/raptor-paddock'));
const installer = (verb) => execFileSync(join(repo, 'scripts/previews-extension.sh'), [verb], { env });

const chrome = spawn(process.env.CHROME ?? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome', [
  '--headless=new', `--user-data-dir=${profile}`, '--remote-debugging-pipe', '--enable-unsafe-extension-debugging',
  '--no-first-run', '--no-default-browser-check', '--use-mock-keychain', '--disable-background-networking', 'about:blank',
], { env, stdio: ['ignore', 'ignore', 'ignore', 'pipe', 'pipe'] });

// The DevTools protocol over the pipe: JSON messages, each ending in NUL.
let nextId = 0;
let buffer = '';
const waiting = new Map();
chrome.stdio[4].setEncoding('utf8').on('data', (chunk) => {
  const parts = (buffer + chunk).split('\0');
  buffer = parts.pop();
  for (const part of parts) {
    const { id, result, error } = JSON.parse(part);
    const done = waiting.get(id);
    if (!done) continue;
    waiting.delete(id);
    if (error) done.reject(new Error(error.message));
    else done.resolve(result);
  }
});
const send = (method, params = {}, sessionId) => new Promise((resolve, reject) => {
  waiting.set(++nextId, { resolve, reject });
  setTimeout(() => reject(new Error(`Chrome never answered ${method}`)), 15_000).unref();
  chrome.stdio[3].write(`${JSON.stringify({ id: nextId, method, params, sessionId })}\0`);
});

async function openPopup(extensionId) {
  const { targetId } = await send('Target.createTarget', { url: 'about:blank' });
  const { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
  const page = (method, params) => send(method, params, sessionId);
  const run = async (expression) => {
    const { result, exceptionDetails } = await page('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
    if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
    return result.value;
  };
  await page('Emulation.setDeviceMetricsOverride', { width: 320, height: 600, deviceScaleFactor: 2, mobile: false });
  await page('Page.navigate', { url: `chrome-extension://${extensionId}/popup.html` });
  const settled = async () => {
    for (let i = 0; i < 300; i++) {
      if (await run("document.querySelector('#main')?.getAttribute('aria-busy') === 'false'")) return;
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
    throw new Error('the popup never finished loading');
  };
  // The panel at the height Chrome would give it, at most 600.
  const shot = async (name) => {
    if (!shots) return;
    const height = Math.min(600, Math.ceil(await run('document.body.getBoundingClientRect().height')));
    await page('Emulation.setDeviceMetricsOverride', { width: 320, height, deviceScaleFactor: 2, mobile: false });
    // A tab in the background never answers.
    await page('Page.bringToFront');
    const { data } = await page('Page.captureScreenshot', { format: 'png' });
    mkdirSync(shots, { recursive: true });
    writeFileSync(join(shots, `${name}.png`), Buffer.from(data, 'base64'));
  };
  const hover = async (selector) => {
    const { x, y } = await run(`(({ x, y, width, height }) => ({ x: x + width / 2, y: y + height / 2 }))(document.querySelector('${selector}').getBoundingClientRect())`);
    await page('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y });
  };
  const reload = async () => {
    await run("document.querySelector('#refresh').click()");
    await settled();
  };
  const scheme = (value) => page('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value }] });
  const press = async (key, code, shift = false) => {
    const event = { key, code: key, windowsVirtualKeyCode: code, modifiers: shift ? 8 : 0, text: key === 'Enter' ? '\r' : undefined };
    await page('Input.dispatchKeyEvent', { type: 'keyDown', ...event });
    await page('Input.dispatchKeyEvent', { type: 'keyUp', ...event });
  };
  return { run, settled, shot, press, hover, reload, scheme, close: () => send('Target.closeTarget', { targetId }) };
}

const text = "document.querySelector('main').innerText";
// The panel as [group, [title, status]...].
const panel = `[...document.querySelectorAll('section')].map((group) => [group.querySelector('h2').textContent,
  ...[...group.querySelectorAll('.row')].map((row) => [row.querySelector('.title').textContent, row.querySelector('.state').textContent])])`;

try {
  const { id } = await send('Extensions.loadUnpacked', { path: join(repo, 'chrome/previews/extension') });
  const popup = await openPopup(id);
  const both = async (name) => {
    for (const scheme of ['light', 'dark']) {
      await popup.scheme(scheme);
      await popup.shot(`${name}-${scheme}`);
    }
  };
  await popup.settled();
  assert.match(await popup.run(text), /^Install the helper/, 'says so before the helper is installed');
  await both('not-installed');

  installer('install');
  installer('install');
  await popup.reload();
  assert.deepEqual(await popup.run(panel), [
    ['For You',
      ['Restock the Gift Shop', 'Ready to merge'],
      ['Build a Taller Fence', 'Ready for your look'],
      ['Draw the Tour Map', 'Ready for your look'],
      ['<img src=x onerror="document.title=1"> Track the <b>Jeeps</b>', 'Ready for your look'],
      ['Serve the Ice Cream First', 'Ready for your look'],
      ['Light the Helipad', 'Showing an older version'],
      ['Paint the Fence', 'Has a question for you']],
    ['visitor-center',
      ['Keep the Freezer Doors Shut When the Power Drops Out', 'Being worked on'],
      ['Dim the Lights at Night', 'Checks running'],
      ['Move the Goat Pen', 'Being worked on'],
      ['main', 'No pull request'],
      ['lab', 'No pull request'],
      ['Label the Amber Samples', 'Already merged']],
    ['weather-station', ['main', "Couldn't check GitHub"]],
  ]);
  assert.equal(await popup.run("document.querySelectorAll('main img, main b').length + document.title"), '0Previews', 'a title with HTML is never parsed');
  assert.deepEqual(await popup.run("[...document.querySelectorAll('a')].filter((a) => !/^(http:\\/\\/localhost:\\d+\\/|https:\\/\\/github\\.com\\/example\\/[a-z-]+\\/pull\\/\\d+)$/.test(a.href) || a.target !== '_blank').length"), 0, 'every link is a preview or a PR, in a tab');

  // A typical day: six previews, three of them waiting on Jordan.
  const prs = join(world, 'prs/visitor-center.json');
  const day = JSON.parse(readFileSync(prs));
  const open = day.data.repository.open;
  open.nodes = open.nodes.filter(({ number }) => [12, 14, 15, 18].includes(number));
  writeFileSync(prs, JSON.stringify(day));
  const code = join(world, 'code');
  writeFileSync(join(world, 'servers'), `101 3112 ${code}/pr-12-serve
102 3114 ${code}/tour-map
103 3115 ${code}/freezer-doors
104 3118 ${code}/night-lights
108 3001 ${code}/visitor-center
109 3200 ${code}/raptor-paddock
`);
  await popup.run("document.querySelector('#refresh').click()");
  assert.equal(await popup.run("document.querySelectorAll('.row').length"), 14, 'refreshing keeps the old rows');
  await popup.settled();
  assert.deepEqual((await popup.run(panel)).map(([name, ...rows]) => [name, rows.length]), [['For You', 3], ['raptor-paddock', 1], ['visitor-center', 3]]);
  await both('typical');
  await popup.hover('section:first-child .open');
  await both('hover');

  // Keyboard: Refresh, then the first preview, then its PR.
  await popup.run("document.querySelector('#refresh').focus()");
  await popup.press('Tab', 9);
  assert.equal(await popup.run('document.activeElement.href'), 'http://localhost:3112/', 'Tab goes to a preview');
  await popup.press('Tab', 9);
  assert.equal(await popup.run('document.activeElement.href'), 'https://github.com/example/visitor-center/pull/12', 'then to its PR');
  assert.equal(await popup.run('getComputedStyle(document.activeElement).opacity'), '1', 'whose button shows');
  assert.equal(await popup.run("document.activeElement.getAttribute('aria-label')"), 'Open pull request 12, Restock the Gift Shop');
  await popup.reload();
  assert.equal(await popup.run('document.activeElement.href'), 'https://github.com/example/visitor-center/pull/12', 'refreshing keeps the focus');

  // No servers and no projects.
  writeFileSync(join(world, 'servers'), '');
  git('config', '--global', '--unset-all', 'previews.project');
  await popup.reload();
  assert.equal(await popup.run(text), 'Nothing is running.');
  await popup.run('document.activeElement.blur()');
  await both('nothing-running');

  // A helper that can't run previews.
  mkdirSync(join(world, 'bin'));
  writeFileSync(join(world, 'bin/jq'), '#!/bin/sh\nexit 3\n', { mode: 0o755 });
  await popup.reload();
  assert.match(await popup.run(text), /^To see why previews couldn't load/);
  await both('error');

  installer('remove');
  installer('remove');
  await popup.reload();
  assert.match(await popup.run(text), /^Install the helper/, 'removing the helper takes effect');
  console.log(`ok: the extension works in ${(await send('Browser.getVersion')).product}`);
} finally {
  const closed = new Promise((resolve) => { chrome.once('exit', resolve); });
  chrome.kill();
  await closed;
  rmSync(world, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
}
