#!/usr/bin/env node
// skill-gate.cjs: the gate on MCP server / skill installs (vetting protocol: approve once, pin the version, cap the active set).
//
//   node skill-gate.cjs --baseline <baseline.json> <opencode.json | .mcp.json> [more config files]
//
// Exit 0 = every active tool is approved; 1 = at least one reason printed as "FAIL <tool>: <why>"; 2 = usage or unreadable input.
// A gate that cannot read its input fails (exit 2), never passes. Node stdlib only; no network; it never installs or edits anything.
// Fails when the installed set holds
//   - a tool that is not in the baseline, or is in it with a verdict other than "approved";
//   - a tool whose baseline entry has touches_personal_data and whose version is not pinned (no version, or latest / next / *);
//   - a pinned version that differs from the baseline's;
//   - more than MAX_ACTIVE active tools in total (disabled entries do not count: disabling beats deleting while you evaluate).
// Baseline: { "version": 1, "tools": [ { "name", "version", "dateRead", "verdict", "touches_personal_data" } ] }, see skill-gate.baseline.example.json.
'use strict';
const fs = require('node:fs');

const MAX_ACTIVE = 10;
const FLOATING = new Set(['latest', 'next', '*', '']);

// "@scope/pkg@1.2.3" -> "1.2.3"; "pkg" -> null; "pkg@latest" -> "latest". Looks only at the part after the first character, so a leading scope @ is not a version.
function parseVersion(spec) {
  const at = String(spec).lastIndexOf('@');
  return at > 0 ? String(spec).slice(at + 1) : null;
}

// The package argument of a launcher command (npx / bunx / pnpm dlx / uvx ...): the first non-flag word after the runner. Other commands have no version.
function commandVersion(argv) {
  const words = argv.map(String);
  if (!words.length || !/^(npx|bunx|pnpx|uvx|pnpm|npm|yarn)(\.cmd|\.exe)?$/i.test(words[0].split(/[\/]/).pop())) return null;
  const pkg = words.slice(1).find((w) => !w.startsWith('-') && !/^(exec|dlx|x|run)$/.test(w));
  return pkg ? parseVersion(pkg) : null;
}

// Active tools from one parsed config: opencode.json ("mcp": { name: { command: [...], enabled } }) or .mcp.json ("mcpServers": { name: { command, args, disabled } }).
function extractTools(config) {
  const tools = [];
  const oc = config && config.mcp && typeof config.mcp === 'object' ? config.mcp : {};
  for (const [name, e] of Object.entries(oc)) {
    if (!e || e.enabled === false) continue;
    tools.push({ name, version: Array.isArray(e.command) ? commandVersion(e.command) : null });
  }
  const cc = config && config.mcpServers && typeof config.mcpServers === 'object' ? config.mcpServers : {};
  for (const [name, e] of Object.entries(cc)) {
    if (!e || e.disabled === true) continue;
    tools.push({ name, version: commandVersion([e.command || '', ...(Array.isArray(e.args) ? e.args : [])]) });
  }
  return tools;
}

// Returns the list of reasons; empty = pass.
function evaluate(tools, baseline, max = MAX_ACTIVE) {
  const known = new Map(((baseline && baseline.tools) || []).map((t) => [t.name, t]));
  const why = [];
  for (const t of tools) {
    const b = known.get(t.name);
    if (!b) { why.push(`FAIL ${t.name}: not in the baseline (read it, pin it, record the verdict first)`); continue; }
    if (b.verdict !== 'approved') why.push(`FAIL ${t.name}: baseline verdict is "${b.verdict}", not "approved"`);
    const floating = t.version === null || FLOATING.has(t.version);
    if (b.touches_personal_data && floating) why.push(`FAIL ${t.name}: touches personal data and is not pinned (${t.version === null ? 'no version' : '@' + t.version}); pin ${b.version || 'a version'}`);
    else if (!floating && b.version && !FLOATING.has(b.version) && t.version !== b.version) why.push(`FAIL ${t.name}: installed ${t.version}, baseline approved ${b.version}`);
  }
  if (tools.length > max) why.push(`FAIL active set: ${tools.length} tools exceed the cap of ${max}`);
  return why;
}

function main(argv) {
  const bi = argv.indexOf('--baseline');
  const files = argv.filter((a, i) => a !== '--baseline' && i !== bi + 1);
  if (bi < 0 || !argv[bi + 1] || !files.length) { process.stderr.write('usage: node skill-gate.cjs --baseline <baseline.json> <opencode.json|.mcp.json> [...]\n'); return 2; }
  let baseline; const tools = [];
  try {
    baseline = JSON.parse(fs.readFileSync(argv[bi + 1], 'utf8'));
    if (!Array.isArray(baseline.tools)) throw new Error('baseline has no "tools" list');
    for (const f of files) tools.push(...extractTools(JSON.parse(fs.readFileSync(f, 'utf8'))));
  } catch (e) { process.stderr.write(`skill-gate: cannot read input: ${e.message}\n`); return 2; }
  const why = evaluate(tools, baseline);
  if (why.length) { process.stdout.write(why.join('\n') + '\n'); return 1; }
  process.stdout.write(`PASS ${tools.length} active tool(s), all approved (cap ${MAX_ACTIVE})\n`);
  return 0;
}

module.exports = { parseVersion, commandVersion, extractTools, evaluate, MAX_ACTIVE };
if (require.main === module) process.exitCode = main(process.argv.slice(2));
