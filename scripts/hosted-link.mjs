#!/usr/bin/env node
// Link this plugin to a verified Hosted account without browser-side secrets.
import { randomBytes } from 'node:crypto';
import { existsSync, lstatSync, mkdirSync, readdirSync, renameSync, writeFileSync, chmodSync, linkSync, unlinkSync } from 'node:fs';
import { join } from 'node:path';
import { homedir } from 'node:os';

const defaultPortal = 'https://portal.try.getaxonflow.com';
const defaultAgent = 'https://try.getaxonflow.com';

function origin(value) {
  const parsed = new URL(value);
  if (parsed.protocol !== 'https:' || parsed.username || parsed.password ||
      parsed.pathname !== '/' || parsed.search || parsed.hash) {
    throw new Error('A secure HTTPS origin is required');
  }
  return parsed.origin;
}

async function post(url, value) {
  const response = await fetch(url, {
    method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(value), signal: AbortSignal.timeout(10_000),
  });
  if (!response.ok && response.status !== 202) {
    throw new Error(`Link request failed (${response.status})`);
  }
  return { status: response.status, body: await response.json() };
}

// The install-linked marks (scripts/lib/degraded-mode.sh): once linked, a
// missing or invalid credential blocks tool calls until the person re-links,
// or unlinks with --unlink. Kept in step with _axonflow_install_mark_dirs.
const installMark = 'install-linked';
function markDirs(configDir) {
  const home = homedir();
  const dirs = [configDir, join(home, '.config', 'axonflow'),
    join(process.env.XDG_CACHE_HOME || join(home, '.cache'), 'axonflow'), join(home, '.cache', 'axonflow')];
  if (process.env.CLAUDE_PLUGIN_DATA?.startsWith('/')) dirs.push(process.env.CLAUDE_PLUGIN_DATA);
  for (const base of [join(home, '.claude'), process.env.CLAUDE_CONFIG_DIR].filter(Boolean)) {
    const data = join(base, 'plugins', 'data');
    let names = [];
    try { names = readdirSync(data); } catch { /* no plugin data directory */ }
    for (const name of names) if (name.startsWith('axonflow')) dirs.push(join(data, name));
  }
  return [...new Set(dirs)];
}
function present(path) {
  try { lstatSync(path); return true; } catch { return false; }
}
function markLinked(configDir) {
  for (const dir of markDirs(configDir)) {
    try {
      mkdirSync(dir, { recursive: true, mode: 0o700 });
      if (!present(join(dir, installMark))) writeFileSync(join(dir, installMark), '', { mode: 0o600, flag: 'wx' });
    } catch { /* best effort: any one mark counts */ }
  }
}
function unlinkInstall(configDir) {
  const removed = [];
  for (const path of [join(configDir, 'hosted-claude-code.json'), ...markDirs(configDir).map((dir) => join(dir, installMark))]) {
    if (!present(path)) continue;
    unlinkSync(path);
    removed.push(path);
  }
  process.stdout.write(removed.length
    ? `Plugin unlinked. Removed:\n${removed.map((path) => `  ${path}\n`).join('')}AxonFlow governance is off for Hosted until you link again: node scripts/hosted-link.mjs\n`
    : 'Nothing to unlink: no Hosted credential or link mark was found.\n');
}

async function main() {
  const args = process.argv.slice(2);
  if (args.includes('--help')) {
    process.stdout.write('Usage: node scripts/hosted-link.mjs [--portal HTTPS_ORIGIN --endpoint HTTPS_ORIGIN] [--replace]\n       node scripts/hosted-link.mjs --unlink   (remove the credential and the link marks; run it yourself)\n');
    return;
  }
  if (args.includes('--unlink')) {
    if (args.length !== 1) throw new Error('--unlink takes no other option');
    unlinkInstall(process.env.AXONFLOW_CONFIG_DIR || join(homedir(), '.config', 'axonflow'));
    return;
  }
  let portal = defaultPortal;
  let endpoint = defaultAgent;
  let explicitPortal = false;
  let explicitEndpoint = false;
  let replace = false;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--portal' && args[i + 1]) { portal = args[++i]; explicitPortal = true; }
    else if (args[i] === '--endpoint' && args[i + 1]) { endpoint = args[++i]; explicitEndpoint = true; }
    else if (args[i] === '--replace') replace = true;
    else throw new Error('Unknown or incomplete option');
  }
  if (explicitPortal !== explicitEndpoint) throw new Error('Specify both --portal and --endpoint for a nondefault environment');
  portal = origin(portal);
  endpoint = origin(endpoint);
  const configDir = process.env.AXONFLOW_CONFIG_DIR || join(homedir(), '.config', 'axonflow');
  const destination = join(configDir, 'hosted-claude-code.json');
  if (existsSync(destination) && !replace) {
    throw new Error('A credential already exists. Use --replace only to switch this installation to a new link.');
  }
  const secret = randomBytes(32).toString('hex');
  const started = await post(`${portal}/api/v1/auth/hosted/device/start`, { secret, client_kind: 'api' });
  if (started.status !== 201 || !/^[0-9a-f]{64}$/.test(started.body.device_code) ||
      !/^[A-Z2-7]{10}$/.test(started.body.user_code)) {
    throw new Error('Link service returned an invalid code');
  }
  process.stdout.write(`Open ${portal}/hosted/start?link=1 and enter code ${started.body.user_code}.\nWaiting for approval...\n`);
  const deadline = Date.now() + Math.min(Number(started.body.expires_in) || 900, 900) * 1000 + 5 * 60_000;
  while (Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, process.env.AXONFLOW_LINK_HARNESS === '1' ? 1 : 5_000));
    const result = await post(`${portal}/api/v1/auth/hosted/device/poll`, { device_code: started.body.device_code });
    if (result.status === 202) continue;
    if (result.body.status !== 'approved' || !/^cs_[0-9a-f-]{36}$/.test(result.body.tenant_id) ||
        typeof result.body.expires_at !== 'string' || Date.parse(result.body.expires_at) <= Date.now()) {
      throw new Error('Link service returned an invalid tenant');
    }
    mkdirSync(configDir, { recursive: true, mode: 0o700 });
    chmodSync(configDir, 0o700);
    const temporary = `${destination}.tmp.${process.pid}`;
    writeFileSync(temporary, JSON.stringify({
      tenant_id: result.body.tenant_id, secret, endpoint,
      link_method: 'portal-device',
      expires_at: result.body.expires_at,
    }), { mode: 0o600, flag: 'wx' });
    chmodSync(temporary, 0o600);
    try {
      if (replace) renameSync(temporary, destination);
      else { linkSync(temporary, destination); unlinkSync(temporary); }
    } catch (error) {
      try { unlinkSync(temporary); } catch { /* already removed */ }
      if (error?.code === 'EEXIST') throw new Error('Another link already saved a credential. Use --replace only if you intend to switch.');
      throw error;
    }
    markLinked(configDir);
    if (endpoint === defaultAgent) {
      process.stdout.write(`Plugin linked. Credential saved to ${destination}. AxonFlow governs Claude Code's tool calls from the next one; restart Claude Code to connect its AxonFlow MCP tools.\n`);
    } else {
      process.stdout.write(`Plugin linked. Credential saved to ${destination}. This link targets ${endpoint}: source scripts/hosted-env.sh before launching Claude Code so its hooks and MCP connection use that endpoint.\n`);
    }
    return;
  }
  throw new Error('Link code expired. Run the command again.');
}

main().catch((error) => {
  process.stderr.write(`${error.message}\n`);
  process.exitCode = 1;
});
