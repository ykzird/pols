#!/usr/bin/env node
// End-to-end tests for auto-tracked games and automatic recording.
//
// Usage: node tools/games-check.mjs
// No npm dependencies. Uses a temp data dir + free loopback port, fake Steam/Epic
// launcher roots via POLS_STEAM_DIR / POLS_EPIC_MANIFESTS_DIR, and renamed copies
// of the Windows ping.exe as fake game processes. The auto start/stop cases run
// the real `pols record` child, which needs the target AMD/ADLX machine.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import net from 'node:net';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const exe = process.env.POLS_EXE || path.join(root, 'bin', process.platform === 'win32' ? 'pols.exe' : 'pols');
if (!fs.existsSync(exe)) {
  console.error(`Built binary not found at ${exe}. Run build.ps1 first.`);
  process.exit(2);
}

const tests = [];
function test(name, fn) { tests.push({ name, fn }); }
function assert(cond, msg) { if (!cond) throw new Error(msg); }
const sleep = ms => new Promise(r => setTimeout(r, ms));

// ---------------------------------------------------------------------------
// Fixtures: temp data dir, fake launcher roots/registry, fake game executables
// ---------------------------------------------------------------------------
const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'pols-games-check-'));
const dataDir = path.join(tmpRoot, 'hub-data');
const steamRoot = path.join(tmpRoot, 'steam');
const epicManifestsDir = path.join(tmpRoot, 'epic-manifests');
const epicInstallDir = path.join(tmpRoot, 'epic-install');
const fakeGamesDir = path.join(tmpRoot, 'fake-games');
const fwd = p => p.replace(/\\/g, '/');
const registryRoot = `Software\\Pols\\GamesCheck-${process.pid}-${Date.now()}-${Math.random().toString(16).slice(2)}`;
const testRegKeys = {
  autostart: `${registryRoot}\\Autostart`,
  gog: `${registryRoot}\\GOG`,
  ea: `${registryRoot}\\EA`,
  ubisoft: `${registryRoot}\\Ubisoft`,
};
const hkcuKey = key => `HKCU\\${key}`;

function reg(args) {
  return spawnSync('reg.exe', args, { encoding: 'utf8', windowsHide: true });
}

function regAdd(key, name, value) {
  const r = reg(['add', hkcuKey(key), '/v', name, '/t', 'REG_SZ', '/d', String(value), '/f']);
  assert(r.status === 0, `reg add failed for ${hkcuKey(key)}\\${name}: ${r.stderr || r.stdout}`);
}

function cleanupTestRegistryKeys() {
  for (const key of [registryRoot]) {
    try { reg(['delete', hkcuKey(key), '/f']); } catch {}
  }
}
cleanupTestRegistryKeys();
process.once('exit', cleanupTestRegistryKeys);

const steamExe = path.join(steamRoot, 'steamapps', 'common', 'Test Game', 'TestGame.exe');
fs.mkdirSync(path.dirname(steamExe), { recursive: true });
fs.writeFileSync(steamExe, Buffer.from('MZ fake Steam game exe (never executed by scanning)\n'));
fs.writeFileSync(path.join(steamRoot, 'steamapps', 'libraryfolders.vdf'), [
  '"libraryfolders"',
  '{',
  '\t"0"',
  '\t{',
  `\t\t"path"\t\t"${fwd(steamRoot)}"`,
  '\t\t"label"\t\t""',
  '\t}',
  '}',
  '',
].join('\r\n'));
fs.writeFileSync(path.join(steamRoot, 'steamapps', 'appmanifest_123.acf'), [
  '"AppState"',
  '{',
  '\t"appid"\t\t"123"',
  '\t"name"\t\t"Test Game"',
  '\t"installdir"\t\t"Test Game"',
  '}',
  '',
].join('\r\n'));

const epicExe = path.join(epicInstallDir, 'EpicTest.exe');
fs.mkdirSync(epicInstallDir, { recursive: true });
fs.mkdirSync(epicManifestsDir, { recursive: true });
fs.writeFileSync(epicExe, Buffer.from('MZ fake Epic game exe (never executed by scanning)\n'));
fs.writeFileSync(path.join(epicManifestsDir, 'epictest.item'), JSON.stringify({
  DisplayName: 'Epic Test',
  LaunchExecutable: 'EpicTest.exe',
  InstallLocation: fwd(epicInstallDir),
  CatalogItemId: 'epic-catalog-456',
  AppName: 'EpicTestApp',
  FormatVersion: 1,
}, null, 2));

const sysRoot = process.env.SystemRoot || process.env.WINDIR || 'C:\\Windows';
const pingSrc = path.join(sysRoot, 'System32', 'ping.exe');
if (!fs.existsSync(pingSrc)) {
  console.error(`ping.exe not found at ${pingSrc}; games-check.mjs targets Windows.`);
  try { fs.rmSync(tmpRoot, { recursive: true, force: true }); } catch {}
  process.exit(2);
}
fs.mkdirSync(fakeGamesDir, { recursive: true });
const fakeExes = {};
for (const name of [
  'PolsTestGame.exe', 'PolsStopGame.exe', 'PolsDisabled.exe', 'PolsUntracked.exe',
  'PolsManual.exe', 'PolsAdHoc.exe', 'PolsShutdown.exe', 'GogTest.exe',
  'EATest.exe', 'UbisoftTest.exe',
]) {
  const dest = path.join(fakeGamesDir, name);
  fs.copyFileSync(pingSrc, dest);
  fakeExes[name] = dest;
}

const testEnv = {
  ...process.env,
  POLS_NO_TRAY: '1',
  POLS_STEAM_DIR: steamRoot,
  POLS_EPIC_MANIFESTS_DIR: epicManifestsDir,
  POLS_AUTOSTART_REG_KEY: testRegKeys.autostart,
  POLS_GOG_REG_KEY: testRegKeys.gog,
  POLS_EA_REG_KEY: testRegKeys.ea,
  POLS_UBISOFT_REG_KEY: testRegKeys.ubisoft,
};

// ---------------------------------------------------------------------------
// Helpers: HTTP, hub lifecycle, fake game processes
// ---------------------------------------------------------------------------
function httpReq(port, method, p, opts = {}) {
  return new Promise((resolve, reject) => {
    const headers = { ...(opts.headers || {}) };
    let body = opts.body;
    if (body !== undefined && body !== null && !Buffer.isBuffer(body)) body = Buffer.from(String(body), 'utf8');
    if (body && body.length > 0 && !Object.keys(headers).some(h => h.toLowerCase() === 'content-length')) {
      headers['Content-Length'] = body.length;
    }
    const req = http.request({
      host: opts.host || '127.0.0.1',
      port,
      method,
      path: p,
      headers,
      agent: false,
      timeout: opts.timeout || 8000,
    }, res => {
      const chunks = [];
      res.on('data', c => chunks.push(c));
      res.on('end', () => {
        const raw = Buffer.concat(chunks);
        const text = raw.toString('utf8');
        let json = null;
        try { json = text.trim() ? JSON.parse(text) : null; } catch { json = null; }
        resolve({ status: res.statusCode, headers: res.headers, raw, text, json });
      });
    });
    req.on('error', reject);
    req.on('timeout', () => req.destroy(new Error(`request timeout: ${method} ${p}`)));
    if (body && body.length > 0) req.write(body);
    req.end();
  });
}

function jsonReq(port, method, p, obj, headers = {}) {
  const body = JSON.stringify(obj === undefined ? {} : obj);
  return httpReq(port, method, p, {
    headers: { 'Content-Type': 'application/json', ...headers },
    body,
  });
}

function freePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.unref();
    srv.on('error', reject);
    srv.listen(0, '127.0.0.1', () => {
      const port = srv.address().port;
      srv.close(() => resolve(port));
    });
  });
}

async function waitUntil(fn, timeoutMs, intervalMs, desc) {
  const deadline = Date.now() + timeoutMs;
  let lastErr = null;
  while (true) {
    try {
      const v = await fn();
      if (v) return v;
    } catch (e) {
      lastErr = e;
    }
    if (Date.now() >= deadline) break;
    await sleep(intervalMs);
  }
  throw new Error(`timed out after ${timeoutMs} ms waiting for ${desc}` +
    (lastErr && lastErr.message ? ` (last error: ${lastErr.message})` : ''));
}

const hubs = new Set();
const fakeProcs = new Set();
const isAlive = child => !!child && child.exitCode === null && child.signalCode === null;

function waitChildExit(child, timeoutMs = 2500) {
  return new Promise(resolve => {
    if (!isAlive(child)) return resolve();
    let done = false;
    const finish = () => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      resolve();
    };
    const timer = setTimeout(() => {
      try { child.kill('SIGKILL'); } catch {}
      finish();
    }, timeoutMs);
    child.once('exit', finish);
  });
}

function childExitsWithin(child, timeoutMs) {
  if (!isAlive(child)) return Promise.resolve(true);
  return new Promise(resolve => {
    let done = false;
    const finish = exited => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      child.removeListener('exit', onExit);
      resolve(exited);
    };
    const onExit = () => finish(true);
    const timer = setTimeout(() => finish(!isAlive(child)), timeoutMs);
    child.once('exit', onExit);
  });
}

async function killChild(child) {
  if (!child) return;
  if (isAlive(child)) {
    try { child.kill(); } catch {}
  }
  await waitChildExit(child, 2500);
  fakeProcs.delete(child);
}

function pidIsAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try { process.kill(pid, 0); return true; }
  catch (e) { return e && e.code !== 'ESRCH'; }
}

function killPidTree(pid) {
  if (!pidIsAlive(pid)) return;
  try { spawnSync('taskkill.exe', ['/PID', String(pid), '/T', '/F'], { encoding: 'utf8', windowsHide: true }); } catch {}
}

function launchFake(exePath) {
  const child = spawn(exePath, ['-n', '30', '127.0.0.1'], { windowsHide: true, stdio: 'ignore' });
  fakeProcs.add(child);
  child.once('exit', () => fakeProcs.delete(child));
  child.once('error', () => fakeProcs.delete(child));
  return child;
}

async function startHub({ dir = dataDir, listenAddr = null, args = [], env = testEnv } = {}) {
  const port = await freePort();
  const addr = listenAddr ? listenAddr(port) : `127.0.0.1:${port}`;
  const child = spawn(exe, ['serve', '-addr', addr, '-data', dir, ...args], {
    cwd: root,
    windowsHide: true,
    stdio: ['ignore', 'pipe', 'pipe'],
    env,
  });
  let out = '';
  let err = '';
  child.stdout.on('data', d => { out += d.toString(); });
  child.stderr.on('data', d => { err += d.toString(); });
  const hub = {
    child,
    port,
    addr,
    dataDir: dir,
    stopped: false,
    logs: () => `\n--- hub stdout ---\n${out}\n--- hub stderr ---\n${err}`,
  };
  try {
    await waitUntil(async () => {
      if (!isAlive(child)) throw new Error('hub exited early' + hub.logs());
      try {
        const r = await httpReq(port, 'GET', '/api/runs', { timeout: 600 });
        return r.status === 200;
      } catch {
        return false;
      }
    }, 8000, 100, 'hub readiness');
  } catch (e) {
    if (isAlive(child)) { try { child.kill(); } catch {} }
    await waitChildExit(child, 1500);
    throw e;
  }
  hubs.add(hub);
  return hub;
}

async function stopHub(hub) {
  if (!hub || hub.stopped) return;
  hub.stopped = true;
  // Gracefully stop any active recording so the recorder child finalizes and exits
  // before the hub is killed.
  try {
    const st = await httpReq(hub.port, 'GET', '/api/recording', { timeout: 1200 });
    if (st.status === 200 && st.json && st.json.active) {
      await jsonReq(hub.port, 'POST', '/api/recording/stop', {}, {}).catch(() => {});
      await waitUntil(async () => {
        const r = await httpReq(hub.port, 'GET', '/api/recording', { timeout: 1200 });
        return r.status === 200 && r.json && r.json.state === 'idle';
      }, 6000, 150, 'recorder idle during cleanup').catch(() => {});
    }
  } catch { /* hub may already be gone */ }
  if (isAlive(hub.child)) { try { hub.child.kill(); } catch {} }
  await waitChildExit(hub.child, 2000);
  hubs.delete(hub);
}

async function getGames(hub) {
  const r = await httpReq(hub.port, 'GET', '/api/games');
  assert(r.status === 200, `GET /api/games status ${r.status}: ${r.text}`);
  assert(r.json && Array.isArray(r.json.games), `GET /api/games invalid JSON: ${r.text}`);
  return r.json.games;
}

async function getStatus(hub) {
  const r = await httpReq(hub.port, 'GET', '/api/recording');
  assert(r.status === 200, `GET /api/recording status ${r.status}: ${r.text}`);
  assert(r.json && typeof r.json === 'object', `GET /api/recording invalid JSON: ${r.text}`);
  return r.json;
}

async function getRuns(hub) {
  const r = await httpReq(hub.port, 'GET', '/api/runs');
  assert(r.status === 200, `GET /api/runs status ${r.status}: ${r.text}`);
  assert(r.json && Array.isArray(r.json.runs), `GET /api/runs invalid JSON: ${r.text}`);
  return r.json.runs;
}

function assertTrackedRunMetadata(run, gameId, exeName, label) {
  assert(run.gameId === gameId, `${label} gameId: expected ${gameId}, got ${JSON.stringify(run.gameId)}`);
  const expectedExe = path.win32.basename(String(exeName).replace(/\//g, '\\')).toLowerCase();
  const actualExe = path.win32.basename(String(run.gameExe || '').replace(/\//g, '\\')).toLowerCase();
  assert(actualExe === expectedExe, `${label} gameExe: expected ${expectedExe}, got ${JSON.stringify(run.gameExe)}`);
}

async function addGameViaApi(hub, label, exeName, headers) {
  const payload = { exe: exeName };
  if (label !== undefined && label !== null) payload.label = label;
  const r = await jsonReq(hub.port, 'POST', '/api/games', payload, headers || {});
  assert(r.status === 200, `add game status ${r.status}: ${r.text}`);
  assert(r.json && r.json.game && typeof r.json.game.id === 'string' && r.json.game.id.length > 0, `add game invalid JSON: ${r.text}`);
  return r.json;
}

// ---------------------------------------------------------------------------
// Shared state across tests
// ---------------------------------------------------------------------------
const state = { hub: null, firstGameId: null, secondGameId: null, steamGameId: null, epicGameId: null };

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------
test('UI routes: /games served with no-store, dashboard links to games, method guards', async () => {
  const hub = await startHub();
  state.hub = hub;

  const dash = await httpReq(hub.port, 'GET', '/');
  assert(dash.status === 200, `GET / status ${dash.status}`);
  assert(String(dash.headers['content-type'] || '').includes('text/html'), 'GET / content-type');
  assert(dash.text.includes('Pols Hub'), 'dashboard body missing brand');
  assert(dash.text.includes('href="/games"'), 'dashboard header missing Games link');
  assert(dash.text.includes('href="/library"'), 'dashboard header missing Library link');

  for (const gp of ['/games', '/games/']) {
    const g = await httpReq(hub.port, 'GET', gp);
    assert(g.status === 200, `GET ${gp} status ${g.status}`);
    assert(String(g.headers['content-type'] || '').startsWith('text/html'), `GET ${gp} content-type: ${g.headers['content-type']}`);
    assert(String(g.headers['cache-control'] || '').includes('no-store'), `GET ${gp} missing no-store cache-control`);
    assert(g.text.includes('Auto-tracked games'), `GET ${gp} missing heading`);
    assert(g.text.includes('href="/library"'), `GET ${gp} missing Library link`);
    assert(g.text.includes('Scan installed games'), `GET ${gp} missing scan button`);
    assert(g.text.includes('Add game'), `GET ${gp} missing add game button`);
    assert(g.text.includes('Start with Windows'), `GET ${gp} missing autostart control`);
    assert(g.text.includes('/api/autostart') && g.text.includes("method: 'PUT'"), `GET ${gp} missing autostart API usage`);
    assert(g.text.includes('Record now') && g.text.includes('/api/recording/start'), `GET ${gp} missing manual recording control/API`);
    assert(g.text.includes('Stop recording'), `GET ${gp} missing stop button`);
    assert(g.text.includes('placeholder="Game.exe"'), `GET ${gp} missing exe placeholder`);
    assert(g.text.includes('/api/recording'), `GET ${gp} missing recording API usage`);
    assert(g.text.includes('application/json'), `GET ${gp} missing JSON content-type usage`);
    assert(g.text.includes('escapeHtml'), `GET ${gp} missing HTML escaping helper`);
    for (const source of ['Steam', 'Epic', 'GOG', 'EA', 'Ubisoft']) {
      assert(g.text.includes(source), `GET ${gp} missing ${source} launcher copy/badge label`);
    }
    assert(g.text.includes('Xbox/Game Pass games can be added manually'), `GET ${gp} missing Xbox/Game Pass limitation copy`);
  }

  const badMethod = await httpReq(hub.port, 'POST', '/games', { headers: { 'Content-Type': 'application/json' }, body: '{}' });
  assert(badMethod.status === 405, `POST /games status ${badMethod.status}`);
  assert(badMethod.json && typeof badMethod.json.error === 'string', 'POST /games 405 shape');

  const cmp = await httpReq(hub.port, 'GET', '/compare');
  assert(cmp.status === 200 && cmp.text.includes('Compare runs'), `GET /compare status ${cmp.status}`);

  const games = await getGames(hub);
  assert(games.length === 0, `fresh games list not empty: ${JSON.stringify(games)}`);

  const st = await getStatus(hub);
  assert(st.active === false && st.state === 'idle', `fresh status not idle: ${JSON.stringify(st)}`);
  for (const k of ['active', 'state', 'gameId', 'label', 'exe', 'pid', 'startedAt', 'lastError', 'lastExitCode', 'lastFinishedAt']) {
    assert(k in st, `status missing field ${k}`);
  }
  assert(st.gameId === null && st.label === null && st.exe === null && st.pid === null && st.startedAt === null, 'idle status fields should be null');

  const stopIdle = await jsonReq(hub.port, 'POST', '/api/recording/stop', {});
  assert(stopIdle.status === 200, `POST stop idle status ${stopIdle.status}`);
  assert(stopIdle.json && stopIdle.json.state === 'idle' && stopIdle.json.active === false, `stop idle body: ${stopIdle.text}`);
});

test('Manual games CRUD, validation, duplicates, games.json persistence across restart', async () => {
  const hub = state.hub;
  const first = await addGameViaApi(hub, '  My Game  ', 'C:\\Games\\My Game.exe', { 'Content-Type': 'Application/JSON; charset=utf-8' });
  assert(first.added === true, `expected added:true, got ${JSON.stringify(first)}`);
  const g1 = first.game;
  assert(g1.label === 'My Game', `label not trimmed: ${JSON.stringify(g1.label)}`);
  assert(g1.exe.toLowerCase() === 'my game.exe', `exe not normalized to basename: ${g1.exe}`);
  assert(g1.source === 'manual', `source: ${g1.source}`);
  assert(g1.enabled === true, `enabled: ${g1.enabled}`);
  assert(/^[A-Za-z0-9._-]+$/.test(g1.id), `id not URL-safe: ${g1.id}`);
  state.firstGameId = g1.id;

  const dup = await addGameViaApi(hub, 'Different label', 'my game.EXE');
  assert(dup.added === false, `duplicate exe should return added:false, got ${JSON.stringify(dup)}`);
  assert(dup.game.id === g1.id, `duplicate returned different id: ${dup.game.id} vs ${g1.id}`);
  assert((await getGames(hub)).length === 1, 'duplicate added a second entry');

  const invalidBodies = [
    { label: 'Bad', exe: 'notexe.txt' },
    { label: 'Bad', exe: '' },
    { label: 'Bad' },
    { label: 123, exe: 'Ok.exe' },
    { exe: 123 },
    [],
    'text',
  ];
  for (const b of invalidBodies) {
    const r = await jsonReq(hub.port, 'POST', '/api/games', b);
    assert(r.status === 400, `expected 400 for ${JSON.stringify(b)}, got ${r.status}: ${r.text}`);
    assert(r.json && typeof r.json.error === 'string' && r.json.error.length > 0, `400 error shape for ${JSON.stringify(b)}: ${r.text}`);
  }
  const malformed = await httpReq(hub.port, 'POST', '/api/games', { headers: { 'Content-Type': 'application/json' }, body: '{not json' });
  assert(malformed.status === 400 && malformed.json && malformed.json.error, `malformed JSON status ${malformed.status}: ${malformed.text}`);

  const second = await addGameViaApi(hub, null, 'Second.exe');
  assert(second.added === true, `second add: ${JSON.stringify(second)}`);
  assert(second.game.label === 'Second', `default label should be exe stem: ${second.game.label}`);
  state.secondGameId = second.game.id;
  assert((await getGames(hub)).length === 2, 'expected 2 games');

  const patch = await jsonReq(hub.port, 'PATCH', `/api/games/${encodeURIComponent(g1.id)}`, { enabled: false });
  assert(patch.status === 200 && patch.json && patch.json.game, `PATCH status ${patch.status}: ${patch.text}`);
  assert(patch.json.game.id === g1.id && patch.json.game.enabled === false, `PATCH body: ${patch.text}`);
  const afterPatch = await getGames(hub);
  assert(afterPatch.find(x => x.id === g1.id).enabled === false, 'PATCH did not persist enabled:false');

  const patchMissing = await jsonReq(hub.port, 'PATCH', '/api/games/no-such-game', { enabled: true });
  assert(patchMissing.status === 404, `PATCH unknown status ${patchMissing.status}`);
  assert(patchMissing.json && patchMissing.json.error === 'game not found', `PATCH unknown body: ${patchMissing.text}`);
  for (const b of [{}, { enabled: 'no' }, { enabled: 1 }]) {
    const r = await jsonReq(hub.port, 'PATCH', `/api/games/${encodeURIComponent(g1.id)}`, b);
    assert(r.status === 400, `PATCH invalid ${JSON.stringify(b)} status ${r.status}: ${r.text}`);
  }
  const patchMalformed = await httpReq(hub.port, 'PATCH', `/api/games/${encodeURIComponent(g1.id)}`, { headers: { 'Content-Type': 'application/json' }, body: '{' });
  assert(patchMalformed.status === 400, `PATCH malformed status ${patchMalformed.status}`);

  const del = await httpReq(hub.port, 'DELETE', `/api/games/${encodeURIComponent(second.game.id)}`);
  assert(del.status === 200, `DELETE status ${del.status}: ${del.text}`);
  assert(del.json && del.json.deleted === second.game.id, `DELETE body: ${del.text}`);
  assert((await getGames(hub)).length === 1, 'DELETE did not remove game');
  const delAgain = await httpReq(hub.port, 'DELETE', `/api/games/${encodeURIComponent(second.game.id)}`);
  assert(delAgain.status === 404 && delAgain.json && delAgain.json.error === 'game not found', `DELETE unknown: ${delAgain.status} ${delAgain.text}`);

  const gamesFile = path.join(dataDir, 'games.json');
  assert(fs.existsSync(gamesFile), 'games.json was not written');
  const rawCfg = fs.readFileSync(gamesFile, 'utf8');
  const cfg = JSON.parse(rawCfg);
  assert(cfg.version === 1, `games.json version: ${cfg.version}`);
  assert(Array.isArray(cfg.games) && cfg.games.length === 1, `games.json games: ${JSON.stringify(cfg.games)}`);
  assert(cfg.games[0].id === g1.id && cfg.games[0].label === 'My Game' && cfg.games[0].enabled === false, `games.json entry: ${JSON.stringify(cfg.games[0])}`);
  assert(cfg.games[0].exe.toLowerCase() === 'my game.exe', `games.json exe: ${cfg.games[0].exe}`);
  assert(!rawCfg.includes('C:\\\\Games') && !rawCfg.includes('Games\\\\My Game') && !/Games[\\/]+My Game/i.test(rawCfg), 'games.json leaked install path');
  assert(!fs.existsSync(gamesFile + '.tmp'), 'games.json.tmp left behind');

  // Restart hub against the same data dir: config must reload.
  await stopHub(hub);
  const hub2 = await startHub();
  state.hub = hub2;
  const reloaded = await getGames(hub2);
  assert(reloaded.length === 1, `reloaded games length ${reloaded.length}`);
  assert(reloaded[0].id === g1.id && reloaded[0].label === 'My Game' && reloaded[0].enabled === false, `reloaded game: ${JSON.stringify(reloaded[0])}`);
});

test('Windows autostart API reads, writes and removes only its HKCU test value', async () => {
  const hub = state.hub;
  const getBefore = await httpReq(hub.port, 'GET', '/api/autostart');
  assert(getBefore.status === 200 && getBefore.json && getBefore.json.enabled === false,
    `initial autostart status: ${getBefore.status} ${getBefore.text}`);

  const enabled = await jsonReq(hub.port, 'PUT', '/api/autostart', { enabled: true });
  assert(enabled.status === 200 && enabled.json && enabled.json.enabled === true,
    `enable autostart: ${enabled.status} ${enabled.text}`);
  const expectedCommand = `"${path.resolve(exe)}" serve --hidden`;
  assert(enabled.json.command === expectedCommand, `autostart command ${JSON.stringify(enabled.json.command)} != ${JSON.stringify(expectedCommand)}`);
  const query = reg(['query', hkcuKey(testRegKeys.autostart), '/v', 'Pols Hub']);
  assert(query.status === 0, `autostart registry value missing: ${query.stderr || query.stdout}`);
  assert(query.stdout.includes(expectedCommand), `registry command missing quoted exe/hidden flag: ${query.stdout}`);

  const getEnabled = await httpReq(hub.port, 'GET', '/api/autostart');
  assert(getEnabled.status === 200 && getEnabled.json && getEnabled.json.enabled === true,
    `GET enabled autostart: ${getEnabled.status} ${getEnabled.text}`);
  const disabled = await jsonReq(hub.port, 'PUT', '/api/autostart', { enabled: false });
  assert(disabled.status === 200 && disabled.json && disabled.json.enabled === false,
    `disable autostart: ${disabled.status} ${disabled.text}`);
  const getDisabled = await httpReq(hub.port, 'GET', '/api/autostart');
  assert(getDisabled.status === 200 && getDisabled.json && getDisabled.json.enabled === false,
    `GET disabled autostart: ${getDisabled.status} ${getDisabled.text}`);
  const absent = reg(['query', hkcuKey(testRegKeys.autostart), '/v', 'Pols Hub']);
  assert(absent.status !== 0 || !/Pols Hub/i.test(absent.stdout), `autostart registry value was not deleted: ${absent.stdout}`);

  for (const body of [{}, { enabled: 'yes' }, { enabled: 1 }, [], 'invalid']) {
    const r = await jsonReq(hub.port, 'PUT', '/api/autostart', body);
    assert(r.status === 400, `invalid autostart ${JSON.stringify(body)} status ${r.status}: ${r.text}`);
  }
});

test('Security guards: JSON Content-Type required for mutating routes; loopback-only control routes', async () => {
  const hub = state.hub;
  const id = state.firstGameId;
  const reqs = [
    ['POST', '/api/games', '{"label":"X","exe":"X.exe"}'],
    ['POST', '/api/games/scan', '{}'],
    ['PATCH', `/api/games/${encodeURIComponent(id)}`, '{"enabled":true}'],
    ['POST', '/api/recording/start', '{"gameId":"x"}'],
    ['POST', '/api/recording/stop', '{}'],
    ['PUT', '/api/autostart', '{"enabled":true}'],
    ['POST', '/api/shutdown', '{}'],
  ];
  for (const [method, p, body] of reqs) {
    const noType = await httpReq(hub.port, method, p, { body });
    assert(noType.status === 415, `${method} ${p} without content-type should be 415, got ${noType.status}: ${noType.text}`);
    assert(noType.json && typeof noType.json.error === 'string', `${method} ${p} 415 JSON error shape: ${noType.text}`);
    const plain = await httpReq(hub.port, method, p, { headers: { 'Content-Type': 'text/plain' }, body });
    assert(plain.status === 415, `${method} ${p} text/plain should be 415, got ${plain.status}: ${plain.text}`);
    assert(plain.json && typeof plain.json.error === 'string', `${method} ${p} 415 JSON error shape: ${plain.text}`);
  }

  const badMethods = [
    ['GET', `/api/games/${encodeURIComponent(id)}`],
    ['PUT', '/api/games/scan'],
    ['POST', '/api/recording'],
    ['GET', '/api/recording/start'],
    ['GET', '/api/recording/stop'],
    ['POST', '/api/autostart'],
    ['GET', '/api/shutdown'],
    ['DELETE', '/api/games/scan'],
  ];
  for (const [method, p] of badMethods) {
    const r = await httpReq(hub.port, method, p);
    assert(r.status === 405, `${method} ${p} should be 405, got ${r.status}: ${r.text}`);
    assert(r.json && typeof r.json.error === 'string', `${method} ${p} 405 JSON error shape: ${r.text}`);
  }

  // Loopback enforcement is only observable from a non-loopback address. Try a local LAN IP
  // when one exists; skip cleanly if the environment cannot route to it.
  let lanIp = null;
  try {
    for (const ifaces of Object.values(os.networkInterfaces())) {
      for (const ni of ifaces || []) {
        if (ni.family === 'IPv4' && !ni.internal && !ni.address.startsWith('169.254.')) { lanIp = ni.address; break; }
      }
      if (lanIp) break;
    }
  } catch { lanIp = null; }
  if (!lanIp) {
    console.log('     (note: no non-loopback IPv4 interface found; loopback-only request check skipped)');
    return;
  }
  const loopHub = await startHub({ dir: path.join(tmpRoot, 'loopback-data'), listenAddr: port => `0.0.0.0:${port}` });
  try {
    const local = await httpReq(loopHub.port, 'GET', '/api/games', { host: '127.0.0.1' });
    assert(local.status === 200, `loopback GET /api/games status ${local.status}`);
    let remote = null;
    let remoteErr = null;
    try {
      remote = await httpReq(loopHub.port, 'GET', '/api/games', { host: lanIp, timeout: 2500 });
    } catch (e) { remoteErr = e; }
    if (!remote) {
      console.log(`     (note: could not reach ${lanIp}:${loopHub.port} (${remoteErr && remoteErr.message}); loopback-only request check skipped)`);
      return;
    }
    assert(remote.status === 403, `non-loopback GET /api/games should be 403, got ${remote.status}: ${remote.text}`);
    assert(remote.json && remote.json.error === 'local requests only', `403 body: ${remote.text}`);
    const remotePost = await httpReq(loopHub.port, 'POST', '/api/recording/stop', {
      host: lanIp, headers: { 'Content-Type': 'application/json' }, body: '{}',
    });
    assert(remotePost.status === 403 && remotePost.json && remotePost.json.error === 'local requests only',
      `non-loopback POST /api/recording/stop should be 403, got ${remotePost.status}: ${remotePost.text}`);
    const remoteShutdown = await httpReq(loopHub.port, 'POST', '/api/shutdown', {
      host: lanIp, headers: { 'Content-Type': 'application/json' }, body: '{}',
    });
    assert(remoteShutdown.status === 403 && remoteShutdown.json && remoteShutdown.json.error === 'local requests only',
      `non-loopback POST /api/shutdown should be 403, got ${remoteShutdown.status}: ${remoteShutdown.text}`);
  } finally {
    await stopHub(loopHub);
  }
});

test('Steam/Epic discovery from fake roots, dedupe on repeat scan and against manual entries', async () => {
  const hub = state.hub;
  const scan = await jsonReq(hub.port, 'POST', '/api/games/scan', {});
  assert(scan.status === 200, `scan status ${scan.status}: ${scan.text}`);
  const res = scan.json;
  assert(res && typeof res.scanned === 'number' && typeof res.added === 'number' && Array.isArray(res.games), `scan shape: ${scan.text}`);
  assert(res.scanned >= 2, `expected at least 2 scanned games, got ${res.scanned}`);
  assert(res.added === 2, `expected 2 added games from fake roots, got ${res.added}: ${JSON.stringify(res.games)}`);
  assert(res.games.length === 3, `expected 3 total games (My Game + 2 scanned), got ${res.games.length}`);

  const steamGame = res.games.find(g => String(g.exe).toLowerCase() === 'testgame.exe');
  assert(steamGame, `steam game TestGame.exe missing: ${JSON.stringify(res.games)}`);
  assert(steamGame.source === 'steam', `steam source: ${steamGame.source}`);
  assert(steamGame.label === 'Test Game', `steam label: ${steamGame.label}`);
  assert(steamGame.id === 'steam-123', `steam id expected steam-123, got ${steamGame.id}`);
  assert(steamGame.enabled === true, `steam enabled: ${steamGame.enabled}`);
  state.steamGameId = steamGame.id;

  const epicGame = res.games.find(g => String(g.exe).toLowerCase() === 'epictest.exe');
  assert(epicGame, `epic game EpicTest.exe missing: ${JSON.stringify(res.games)}`);
  assert(epicGame.source === 'epic', `epic source: ${epicGame.source}`);
  assert(epicGame.label === 'Epic Test', `epic label: ${epicGame.label}`);
  assert(String(epicGame.id).startsWith('epic-'), `epic id: ${epicGame.id}`);
  assert(epicGame.enabled === true, `epic enabled: ${epicGame.enabled}`);
  state.epicGameId = epicGame.id;

  const rawCfg = fs.readFileSync(path.join(dataDir, 'games.json'), 'utf8');
  assert(rawCfg.includes('testgame.exe') || /TestGame\.exe/i.test(rawCfg), 'games.json missing scanned steam entry');
  assert(!rawCfg.includes('steamapps'), 'games.json leaked Steam install path');
  assert(!rawCfg.includes(tmpRoot.replace(/\\/g, '\\\\')) && !rawCfg.includes(fwd(tmpRoot)), 'games.json leaked temp install path');

  const scan2 = await jsonReq(hub.port, 'POST', '/api/games/scan', {});
  assert(scan2.status === 200, `repeat scan status ${scan2.status}: ${scan2.text}`);
  assert(scan2.json.added === 0, `repeat scan should add 0, got ${scan2.json.added}`);
  assert(scan2.json.scanned >= 2, `repeat scanned: ${scan2.json.scanned}`);
  assert(scan2.json.games.length === 3, `repeat scan games length: ${scan2.json.games.length}`);

  // Adding a manual entry for an already-discovered exe is a no-op returning the existing game.
  const dupSteam = await addGameViaApi(hub, 'Manual Duplicate', 'testgame.exe');
  assert(dupSteam.added === false, `manual duplicate of steam exe should be added:false: ${JSON.stringify(dupSteam)}`);
  assert(dupSteam.game.id === steamGame.id && dupSteam.game.source === 'steam', `manual duplicate returned: ${JSON.stringify(dupSteam.game)}`);
  const dupEpic = await addGameViaApi(hub, 'Manual Epic Duplicate', 'C:\\Somewhere\\EPICTEST.EXE');
  assert(dupEpic.added === false, `manual duplicate of epic exe should be added:false: ${JSON.stringify(dupEpic)}`);
  assert(dupEpic.game.id === epicGame.id && dupEpic.game.source === 'epic', `manual epic duplicate returned: ${JSON.stringify(dupEpic.game)}`);
  assert((await getGames(hub)).length === 3, 'manual duplicates changed game count');
});

test('GOG/EA/Ubisoft registry discovery labels, executable basenames, dedupe and malformed entries', async () => {
  const hub = state.hub;
  const gogDir = path.join(tmpRoot, 'GOG Test');
  const eaDir = path.join(tmpRoot, 'EA Test');
  const ubisoftDir = path.join(tmpRoot, 'Ubisoft Test');
  for (const dir of [gogDir, eaDir, ubisoftDir]) fs.mkdirSync(dir, { recursive: true });
  const gogExe = path.join(gogDir, 'GogTest.exe');
  const eaExe = path.join(eaDir, 'EATest.exe');
  const ubisoftExe = path.join(ubisoftDir, 'UbisoftTest.exe');
  fs.copyFileSync(fakeExes['GogTest.exe'], gogExe);
  fs.copyFileSync(fakeExes['EATest.exe'], eaExe);
  fs.copyFileSync(fakeExes['UbisoftTest.exe'], ubisoftExe);

  regAdd(`${testRegKeys.gog}\\12345`, 'gameName', 'GOG Test');
  regAdd(`${testRegKeys.gog}\\12345`, 'path', gogDir);
  regAdd(`${testRegKeys.gog}\\12345`, 'exe', gogExe);
  regAdd(`${testRegKeys.ea}\\PolsTestEA`, 'ProductName', 'EA Test Game');
  regAdd(`${testRegKeys.ea}\\PolsTestEA`, 'Install Dir', eaDir);
  regAdd(`${testRegKeys.ubisoft}\\67890`, 'InstallDir', ubisoftDir);

  const scan = await jsonReq(hub.port, 'POST', '/api/games/scan', {});
  assert(scan.status === 200 && scan.json && Array.isArray(scan.json.games),
    `launcher scan: ${scan.status} ${scan.text}`);
  assert(scan.json.added === 3, `expected 3 launcher games, added ${scan.json.added}: ${JSON.stringify(scan.json.games)}`);
  const expected = [
    { source: 'gog', exe: 'GogTest.exe', label: 'GOG Test' },
    { source: 'ea', exe: 'EATest.exe', label: 'EA Test Game' },
    { source: 'ubisoft', exe: 'UbisoftTest.exe', label: 'Ubisoft Test' },
  ];
  for (const want of expected) {
    const game = scan.json.games.find(g => String(g.exe).toLowerCase() === want.exe.toLowerCase());
    assert(game, `${want.source} exe missing: ${JSON.stringify(scan.json.games)}`);
    assert(game.source === want.source, `${want.source} source: ${game.source}`);
    assert(game.label === want.label, `${want.source} label: ${game.label}`);
    assert(!path.isAbsolute(game.exe) && !game.exe.includes('\\'), `${want.source} exe should be basename only: ${game.exe}`);
    assert(game.enabled === true, `${want.source} should default enabled`);
  }
  const rawCfg = fs.readFileSync(path.join(dataDir, 'games.json'), 'utf8');
  assert(!rawCfg.includes(tmpRoot.replace(/\\/g, '\\\\')) && !rawCfg.includes(fwd(tmpRoot)),
    'games.json leaked GOG/EA/Ubisoft install paths');

  // Bad/missing metadata is skipped without failing the overall scan.
  regAdd(`${testRegKeys.gog}\\malformed`, 'gameName', 'Malformed');
  regAdd(`${testRegKeys.gog}\\malformed`, 'path', path.join(tmpRoot, 'missing-install'));
  regAdd(`${testRegKeys.gog}\\malformed`, 'exe', 'not-an-executable.txt');
  const rescan = await jsonReq(hub.port, 'POST', '/api/games/scan', {});
  assert(rescan.status === 200, `scan with malformed launcher entries failed: ${rescan.status} ${rescan.text}`);
  assert(rescan.json.added === 0, `launcher rescan should dedupe, added ${rescan.json.added}`);
  assert(rescan.json.games.length === 6, `launcher rescan games count: ${rescan.json.games.length}`);
});

test('Manual record now: tracked and ad-hoc starts, active conflict, validation and uploaded runs', async () => {
  const hub = state.hub;
  const tracked = await addGameViaApi(hub, 'Pols Manual Start', 'PolsManual.exe');
  assert(tracked.added === true, `add manual-start fixture: ${JSON.stringify(tracked)}`);
  const disabled = await jsonReq(hub.port, 'PATCH', `/api/games/${encodeURIComponent(tracked.game.id)}`, { enabled: false });
  assert(disabled.status === 200 && disabled.json.game.enabled === false, `disable manual-start fixture: ${disabled.status} ${disabled.text}`);

  async function finishAndFindRun(label) {
    await sleep(1200);
    const stop = await jsonReq(hub.port, 'POST', '/api/recording/stop', {});
    assert(stop.status === 200 && stop.json, `manual stop ${label}: ${stop.status} ${stop.text}`);
    await waitUntil(async () => {
      const st = await getStatus(hub);
      return st.state === 'idle' && st.active === false;
    }, 8000, 150, `${label} recording to stop`);
    const run = await waitUntil(async () => (await getRuns(hub)).find(r => r.label === label) || null,
      8000, 150, `${label} run to upload`);
    assert(run.sampleCount > 0, `${label} sampleCount: ${run.sampleCount}`);
    assert(fs.existsSync(path.join(dataDir, 'runs', `${run.id}.pols`)), `${label} uploaded .pols missing from hub data`);
    return run;
  }

  const trackedProc = launchFake(fakeExes['PolsManual.exe']);
  try {
    await sleep(700);
    const idle = await getStatus(hub);
    assert(idle.state === 'idle' && idle.active === false, `disabled game auto-started before manual start: ${JSON.stringify(idle)}`);

    const start = await jsonReq(hub.port, 'POST', '/api/recording/start', { gameId: tracked.game.id });
    assert(start.status === 200 && start.json && start.json.active === true,
      `tracked manual start: ${start.status} ${start.text}`);
    assert(start.json.gameId === tracked.game.id && start.json.label === 'Pols Manual Start',
      `tracked manual status: ${JSON.stringify(start.json)}`);
    const active = await waitUntil(async () => {
      const st = await getStatus(hub);
      return st.active && st.gameId === tracked.game.id && st.state === 'recording' ? st : null;
    }, 8000, 150, 'tracked manual recording state');

    const conflict = await jsonReq(hub.port, 'POST', '/api/recording/start', { label: 'Second', exe: 'PolsAdHoc.exe' });
    assert(conflict.status === 409 && conflict.json && /recording already active/i.test(conflict.json.error),
      `duplicate active start should be 409: ${conflict.status} ${conflict.text}`);
    assert(active.pid > 0, `tracked recorder pid: ${active.pid}`);
    const trackedRun = await finishAndFindRun('Pols Manual Start');
    assert(trackedRun.source === 'pols', `tracked run source: ${trackedRun.source}`);
    assertTrackedRunMetadata(trackedRun, tracked.game.id, tracked.game.exe, 'manual tracked run');
  } finally {
    await killChild(trackedProc);
  }

  const adhocProc = launchFake(fakeExes['PolsAdHoc.exe']);
  try {
    const adhoc = await jsonReq(hub.port, 'POST', '/api/recording/start', {
      label: 'Pols Ad Hoc Start',
      exe: fakeExes['PolsAdHoc.exe'],
    });
    assert(adhoc.status === 200 && adhoc.json && adhoc.json.active === true,
      `ad-hoc manual start: ${adhoc.status} ${adhoc.text}`);
    assert(adhoc.json.gameId === null && adhoc.json.label === 'Pols Ad Hoc Start' &&
      String(adhoc.json.exe).toLowerCase() === 'polsadhoc.exe', `ad-hoc status: ${JSON.stringify(adhoc.json)}`);
    const run = await finishAndFindRun('Pols Ad Hoc Start');
    assert(run.source === 'pols', `ad-hoc run source: ${run.source}`);
    assert(run.gameId === undefined || run.gameId === null,
      `ad-hoc run should omit gameId: ${JSON.stringify(run)}`);
    assert(path.win32.basename(String(run.gameExe || '').replace(/\//g, '\\')).toLowerCase() === 'polsadhoc.exe',
      `ad-hoc gameExe should be normalized basename: ${JSON.stringify(run.gameExe)}`);
  } finally {
    await killChild(adhocProc);
  }

  const unknown = await jsonReq(hub.port, 'POST', '/api/recording/start', { gameId: 'not-a-real-game' });
  assert(unknown.status === 404 && unknown.json && unknown.json.error, `unknown gameId: ${unknown.status} ${unknown.text}`);
  for (const body of [
    {}, { gameId: 7 }, { gameId: '' }, { label: 'Missing exe' }, { exe: 'bad.txt' },
    { label: 123, exe: 'Valid.exe' }, [], 'not an object',
  ]) {
    const r = await jsonReq(hub.port, 'POST', '/api/recording/start', body);
    assert(r.status === 400, `invalid manual start ${JSON.stringify(body)}: ${r.status} ${r.text}`);
  }
  const malformed = await httpReq(hub.port, 'POST', '/api/recording/start', {
    headers: { 'Content-Type': 'application/json' }, body: '{',
  });
  assert(malformed.status === 400, `malformed manual start JSON: ${malformed.status} ${malformed.text}`);
});

test('Graceful shutdown stops recorder, exits hub and preserves uploaded .pols run', async () => {
  const shutdownData = path.join(tmpRoot, 'shutdown-hub-data');
  const hub = await startHub({ dir: shutdownData });
  let gameProc = null;
  let recorderPid = null;
  try {
    const noType = await httpReq(hub.port, 'POST', '/api/shutdown', { body: '{}' });
    assert(noType.status === 415, `non-JSON shutdown should be 415: ${noType.status} ${noType.text}`);
    const wrongMethod = await httpReq(hub.port, 'GET', '/api/shutdown');
    assert(wrongMethod.status === 405, `GET shutdown should be 405: ${wrongMethod.status} ${wrongMethod.text}`);

    gameProc = launchFake(fakeExes['PolsShutdown.exe']);
    const start = await jsonReq(hub.port, 'POST', '/api/recording/start', {
      label: 'Pols Graceful Shutdown',
      exe: fakeExes['PolsShutdown.exe'],
    });
    assert(start.status === 200 && start.json && start.json.active, `shutdown recording start: ${start.status} ${start.text}`);
    const active = await waitUntil(async () => {
      const st = await getStatus(hub);
      return st.active && st.state === 'recording' ? st : null;
    }, 8000, 150, 'shutdown fixture recording');
    recorderPid = active.pid;
    assert(Number.isInteger(recorderPid) && recorderPid > 0, `shutdown recorder pid: ${recorderPid}`);
    await sleep(1400);

    const request = await jsonReq(hub.port, 'POST', '/api/shutdown', {});
    assert(request.status === 200 && request.json && request.json.shuttingDown === true,
      `shutdown response: ${request.status} ${request.text}`);
    const exited = await childExitsWithin(hub.child, 12000);
    assert(exited, `hub did not exit within 12 seconds${hub.logs()}`);
    hub.stopped = true;
    hubs.delete(hub);
    await waitUntil(() => !pidIsAlive(recorderPid), 6000, 100, 'recorder child to exit after graceful shutdown');

    const runsDir = path.join(shutdownData, 'runs');
    const runFiles = fs.existsSync(runsDir) ? fs.readdirSync(runsDir).filter(name => /\.pols$/i.test(name)) : [];
    assert(runFiles.length > 0, `graceful shutdown did not leave an uploaded .pols run in ${runsDir}`);
    assert(fs.statSync(path.join(runsDir, runFiles[0])).size > 20, 'shutdown .pols run is empty');
  } finally {
    if (gameProc) await killChild(gameProc);
    if (isAlive(hub.child)) await stopHub(hub);
    else { hub.stopped = true; hubs.delete(hub); }
    if (recorderPid && pidIsAlive(recorderPid)) {
      killPidTree(recorderPid);
      await waitUntil(() => !pidIsAlive(recorderPid), 3000, 100, 'recorder cleanup').catch(() => {});
    }
  }
});

test('Auto start: launching a tracked game starts recording, Stop finalizes and uploads the run', async () => {
  const hub = state.hub;
  const added = await addGameViaApi(hub, 'Pols Test Game', 'PolsTestGame.exe');
  assert(added.added === true && added.game.enabled === true, `add fake test game: ${JSON.stringify(added)}`);
  const gameId = added.game.id;

  const beforeRuns = await getRuns(hub);
  assert(!beforeRuns.some(r => r.label === 'Pols Test Game'), 'unexpected pre-existing run for Pols Test Game');

  const game = launchFake(fakeExes['PolsTestGame.exe']);
  let rec;
  try {
    rec = await waitUntil(async () => {
      const st = await getStatus(hub);
      return st.state === 'recording' && st.gameId === gameId ? st : null;
    }, 8000, 150, 'recording to start for PolsTestGame.exe');
  } catch (e) {
    await killChild(game);
    throw new Error(e.message + hub.logs());
  }
  try {
    assert(rec.active === true, `active: ${JSON.stringify(rec)}`);
    assert(rec.label === 'Pols Test Game', `label: ${rec.label}`);
    assert(String(rec.exe).toLowerCase() === 'polstestgame.exe', `exe: ${rec.exe}`);
    assert(typeof rec.pid === 'number' && rec.pid > 0, `pid: ${rec.pid}`);
    assert(typeof rec.startedAt === 'string' && !isNaN(Date.parse(rec.startedAt)), `startedAt: ${rec.startedAt}`);

    // Let the recorder collect a few samples before asking for a graceful stop.
    await sleep(1500);

    const stop = await jsonReq(hub.port, 'POST', '/api/recording/stop', {});
    assert(stop.status === 200, `stop status ${stop.status}: ${stop.text}`);
    assert(stop.json && typeof stop.json.state === 'string', `stop body: ${stop.text}`);

    const idle = await waitUntil(async () => {
      const st = await getStatus(hub);
      return st.state === 'idle' && st.active === false ? st : null;
    }, 8000, 150, 'recording to become idle after Stop');
    assert(idle.gameId === null && idle.label === null && idle.exe === null && idle.pid === null && idle.startedAt === null,
      `idle status fields should be null: ${JSON.stringify(idle)}`);

    const run = await waitUntil(async () => {
      const runs = await getRuns(hub);
      return runs.find(r => r.label === 'Pols Test Game') || null;
    }, 8000, 150, 'uploaded run for Pols Test Game');
    assert(typeof run.id === 'string' && run.id.length > 0, `run id: ${JSON.stringify(run)}`);
    assert(run.sampleCount > 0, `run sampleCount: ${run.sampleCount}`);
    assert(run.durationMs >= 0, `run durationMs: ${run.durationMs}`);
    assert(run.source === 'pols', `run source: ${run.source}`);
    assertTrackedRunMetadata(run, gameId, 'PolsTestGame.exe', 'auto-start run');

    const raw = await httpReq(hub.port, 'GET', `/api/runs/${encodeURIComponent(run.id)}/pols`);
    assert(raw.status === 200, `run download status ${raw.status}`);
    assert(raw.raw.length > 20 && (raw.raw.subarray(0, 4).toString('latin1') === 'POLS' || raw.raw.subarray(0, 4).toString('latin1') === 'NPF1'), 'downloaded run has bad magic');
    const report = await httpReq(hub.port, 'GET', `/run/${encodeURIComponent(run.id)}`);
    assert(report.status === 200 && report.text.includes('window.__RUN__'), `run report status ${report.status}`);
  } finally {
    await killChild(game);
  }
  // Give the supervisor a poll tick to observe the game exit and clear stop suppression.
  await sleep(700);
  const after = await getStatus(hub);
  assert(after.state === 'idle' && after.active === false, `expected idle after killing fake game: ${JSON.stringify(after)}`);
});

test('Auto stop: killing the tracked game stops recording and uploads the run', async () => {
  const hub = state.hub;
  const added = await addGameViaApi(hub, 'Pols Auto Stop Game', 'PolsStopGame.exe');
  assert(added.added === true && added.game.enabled === true, `add auto-stop game: ${JSON.stringify(added)}`);
  const gameId = added.game.id;

  const game = launchFake(fakeExes['PolsStopGame.exe']);
  let rec;
  try {
    rec = await waitUntil(async () => {
      const st = await getStatus(hub);
      return st.state === 'recording' && st.gameId === gameId ? st : null;
    }, 8000, 150, 'recording to start for PolsStopGame.exe');
    assert(rec.active === true, `active: ${JSON.stringify(rec)}`);
    await sleep(1500);
    await killChild(game);
    const idle = await waitUntil(async () => {
      const st = await getStatus(hub);
      return st.state === 'idle' && st.active === false ? st : null;
    }, 8000, 150, 'recording to stop after game exit');
    assert(idle.lastFinishedAt && !isNaN(Date.parse(idle.lastFinishedAt)), `lastFinishedAt after auto stop: ${JSON.stringify(idle)}`);
  } catch (e) {
    await killChild(game);
    throw new Error(e.message + hub.logs());
  }
  await killChild(game);

  const run = await waitUntil(async () => {
    const runs = await getRuns(hub);
    return runs.find(r => r.label === 'Pols Auto Stop Game') || null;
  }, 8000, 150, 'uploaded run for Pols Auto Stop Game');
  assert(run.sampleCount > 0, `auto-stop run sampleCount: ${run.sampleCount}`);
  assert(run.source === 'pols', `auto-stop run source: ${run.source}`);
  assertTrackedRunMetadata(run, gameId, 'PolsStopGame.exe', 'auto-stop run');
  const raw = await httpReq(hub.port, 'GET', `/api/runs/${encodeURIComponent(run.id)}/pols`);
  assert(raw.status === 200 && raw.raw.length > 20, 'auto-stop run not downloadable');
  await sleep(500);
});

test('Disabled games and untracked processes do not auto-start recording', async () => {
  const hub = state.hub;
  const added = await addGameViaApi(hub, 'Pols Disabled Game', 'PolsDisabled.exe');
  assert(added.added === true, `add disabled game: ${JSON.stringify(added)}`);
  const patch = await jsonReq(hub.port, 'PATCH', `/api/games/${encodeURIComponent(added.game.id)}`, { enabled: false });
  assert(patch.status === 200 && patch.json && patch.json.game && patch.json.game.enabled === false, `disable game: ${patch.status} ${patch.text}`);

  const baselineRuns = (await getRuns(hub)).length;

  const disabledProc = launchFake(fakeExes['PolsDisabled.exe']);
  try {
    await sleep(1800);
    const st = await getStatus(hub);
    assert(st.state === 'idle' && st.active === false, `disabled game started recording: ${JSON.stringify(st)}`);
    const runs = await getRuns(hub);
    assert(!runs.some(r => r.label === 'Pols Disabled Game'), 'disabled game produced a run');
    assert(runs.length === baselineRuns, 'disabled game changed run count');
  } finally {
    await killChild(disabledProc);
  }

  const games = await getGames(hub);
  assert(!games.some(g => String(g.exe).toLowerCase() === 'polsuntracked.exe'), 'untracked exe unexpectedly tracked');

  const untrackedProc = launchFake(fakeExes['PolsUntracked.exe']);
  try {
    await sleep(1300);
    const st = await getStatus(hub);
    assert(st.state === 'idle' && st.active === false, `untracked process started recording: ${JSON.stringify(st)}`);
    const runs = await getRuns(hub);
    assert(runs.length === baselineRuns, 'untracked process changed run count');
  } finally {
    await killChild(untrackedProc);
  }
});

// ---------------------------------------------------------------------------
// Runner + cleanup
// ---------------------------------------------------------------------------
let passed = 0, failed = 0;
try {
  for (const t of tests) {
    try {
      await t.fn();
      passed++;
      console.log(`ok   ${t.name}`);
    } catch (e) {
      failed++;
      console.error(`FAIL ${t.name}\n     ${e && e.stack ? e.stack.split('\n').slice(0, 4).join('\n     ') : e}`);
    }
  }
} finally {
  // Stop any active recording via the hub first, then kill hubs and fake game processes.
  for (const hub of Array.from(hubs)) {
    try { await stopHub(hub); } catch {}
  }
  for (const child of Array.from(fakeProcs)) {
    try { await killChild(child); } catch {}
  }
  await sleep(150);
  cleanupTestRegistryKeys();
  try { fs.rmSync(tmpRoot, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }); } catch {}
}
console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
