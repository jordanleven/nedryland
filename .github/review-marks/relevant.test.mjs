// Tests which events run Reviews Complete, and how its runs queue: the
// `relevant` and `required` inputs' defaults and the job's own expressions
// in .github/workflows/review-marks.yml, read with GitHub's own
// expression evaluator.
//
// Usage:
//   npm install --no-save --ignore-scripts --prefix <dir> @actions/expressions@0.3.62
//   EXPRESSIONS_DIR=<dir> node .github/review-marks/relevant.test.mjs
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const dir = process.env.EXPRESSIONS_DIR;
if (!dir) throw new Error('EXPRESSIONS_DIR is required');
const { Lexer, Parser, Evaluator, data } = await import(
  pathToFileURL(resolve(dir, 'node_modules/@actions/expressions/dist/index.js')).href
);

const workflow = readFileSync(new URL('../workflows/review-marks.yml', import.meta.url), 'utf8');

function toData(value) {
  if (value === null || value === undefined) return new data.Null();
  if (typeof value === 'string') return new data.StringData(value);
  if (typeof value === 'number') return new data.NumberData(value);
  if (typeof value === 'boolean') return new data.BooleanData(value);
  return new data.Dictionary(...Object.entries(value).map(([key, v]) => ({ key, value: toData(v) })));
}

function evaluate(source, context) {
  const { tokens } = new Lexer(source).lex();
  const tree = new Parser(tokens, Object.keys(context), []).parse();
  return new Evaluator(tree, toData(context)).evaluate();
}

// The text between the `${{` and `}}` that follow `after`.
function expression(after) {
  const start = workflow.indexOf(after);
  const open = workflow.indexOf('${{', start);
  const close = workflow.indexOf('}}', open);
  if (start < 0 || open < 0 || close < 0) throw new Error(`No expression after ${JSON.stringify(after)}`);
  return workflow.slice(open + 3, close);
}

let failed = 0;
let passed = 0;
function check(name, got, want) {
  if (got === want) passed += 1;
  else failed += 1;
  console.log(got === want ? `ok   ${name}` : `FAIL ${name}: ${got} (want ${want})`);
}

const relevant = expression('\n      relevant:');
const runs = (event, { attempt = '1', eventName = 'pull_request_target' } = {}) =>
  evaluate(relevant, { github: { event_name: eventName, run_attempt: attempt, event } }).coerceString() === 'true';

const pr = (body) => ({ number: 7, body });
const edit = (from, to) => ({ action: 'edited', changes: { body: { from } }, pull_request: pr(to) });
const label = (action, name) => ({ action, label: { name }, pull_request: pr('') });

const pending = '## Status\n\n- /code-review: pending\n';
const marks = {
  'an approval': '- /code-review: approved on abc1234',
  'changes requested': '- /code-review (agent x): Changes Requested on abc1234',
  blockers: '- /code-review: blockers on abc1234.',
  'a fix check': '- Lead: fixes checked on abc1234',
  "Jordan's OK": '- Jordan: OK on abc1234 (Orca item 3)',
  'an open question': '## Needs your call\n\n- [ ] Ship it?',
};

for (const action of ['opened', 'reopened', 'synchronize', 'some_new_action']) {
  check(`${action} runs`, runs({ action, pull_request: pr(pending) }), true);
}
for (const action of ['ready_for_review', 'converted_to_draft']) {
  check(`${action} is skipped`, runs({ action, pull_request: pr(marks['an approval']) }), false);
}
for (const action of ['labeled', 'unlabeled']) {
  for (const name of ['agent-reviewed', 'jordan-reviewed', 'curated']) {
    check(`${action} ${name} runs`, runs(label(action, name)), true);
  }
  check(`${action} another label is skipped`, runs(label(action, 'dependencies')), false);
}

const marked = `${pending}${marks['an approval']}`;
check('a title edit is skipped', runs({ action: 'edited', changes: { title: { from: 'Old' } }, pull_request: pr(marked) }), false);
check('a new base runs', runs({ action: 'edited', changes: { base: { ref: { from: 'x' } } }, pull_request: pr(pending) }), true);
check('a body edit with no marks or questions is skipped', runs(edit(`One.\n${pending}`, `Two.\n${pending}`)), false);
check('a first body with no marks is skipped', runs(edit(null, pending)), false);
check('an emptied body with no marks is skipped', runs(edit(pending, null)), false);
for (const [name, line] of Object.entries(marks)) {
  check(`adding ${name} runs`, runs(edit(pending, `${pending}${line}`)), true);
  check(`removing ${name} runs`, runs(edit(`${pending}${line}`, pending)), true);
}
check('emptying a marked body runs', runs(edit(marked, null)), true);
check('braces in a body are taken as text', runs(edit('{0} {x} }}', `{1} ${marks['an approval']}`)), true);

check('a re-run of a skipped event runs', runs({ action: 'ready_for_review', pull_request: pr('') }, { attempt: '2' }), true);
check('a push is skipped', runs({ ref: 'refs/heads/master' }, { eventName: 'push' }), false);
check('a re-run push is skipped', runs({}, { eventName: 'push', attempt: '2' }), false);

// A repo that requires the check reports it on every pull request event,
// since GitHub reads it only from the newest run.
const requiredDefault = expression('\n      required:');
const required = (repository) => evaluate(requiredDefault, { github: { event: { repository } } }).coerceString();
check('a public repo reports every event', required({ private: false }), 'true');
check('a private repo skips what it can', required({ private: true }), 'false');

// The text after `key` on its line, in the reviews-complete job.
const job = workflow.slice(workflow.indexOf('\n  reviews-complete:'), workflow.indexOf('\n  recheck-open-prs:'));
function line(key) {
  const found = job.split('\n').filter((text) => text.trim().startsWith(`${key}: `));
  if (found.length !== 1) throw new Error(`${found.length} lines for ${key}`);
  return found[0].trim().slice(key.length + 2);
}
// A value as Actions reads it: text, with each `${{ }}` evaluated.
const value = (key, context) =>
  line(key).replace(/\$\{\{(.*?)\}\}/g, (_, source) => evaluate(source, context).coerceString());

// A skipped check counts as passed, so its name must never be the required
// one; nor may it share a real run's concurrency group.
for (const eventName of ['pull_request_target', 'push']) {
  for (const isRequired of [true, false]) {
    for (const isRelevant of eventName === 'push' ? [false] : [true, false]) {
      const context = {
        inputs: { required: isRequired, relevant: isRelevant },
        github: {
          event_name: eventName,
          repository: 'o/r',
          run_id: '99',
          event: eventName === 'push' ? {} : { pull_request: { number: 7 } },
        },
      };
      const want = eventName === 'pull_request_target' && (isRequired || isRelevant);
      const when = `${eventName}, ${isRequired ? '' : 'not '}required, ${isRelevant ? '' : 'not '}relevant`;
      check(`${when}: the job ${want ? 'runs' : 'is skipped'}`, evaluate(line('if'), context).coerceString(), String(want));
      check(`${when}: its name`, value('name', context), want ? 'Reviews Complete' : 'Not Needed');
      check(`${when}: its group`, value('group', context), `review-marks-o/r-${want ? '7' : '99'}`);
      check(`${when}: cancels an older run`, value('cancel-in-progress', context), String(!isRequired));
      // GitHub rejects `max` together with cancel-in-progress.
      check(`${when}: its queue`, value('queue', context), isRequired ? 'max' : 'single');
    }
  }
}
// GitHub shows a skipped job's name expression as written.
check('an unevaluated name is another name too', /^(\$\{\{)?\s*Reviews Complete/.test(line('name')), false);

console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
