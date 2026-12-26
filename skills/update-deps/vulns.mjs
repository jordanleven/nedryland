// Does the work of vulns.sh, which documents it. Runs on Node 14.14 and later,
// with no dependencies.
import { spawn } from 'child_process';
import fs from 'fs';
import os from 'os';
import path from 'path';
import { fileURLToPath } from 'url';

const TIMEOUT = Number(process.env.UPDATE_DEPS_TIMEOUT) || 60;
const SEVERITIES = ['critical', 'high', 'unknown', 'medium', 'low'];

// Advisories and pull requests are written by strangers, so print them as
// one short line with nothing a terminal would act on.
const clean = (text, max = 110) => {
  const line = String(text == null ? '' : text).replace(/[\p{C}\p{Z}\s]+/gu, ' ').trim();
  return line.length > max ? `${line.slice(0, max - 3)}...` : line;
};
const unique = (list) => [...new Set(list)];
const plural = (n, one, many = `${one}s`) => `${n} ${n === 1 ? one : many}`;

// ---- Running commands ----

function run(command, args, { cwd = '.' } = {}) {
  return new Promise((resolve) => {
    // Its own process group, so a timeout also stops what it started.
    const child = spawn(command, args, { cwd, detached: true, stdio: ['ignore', 'pipe', 'pipe'] });
    const out = [];
    const err = [];
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      try { process.kill(-child.pid, 'SIGKILL'); } catch { /* already gone */ }
    }, TIMEOUT * 1000);
    child.stdout.on('data', (data) => out.push(data));
    child.stderr.on('data', (data) => err.push(data));
    const done = (code, failure) => {
      clearTimeout(timer);
      resolve({
        code,
        out: Buffer.concat(out).toString(),
        err: Buffer.concat(err).toString(),
        failure: timedOut ? `timed out after ${TIMEOUT}s` : failure,
      });
    };
    child.on('error', (error) => done(null, error.code === 'ENOENT' ? `${command} isn't installed` : error.message));
    child.on('close', (code) => done(code));
  });
}

const lastLine = (text) => text.trim().split('\n').pop();
class NotRun extends Error {}

// Every JSON value in a text that may hold several, one after another: gh
// prints one per page, yarn one per line, and govulncheck a stream.
function jsonValues(text) {
  try { return [JSON.parse(text)]; } catch { /* several, or none */ }
  const values = [];
  let depth = 0;
  let start = -1;
  let quoted = false;
  for (let i = 0; i < text.length; i += 1) {
    const char = text[i];
    if (quoted) {
      if (char === '\\') i += 1;
      else if (char === '"') quoted = false;
    } else if (char === '"') quoted = depth > 0;
    else if (char === '{' || char === '[') {
      if (depth === 0) start = i;
      depth += 1;
    } else if ((char === '}' || char === ']') && depth > 0) {
      depth -= 1;
      if (depth === 0) values.push(JSON.parse(text.slice(start, i + 1)));
    }
  }
  if (depth) throw new Error('cut off');
  return values;
}

function parsed(result) {
  if (result.failure) throw new NotRun(result.failure);
  try {
    const values = jsonValues(result.out);
    if (values.length) return values;
  } catch { /* fall through */ }
  if (/^\s*[{[]/.test(result.out)) throw new NotRun('its output was cut off');
  throw new NotRun(clean(lastLine(result.err) || lastLine(result.out)) || `exited with ${result.code} and no result`);
}

async function gh(args) {
  const result = await run('gh', args);
  if (result.failure) throw new NotRun(result.failure);
  if (result.code === 0) return parsed(result);
  let message = lastLine(result.err.trim().split('\n')[0]);
  try { message = jsonValues(result.out).pop().message || message; } catch { /* keep gh's own */ }
  throw new NotRun(clean(message) || `gh exited with ${result.code}`);
}

// ---- Versions ----

function parseVersion(text) {
  const match = /^[v=\s]*(\d+(?:\.\d+)*)(?:[-.]?([a-z][\w.-]*|\d[\w.-]*))?(?:\+.*)?$/i.exec(String(text).trim());
  return match && { numbers: match[1].split('.').map(Number), pre: match[2] || '' };
}

function compare(a, b) {
  const [x, y] = [parseVersion(a), parseVersion(b)];
  if (!x || !y) return null;
  for (let i = 0; i < Math.max(x.numbers.length, y.numbers.length); i += 1) {
    const difference = (x.numbers[i] || 0) - (y.numbers[i] || 0);
    if (difference) return Math.sign(difference);
  }
  if (x.pre === y.pre) return 0;
  // Composer's "-p3" and Python's ".post1" come after the plain version.
  // Any other suffix comes before it.
  const rank = ({ pre }) => (/^(p|pl|patch|post)[.-]?\d*$/i.test(pre) ? 1 : -!!pre);
  if (rank(x) !== rank(y)) return Math.sign(rank(x) - rank(y));
  return Math.sign(x.pre.localeCompare(y.pre, 'en', { numeric: true }));
}

const highest = (versions) => versions.reduce((a, b) => (compare(a, b) >= 0 ? a : b));
const major = (version) => (parseVersion(version) || { numbers: [] }).numbers[0];

// Whether a version comes before the one after a partial version: before 3 for
// "2", or 1.3 for "1.2". 3.0.0-beta counts as 3, not as before it. A full
// version has no "after", unless it's cut to the parts to keep.
function beforeNext(version, partial, kept) {
  const next = /^v?\d+(\.\d+)*$/.test(partial) && partial.replace(/^v/, '').split('.').map(Number);
  if (!next || (!kept && next.length > 2)) return false;
  next[next.length - 1] += 1;
  return compare(parseVersion(version).numbers.join('.'), next.join('.')) < 0;
}

// Whether a range allows a version: true, false, or null when it can't tell
// (a git URL, a tag, a branch). Covers npm's and Composer's ranges and the
// ones advisories use. `~1.2` stops at 1.3 in npm but at 2.0 in Composer.
function allows(range, version, ecosystem) {
  const text = String(range).trim().replace(/^npm:(@?[^@]+)@/, '');
  if (!parseVersion(version)) return null;
  const answers = text.split(/\|\|?/).map((part) => {
    const hyphen = /^\s*(\S+)\s+-\s+(\S+)\s*$/.exec(part);
    // An upper end of "2" takes in all of 2.x, in npm and Composer alike.
    if (hyphen) return compare(version, hyphen[1]) >= 0 && (compare(version, hyphen[2]) <= 0 || beforeNext(version, hyphen[2]));
    const comparators = part.replace(/([<>=~^!]+)\s+/g, '$1').split(/[\s,]+/).filter(Boolean);
    const results = comparators.map((comparator) => {
      const match = /^(>=|<=|!=|==?|>|<|\^|~>?|)v?(\d+(?:\.\d+)*)?((?:\.[x*])+|[x*])?([-+@].+|\.?[a-z].*)?$/i.exec(comparator);
      if (!match || (!match[2] && !match[3])) return null;
      const [, operator, digits, wild, suffix] = match;
      if (!digits) return true;
      const wanted = digits + (suffix && !suffix.startsWith('@') ? suffix : '');
      const order = compare(version, wanted);
      if (order === null) return null;
      const parts = digits.split('.').map(Number);
      const below = (kept) => order >= 0 && beforeNext(version, parts.slice(0, kept).join('.'), kept);
      // npm reads "1.2" as all of 1.2.x, so ">1.2" starts at 1.3.0.
      const whole = ecosystem === 'npm' && !suffix && beforeNext(version, digits);
      switch (operator) {
        case '>=': return order >= 0;
        case '<=': return order <= 0 || whole;
        case '>': return order > 0 && !whole;
        case '<': return order < 0;
        case '!=': return order !== 0;
        case '^': {
          const first = parts.findIndex((number) => number > 0);
          return below(first < 0 ? parts.length : first + 1);
        }
        case '~':
        case '~>':
          return below(ecosystem === 'npm' ? Math.min(2, parts.length) : Math.max(1, parts.length - 1));
        default:
          // npm reads a bare "1.2" as 1.2.x. Composer reads it as 1.2.0.
          return wild || (ecosystem === 'npm' && !operator && parts.length < 3) ? below(parts.length) : order === 0;
      }
    });
    if (results.includes(false)) return false;
    return results.includes(null) ? null : true;
  });
  if (answers.includes(true)) return true;
  return answers.includes(null) ? null : false;
}

// ---- Lockfiles ----
//
// Each reader returns every installed package as
//   { name, version, dev, direct, wantedBy: [{ name, version, range, root }] }
// where dev is true when it's only for development, as shipped-deps-changed.sh
// decides it. A reader marked `partial` may leave out some that are
// installed. dev and direct are null when the lockfile doesn't say, and
// wantedBy when the reader doesn't work it out.

function npmPackages(lock, manifest) {
  let entries = lock.packages;
  if (!entries) {
    // v1 lockfiles nest "dependencies".
    entries = { '': manifest || {} };
    const walk = (dependencies, prefix) => {
      for (const [name, info] of Object.entries(dependencies || {})) {
        const at = `${prefix}node_modules/${name}`;
        entries[at] = { ...info, dependencies: info.requires };
        walk(info.dependencies, `${at}/`);
      }
    };
    walk(lock.dependencies, '');
  }
  const packages = new Map();
  for (const [at, info] of Object.entries(entries)) {
    if (!at.includes('node_modules/') || info.link) continue;
    packages.set(at, {
      name: info.name || at.replace(/^.*node_modules\//, ''), version: info.version, dev: !!info.dev, direct: false, wantedBy: [],
    });
  }
  for (const [at, info] of Object.entries(entries)) {
    // A workspace's own package.json counts as the project's, like the root.
    const root = !at.includes('node_modules/');
    const wants = {
      ...info.peerDependencies, ...info.optionalDependencies, ...(root ? info.devDependencies : {}), ...info.dependencies,
    };
    for (const [name, range] of Object.entries(wants)) {
      for (let from = at; ; from = from.slice(0, Math.max(0, from.lastIndexOf('/')))) {
        const found = packages.get(`${from ? `${from}/` : ''}node_modules/${name}`);
        if (found) {
          if (root) found.direct = true;
          const parent = packages.get(at);
          found.wantedBy.push(root ? { root, name: at || 'package.json', range }
            : { root, name: parent ? parent.name : at, version: info.version, range });
          break;
        }
        if (!from) break;
      }
    }
  }
  return [...packages.values()];
}

function composerPackages(lock, manifest) {
  const packages = [
    ...(lock.packages || []).map((info) => ({ info, dev: false })),
    ...(lock['packages-dev'] || []).map((info) => ({ info, dev: true })),
  ];
  const root = { ...manifest.require, ...manifest['require-dev'] };
  return packages.map(({ info, dev }) => ({
    name: info.name.toLowerCase(),
    version: info.version,
    dev,
    direct: info.name in root,
    wantedBy: [
      ...(info.name in root ? [{ root: true, name: 'composer.json', range: root[info.name] }] : []),
      ...packages.filter(({ info: other }) => other.require && info.name in other.require)
        .map(({ info: other }) => ({ root: false, name: other.name, version: other.version, range: other.require[info.name] })),
    ],
  }));
}

const plain = (name, version, dev = null, direct = null) => ({ name, version, dev, direct, wantedBy: null });
const matches = (text, pattern) => [...text.matchAll(pattern)];

// yarn.lock and pnpm-lock.yaml say what's installed. package.json says which
// of those are the project's own, which is all there is to tell dev from not.
// In a project with workspaces, one it doesn't name may be a workspace's own.
function withManifest(packages, manifest, workspaces = !!manifest.workspaces) {
  const { dependencies = {}, optionalDependencies = {}, devDependencies = {} } = manifest;
  const named = (wants, name) => name in wants || Object.values(wants).some((range) => String(range).startsWith(`npm:${name}@`));
  return packages.map((entry) => {
    const ships = named(dependencies, entry.name) || named(optionalDependencies, entry.name);
    const direct = ships || named(devDependencies, entry.name) || (workspaces ? null : false);
    return { ...entry, direct, dev: ships ? false : null };
  });
}
// The folders a pnpm lockfile covers, the root's being ".".
const pnpmFolders = (text) => matches((text.split(/^importers:$/m)[1] || '').split(/^\S/m)[0], /^ {2}'?([^\s'][^:']*)'?:/gm)
  .map(([, folder]) => folder);
const pythonName = (name) => name.toLowerCase().replace(/[-_.]+/g, '-');

function goPackages(text) {
  const required = [];
  const replaced = [];
  let block = '';
  for (const line of text.split('\n')) {
    const [code, comment = ''] = line.split('//');
    const words = code.trim().split(/\s+/);
    if (words[1] === '(') [block] = words;
    else if (words[0] === ')') block = '';
    else {
      const kind = block || words.shift();
      if (kind === 'require' && words[1]) required.push(plain(words[0], words[1], null, !comment.includes('indirect')));
      if (kind === 'replace') replaced.push(words);
    }
  }
  return required.map((entry) => {
    const words = replaced.find((other) => other[0] === entry.name && (other[1] === '=>' || other[1] === entry.version));
    if (!words) return entry;
    // Replaced by a folder, it has no version.
    const [name, version] = words.slice(words.indexOf('=>') + 1);
    return version ? { ...entry, name, version } : { ...entry, version: undefined };
  });
}

// Files that list dependencies but that no audit here reads.
const UNAUDITED = /(^|\/)(poetry\.lock|uv\.lock|pdm\.lock|pylock[\w.-]*\.toml|bun\.lockb?|npm-shrinkwrap\.json|Cargo\.lock|mix\.lock|pubspec\.lock|Podfile\.lock|Package\.resolved|packages\.lock\.json|gradle\.lockfile|pom\.xml|build\.gradle(\.kts)?|[^/]*\.csproj|(?!requirements\.txt$)[^/]*requirements[^/]*\.txt|requirements\/[^/]*\.txt)$/i;

const LOCKFILES = {
  'package-lock.json': {
    ecosystem: 'npm', manifest: 'package.json', tool: 'npm audit',
    read: (text, manifest) => npmPackages(JSON.parse(text), manifest),
  },
  'yarn.lock': {
    ecosystem: 'npm', manifest: 'package.json', tool: 'yarn audit',
    read: (text, manifest) => withManifest(
      // An alias is "old-map@npm:map@^1.0.0". What's installed is map.
      matches(text, /^"?(@?[^@\s"]+)@(?:npm:(@?[^@\s"]+)@)?[^\n]*:\n {2}version:? "?([^"\s]+)/gm)
        .filter(([, , , version]) => version !== '0.0.0-use.local').map(([, name, real, version]) => plain(real || name, version)), manifest),
  },
  'pnpm-lock.yaml': {
    ecosystem: 'npm', manifest: 'package.json', tool: 'pnpm audit',
    read: (text, manifest) => withManifest(
      matches(text.split(/^packages:$/m)[1] || '', /^ {2}'?\/?(@?[^@\s'/]+(?:\/[^@\s'/]+)?)[@/](\d[^\s:'(_]*)[^\n]*:$/gm)
        .map(([, name, version]) => plain(name, version)), manifest, pnpmFolders(text).length > 1),
  },
  'composer.lock': {
    ecosystem: 'composer', manifest: 'composer.json', tool: 'composer audit',
    read: (text, manifest) => composerPackages(JSON.parse(text), manifest),
  },
  'Pipfile.lock': {
    ecosystem: 'pip', tool: 'pip-audit',
    // One from git, a URL or a folder has no version.
    read: (text) => {
      const lock = JSON.parse(text);
      return ['default', 'develop'].flatMap((section) => Object.entries(lock[section] || {})
        .filter(([name]) => !(section === 'develop' && lock.default && name in lock.default))
        .map(([name, info]) => plain(pythonName(name), info.version && info.version.replace(/^==/, ''), section === 'develop')));
    },
  },
  'requirements.txt': {
    ecosystem: 'pip', tool: 'pip-audit', partial: true,
    // An unpinned one is installed too, at a version the file doesn't say.
    read: (text) => matches(text, /^([\w.-]+)(?:\[[^\]]*\])?[ \t]*(?:==[ \t]*([^\s;#\\,]+))?/gm)
      .filter(([, name]) => !name.startsWith('-')).map(([, name, version]) => plain(pythonName(name), version)),
  },
  'go.mod': {
    ecosystem: 'go', tool: 'govulncheck', partial: true, read: goPackages,
  },
  'Gemfile.lock': {
    ecosystem: 'rubygems', tool: 'bundle-audit',
    read: (text) => {
      const direct = matches((text.split(/^DEPENDENCIES$/m)[1] || '').split(/^\S/m)[0], /^ {2}([\w.-]+)/gm).map(([, name]) => name);
      // A gem built for one platform is "1.13.10-x86_64-linux".
      return unique(matches(text, /^ {4}([\w.-]+) \(([^)\s-]+)[^)\s]*\)$/gm).map(([, name, version]) => `${name} ${version}`))
        .map((gem) => gem.split(' ')).map(([name, version]) => plain(name, version, null, direct.includes(name)));
    },
  },
};
const sameEcosystem = (name) => ({ gomod: 'go', golang: 'go' }[name] || name);
const packageName = (ecosystem, name) => {
  if (ecosystem === 'pip') return pythonName(name);
  return ecosystem === 'composer' ? name.toLowerCase() : name;
};

function readLockfile(file, read) {
  const kind = LOCKFILES[path.basename(file)];
  let manifest = {};
  if (kind.manifest) {
    try { manifest = JSON.parse(read(path.join(path.dirname(file), kind.manifest))) || {}; } catch { /* do without */ }
  }
  return { packages: kind.read(read(file), manifest), manifest };
}

// ---- Audits ----
//
// Each returns advisories as { name, ids, severity, title, ranges }, with
// ranges [{ range, fixed }] and fixed null when the audit doesn't name one.

const SEVERITY_NAMES = { moderate: 'medium', info: 'low', none: 'unknown' };
const severity = (name) => {
  const lower = String(name || '').toLowerCase();
  const known = SEVERITY_NAMES[lower] || lower;
  return SEVERITIES.includes(known) ? known : 'unknown';
};
const idsIn = (...texts) => unique(texts.filter(Boolean).join(' ')
  .match(/GHSA(?:-[\da-z]{4}){3}|CVE-\d{4}-\d+|PYSEC-\d{4}-\d+|GO-\d{4}-\d+/gi) || [])
  .map((id) => (/^ghsa/i.test(id) ? `GHSA${id.slice(4).toLowerCase()}` : id.toUpperCase()))
  .sort((a, b) => b.startsWith('GHSA') - a.startsWith('GHSA'));

// "<1.2.3" says the fix is 1.2.3. "<=1.2.2" doesn't say what came next.
const splitRanges = (text) => String(text).split(/\|\|?/).map((part) => {
  const below = /(?:^|[\s,])<\s*([^\s,=]+)/.exec(part);
  return { range: part.trim(), fixed: below ? below[1] : null };
});

function npmStyle(advisories) {
  return Object.values(advisories).map((advisory) => {
    const patched = /^>=\s*(\S+)$/.exec(advisory.patched_versions || '');
    const ranges = splitRanges(advisory.vulnerable_versions);
    return {
      name: advisory.module_name,
      ids: idsIn(advisory.github_advisory_id, advisory.url, ...(advisory.cves || [])),
      severity: severity(advisory.severity),
      title: advisory.title,
      ranges: patched && ranges.length === 1 ? [{ ...ranges[0], fixed: patched[1] }] : ranges,
    };
  });
}

function jsAuditFailure(result, answer) {
  const error = answer && (answer.error || (answer.type === 'error' && { summary: answer.data }));
  const text = (error && (error.summary || error.message || error.code)) || (answer && answer.message)
    || lastLine(result.err);
  return new NotRun(clean(text) || `exited with ${result.code} and no result`);
}

// What an audit found, marked when it couldn't look at everything.
const incomplete = (missed, advisories) => (missed ? Object.assign(advisories, { missed }) : advisories);

const AUDITS = {
  async 'npm audit'(cwd) {
    const result = await run('npm', ['audit', '--json', '--package-lock-only', '--include=dev', '--include=optional', '--include=peer'], { cwd });
    const [answer] = parsed(result);
    if (answer.error) throw jsAuditFailure(result, answer);
    if (answer.advisories) return npmStyle(answer.advisories);
    if (!answer.vulnerabilities) throw jsAuditFailure(result, answer);
    // A string in "via" only says which other package is to blame.
    const via = Object.values(answer.vulnerabilities).flatMap((entry) => entry.via.filter((item) => typeof item === 'object'));
    const seen = new Set();
    return via.filter((item) => {
      const key = `${item.name} ${item.source} ${item.range}`;
      return !seen.has(key) && seen.add(key);
    }).map((item) => ({
      name: item.name, ids: idsIn(item.url), severity: severity(item.severity), title: item.title, ranges: splitRanges(item.range),
    }));
  },

  async 'yarn audit'(cwd, file) {
    if (/^__metadata:/m.test(fs.readFileSync(file, 'utf8'))) {
      const result = await run('yarn', ['npm', 'audit', '--all', '--recursive', '--json'], { cwd });
      if (result.failure) throw new NotRun(result.failure);
      if (result.code === 0 && !result.out.trim()) return [];
      const values = parsed(result);
      if (values[0].advisories) return npmStyle(values[0].advisories);
      if (!values.every((value) => value.value && value.children)) throw jsAuditFailure(result, values[0]);
      // Without a URL it's a deprecation notice, not an advisory.
      return values.filter(({ children }) => children.URL).map(({ value, children }) => ({
        name: value,
        ids: idsIn(children.URL),
        severity: severity(children.Severity),
        title: children.Issue,
        ranges: splitRanges(children['Vulnerable Versions']),
      }));
    }
    const result = await run('yarn', ['audit', '--json'], { cwd });
    const values = parsed(result);
    // The summary comes last, so without it the list may be cut short.
    if (!values.some((value) => value.type === 'auditSummary')) {
      throw jsAuditFailure(result, values.find((value) => value.type === 'error'));
    }
    const advisories = values.filter((value) => value.type === 'auditAdvisory').map((value) => value.data.advisory);
    return npmStyle(Object.fromEntries(advisories.map((advisory) => [advisory.id, advisory])));
  },

  async 'pnpm audit'(cwd) {
    const result = await run('pnpm', ['audit', '--json'], { cwd });
    const [answer] = parsed(result);
    if (!answer.advisories) throw jsAuditFailure(result, answer);
    return npmStyle(answer.advisories);
  },

  async 'composer audit'(cwd) {
    // Plugins are the project's own code, and an audit doesn't need them.
    const result = await run('composer', ['audit', '--locked', '--format=json', '--no-interaction', '--no-plugins'], { cwd });
    const [answer] = parsed(result);
    if (!answer.advisories) throw new NotRun(clean(lastLine(result.err)) || `exited with ${result.code} and no result`);
    const unreachable = answer['unreachable-repositories'] || [];
    const missed = unreachable.length && clean(`couldn't reach ${unreachable.join(', ')}`);
    return incomplete(missed, Object.values(answer.advisories).flatMap((list) => Object.values(list)).map((advisory) => ({
      name: advisory.packageName.toLowerCase(),
      ids: idsIn(advisory.cve, advisory.link, ...(advisory.sources || []).map((source) => source.remoteId)),
      severity: severity(advisory.severity),
      title: advisory.title,
      ranges: splitRanges(advisory.affectedVersions),
    })));
  },

  async 'pip-audit'(cwd, file, packages) {
    // --no-deps and --disable-pip keep it from installing, and so running,
    // any package. They need every version pinned.
    let list = path.basename(file);
    let folder;
    if (list === 'Pipfile.lock') {
      folder = fs.mkdtempSync(path.join(os.tmpdir(), 'vulns-'));
      list = path.join(folder, 'requirements.txt');
      fs.writeFileSync(list, packages.filter(({ version }) => version).map(({ name, version }) => `${name}==${version}\n`).join(''));
    }
    try {
      const result = await run('pip-audit', ['-r', list, '-f', 'json', '--no-deps', '--disable-pip', '--progress-spinner', 'off'], { cwd });
      const [answer] = parsed(result);
      if (!answer.dependencies) throw new NotRun(clean(lastLine(result.err)));
      const skipped = answer.dependencies.filter((entry) => entry.skip_reason);
      const versionless = folder ? packages.filter(({ version }) => !version).map(({ name }) => name) : [];
      const missed = clean([
        skipped.length && `skipped ${skipped.map((entry) => entry.name).join(', ')}: ${skipped[0].skip_reason}`,
        versionless.length && `can't look up ${versionless.join(', ')}, which the lockfile gives no version`,
      ].filter(Boolean).join('; '));
      return incomplete(missed, answer.dependencies.flatMap(({ name, version, vulns = [] }) => vulns.map((vuln) => ({
        name: pythonName(name),
        ids: idsIn(vuln.id, ...(vuln.aliases || [])),
        severity: 'unknown',
        title: vuln.description,
        ranges: [{ range: `=${version}`, fixed: lowestAbove(version, vuln.fix_versions || []) }],
      }))));
    } finally {
      if (folder) fs.rmSync(folder, { recursive: true });
    }
  },

  async govulncheck(cwd) {
    const result = await run('govulncheck', ['-format', 'json', './...'], { cwd });
    if (result.failure) throw new NotRun(result.failure);
    if (result.code !== 0) throw new NotRun(clean(lastLine(result.err)) || `exited with ${result.code}`);
    const values = parsed(result);
    const details = new Map(values.filter((value) => value.osv).map((value) => [value.osv.id, value.osv]));
    const seen = new Set();
    return values.filter((value) => value.finding).map((value) => value.finding).filter((finding) => {
      const key = `${finding.osv} ${finding.trace[0].module}`;
      return !seen.has(key) && seen.add(key);
    }).map((finding) => {
      const osv = details.get(finding.osv) || {};
      return {
        name: finding.trace[0].module,
        ids: idsIn(finding.osv, ...(osv.aliases || [])),
        severity: 'unknown',
        title: osv.summary,
        // Go's own library isn't in go.mod, so say which version it found.
        found: finding.trace[0].version,
        ranges: [{ range: `=${finding.trace[0].version}`, fixed: finding.fixed_version || null }],
      };
    });
  },

  async 'bundle-audit'(cwd) {
    const result = await run('bundle-audit', ['check', '--update', '--quiet', '--format', 'json'], { cwd });
    const answer = parsed(result).find((value) => value.results);
    if (!answer) throw new NotRun(clean(lastLine(result.err)) || `exited with ${result.code} and no result`);
    return answer.results.filter((entry) => entry.advisory).map(({ gem, advisory }) => ({
      name: gem.name,
      ids: idsIn(advisory.id, advisory.url, advisory.ghsa && `GHSA-${advisory.ghsa}`, advisory.cve && `CVE-${advisory.cve}`),
      severity: severity(advisory.criticality),
      title: advisory.title,
      ranges: [{
        range: `=${gem.version}`,
        // One may be "~> 5.2.4, >= 5.2.4.3", where 5.2.4 isn't enough.
        fixed: lowestAbove(gem.version, (advisory.patched_versions || []).flatMap((range) => (range.match(/\d[\w.]*/g) || [])
          .filter((version) => allows(range, version, 'rubygems')))),
      }],
    }));
  },
};

function lowestAbove(version, candidates) {
  const above = candidates.filter((candidate) => compare(candidate, version) > 0);
  return above.length ? above.reduce((a, b) => (compare(a, b) <= 0 ? a : b)) : null;
}

// ---- GitHub ----

async function alerts() {
  const pages = await gh(['api', '--paginate', 'repos/{owner}/{repo}/dependabot/alerts?state=open,dismissed,auto_dismissed&per_page=100']);
  return pages.flat().map((alert) => {
    const { package: { ecosystem, name } } = alert.dependency;
    const affected = (alert.security_advisory.vulnerabilities || [])
      .filter((entry) => entry.package.name === name && entry.package.ecosystem === ecosystem);
    const kind = sameEcosystem(ecosystem);
    return {
      number: alert.number,
      state: alert.state,
      reason: alert.dismissed_reason,
      ecosystem: kind,
      name: packageName(kind, name),
      manifest: alert.dependency.manifest_path,
      dev: { development: true, runtime: false }[alert.dependency.scope],
      direct: { direct: true, transitive: false }[alert.dependency.relationship],
      ids: idsIn(...(alert.security_advisory.identifiers || []).map((id) => id.value), alert.security_advisory.ghsa_id),
      severity: severity(alert.security_vulnerability.severity),
      title: alert.security_advisory.summary,
      ranges: (affected.length ? affected : [alert.security_vulnerability]).map((entry) => ({
        range: entry.vulnerable_version_range,
        fixed: entry.first_patched_version ? entry.first_patched_version.identifier : null,
        none: !entry.first_patched_version,
      })),
    };
  });
}

const ended = (entry) => `${clean(entry.conclusion)} on ${entry.created_at.slice(0, 10)}: ${clean(entry.html_url, 200)}`;

// Some audits give only the vulnerable versions, or no severity. GitHub's
// public advisory has both.
async function lookUp(findings) {
  const wanted = findings.filter((entry) => entry.ids[0] && entry.ids[0].startsWith('GHSA')
    && (entry.severity === 'unknown' || entry.ranges.some((range) => !range.fixed && !range.none)));
  const ids = unique(wanted.map((entry) => entry.ids[0]));
  const found = new Map();
  let failure;
  const worker = async () => {
    while (ids.length) {
      const id = ids.pop();
      try { found.set(id, (await gh(['api', `advisories/${id}`]))[0]); } catch (error) { failure = error; }
    }
  };
  await Promise.all(Array.from({ length: 8 }, worker));
  for (const finding of wanted) {
    const advisory = found.get(finding.ids[0]);
    if (!advisory) continue;
    const affected = advisory.vulnerabilities.filter((entry) => sameEcosystem(entry.package.ecosystem) === finding.ecosystem
      && packageName(finding.ecosystem, entry.package.name) === finding.name);
    if (finding.severity === 'unknown') finding.severity = severity(advisory.severity);
    if (affected.length && finding.ranges.some((range) => !range.fixed)) {
      finding.ranges = affected.map((entry) => ({
        range: entry.vulnerable_version_range, fixed: entry.first_patched_version || null, none: !entry.first_patched_version,
      }));
    }
  }
  if (failure) throw failure;
  return found.size;
}

// The newest run of each of Dependabot's update jobs.
async function dependabotRuns() {
  const pages = await gh(['api', '--paginate', 'repos/{owner}/{repo}/actions/workflows?per_page=100']);
  const workflow = pages.flatMap((page) => page.workflows).find((entry) => /^dynamic\/dependabot\//.test(entry.path));
  if (!workflow) return [];
  const [{ workflow_runs: runs }] = await gh(['api', `repos/{owner}/{repo}/actions/workflows/${workflow.id}/runs?status=completed&per_page=100`]);
  const newest = new Map();
  for (const entry of [...runs].sort((a, b) => b.created_at.localeCompare(a.created_at))) {
    const job = entry.display_title.replace(/ - Update #\d+$/, '');
    if (!newest.has(job)) newest.set(job, { ...entry, job, names: (/ for (.+)$/.exec(job) || ['', ''])[1].split(', ').filter(Boolean) });
  }
  return [...newest.values()];
}

// Each open pull request that changes a lockfile, with a reader for the files
// at its head and where it left the checked-out branch.
async function pullRequests(files) {
  const [[list], [repo]] = await Promise.all([
    gh(['pr', 'list', '--state', 'open', '--limit', '200', '--json', 'number,author,headRefOid,baseRefName,isCrossRepository']),
    gh(['repo', 'view', '--json', 'defaultBranchRef']),
  ]);
  // Alerts are about the default branch, so only a PR into it is a fix. Anyone
  // can open one from a fork, so those don't count.
  const ours = list.filter((pr) => !pr.isCrossRepository && pr.baseRefName === repo.defaultBranchRef.name);
  if (!ours.length) return [];
  const git = async (...args) => {
    const result = await run('git', args);
    if (result.failure || result.code !== 0) throw new NotRun(clean(result.failure || lastLine(result.err)) || `git ${args[0]} failed`);
    return result.out;
  };
  await git('fetch', '--quiet', '--no-write-fetch-head', 'origin', ...ours.map((pr) => `refs/pull/${pr.number}/head`));
  const read = async (commit, file) => {
    const wanted = [file, ...(LOCKFILES[path.basename(file)].manifest ? [path.join(path.dirname(file), LOCKFILES[path.basename(file)].manifest)] : [])];
    const texts = new Map();
    for (const name of wanted) {
      const shown = await run('git', ['show', `${commit}:${name}`]);
      if (shown.code === 0) texts.set(name, shown.out);
      else if (name === file) throw new Error(`no ${file}`);
    }
    return readLockfile(file, (name) => texts.get(name)).packages;
  };
  const changed = await Promise.all(ours.map(async (pr) => {
    const base = (await git('merge-base', 'HEAD', pr.headRefOid)).trim();
    const names = (await git('diff', '--name-only', base, pr.headRefOid)).split('\n').filter((name) => files.includes(name));
    const locks = new Map();
    for (const name of names) {
      try { locks.set(name, { before: await read(base, name), after: await read(pr.headRefOid, name) }); } catch { /* new or gone */ }
    }
    return { number: pr.number, dependabot: /dependabot/.test(pr.author.login), locks };
  }));
  return changed.filter((pr) => pr.locks.size);
}

// ---- Putting it together ----

const vulnerable = (advisory, version, ecosystem) => advisory.ranges.some(({ range }) => allows(range, version, ecosystem) !== false);
const has = (packages, finding) => packages.some((entry) => entry.name === finding.name
  && vulnerable(finding, entry.version, finding.ecosystem));

// Whether a pull request's lockfile is clear of a finding. Some audits only say
// that the installed version is bad, so there it has to reach the fixed one.
// A copy that was never affected can stay where it is.
function clears(before, after, finding) {
  const exact = finding.ranges.every(({ range }) => /^=/.test(range));
  const reached = (version) => finding.ranges.some(({ fixed }) => fixed && compare(version, fixed) >= 0);
  const unaffected = before.filter((entry) => entry.name === finding.name && !has([entry], finding)).map((entry) => entry.version);
  return !has(after, finding) && (!exact || after.filter((entry) => entry.name === finding.name)
    .every((entry) => unaffected.includes(entry.version) || reached(entry.version)));
}

// The lowest version clear of every advisory that names a fix, starting from
// an installed one, and the advisories that still apply there: `none` have no
// fix yet, and for `unknown` no source named one that's high enough.
function target(version, advisories, ecosystem) {
  let fixed = null;
  const at = () => fixed || version;
  const rangeAt = ({ ranges }) => ranges.find((entry) => allows(entry.range, at(), ecosystem) !== false);
  // The fix for one advisory may itself be in another's range, so go again
  // from there. Each pass goes higher, so it ends.
  for (;;) {
    const higher = advisories.map(rangeAt).filter((range) => range && range.fixed
      && (!parseVersion(at()) || compare(range.fixed, at()) > 0)).map((range) => range.fixed);
    if (!higher.length) break;
    fixed = highest(higher);
  }
  // Past its own fix, a range that can't be read no longer counts.
  const left = advisories.filter((entry) => {
    const range = rangeAt(entry);
    return range && !(range.fixed && fixed && allows(range.range, fixed, ecosystem) === null);
  });
  return { fixed, none: left.filter((entry) => rangeAt(entry).none), unknown: left.filter((entry) => !rangeAt(entry).none) };
}

function directParents(entry, packages) {
  const names = new Set();
  const seen = new Set([entry]);
  for (const current of seen) {
    for (const want of current.wantedBy || []) {
      if (want.root) { if (current !== entry) names.add(current.name); continue; }
      packages.filter((other) => other.name === want.name && other.version === want.version).forEach((other) => seen.add(other));
    }
  }
  return [...names].sort();
}

const MOST = 8; // advisories shown in full for one package
// Many titles start with the package's name, which is already on show.
const titleOf = ({ title, name }) => (String(title).startsWith(`${name}: `) ? String(title).slice(name.length + 2) : title);
const some = (list, max = 3) => list.slice(0, max).join(', ') + (list.length > max ? ` and ${list.length - max} more` : '');

function fixFor(group, version, lock) {
  if (group.ecosystem === 'go' && group.name === 'stdlib') return "update Go itself. This is this computer's Go, so check what builds the project";
  const { fixed, none, unknown } = target(version, group.advisories, group.ecosystem);
  const ids = (list) => some(list.map((entry) => entry.ids[0] || 'one with no ID'));
  if (!fixed && !unknown.length) return 'no fixed version yet';
  if (!fixed) return `look up the fixed version, which ${group.sources.join(' and ')} didn't give`;
  return [
    stepsTo(fixed, group, version, lock),
    none.length && `no fix yet for ${ids(none)}`,
    unknown.length && `look up the fixed version for ${ids(unknown)}`,
  ].filter(Boolean).join('; ');
}

function stepsTo(fixed, group, version, lock) {
  const entries = group.installed.filter((entry) => entry.version === version);
  if (!version) return `the version isn't pinned, so check it's at least ${clean(fixed, 40)}`;
  const wants = entries.flatMap((entry) => entry.wantedBy || []);
  const jump = major(fixed) !== major(version);
  if (!wants.length) return `update it${jump ? ', which crosses a MAJOR version' : ''}`;
  const overridden = JSON.stringify(lock.manifest.overrides || {});
  if (overridden.includes(`"${group.name}":`) || overridden.includes(`"${group.name}@`)) {
    return "raise its entry in package.json's overrides";
  }
  const blocked = wants.filter((want) => allows(want.range, fixed, group.ecosystem) !== true);
  if (!blocked.length) return 'refresh the lockfile: every range already allows it';
  const steps = [];
  const root = blocked.find((want) => want.root);
  if (root) steps.push(`${jump ? 'MAJOR update: ' : ''}change the range in ${root.name}, "${clean(root.range, 40)}"`);
  const parents = unique(blocked.filter((want) => !want.root).map((want) => `${want.name} ${want.version} (wants ${clean(want.range, 40)})`));
  if (parents.length) steps.push(`update what holds it back: ${some(parents)}`);
  return steps.join(', and ');
}

function describe(group, locks, runs, { covered, alertsRead }) {
  const lock = locks.get(group.manifest);
  const { installed } = group;
  const versions = unique(installed.map((entry) => entry.version)).sort((a, b) => compare(a, b) || 0);
  const devs = installed.map((entry) => entry.dev).filter((dev) => dev !== null);
  const dev = devs.length ? devs.every(Boolean) : group.dev;
  const known = installed.some((entry) => entry.direct !== null);
  const direct = known ? installed.some((entry) => entry.direct) : group.direct;
  const parents = lock ? unique(installed.flatMap((entry) => directParents(entry, lock.packages))) : [];
  const lines = [];
  const from = parents.length ? ` by ${some(parents)}` : ' by another package';
  const ships = { true: 'development only', false: 'ships' }[dev] || 'may ship (the lockfile doesn\'t say)';
  let how = direct ? 'direct' : `pulled in${from}`;
  if (direct && parents.length) how += `, also pulled in${from}`;
  if (direct === undefined) how = "can't tell whether it's direct";
  lines.push(`${ships}; ${how}; in ${clean(group.manifest)}`);
  for (const version of versions) {
    const { fixed } = target(version, group.advisories, group.ecosystem);
    const to = fixed ? clean(fixed, 40) : '?';
    lines.push(`${clean(version, 40) || 'unknown version'} -> ${to}${covered ? '' : `: ${fixFor(group, version, lock)}`}`);
  }
  if (!versions.length) {
    const fixes = unique(group.advisories.flatMap((entry) => entry.ranges.map((range) => range.fixed)).filter(Boolean));
    lines.push(`installed version unknown; fixed in ${clean(fixes.join(', ')) || 'no version yet'}`);
  }
  for (const advisory of group.advisories.slice(0, MOST)) {
    const number = advisory.alerts.length ? `alert ${advisory.alerts.map((n) => `#${n}`).join(', ')}` : `found by ${advisory.sources.join(', ')}${alertsRead ? ', not GitHub' : ''}`;
    const fixes = advisory.prs.length ? `; fixed by ${advisory.prs.map((pr) => `#${pr.number}`).join(', ')}` : '';
    lines.push(`${advisory.severity}  ${advisory.ids[0] || 'no ID'}  ${clean(titleOf(advisory), 80)} (${number}${fixes})`);
  }
  const rest = group.advisories.slice(MOST);
  if (rest.length) {
    lines.push(`and ${rest.length} more: ${rest.map((entry) => (entry.ids[0] || 'no ID')
      + (entry.alerts.length ? ` (alert ${entry.alerts.map((n) => `#${n}`).join(', ')})` : '')).join(', ')}`);
  }
  const last = runs.find((entry) => entry.names.includes(group.name));
  if (last && last.conclusion !== 'success' && group.advisories.some((entry) => !entry.prs.length)) {
    lines.push(`Dependabot's last update for it ended in ${ended(last)}`);
  }
  return lines;
}

const worst = (advisories) => SEVERITIES[Math.min(...advisories.map((entry) => SEVERITIES.indexOf(entry.severity)))];

function grouped(findings, locks) {
  const groups = new Map();
  for (const finding of findings) {
    const key = [finding.ecosystem, finding.name, finding.manifest].join(' ');
    const group = groups.get(key) || { ...finding, advisories: [], sources: [] };
    group.advisories.push(finding);
    group.sources = unique([...group.sources, ...finding.sources]);
    groups.set(key, group);
  }
  for (const group of groups.values()) {
    const lock = locks.get(group.manifest);
    group.installed = lock ? lock.packages.filter((entry) => group.advisories.some((advisory) => has([entry], advisory))) : [];
    if (!group.installed.length && group.found) group.installed = [plain(group.name, group.found)];
    group.advisories.sort((a, b) => SEVERITIES.indexOf(a.severity) - SEVERITIES.indexOf(b.severity) || String(a.ids[0]).localeCompare(String(b.ids[0])));
    group.severity = worst(group.advisories);
  }
  return [...groups.values()].sort((a, b) => SEVERITIES.indexOf(a.severity) - SEVERITIES.indexOf(b.severity)
    || a.name.localeCompare(b.name) || a.manifest.localeCompare(b.manifest));
}

// Whether the project in <dir> has <folder>, relative to it, as a workspace.
function inWorkspaces(folder, dir, { workspaces = [] }) {
  const pnpm = path.join(dir, 'pnpm-lock.yaml');
  if (fs.existsSync(pnpm) && pnpmFolders(fs.readFileSync(pnpm, 'utf8')).includes(folder)) return true;
  const globs = Array.isArray(workspaces) ? workspaces : workspaces.packages || [];
  const covers = (glob) => new RegExp(`^${glob.replace(/^\.\/|\/$/g, '').replace(/[.+?^${}()|[\]\\]/g, '\\$&')
    .replace(/\*\*\/?|\*/g, (stars) => (stars === '*' ? '[^/]*' : '.*'))}$`).test(folder);
  return globs.some((glob) => !glob.startsWith('!') && covers(glob)) && !globs.some((glob) => glob.startsWith('!') && covers(glob.slice(1)));
}

async function main() {
  const checks = [];
  const check = async (name, work, summary) => {
    try {
      const value = await work();
      const note = summary(value);
      checks.push({ name, ok: true, status: 'ok', ...(typeof note === 'string' ? { note } : note) });
      return value;
    } catch (error) {
      checks.push({ name, ok: false, status: 'NOT RUN', note: error instanceof NotRun ? error.message : clean(`couldn't read it: ${error.message}`) });
      return null;
    }
  };

  const tracked = (await run('git', ['ls-files', '-z'])).out.split('\0')
    .filter((file) => file && !/(^|\/)(node_modules|vendor)\//.test(file) && fs.existsSync(file));
  const lockfiles = tracked.filter((file) => path.basename(file) in LOCKFILES);
  const locks = new Map();
  const problems = [];
  for (const file of lockfiles) {
    try { locks.set(file, readLockfile(file, (name) => fs.readFileSync(name, 'utf8'))); } catch {
      problems.push({ name: file, ok: false, note: "couldn't read it, so what's installed is unknown" });
    }
  }
  // Without a lockfile there's nothing to audit, which isn't a clean result.
  // Only a workspace's package.json is covered by a lockfile further up.
  const manifestAt = (file) => { try { return JSON.parse(fs.readFileSync(file, 'utf8')) || {}; } catch { return {}; } };
  const locked = (file, names) => {
    const folder = path.dirname(file);
    const beside = (dir) => names.some((name) => tracked.includes(path.join(dir, name)));
    if (beside(folder)) return true;
    if (path.basename(file) === 'pyproject.toml') {
      // A uv workspace has one lockfile, which gets its own NOT RUN line.
      for (let dir = folder; dir !== '.';) {
        dir = path.dirname(dir);
        const root = path.join(dir, 'pyproject.toml');
        if (tracked.includes(path.join(dir, 'uv.lock')) && tracked.includes(root)
          && /^\[tool\.uv\.workspace\]/m.test(fs.readFileSync(root, 'utf8'))) return true;
      }
      return false;
    }
    if (path.basename(file) !== 'package.json') return false;
    const own = manifestAt(file);
    if (!['dependencies', 'devDependencies', 'optionalDependencies'].some((key) => Object.keys(own[key] || {}).length)) return true;
    for (let dir = folder; dir !== '.';) {
      dir = path.dirname(dir);
      if (beside(dir) && inWorkspaces(path.relative(dir, folder), dir, manifestAt(path.join(dir, 'package.json')))) return true;
    }
    return false;
  };
  for (const [manifest, names] of [['package.json', ['package-lock.json', 'yarn.lock', 'pnpm-lock.yaml', 'npm-shrinkwrap.json', 'bun.lock', 'bun.lockb']],
    ['composer.json', ['composer.lock']], ['Pipfile', ['Pipfile.lock']], ['Gemfile', ['Gemfile.lock']], ['pyproject.toml', ['poetry.lock', 'uv.lock', 'pdm.lock', 'Pipfile.lock', 'requirements.txt']]]) {
    for (const file of tracked.filter((name) => path.basename(name) === manifest && !locked(name, names))) {
      // Many a pyproject.toml only holds settings.
      if (manifest === 'pyproject.toml' && !/^dependencies\s*=|^\[tool\.poetry\.dependencies\]/m.test(fs.readFileSync(file, 'utf8'))) continue;
      problems.push({ name: `audit of ${file}`, ok: false, note: 'it has no committed lockfile' });
    }
  }

  for (const file of tracked.filter((name) => UNAUDITED.test(name))) {
    problems.push({ name: `audit of ${file}`, ok: false, note: 'this script has no audit for it' });
  }

  const [open, runs, ...audits] = await Promise.all([
    check('GitHub alerts', alerts, (list) => `${list.filter((alert) => alert.state === 'open').length} open`),
    check("Dependabot's update runs", dependabotRuns, (list) => {
      const failed = list.filter((entry) => !entry.names.length && entry.conclusion !== 'success');
      return failed.length ? { status: 'FAILED', note: failed.map((entry) => `the last "${clean(entry.job, 60)}" run ended in ${ended(entry)}`).join('; ') }
        : 'the last scheduled ones passed, or there are none';
    }),
    ...[...locks].map(async ([file, lock]) => {
      const { tool, ecosystem } = LOCKFILES[path.basename(file)];
      const found = await check(`${tool} (${file})`, () => AUDITS[tool](path.dirname(file), path.resolve(file), lock.packages),
        (list) => {
          const count = plural(list.length, 'advisory', 'advisories');
          return list.missed ? { ok: false, status: 'PARTIAL', note: `${count}, but it ${list.missed}` } : count;
        });
      return (found || []).map((advisory) => ({ ...advisory, tool, ecosystem, manifest: file }));
    }),
  ]);

  // One finding per advisory, package and lockfile, whoever reported it.
  const findings = [];
  const dismissed = [];
  const gone = [];
  const same = (a, b) => a.name === b.name && a.ecosystem === b.ecosystem && a.manifest === b.manifest
    && a.ids.some((id) => b.ids.includes(id));
  const add = (list, finding, source) => {
    const known = list.find((entry) => same(entry, finding));
    if (!known) list.push({ ...finding, alerts: finding.number ? [finding.number] : [], sources: [source], prs: [] });
    else {
      if (finding.number) known.alerts = unique([...known.alerts, finding.number]);
      // npm audit gives each range of an advisory on its own. GitHub gives
      // them all at once.
      if (!known.sources.includes('GitHub')) {
        known.ranges = [...known.ranges, ...finding.ranges.filter(({ range }) => !known.ranges.some((entry) => entry.range === range))];
      }
      known.sources = unique([...known.sources, source]);
      if (known.severity === 'unknown') known.severity = finding.severity;
    }
  };
  const setAside = (open || []).filter((alert) => alert.state !== 'open');
  for (const alert of (open || []).filter((entry) => entry.state === 'open')) {
    const lock = locks.get(alert.manifest);
    // Only a package seen at a safe version, or missing from a lockfile that
    // lists everything, is fixed.
    const listed = lock && (lock.packages.some((entry) => entry.name === alert.name)
      || (lock.packages.length > 0 && !LOCKFILES[path.basename(alert.manifest)].partial));
    const stays = listed ? has(lock.packages, alert) : fs.existsSync(alert.manifest);
    add(stays ? findings : gone, alert, 'GitHub');
  }
  for (const advisory of audits.flat()) {
    const finding = { ...advisory, name: packageName(advisory.ecosystem, advisory.name) };
    const reviewed = !findings.some((entry) => same(entry, finding)) && setAside.find((alert) => same(alert, finding));
    if (reviewed) add(dismissed, { ...finding, number: reviewed.number, state: reviewed.state, reason: reviewed.reason }, finding.tool);
    else add(findings, finding, finding.tool);
  }

  if (findings.length) {
    await check('Advisory details', () => lookUp(findings), (count) => `looked up ${count}`);
    const prs = await check('Open pull requests', () => pullRequests(lockfiles), (list) => `${list.length} change a lockfile`);
    for (const finding of findings) {
      finding.prs = (prs || []).filter(({ locks: changed }) => {
        const lock = changed.get(finding.manifest);
        return lock && has(lock.before, finding) && clears(lock.before, lock.after, finding);
      });
    }
  }

  // ---- Report ----
  const all = [...checks, ...problems].sort((a, b) => a.name.localeCompare(b.name));
  const failed = all.filter((entry) => !entry.ok);
  const groups = grouped(findings, locks);
  const out = [];
  const audited = locks.size > 0;
  const gaps = failed.length || !audited;
  if (groups.length) {
    out.push(`${plural(findings.length, 'known vulnerability', 'known vulnerabilities')} in ${plural(groups.length, 'package')}, the worst ${worst(findings)}.${gaps ? ' There may be more: not every check ran in full.' : ''}`);
  } else {
    const rest = dismissed.length ? `, apart from ${dismissed.length} dismissed on GitHub` : '';
    out.push(gaps ? `Found no vulnerabilities to fix${rest}, but that isn't an all-clear: not every check ran in full.`
      : `No known vulnerabilities${rest}. Every check ran.`);
  }
  out.push('', 'Checks');
  for (const entry of all) out.push(`  ${(entry.status || 'NOT RUN').padEnd(7)}  ${clean(entry.name)}: ${entry.note}`);
  if (!lockfiles.length) out.push('  NOT RUN  Package audit: found no lockfile this script knows');

  const covered = (group) => group.advisories.every((entry) => entry.prs.length);
  const section = (title, list) => {
    if (!list.length) return;
    out.push('', title);
    list.forEach((group, index) => {
      out.push(`  ${index + 1}. ${group.severity.toUpperCase()}  ${clean(group.name)}`);
      for (const line of describe(group, locks, runs || [], { covered: covered(group), alertsRead: !!open })) out.push(`       ${line}`);
    });
  };
  section('To fix: no open pull request covers these', groups.filter((group) => !covered(group)));
  section('An open pull request fixes these', groups.filter(covered));
  const list = (title, entries, note) => {
    if (!entries.length) return;
    out.push('', title);
    for (const entry of entries) out.push(`  ${clean(entry.name)}  ${entry.severity}  ${entry.ids[0] || 'no ID'}  ${note(entry)}`);
  };
  const numbers = (entry) => `alert ${entry.alerts.map((n) => `#${n}`).join(', ')}`;
  list('Fixed in this checkout (GitHub closes these alerts only once this is on the default branch)', gone, numbers);
  list('Dismissed on GitHub, so left alone', dismissed, (entry) => `${numbers(entry)}, ${entry.state === 'dismissed' ? clean(entry.reason).replace(/_/g, ' ') : 'dismissed by a rule'}`);
  console.log(out.join('\n'));
}

// The tests import the version rules, which mustn't run the report.
export { allows, compare };
if (process.argv[1] && fs.realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) await main();
