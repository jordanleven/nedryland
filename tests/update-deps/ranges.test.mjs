import assert from 'node:assert/strict';
import test from 'node:test';
import { allows, compare } from '../../skills/update-deps/vulns.mjs';

test('versions in order', () => {
  const order = ['0.9.0', '1.0.0-alpha.2', '1.0.0-alpha.10', '1.0.0-rc.1', '1.0.0', '1.0.0-p1', '1.0.0-p3', 'v1.0.1', '1.2', '1.10.0', '2.0.0+build'];
  order.slice(1).forEach((version, index) => assert.equal(compare(order[index], version), -1, `${order[index]} < ${version}`));
  assert.equal(compare('v1.2', '1.2.0'), 0);
  assert.equal(compare('dev-main', '1.0.0'), null);
});

const cases = [
  // npm
  ['npm', '^7.0.0', '7.1.1', true], ['npm', '^7.0.0', '8.0.0', false],
  ['npm', '^0.7.0', '0.8.3', false], ['npm', '^0.0.3', '0.0.4', false], ['npm', '^0.7.0', '0.7.9', true],
  ['npm', '~1.2.3', '1.2.9', true], ['npm', '~1.2.3', '1.3.0', false], ['npm', '~1.2', '1.3.0', false], ['npm', '~1', '1.9.0', true],
  ['npm', '1.2', '1.2.7', true], ['npm', '1', '1.9.0', true], ['npm', '1.2.3', '1.2.4', false], ['npm', '=1.2.3', '1.2.3', true],
  ['npm', '0.7.x', '0.8.3', false], ['npm', '0.7.x', '0.7.6', true], ['npm', '*', '9.0.0', true],
  ['npm', '^3.0.0 || ^4.1.0', '4.1.0', true], ['npm', '^3.0.0 || ^4.1.0', '4.0.0', false],
  ['npm', '1.0.0 - 2.0.0', '1.5.0', true], ['npm', '1.0.0 - 2.0.0', '2.0.1', false],
  ['npm', '>= 1.0 < 2', '1.4.0', true], ['npm', 'npm:other@^1.0.0', '1.4.0', true],
  ['npm', 'github:park/map', '1.0.0', null], ['npm', 'latest', '1.0.0', null], ['npm', '', '1.0.0', true],
  ['npm', '1 - 2', '2.5.0', true], ['npm', '1 - 2', '3.0.0', false], ['npm', '<=1.2', '1.2.5', true], ['npm', '<=1.2', '1.3.0', false],
  ['npm', '<=1.2.0', '1.2.5', false], ['npm', '>1', '1.5.0', false], ['npm', '>1', '2.0.0', true], ['npm', '>1.2.0', '1.2.1', true],
  ['npm', '^2.0.0', '3.0.0-beta', false], ['npm', '~1.2.0', '1.3.0-rc.1', false], ['npm', '^2.0.0-beta.1', '2.0.0-beta.2', true],
  // Composer
  ['composer', '~1.2', '1.9.0', true], ['composer', '~1.2', '2.0.0', false], ['composer', '~1.2.3', '1.3.0', false],
  ['composer', '1.2', '1.2.7', false], ['composer', '^1.0|^2.0', '2.1.0', true], ['composer', '1.*', '1.9.0', true],
  ['composer', 'dev-main', '1.0.0', null], ['composer', '1.0 - 2.0', '2.0.9', true], ['composer', '<=1.2', '1.2.5', false], ['composer', '>=1.0,<1.3|>=2.0,<2.1', '2.0.5', true],
  // advisories
  ['npm', '>= 2.8.0, <= 4.0.2', '4.0.2', true], ['npm', '>= 2.8.0, <= 4.0.2', '4.1.0', false], ['npm', '= 1.4.0', '1.4.0', true],
  ['composer', '<2.4.6-p3', '2.4.6', true], ['composer', '<2.4.6', '2.4.6-p3', false], ['pip', '< 1.2', '1.2.post1', false],
  ['rubygems', '~> 5.2.4, >= 5.2.4.3', '5.2.4', false], ['rubygems', '~> 5.2.4, >= 5.2.4.3', '5.2.4.3', true],
  ['pip', '=1.2.post1', '1.2.post1', true], ['pip', '=2.11.2', '2.11.2', true], ['go', '=v0.3.0', 'v0.3.0', true],
];
for (const [ecosystem, range, version, expected] of cases) {
  test(`${ecosystem} "${range}" and ${version}`, () => assert.equal(allows(range, version, ecosystem), expected));
}
