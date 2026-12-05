// Run: node --test tests/skill-gate.test.cjs
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const gate = path.join(__dirname, '..', 'engine', 'tools', 'skill-gate.cjs');
const g = require(gate);
const baseline = {
  version: 1,
  tools: [
    { name: 'browser', version: '0.0.41', dateRead: '2026-12-04', verdict: 'approved', touches_personal_data: true },
    { name: 'docs', version: 'latest', dateRead: '2026-12-04', verdict: 'approved', touches_personal_data: false },
    { name: 'sketchy', version: '1.0.0', dateRead: '2026-12-04', verdict: 'rejected', touches_personal_data: false },
  ],
};
const oc = (name, command, extra = {}) => ({ mcp: { [name]: { type: 'local', command, ...extra } } });

test('parseVersion reads a pinned, a floating and an absent version, scope @ is not a version', () => {
  assert.equal(g.parseVersion('pkg@1.2.3'), '1.2.3');
  assert.equal(g.parseVersion('@scope/pkg@latest'), 'latest');
  assert.equal(g.parseVersion('@scope/pkg'), null);
  assert.equal(g.parseVersion('pkg'), null);
});

test('extractTools reads opencode.json and .mcp.json, skips disabled entries', () => {
  const t1 = g.extractTools({ mcp: { a: { command: ['npx', '-y', 'a-mcp@1.0.0'] }, b: { command: ['npx', 'b@2'], enabled: false } } });
  assert.deepEqual(t1, [{ name: 'a', version: '1.0.0' }]);
  const t2 = g.extractTools({ mcpServers: { c: { command: 'npx', args: ['-y', '@x/c@latest'] }, d: { command: 'node', args: ['d.js'] }, e: { command: 'npx', args: ['e@1'], disabled: true } } });
  assert.deepEqual(t2, [{ name: 'c', version: 'latest' }, { name: 'd', version: null }]);
});

test('a pinned approved tool passes', () => {
  assert.deepEqual(g.evaluate(g.extractTools(oc('browser', ['npx', '-y', '@pw/mcp@0.0.41'])), baseline), []);
});

test('a tool not in the baseline fails', () => {
  const why = g.evaluate(g.extractTools(oc('newthing', ['npx', 'newthing@1.0.0'])), baseline);
  assert.equal(why.length, 1);
  assert.match(why[0], /newthing: not in the baseline/);
});

test('a baseline entry with a verdict other than approved fails', () => {
  assert.match(g.evaluate(g.extractTools(oc('sketchy', ['npx', 'sketchy@1.0.0'])), baseline)[0], /verdict is "rejected"/);
});

test('@latest on a personal-data tool fails; the same on a harmless tool passes', () => {
  assert.match(g.evaluate(g.extractTools(oc('browser', ['npx', '-y', '@pw/mcp@latest'])), baseline)[0], /not pinned/);
  assert.deepEqual(g.evaluate(g.extractTools(oc('docs', ['npx', '-y', 'docs-mcp@latest'])), baseline), []);
});

test('a personal-data tool with no version at all (a bare binary) fails', () => {
  assert.match(g.evaluate(g.extractTools(oc('browser', ['/usr/bin/browser-mcp'])), baseline)[0], /no version/);
});

test('a pinned version that differs from the approved one fails', () => {
  assert.match(g.evaluate(g.extractTools(oc('browser', ['npx', '@pw/mcp@0.0.42'])), baseline)[0], /installed 0\.0\.42, baseline approved 0\.0\.41/);
});

test('more than ten active tools fails, ten passes, disabled ones are not counted', () => {
  const mk = (n, extra) => Object.fromEntries(Array.from({ length: n }, (_, i) => [`t${i}`, { command: ['npx', `t${i}@1`], ...extra }]));
  const bl = { tools: Array.from({ length: 12 }, (_, i) => ({ name: `t${i}`, version: '1', verdict: 'approved' })) };
  assert.deepEqual(g.evaluate(g.extractTools({ mcp: mk(10) }), bl), []);
  assert.match(g.evaluate(g.extractTools({ mcp: mk(11) }), bl).join('\n'), /11 tools exceed the cap of 10/);
  const cfg = { mcp: { ...mk(10), t10: { command: ['npx', 't10@1'], enabled: false }, t11: { command: ['npx', 't11@1'], enabled: false } } };
  assert.deepEqual(g.evaluate(g.extractTools(cfg), bl), []);
});

test('the command line: exit 0 on pass, 1 on a failure, 2 on unreadable input or bad usage', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'sg-'));
  try {
    const bl = path.join(dir, 'baseline.json'); fs.writeFileSync(bl, JSON.stringify(baseline));
    const ok = path.join(dir, 'ok.json'); fs.writeFileSync(ok, JSON.stringify(oc('browser', ['npx', '@pw/mcp@0.0.41'])));
    const bad = path.join(dir, 'bad.json'); fs.writeFileSync(bad, JSON.stringify(oc('browser', ['npx', '@pw/mcp@latest'])));
    const junk = path.join(dir, 'junk.json'); fs.writeFileSync(junk, '{not json');
    const run = (...a) => spawnSync(process.execPath, [gate, ...a], { encoding: 'utf8' });
    const r0 = run('--baseline', bl, ok);
    assert.equal(r0.status, 0); assert.match(r0.stdout, /^PASS 1 active tool/);
    const r1 = run('--baseline', bl, bad);
    assert.equal(r1.status, 1); assert.match(r1.stdout, /^FAIL browser/);
    assert.equal(run('--baseline', bl, junk).status, 2);
    assert.equal(run('--baseline', path.join(dir, 'missing.json'), ok).status, 2);
    assert.equal(run(ok).status, 2);
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test('the example baseline parses and every entry has the vetting fields', () => {
  const ex = JSON.parse(fs.readFileSync(path.join(__dirname, '..', 'engine', 'tools', 'skill-gate.baseline.example.json'), 'utf8'));
  for (const t of ex.tools) for (const k of ['name', 'version', 'dateRead', 'verdict', 'touches_personal_data']) assert.ok(k in t, `${t.name} lacks ${k}`);
});
