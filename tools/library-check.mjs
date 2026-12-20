#!/usr/bin/env node
// End-to-end tests for the experimental game-centric Library and settings APIs.
//
// Usage: node tools/library-check.mjs
// No npm dependencies. Uses a temporary hub data directory, isolated launcher
// roots and HKCU test key. The optional browser smoke test uses headless Edge
// and Node's built-in WebSocket/CDP client.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import net from 'node:net';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const exe = path.resolve(process.env.POLS_EXE || path.join(root, 'bin', process.platform === 'win32' ? 'pols.exe' : 'pols'));
if (!fs.existsSync(exe)) {
  console.error(`Built binary not found at ${exe}. Run build.ps1 first.`);
  process.exit(2);
}
if (process.platform !== 'win32') {
  console.error('library-check.mjs targets Windows (HKCU registry and Edge).');
  process.exit(2);
}

const tests = [];
const SKIP = Symbol('skip');
function test(name, fn) { tests.push({ name, fn }); }
function assert(cond, msg) { if (!cond) throw new Error(msg); }
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

// ---------------------------------------------------------------------------
// Fixtures: temporary hub data, isolated launcher roots and a unique HKCU key
// ---------------------------------------------------------------------------
const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'pols-library-check-'));
const dataDir = path.join(tmpRoot, 'hub-data');
const fakeGamesDir = path.join(tmpRoot, 'fake-games');
fs.mkdirSync(fakeGamesDir, { recursive: true });
const fakeGameExe = path.join(fakeGamesDir, 'PolsTestLibrary.exe');
fs.writeFileSync(fakeGameExe, Buffer.from('MZ fake Library fixture (never executed)\n'));

const registryRoot = `Software\\Pols\\LibraryCheck-${process.pid}-${Date.now()}-${Math.random().toString(16).slice(2)}`;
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

function cleanupTestRegistryKeys() {
  try { reg(['delete', hkcuKey(registryRoot), '/f']); } catch {}
}
cleanupTestRegistryKeys();
process.once('exit', cleanupTestRegistryKeys);

const testEnv = {
  ...process.env,
  POLS_NO_TRAY: '1',
  POLS_NO_OPEN: '1',
  POLS_STEAM_DIR: path.join(tmpRoot, 'nonexistent-steam-root'),
  POLS_EPIC_MANIFESTS_DIR: path.join(tmpRoot, 'nonexistent-epic-manifests'),
  POLS_GOG_REG_KEY: testRegKeys.gog,
  POLS_EA_REG_KEY: testRegKeys.ea,
  POLS_UBISOFT_REG_KEY: testRegKeys.ubisoft,
  POLS_AUTOSTART_REG_KEY: testRegKeys.autostart,
};

// ---------------------------------------------------------------------------
// Helpers: HTTP, hub lifecycle, test data and registry
// ---------------------------------------------------------------------------
function httpReq(port, method, requestPath, opts = {}) {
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
      path: requestPath,
      headers,
      agent: false,
      timeout: opts.timeout || 8000,
    }, res => {
      const chunks = [];
      res.on('data', chunk => chunks.push(chunk));
      res.on('end', () => {
        const raw = Buffer.concat(chunks);
        const text = raw.toString('utf8');
        let json = null;
        try { json = text.trim() ? JSON.parse(text) : null; } catch {}
        resolve({ status: res.statusCode, headers: res.headers, raw, text, json });
      });
    });
    req.on('error', reject);
    req.on('timeout', () => req.destroy(new Error(`request timeout: ${method} ${requestPath}`)));
    if (body && body.length > 0) req.write(body);
    req.end();
  });
}

function jsonReq(port, method, requestPath, obj, headers = {}) {
  return httpReq(port, method, requestPath, {
    headers: { 'Content-Type': 'application/json', ...headers },
    body: JSON.stringify(obj === undefined ? {} : obj),
  });
}

function freePort() {
  return new Promise((resolve, reject) => {
    const server = net.createServer();
    server.unref();
    server.on('error', reject);
    server.listen(0, '127.0.0.1', () => {
      const port = server.address().port;
      server.close(() => resolve(port));
    });
  });
}

async function waitUntil(fn, timeoutMs, intervalMs, description) {
  const deadline = Date.now() + timeoutMs;
  let lastErr = null;
  while (true) {
    try {
      const value = await fn();
      if (value) return value;
    } catch (error) {
      lastErr = error;
    }
    if (Date.now() >= deadline) break;
    await sleep(intervalMs);
  }
  throw new Error(`timed out after ${timeoutMs} ms waiting for ${description}` +
    (lastErr?.message ? ` (last error: ${lastErr.message})` : ''));
}

const hubs = new Set();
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
      try { child.kill(); } catch {}
      finish();
    }, timeoutMs);
    child.once('exit', finish);
  });
}

async function startHub({ dir = dataDir, listenAddr = null } = {}) {
  const port = await freePort();
  const addr = listenAddr ? listenAddr(port) : `127.0.0.1:${port}`;
  const child = spawn(exe, ['serve', '-addr', addr, '-data', dir], {
    cwd: root,
    windowsHide: true,
    stdio: ['ignore', 'pipe', 'pipe'],
    env: testEnv,
  });
  let stdout = '';
  let stderr = '';
  child.stdout.on('data', data => { stdout += data.toString(); });
  child.stderr.on('data', data => { stderr += data.toString(); });
  const hub = {
    child,
    port,
    addr,
    dataDir: dir,
    stopped: false,
    logs: () => `\n--- hub stdout ---\n${stdout}\n--- hub stderr ---\n${stderr}`,
  };
  try {
    await waitUntil(async () => {
      if (!isAlive(child)) throw new Error(`hub exited early${hub.logs()}`);
      try {
        const response = await httpReq(port, 'GET', '/api/runs', { timeout: 600 });
        return response.status === 200;
      } catch {
        return false;
      }
    }, 8000, 100, 'hub readiness');
  } catch (error) {
    if (isAlive(child)) { try { child.kill(); } catch {} }
    await waitChildExit(child, 1500);
    throw error;
  }
  hubs.add(hub);
  return hub;
}

async function stopHub(hub) {
  if (!hub || hub.stopped) return;
  hub.stopped = true;
  if (isAlive(hub.child)) { try { hub.child.kill(); } catch {} }
  await waitChildExit(hub.child, 2500);
  hubs.delete(hub);
}

let hubGroup = 0;
function hubTest(name, fn) {
  test(name, async () => {
    const existing = new Set(hubs);
    const hub = await startHub({ dir: path.join(tmpRoot, `hub-group-${++hubGroup}`) });
    try {
      return await fn(hub);
    } finally {
      for (const active of Array.from(hubs)) {
        if (!existing.has(active)) await stopHub(active);
      }
    }
  });
}

async function getSettings(hub) {
  const response = await httpReq(hub.port, 'GET', '/api/settings');
  assert(response.status === 200 && response.json, `GET /api/settings: ${response.status} ${response.text}`);
  return response.json;
}

async function getRuns(hub) {
  const response = await httpReq(hub.port, 'GET', '/api/runs');
  assert(response.status === 200 && response.json && Array.isArray(response.json.runs),
    `GET /api/runs: ${response.status} ${response.text}`);
  return response.json.runs;
}

function buildPols({ id, label, gameId, gameExe, samples = makeSamples() }) {
  const columns = [
    { key: 'fps', label: 'FPS', unit: 'FPS', decimals: 1, chart: 'Framerate', color: '#ff5c4d' },
    { key: 'frame_ms', label: 'Avg frame time', unit: 'ms', decimals: 2, chart: 'Frame time', color: '#5ec8ff' },
    { key: 'gpu_usage', label: 'GPU utilization', unit: '%', decimals: 1, chart: 'GPU utilization', color: '#ff6b5e' },
    { key: 'gpu_power', label: 'GPU power', unit: 'W', decimals: 1, chart: 'GPU power', color: '#fbbf24' },
    { key: 'gpu_sclk', label: 'GPU core clock', unit: 'MHz', decimals: 0, chart: 'GPU clock', color: '#6ee7b7' },
    { key: 'gpu_voltage', label: 'GPU voltage', unit: 'mV', decimals: 0, chart: 'GPU voltage', color: '#c084fc' },
  ];
  const header = {
    id,
    label,
    startedAt: new Date(Date.now() - 60_000).toISOString(),
    source: 'pols',
    durationMs: samples.length ? samples[samples.length - 1].t : 0,
    sampler: { intervalMs: 50, rateHz: 20, samples: samples.length },
    columns,
  };
  if (gameId) header.gameId = gameId;
  if (gameExe) header.gameExe = gameExe;
  const headerBytes = Buffer.from(JSON.stringify(header), 'utf8');
  const numCols = columns.length;
  const out = Buffer.alloc(20 + headerBytes.length + samples.length * (4 + 4 * numCols));
  out.write('POLS', 0, 'latin1');
  out.writeUInt16LE(1, 4);
  out.writeUInt16LE(0, 6);
  out.writeUInt32LE(headerBytes.length, 8);
  out.writeUInt32LE(samples.length, 12);
  out.writeUInt16LE(numCols, 16);
  out.writeUInt16LE(0, 18);
  headerBytes.copy(out, 20);
  let offset = 20 + headerBytes.length;
  for (const sample of samples) {
    out.writeUInt32LE(sample.t, offset);
    offset += 4;
    for (const value of sample.values) {
      out.writeFloatLE(value, offset);
      offset += 4;
    }
  }
  return out;
}

function makeSamples() {
  const samples = [];
  for (let i = 0; i < 120; i++) {
    const dip = i >= 66 && i <= 82;
    const fps = dip ? (i % 3 === 0 ? 19 : 24) : 60 + (i % 5) * 0.2;
    samples.push({
      t: i * 50,
      values: [
        fps,
        1000 / fps,
        dip ? 42 : 93,
        dip ? 112 : 220,
        dip ? 1280 : 2320,
        dip ? 810 : 1050,
      ],
    });
  }
  return samples;
}

function readPolsHeader(raw) {
  assert(raw.length >= 20, `download too short for POLS header: ${raw.length} bytes`);
  assert(raw.subarray(0, 4).toString('latin1') === 'POLS', 'download magic is not POLS');
  assert(raw.readUInt16LE(4) === 1, 'download version is not 1');
  const headerLen = raw.readUInt32LE(8);
  assert(20 + headerLen <= raw.length, 'download header length exceeds file size');
  return JSON.parse(raw.subarray(20, 20 + headerLen).toString('utf8'));
}

function registryValue() {
  return reg(['query', hkcuKey(testRegKeys.autostart), '/v', 'Pols Hub']);
}

function normalizedPath(value) {
  return String(value).replace(/\//g, '\\').replace(/\\+$/, '').toLowerCase();
}

function getLanIpv4() {
  for (const interfaces of Object.values(os.networkInterfaces())) {
    for (const iface of interfaces || []) {
      if (iface.family === 'IPv4' && !iface.internal && !iface.address.startsWith('169.254.')) return iface.address;
    }
  }
  return null;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------
hubTest('Library route, guards, local assets, copy rules and navigation links', async hub => {
  for (const route of ['/library', '/library/']) {
    const response = await httpReq(hub.port, 'GET', route);
    assert(response.status === 200, `GET ${route}: ${response.status} ${response.text}`);
    assert(/^text\/html;\s*charset=utf-8$/i.test(String(response.headers['content-type'] || '')),
      `${route} Content-Type: ${response.headers['content-type']}`);
    assert(String(response.headers['cache-control'] || '').toLowerCase().includes('no-store'),
      `${route} missing Cache-Control: no-store`);
    const html = response.text;
    for (const expected of [
      '/anomaly-core.js', '/api/runs', '/api/games', '/api/recording',
      '/api/settings', '/api/autostart', '#settings',
    ]) {
      assert(html.includes(expected), `${route} missing ${expected}`);
    }
    assert(/settings/i.test(html) && /Start with Windows/i.test(html), `${route} missing Settings UI markers`);
    assert(html.includes('/wordmark.png') && html.includes('/favicon.ico') && html.includes('/icon.png'),
      `${route} missing brand assets`);
    const forbidden = ['\u2014', '\u2013', '\u00b7', '\u2022'];
    for (const char of forbidden) assert(!html.includes(char), `${route} contains forbidden separator ${JSON.stringify(char)}`);
    const protocolUrls = [...html.matchAll(/\bhttps?:\/\/[^\s"'<>)}]+/gi)].map(match => match[0]);
    for (const url of protocolUrls) {
      let hostname = '';
      try { hostname = new URL(url).hostname.toLowerCase(); } catch {}
      assert(['localhost', '127.0.0.1', '::1', '[::1]'].includes(hostname),
        `${route} contains external URL ${url}`);
    }
    const externalAssets = [...html.matchAll(/<(?:script|link)\b[^>]*(?:src|href)\s*=\s*["'](https?:\/\/[^"']+)["'][^>]*>/gi)];
    assert(externalAssets.length === 0, `${route} references external script/style asset ${externalAssets[0]?.[1]}`);
  }

  const dash = await httpReq(hub.port, 'GET', '/');
  assert(dash.status === 200 && dash.text.includes('href="/library"'), 'dashboard missing Library link');
  assert(dash.text.includes('/wordmark.png') && dash.text.includes('/favicon.ico'), 'dashboard missing brand assets');
  const games = await httpReq(hub.port, 'GET', '/games');
  assert(games.status === 200 && games.text.includes('href="/library"'), '/games missing Library link');
  assert(games.text.includes('/wordmark.png') && games.text.includes('/favicon.ico'), '/games missing brand assets');
  const compare = await httpReq(hub.port, 'GET', '/compare');
  assert(compare.status === 200 && compare.text.includes('/wordmark.png') && compare.text.includes('/favicon.ico'),
    '/compare missing brand assets');
  const badMethod = await httpReq(hub.port, 'POST', '/library');
  assert(badMethod.status === 405, `POST /library should be 405, got ${badMethod.status}: ${badMethod.text}`);

  // Embedded brand assets (app icon / favicon / wordmark) are served locally.
  const favicon = await httpReq(hub.port, 'GET', '/favicon.ico');
  assert(favicon.status === 200, `GET /favicon.ico: ${favicon.status}`);
  assert(/^image\/x-icon/i.test(String(favicon.headers['content-type'] || '')), `favicon content-type: ${favicon.headers['content-type']}`);
  assert(favicon.raw.subarray(0, 4).equals(Buffer.from([0, 0, 1, 0])), 'favicon is not an ICO');
  const icon = await httpReq(hub.port, 'GET', '/icon.png');
  assert(icon.status === 200 && /^image\/png/i.test(String(icon.headers['content-type'] || '')), `GET /icon.png: ${icon.status} ${icon.headers['content-type']}`);
  assert(icon.raw.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])), 'icon is not a PNG');
  const wordmark = await httpReq(hub.port, 'GET', '/wordmark.png');
  assert(wordmark.status === 200 && /^image\/png/i.test(String(wordmark.headers['content-type'] || '')), `GET /wordmark.png: ${wordmark.status} ${wordmark.headers['content-type']}`);
  assert(wordmark.raw.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])), 'wordmark is not a PNG');
  const assetPost = await httpReq(hub.port, 'POST', '/favicon.ico', { headers: { 'Content-Type': 'application/json' }, body: '{}' });
  assert(assetPost.status === 405, `POST /favicon.ico should be 405, got ${assetPost.status}`);
});

hubTest('Recording metadata upload/list/read/download roundtrip and legacy run compatibility', async hub => {
  const gameResponse = await jsonReq(hub.port, 'POST', '/api/games', {
    label: 'Library Fixture Game',
    exe: fakeGameExe,
  });
  assert(gameResponse.status === 200 && gameResponse.json?.game?.id, `add fixture game: ${gameResponse.status} ${gameResponse.text}`);
  const game = gameResponse.json.game;
  assert(game.exe.toLowerCase() === 'polstestlibrary.exe', `fixture exe not basename: ${game.exe}`);

  const suffix = `${Date.now()}-${Math.random().toString(16).slice(2, 8)}`;
  const trackedId = `library-tracked-${suffix}`;
  const trackedBytes = buildPols({
    id: trackedId,
    label: 'Library Fixture Game',
    gameId: game.id,
    gameExe: game.exe,
  });
  const upload = await httpReq(hub.port, 'POST', '/api/runs', {
    headers: { 'Content-Type': 'application/octet-stream' },
    body: trackedBytes,
  });
  assert(upload.status === 200 && upload.json, `tracked upload: ${upload.status} ${upload.text}`);
  assert(upload.json.gameId === game.id, `upload response gameId: ${JSON.stringify(upload.json)}`);
  assert(String(upload.json.gameExe).toLowerCase() === game.exe.toLowerCase(),
    `upload response gameExe: ${JSON.stringify(upload.json)}`);
  const metadataRunId = upload.json.id;

  const listed = (await getRuns(hub)).find(run => run.id === metadataRunId);
  assert(listed, `uploaded tracked run not listed (${metadataRunId})`);
  assert(listed.gameId === game.id, `list gameId: ${JSON.stringify(listed)}`);
  assert(String(listed.gameExe).toLowerCase() === game.exe.toLowerCase(), `list gameExe: ${JSON.stringify(listed)}`);
  const detail = await httpReq(hub.port, 'GET', `/api/runs/${encodeURIComponent(metadataRunId)}`);
  assert(detail.status === 200 && detail.json, `GET run detail: ${detail.status} ${detail.text}`);
  assert(detail.json.gameId === game.id &&
    String(detail.json.gameExe).toLowerCase() === game.exe.toLowerCase(),
  `detail metadata: ${JSON.stringify(detail.json)}`);

  const downloaded = await httpReq(hub.port, 'GET', `/api/runs/${encodeURIComponent(metadataRunId)}/pols`);
  assert(downloaded.status === 200, `download metadata run: ${downloaded.status}`);
  const downloadedHeader = readPolsHeader(downloaded.raw);
  assert(downloadedHeader.gameId === game.id &&
    String(downloadedHeader.gameExe).toLowerCase() === game.exe.toLowerCase(),
  `download header metadata: ${JSON.stringify(downloadedHeader)}`);
  assert(downloaded.raw.equals(trackedBytes), 'downloaded .pols bytes changed during upload/save');

  const legacyId = `library-legacy-${suffix}`;
  const legacyBytes = buildPols({ id: legacyId, label: 'Imported Fixture Session' });
  const oldUpload = await httpReq(hub.port, 'POST', '/api/runs', {
    headers: { 'Content-Type': 'application/octet-stream' },
    body: legacyBytes,
  });
  assert(oldUpload.status === 200 && oldUpload.json, `legacy upload: ${oldUpload.status} ${oldUpload.text}`);
  assert(!Object.hasOwn(oldUpload.json, 'gameId') && !Object.hasOwn(oldUpload.json, 'gameExe'),
    `metadata-free upload unexpectedly has metadata fields: ${JSON.stringify(oldUpload.json)}`);
  const oldListed = (await getRuns(hub)).find(run => run.id === oldUpload.json.id);
  assert(oldListed, 'metadata-free run not listed');
  assert(!Object.hasOwn(oldListed, 'gameId') && !Object.hasOwn(oldListed, 'gameExe'),
    `metadata-free list entry unexpectedly has metadata fields: ${JSON.stringify(oldListed)}`);
  const oldDetail = await httpReq(hub.port, 'GET', `/api/runs/${encodeURIComponent(oldUpload.json.id)}`);
  assert(oldDetail.status === 200 && oldDetail.json, `GET legacy run detail: ${oldDetail.status} ${oldDetail.text}`);
  assert(!Object.hasOwn(oldDetail.json, 'gameId') && !Object.hasOwn(oldDetail.json, 'gameExe'),
    `metadata-free detail unexpectedly has metadata fields: ${JSON.stringify(oldDetail.json)}`);
  const oldDownload = await httpReq(hub.port, 'GET', `/api/runs/${encodeURIComponent(oldUpload.json.id)}/pols`);
  assert(oldDownload.status === 200 && readPolsHeader(oldDownload.raw).id === legacyId, 'metadata-free download is invalid');
});

hubTest('Settings defaults, partial updates, validation, open-data and persistence across hub restart', async initialHub => {
  let hub = initialHub;
  const defaults = await getSettings(hub);
  assert(defaults.version === 1, `settings version: ${JSON.stringify(defaults)}`);
  for (const key of ['notifyStarted', 'notifyFinished', 'notifyErrors', 'showTrayIcon', 'startMinimized']) {
    assert(defaults[key] === true, `default ${key} should be true: ${JSON.stringify(defaults)}`);
  }
  assert(normalizedPath(defaults.dataDir) === normalizedPath(initialHub.dataDir),
    `settings dataDir ${defaults.dataDir} != ${initialHub.dataDir}`);

  const update = await jsonReq(hub.port, 'PUT', '/api/settings', {
    notifyStarted: false,
    showTrayIcon: false,
  });
  assert(update.status === 200 && update.json, `partial settings PUT: ${update.status} ${update.text}`);
  assert(update.json.notifyStarted === false && update.json.showTrayIcon === false,
    `partial settings update not applied: ${JSON.stringify(update.json)}`);
  assert(update.json.notifyFinished === true && update.json.notifyErrors === true && update.json.startMinimized === true,
    `partial settings response omitted unchanged defaults: ${JSON.stringify(update.json)}`);
  const reread = await getSettings(hub);
  assert(reread.notifyStarted === false && reread.showTrayIcon === false, `settings GET not updated: ${JSON.stringify(reread)}`);

  const invalidCases = [
    { body: '{}', label: 'empty object' },
    { body: '{"unknown":true}', label: 'unknown key' },
    { body: '{"notifyStarted":"false"}', label: 'non-boolean' },
    { body: '[]', label: 'array' },
    { body: '{broken', label: 'invalid JSON' },
  ];
  for (const item of invalidCases) {
    const response = await httpReq(hub.port, 'PUT', '/api/settings', {
      headers: { 'Content-Type': 'application/json' },
      body: item.body,
    });
    assert(response.status === 400, `${item.label} should be 400, got ${response.status}: ${response.text}`);
  }
  const wrongType = await httpReq(hub.port, 'PUT', '/api/settings', {
    headers: { 'Content-Type': 'text/plain' },
    body: '{"notifyStarted":true}',
  });
  assert(wrongType.status === 415, `non-JSON settings PUT should be 415, got ${wrongType.status}: ${wrongType.text}`);
  const postSettings = await jsonReq(hub.port, 'POST', '/api/settings', {});
  assert(postSettings.status === 405, `POST /api/settings should be 405, got ${postSettings.status}`);
  const getOpenData = await httpReq(hub.port, 'GET', '/api/settings/open-data');
  assert(getOpenData.status === 405, `GET /api/settings/open-data should be 405, got ${getOpenData.status}`);
  const opened = await jsonReq(hub.port, 'POST', '/api/settings/open-data', {});
  assert(opened.status === 200 && opened.json?.opened === true, `open-data test seam: ${opened.status} ${opened.text}`);

  await stopHub(hub);
  hub = await startHub({ dir: initialHub.dataDir });
  const persisted = await getSettings(hub);
  assert(persisted.notifyStarted === false && persisted.showTrayIcon === false,
    `settings not persisted after restart: ${JSON.stringify(persisted)}`);
  assert(persisted.notifyFinished === true && persisted.notifyErrors === true && persisted.startMinimized === true,
    `restart changed untouched settings: ${JSON.stringify(persisted)}`);
});

hubTest('startMinimized rewrites the enabled HKCU autostart command and disable removes it', async hub => {
  const enabled = await jsonReq(hub.port, 'PUT', '/api/autostart', { enabled: true });
  assert(enabled.status === 200 && enabled.json?.enabled === true, `enable autostart: ${enabled.status} ${enabled.text}`);
  const hiddenCommand = `"${exe}" serve --hidden`;
  assert(enabled.json.command === hiddenCommand, `enabled autostart command ${JSON.stringify(enabled.json.command)}`);
  const hiddenRegistry = registryValue();
  assert(hiddenRegistry.status === 0 && hiddenRegistry.stdout.includes(hiddenCommand),
    `registry value missing quoted executable and hidden flag: ${hiddenRegistry.stdout} ${hiddenRegistry.stderr}`);

  const minimizeOff = await jsonReq(hub.port, 'PUT', '/api/settings', { startMinimized: false });
  assert(minimizeOff.status === 200 && minimizeOff.json?.startMinimized === false,
    `set startMinimized false: ${minimizeOff.status} ${minimizeOff.text}`);
  const visible = await httpReq(hub.port, 'GET', '/api/autostart');
  const visibleCommand = `"${exe}" serve`;
  assert(visible.status === 200 && visible.json?.command === visibleCommand,
    `visible autostart command: ${visible.status} ${visible.text}`);
  const visibleRegistry = registryValue();
  assert(visibleRegistry.status === 0 && visibleRegistry.stdout.includes(visibleCommand) &&
    !visibleRegistry.stdout.includes('--hidden'), `registry value not rewritten without hidden flag: ${visibleRegistry.stdout}`);

  const minimizeOn = await jsonReq(hub.port, 'PUT', '/api/settings', { startMinimized: true });
  assert(minimizeOn.status === 200 && minimizeOn.json?.startMinimized === true,
    `set startMinimized true: ${minimizeOn.status} ${minimizeOn.text}`);
  const hiddenAgain = await httpReq(hub.port, 'GET', '/api/autostart');
  assert(hiddenAgain.status === 200 && hiddenAgain.json?.command === hiddenCommand,
    `hidden autostart command not restored: ${hiddenAgain.status} ${hiddenAgain.text}`);
  const hiddenRegistryAgain = registryValue();
  assert(hiddenRegistryAgain.status === 0 && hiddenRegistryAgain.stdout.includes(hiddenCommand),
    `registry value not rewritten with hidden flag: ${hiddenRegistryAgain.stdout}`);

  const disabled = await jsonReq(hub.port, 'PUT', '/api/autostart', { enabled: false });
  assert(disabled.status === 200 && disabled.json?.enabled === false, `disable autostart: ${disabled.status} ${disabled.text}`);
  const absent = registryValue();
  assert(absent.status !== 0 || !/Pols Hub/i.test(absent.stdout), `autostart registry value was not removed: ${absent.stdout}`);
});

test('settings, open-data, autostart and shutdown reject non-loopback peers', async () => {
  const lanIp = getLanIpv4();
  if (!lanIp) {
    console.log('     (note: no non-loopback IPv4 interface found; loopback-only checks skipped)');
    return;
  }
  const hub = await startHub({
    dir: path.join(tmpRoot, 'loopback-data'),
    listenAddr: port => `0.0.0.0:${port}`,
  });
  try {
    let probe;
    try {
      probe = await httpReq(hub.port, 'GET', '/api/settings', { host: lanIp, timeout: 2500 });
    } catch (error) {
      console.log(`     (note: could not reach ${lanIp}:${hub.port} (${error.message}); loopback-only checks skipped)`);
      return;
    }
    assert(probe.status === 403 && probe.json?.error === 'local requests only',
      `non-loopback GET /api/settings: ${probe.status} ${probe.text}`);
    const requests = [
      ['POST', '/api/settings/open-data', '{}'],
      ['GET', '/api/autostart', undefined],
      ['POST', '/api/shutdown', '{}'],
    ];
    for (const [method, requestPath, body] of requests) {
      const response = await httpReq(hub.port, method, requestPath, {
        host: lanIp,
        ...(body !== undefined ? { headers: { 'Content-Type': 'application/json' }, body } : {}),
        timeout: 2500,
      });
      assert(response.status === 403 && response.json?.error === 'local requests only',
        `non-loopback ${method} ${requestPath}: ${response.status} ${response.text}`);
    }
  } finally {
    await stopHub(hub);
  }
});

function findEdge() {
  const candidates = [
    process.env.POLS_EDGE,
    process.env['ProgramFiles(x86)'] && path.join(process.env['ProgramFiles(x86)'], 'Microsoft', 'Edge', 'Application', 'msedge.exe'),
    process.env.ProgramFiles && path.join(process.env.ProgramFiles, 'Microsoft', 'Edge', 'Application', 'msedge.exe'),
  ].filter(Boolean);
  return candidates.find(candidate => fs.existsSync(candidate)) || null;
}

function cdpConnect(url) {
  return new Promise((resolve, reject) => {
    const socket = new WebSocket(url);
    const pending = new Map();
    const eventHandlers = new Map();
    let nextId = 0;
    let closed = false;
    const rejectPending = error => {
      for (const [, item] of pending) {
        clearTimeout(item.timer);
        item.reject(error);
      }
      pending.clear();
    };
    socket.addEventListener('open', () => {
      resolve({
        events: eventHandlers,
        on(eventName, handler) {
          if (!eventHandlers.has(eventName)) eventHandlers.set(eventName, []);
          eventHandlers.get(eventName).push(handler);
        },
        command(method, params = {}) {
          if (closed) return Promise.reject(new Error('CDP WebSocket is closed'));
          const id = ++nextId;
          return new Promise((commandResolve, commandReject) => {
            const timer = setTimeout(() => {
              pending.delete(id);
              commandReject(new Error(`CDP command timed out: ${method}`));
            }, 10000);
            pending.set(id, { resolve: commandResolve, reject: commandReject, timer });
            try { socket.send(JSON.stringify({ id, method, params })); }
            catch (error) {
              clearTimeout(timer);
              pending.delete(id);
              commandReject(error);
            }
          });
        },
        close() {
          closed = true;
          rejectPending(new Error('CDP connection closed'));
          try { socket.close(); } catch {}
        },
      });
    });
    socket.addEventListener('error', () => {
      const error = new Error('CDP WebSocket connection error');
      if (!closed) reject(error);
      rejectPending(error);
    });
    socket.addEventListener('close', () => {
      closed = true;
      rejectPending(new Error('CDP WebSocket closed'));
    });
    socket.addEventListener('message', event => {
      let message;
      try { message = JSON.parse(String(event.data)); } catch { return; }
      if (message.id !== undefined) {
        const item = pending.get(message.id);
        if (!item) return;
        pending.delete(message.id);
        clearTimeout(item.timer);
        if (message.error) item.reject(new Error(message.error.message || JSON.stringify(message.error)));
        else item.resolve(message.result || {});
      } else if (message.method) {
        for (const handler of eventHandlers.get(message.method) || []) {
          try { handler(message.params || {}); } catch {}
        }
      }
    });
  });
}

async function cdpEvaluate(cdp, expression) {
  const response = await cdp.command('Runtime.evaluate', {
    expression,
    awaitPromise: true,
    returnByValue: true,
    userGesture: true,
  });
  if (response.exceptionDetails) {
    throw new Error(response.exceptionDetails.exception?.description || response.exceptionDetails.text || 'page evaluation failed');
  }
  return response.result?.value;
}

async function browserSmoke(hub) {
  const edge = findEdge();
  if (!edge) {
    console.log('     (skip: Edge not found; set POLS_EDGE to enable the browser smoke test)');
    return SKIP;
  }
  if (typeof WebSocket !== 'function') {
    console.log('     (skip: this Node runtime has no built-in WebSocket for CDP)');
    return SKIP;
  }

  const port = await freePort();
  const profile = path.join(tmpRoot, 'edge-user-data');
  const child = spawn(edge, [
    '--headless=new',
    '--disable-gpu',
    '--no-first-run',
    '--no-default-browser-check',
    '--disable-background-networking',
    '--remote-debugging-address=127.0.0.1',
    `--remote-debugging-port=${port}`,
    '--remote-allow-origins=*',
    `--user-data-dir=${profile}`,
    'about:blank',
  ], { windowsHide: true, stdio: 'ignore' });
  let cdp = null;
  const errors = [];
  try {
    const target = await waitUntil(async () => {
      if (!isAlive(child)) throw new Error(`Edge exited with code ${child.exitCode}`);
      const response = await fetch(`http://127.0.0.1:${port}/json/list`);
      if (!response.ok) return null;
      const targets = await response.json();
      return targets.find(item => item.type === 'page' && item.webSocketDebuggerUrl) || null;
    }, 10000, 200, 'Edge remote debugging target');
    cdp = await cdpConnect(target.webSocketDebuggerUrl);
    cdp.on('Runtime.exceptionThrown', params => errors.push(`uncaught: ${params.exceptionDetails?.text || 'exception'}`));
    cdp.on('Runtime.consoleAPICalled', params => {
      if (params.type === 'error') {
        const text = (params.args || []).map(arg => arg.value ?? arg.description ?? '').join(' ');
        errors.push(`console.error: ${text}`);
      }
    });
    cdp.on('Log.entryAdded', params => {
      if (params.entry?.level === 'error' && !/favicon/i.test(`${params.entry.url || ''} ${params.entry.text || ''}`)) {
        errors.push(`browser log: ${params.entry.text || params.entry.url || 'error'}`);
      }
    });
    await cdp.command('Page.enable');
    await cdp.command('Runtime.enable');
    await cdp.command('Log.enable');
    await cdp.command('Emulation.setDeviceMetricsOverride', {
      width: 1440, height: 1000, deviceScaleFactor: 1, mobile: false,
    });
    await cdp.command('Page.navigate', { url: `http://127.0.0.1:${hub.port}/library` });
    await waitUntil(async () => {
      const ready = await cdpEvaluate(cdp, `(() => {
        const text = document.body?.innerText || '';
        const game = ${JSON.stringify('Library Fixture Game')};
        return document.readyState !== 'loading' && text.includes(game) &&
          document.querySelectorAll('svg polyline, svg path').length > 0;
      })()`);
      return ready === true;
    }, 12000, 250, 'Library game and analysed chart render');

    const initialDom = await cdpEvaluate(cdp, `(() => {
      const nav = document.querySelector('a[href="/library"]');
      const text = document.body?.innerText || '';
      return {
        text,
        navActive: !!nav && (nav.getAttribute('aria-current') === 'page' ||
          /active|selected/i.test(nav.className || '') ||
          !!nav.closest('[aria-current="page"]')),
        hasTrackedGame: text.includes('Library Fixture Game'),
        hasSession: text.includes('Session history') && text.includes('Library Fixture Game'),
        chartCount: document.querySelectorAll('svg polyline, svg path').length,
      };
    })()`);
    assert(initialDom.navActive, `Library nav is not active: ${JSON.stringify(initialDom)}`);
    assert(initialDom.hasTrackedGame && initialDom.hasSession && initialDom.chartCount > 0,
      `seeded game/session chart not rendered: ${JSON.stringify(initialDom)}`);

    await cdp.command('Runtime.evaluate', { expression: "location.hash = '#settings'" });
    await waitUntil(async () => {
      const result = await cdpEvaluate(cdp, `(() => {
        const text = document.body?.innerText || '';
        return location.hash === '#settings' && text.includes('Start with Windows') &&
          text.includes('Start minimized to tray') && text.includes('Recording finished');
      })()`);
      return result === true;
    }, 8000, 200, 'Library Settings view');

    const toggleResult = await cdpEvaluate(cdp, `(() => {
      const controls = [...document.querySelectorAll('input[type="checkbox"], [role="switch"], button[aria-pressed]')];
      const labelFor = el => [
        el.getAttribute('aria-label') || '',
        el.getAttribute('name') || '',
        el.id || '',
        ...[...(el.labels || [])].map(label => label.innerText || label.textContent || ''),
      ].join(' ');
      let control = controls.find(el => /Recording finished|notifyFinished/i.test(labelFor(el)));
      if (!control) {
        const label = [...document.querySelectorAll('label')]
          .find(el => /Recording finished/i.test((el.innerText || el.textContent || '').trim()));
        if (label) {
          control = label.querySelector('input[type="checkbox"], [role="switch"]') ||
            (label.htmlFor ? document.getElementById(label.htmlFor) : null);
        }
      }
      if (!control) return { found: false, controls: controls.map(labelFor) };
      control.click();
      return { found: true, label: labelFor(control) };
    })()`);
    assert(toggleResult?.found, `could not find accessible Recording finished toggle: ${JSON.stringify(toggleResult)}`);
    const changedSettings = await waitUntil(async () => {
      const response = await fetch(`http://127.0.0.1:${hub.port}/api/settings`);
      const settings = await response.json();
      return settings.notifyFinished === false ? settings : null;
    }, 8000, 200, 'Settings toggle PUT to persist');
    assert(changedSettings.notifyFinished === false, `notifyFinished did not persist: ${JSON.stringify(changedSettings)}`);

    for (const width of [1440, 1024, 720]) {
      await cdp.command('Emulation.setDeviceMetricsOverride', {
        width, height: 1000, deviceScaleFactor: 1, mobile: width <= 720,
      });
      const overflow = await cdpEvaluate(cdp, `(() => ({
        width: window.innerWidth,
        documentWidth: document.documentElement.scrollWidth,
        bodyWidth: document.body.scrollWidth
      }))()`);
      assert(overflow.documentWidth <= width + 1 && overflow.bodyWidth <= width + 1,
        `horizontal overflow at ${width}px: ${JSON.stringify(overflow)}`);
    }
    await sleep(250);
    assert(errors.length === 0, `browser console/runtime errors: ${errors.join(' | ')}`);
    return true;
  } finally {
    if (cdp) cdp.close();
    if (isAlive(child)) {
      try { spawnSync('taskkill.exe', ['/PID', String(child.pid), '/T', '/F'], { encoding: 'utf8', windowsHide: true }); } catch {}
      try { child.kill(); } catch {}
    }
    await waitChildExit(child, 2500);
  }
}

test('Headless Edge Library smoke: game, chart, Settings toggle and responsive widths', async () => {
  const existing = new Set(hubs);
  const hub = await startHub({ dir: path.join(tmpRoot, 'browser-data') });
  try {
    const added = await jsonReq(hub.port, 'POST', '/api/games', {
      label: 'Library Fixture Game',
      exe: fakeGameExe,
    });
    assert(added.status === 200 && added.json?.game?.id, `add browser fixture game: ${added.status} ${added.text}`);
    const game = added.json.game;
    const bytes = buildPols({
      id: `library-browser-${Date.now()}-${Math.random().toString(16).slice(2, 8)}`,
      label: 'Library Fixture Game',
      gameId: game.id,
      gameExe: game.exe,
    });
    const uploaded = await httpReq(hub.port, 'POST', '/api/runs', {
      headers: { 'Content-Type': 'application/octet-stream' },
      body: bytes,
    });
    assert(uploaded.status === 200 && uploaded.json?.gameId === game.id,
      `upload browser fixture run: ${uploaded.status} ${uploaded.text}`);
    return await browserSmoke(hub);
  } finally {
    for (const active of Array.from(hubs)) {
      if (!existing.has(active)) await stopHub(active);
    }
  }
});

// ---------------------------------------------------------------------------
// Runner + cleanup
// ---------------------------------------------------------------------------
let passed = 0, failed = 0, skipped = 0;
try {
  for (const item of tests) {
    try {
      const result = await item.fn();
      if (result === SKIP) {
        skipped++;
        console.log(`skip ${item.name}`);
      } else {
        passed++;
        console.log(`ok   ${item.name}`);
      }
    } catch (error) {
      failed++;
      console.error(`FAIL ${item.name}\n     ${error?.stack ? error.stack.split('\n').slice(0, 4).join('\n     ') : error}`);
    }
  }
} finally {
  for (const hub of Array.from(hubs)) {
    try { await stopHub(hub); } catch {}
  }
  await sleep(100);
  cleanupTestRegistryKeys();
  try { fs.rmSync(tmpRoot, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }); } catch {}
}
console.log(`\n${passed} passed, ${failed} failed${skipped ? `, ${skipped} skipped` : ''}`);
process.exit(failed ? 1 : 0);
