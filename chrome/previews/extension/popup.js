// The popup. It asks the helper once when it opens and again on Refresh.
// Text from the helper only ever goes in through textContent, or an
// attribute that's only ever read as text.
import { HOST, readAnswer, readError } from './model.js';

const TIMEOUT_MS = 75_000;
const PROBLEMS = {
  install: ['Install the helper from nedryland.', 'scripts/previews-extension.sh install'],
  version: ['Reload this extension in chrome://extensions.'],
  timeout: ['Previews took too long to load.'],
  'too-large': ['There are too many previews to show here.', 'previews'],
  error: ["To see why previews couldn't load, run this.", 'previews --json --all'],
};
const main = document.querySelector('#main');
const status = document.querySelector('#status');
const refresh = document.querySelector('#refresh');
const prIcon = document.querySelector('#pr-icon');
let loading = false;

function el(tag, props = {}, ...children) {
  const node = Object.assign(document.createElement(tag), props);
  node.append(...children);
  return node;
}

function link(url, key, props, ...children) {
  const node = el('a', { target: '_blank', rel: 'noreferrer', ...props }, ...children);
  if (url) node.href = url;
  node.dataset.key = key;
  return node;
}

function rowNode(row) {
  const node = el('li', { className: 'row' },
    link(row.url, row.key, { className: 'open', title: row.tooltip },
      el('span', { className: 'title', dir: 'auto', textContent: row.title }),
      el('span', { className: 'state' }, el('span', { className: `dot ${row.dot}` }), row.status)));
  if (row.pr) {
    const pr = link(row.pr.url, `${row.key}/pr`, { className: 'icon', title: 'Open pull request' }, prIcon.content.cloneNode(true));
    pr.setAttribute('aria-label', `Open pull request ${row.pr.number}, ${row.title}`);
    node.append(pr);
  }
  return node;
}

function message(text, command) {
  main.replaceChildren(el('div', { className: 'message' }, el('p', { textContent: text })));
  if (command) main.firstChild.append(el('code', { textContent: command }));
}

function show({ groups, problem, detail }) {
  if (problem) {
    console.warn(`previews: ${detail}`);
    message(...PROBLEMS[problem]);
  } else if (!groups.length) {
    message('Nothing is running.');
  } else {
    main.replaceChildren(...groups.map((group) => el('section', {},
      el('h2', { textContent: group.name }),
      ...(group.note ? [el('p', { className: 'note', textContent: group.note })] : []),
      ...(group.rows.length ? [el('ul', {}, ...group.rows.map(rowNode))] : []))));
  }
  // Read out only: the panel itself has changed for everyone else.
  status.textContent = main.querySelector('.message p')?.textContent ?? 'Updated';
}

function ask() {
  let timer;
  const late = new Promise((resolve) => {
    timer = setTimeout(() => resolve({ ok: false, error: 'timeout', message: 'The helper never answered.' }), TIMEOUT_MS);
  });
  return Promise.race([chrome.runtime.sendNativeMessage(HOST, {}), late]).finally(() => clearTimeout(timer));
}

async function load() {
  if (loading) return;
  loading = true;
  // Not `disabled`, which would drop the keyboard focus.
  refresh.setAttribute('aria-disabled', 'true');
  main.setAttribute('aria-busy', 'true');
  status.textContent = 'Loading';
  if (!main.querySelector('section')) message('Loading…');

  let result;
  try {
    result = readAnswer(await ask());
  } catch (error) {
    result = readError(error.message);
  }
  const focused = main.contains(document.activeElement) ? document.activeElement.dataset.key : null;
  show(result);
  if (focused) {
    const again = [...main.querySelectorAll('[data-key]')].find((node) => node.dataset.key === focused);
    (again ?? refresh).focus();
  }

  main.setAttribute('aria-busy', 'false');
  refresh.removeAttribute('aria-disabled');
  loading = false;
}

refresh.addEventListener('click', load);
load();
