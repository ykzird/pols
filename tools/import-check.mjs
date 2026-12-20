#!/usr/bin/env node
// Synthetic regression tests for `pols import` (Afterburner/RivaTuner, HWiNFO,
// PresentMon, CapFrameX CSV) and `pols sanitize`.
//
// Usage: node tools/import-check.mjs
// No dependencies, no network. All logs are generated in a temp directory and
// removed afterwards; no real recordings are needed or touched.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import { spawnSync, spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const exe = path.join(root, 'bin', process.platform === 'win32' ? 'pols.exe' : 'pols');
if (!fs.existsSync(exe)) {
  console.error(`Built binary not found at ${exe}. Run build.ps1 first.`);
  process.exit(2);
}

const tests = [];
function test(name, fn) { tests.push({ name, fn }); }
function assert(cond, msg) { if (!cond) throw new Error(msg); }
function near(a, b, eps, msg) {
  if (!(Number.isFinite(a) && Math.abs(a - b) <= eps)) {
    throw new Error(`${msg || 'value mismatch'}: got ${a}, expected ${b} ± ${eps}`);
  }
}
function isNaN32(v) { return typeof v === 'number' && Number.isNaN(v); }

function runPols(args, opts = {}) {
  const r = spawnSync(exe, args, {
    encoding: 'utf8',
    maxBuffer: 64 * 1024 * 1024,
    windowsHide: true,
    cwd: opts.cwd || root,
  });
  return { status: r.status, stdout: r.stdout || '', stderr: r.stderr || '' };
}

function extractFirstJson(text) {
  const start = text.indexOf('{');
  if (start < 0) throw new Error('no JSON object in output: ' + text.slice(0, 200));
  let depth = 0, inStr = false, esc = false;
  for (let i = start; i < text.length; i++) {
    const c = text[i];
    if (inStr) {
      if (esc) esc = false;
      else if (c === '\\') esc = true;
      else if (c === '"') inStr = false;
      continue;
    }
    if (c === '"') inStr = true;
    else if (c === '{') depth++;
    else if (c === '}') {
      depth--;
      if (depth === 0) return JSON.parse(text.slice(start, i + 1));
    }
  }
  throw new Error('unterminated JSON object in output');
}

function parsePols(file) {
  const buf = fs.readFileSync(file);
  assert(buf.length >= 20, 'file too short for POLS header');
  const magic = buf.subarray(0, 4).toString('latin1');
  assert(magic === 'POLS' || magic === 'NPF1', `bad magic: ${magic}`);
  const version = buf.readUInt16LE(4);
  assert(version === 1, `bad version: ${version}`);
  const headerLen = buf.readUInt32LE(8);
  const count = buf.readUInt32LE(12);
  const numCols = buf.readUInt16LE(16);
  assert(20 + headerLen <= buf.length, 'header length exceeds file');
  const header = JSON.parse(buf.subarray(20, 20 + headerLen).toString('utf8'));
  const recSize = 4 + 4 * numCols;
  const off = 20 + headerLen;
  assert(off + count * recSize <= buf.length, 'sample data truncated');
  const times = new Array(count);
  const values = new Array(count);
  for (let i = 0; i < count; i++) {
    const p = off + i * recSize;
    times[i] = buf.readUInt32LE(p);
    const row = new Array(numCols);
    for (let c = 0; c < numCols; c++) row[c] = buf.readFloatLE(p + 4 + c * 4);
    values[i] = row;
  }
  return { file, magic, version, header, count, numCols, times, values, raw: buf };
}

function colIndex(parsed, key) {
  const cols = parsed.header.columns || [];
  for (let i = 0; i < cols.length; i++) if (cols[i].key === key) return i;
  return -1;
}
function colValues(parsed, key) {
  const ci = colIndex(parsed, key);
  assert(ci >= 0, `missing column ${key}; have ${(parsed.header.columns || []).map(c => c.key).join(',')}`);
  return parsed.values.map(row => row[ci]);
}
function colMeta(parsed, key) {
  const ci = colIndex(parsed, key);
  assert(ci >= 0, `missing column ${key}`);
  return parsed.header.columns[ci];
}
function keys(parsed) {
  return (parsed.header.columns || []).map(c => c.key);
}
function stats(parsed) { return parsed.header.stats || {}; }

function csvLine(fields) {
  return fields.map(f => {
    const s = String(f);
    if (/[",\r\n]/.test(s)) return '"' + s.replace(/"/g, '""') + '"';
    return s;
  }).join(',');
}

function write(file, data) {
  fs.writeFileSync(file, data, 'utf8');
  return file;
}

function importRun(file, dataDir, extra = []) {
  const r = runPols(['import', file, '-data', dataDir, ...extra]);
  assert(r.status === 0, `import failed (${r.status}): ${r.stderr}\n${r.stdout}`);
  const info = extractFirstJson(r.stdout);
  const m = r.stdout.match(/run saved in (.+?)\r?\n?$/m);
  assert(m, 'missing "run saved in <path>" line in import output');
  const savedPath = m[1].trim();
  return { info, savedPath, stdout: r.stdout, stderr: r.stderr };
}

function sanitizeRun(args) {
  const r = runPols(['sanitize', ...args]);
  return { ...r, json: r.status === 0 ? extractFirstJson(r.stdout) : null };
}

const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'pols-import-check-'));
const dataDir = path.join(tmpRoot, 'hub-data');
const runsDir = path.join(dataDir, 'runs');
const shareDir = path.join(tmpRoot, 'share');
fs.mkdirSync(shareDir, { recursive: true });

// ---- shared state across tests -------------------------------------------
const state = {};

// ---------------------------------------------------------------------------
// Synthetic log fixtures
// ---------------------------------------------------------------------------

function afterburnerCsv() {
  const header = [
    '"Date"', '"Time"', '"GPU temperature"', '"GPU usage"', '"GPU power"',
    '"GPU hot spot temperature"', '"GPU core clock"', '"GPU memory clock"',
    '"GPU fan speed"', '"GPU voltage"', '"Memory usage"', '"CPU total usage"',
    '"CPU clock"', '"CPU power"', '"CPU temperature"', '"RAM usage"', '"Framerate"',
  ].join(',');
  const rows = [
    // Quoted decimal comma (locale tolerant) + quoted fields.
    '"12-06-2024","14:22:33.000","61,5","95","250","87","2400","1000","1200","1100","8000","55","4500","90","70","12000","58"',
    '"12-06-2024","14:22:34.000","62","96","N/A","--","2410","1000","","1100","8050","56","4510","91","71","12050","59"',
    '"12-06-2024","14:22:35.000","63","97","251","88","2420","1000","1220","1100","8100","57","4520","92","72","12100","60"',
    '"12-06-2024","14:22:36.000","64","98","252","89","2430","1000","1240","1100","8150","58","4530","93","73","12150","61"',
    '"12-06-2024","14:22:37.000","65","99","253","90","2440","1000","1260","1100","8200","59","4540","94","74","12200","62"',
    // Malformed row (invalid timestamp) must be skipped safely.
    '"bad-date","xx","1","2","3","4","5","6","7","8","9","10","11","12","13","14","15"',
  ];
  // UTF-8 BOM + CRLF.
  return '\uFEFF' + [header, ...rows].join('\r\n') + '\r\n';
}

function hwinfoCsv() {
  const header = [
    'Date', 'Time',
    '"CPU (Tctl/Tdie) [°C]"', '"CPU Package Power [W]"', '"CPU Total Usage [%]"',
    '"CPU Core Clocks [MHz]"', '"GPU Temperature (°C)"', '"GPU Hot Spot Temperature [°C]"',
    '"GPU Usage [%]"', '"GPU Power [W]"', '"GPU Core Clock [MHz]"', '"GPU Memory Clock [MHz]"',
    '"GPU Fan Speed [RPM]"', '"GPU Core Voltage [V]"', '"GPU Memory Used [MB]"',
    '"Physical Memory Used [MB]"', '"Physical Memory Load [%]"', '"Framerate [FPS]"',
  ].join(';');
  const rows = [
    '12.06.2024;14:22:33.123;65,5;90,0;55,0;4500,0;62,5;85,5;95,0;250,0;2400,0;1000,0;1200;1,05;8000;12000;50,5;60,0',
    '12.06.2024;14:22:34.123;N/A;91,0;56,0;4510,0;63,5;86,5;96,0;;2410,0;1000,0;1210;1,06;8050;12050;50,6;60,5',
    '12.06.2024;14:22:35.123;66,0;92,0;57,0;4520,0;64,0;87,0;97,0;252,0;2420,0;1000,0;1220;1,07;8100;12100;50,7;61,0',
    '12.06.2024;14:22:36.123;66,5;93,0;58,0;4530,0;64,5;87,5;98,0;253,0;2430,0;1000,0;1230;1,08;8150;12150;50,8;61,5',
    '12.06.2024;14:22:37.123;67,0;94,0;59,0;4540,0;65,0;88,0;99,0;254,0;2440,0;1000,0;1240;1,09;8200;12200;50,9;62,0',
  ];
  // Semicolon delimiter + locale decimal comma + BOM + CRLF.
  return '\uFEFF' + [header, ...rows].join('\r\n') + '\r\n';
}

function presentMonCsv() {
  const header = 'Application,ProcessID,SwapChainAddress,Runtime,SyncInterval,PresentFlags,AllowsTearing,PresentMode,TimeInSeconds,msInPresentAPI,msBetweenPresents,msUntilRenderComplete,msUntilDisplayed,msBetweenDisplayChange';
  const rows = [];
  const game = 'SecretGame.exe';
  const bg = 'background.exe';
  const ft = 1000 / 60;
  const fmt = (x) => x.toFixed(6);
  // Background process: fewer valid frames, different cadence.
  for (let i = 0; i < 4; i++) {
    rows.push([bg, 222, '0x2', 'D3D11', 1, 0, 1, 'Composed: Flip', fmt(5 + i * (1 / 144)), '0.2', '6.944444', '0.1', '0.2', '6.944444'].join(','));
  }
  // Dominant process: 12 valid frames at 60 Hz (6 per 100 ms bin), one 50 ms stutter frame.
  for (let i = 0; i < 12; i++) {
    const ftMs = i === 8 ? 50.0 : ft;
    rows.push([game, 111, '0x1', 'D3D11', 1, 0, 1, 'Composed: Flip', fmt(5 + i * (1 / 60)), '0.2', fmt(ftMs), '0.1', '0.2', fmt(ftMs)].join(','));
  }
  // Invalid frame times for the dominant process: must be skipped.
  rows.push([game, 111, '0x1', 'D3D11', 1, 0, 1, 'Composed: Flip', fmt(5 + 0.30), '0.2', '-1', '0.1', '0.2', '-1'].join(','));
  rows.push([game, 111, '0x1', 'D3D11', 1, 0, 1, 'Composed: Flip', fmt(5 + 0.31), '0.2', '0', '0.1', '0.2', '0'].join(','));
  rows.push([game, 111, '0x1', 'D3D11', 1, 0, 1, 'Composed: Flip', fmt(5 + 0.32), '0.2', 'NaN', '0.1', '0.2', 'NaN'].join(','));
  return [header, ...rows].join('\r\n') + '\r\n';
}

function capFrameXCsv() {
  const lines = [];
  lines.push('"CapFrameX","Version=1.7"');
  lines.push('Time,FrameTime');
  // 12 frames at 16.6667 ms cadence -> 6 frames in bins [0..83.3] and [100..183.3] ms.
  for (let i = 0; i < 12; i++) {
    lines.push(`${(i * 16.666667).toFixed(4)},${(16.666667).toFixed(6)}`);
  }
  return lines.join('\r\n') + '\r\n';
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test('Afterburner CSV: BOM, CRLF, quotes, decimal comma, N/A, units, timestamps', () => {
  const file = write(path.join(tmpRoot, 'ab_private_run.csv'), afterburnerCsv());
  const r = importRun(file, dataDir);
  state.ab = r;
  assert(/^afterburner-20240612-142233$/.test(r.info.id), `unexpected id ${r.info.id}`);
  assert(fs.existsSync(r.savedPath), 'saved file missing');
  assert(path.basename(r.savedPath) === r.info.id + '.pols', `filename mismatch: ${r.savedPath}`);

  const p = parsePols(r.savedPath);
  assert(p.header.source === 'msi-afterburner', `source ${p.header.source}`);
  assert(/^Afterburner log/.test(p.header.label), `label ${p.header.label}`);
  assert(r.info.label === p.header.label, 'RunInfo label mismatch');
  assert(r.info.sampleCount === 5, `samples ${r.info.sampleCount}`);
  assert(p.count === 5, `count ${p.count}`);
  assert(p.header.durationMs === 4000, `durationMs ${p.header.durationMs}`);
  assert(p.header.sampler.intervalMs === 1000, `intervalMs ${p.header.sampler.intervalMs}`);
  assert(p.header.sampler.rateHz === 1, `rateHz ${p.header.sampler.rateHz}`);
  assert(p.header.sampler.samples === 5, `sampler.samples ${p.header.sampler.samples}`);
  assert(/^2024-06-12T14:22:33(?:Z|[+-]\d{2}:\d{2})$/.test(p.header.startedAt), `startedAt ${p.header.startedAt}`);
  assert(JSON.stringify(p.times) === JSON.stringify([0, 1000, 2000, 3000, 4000]), `times ${p.times}`);
  assert(/skipped/.test(p.header.notes || ''), `notes ${p.header.notes}`);

  const expectedKeys = ['fps', 'gpu_usage', 'gpu_temp', 'gpu_hotspot', 'gpu_power', 'gpu_sclk', 'gpu_mclk', 'gpu_fan', 'gpu_voltage', 'gpu_vram', 'ram_used', 'cpu_usage', 'cpu_temp', 'cpu_power', 'cpu_freq'];
  assert(JSON.stringify(keys(p)) === JSON.stringify(expectedKeys), `columns ${keys(p)}`);

  const temp = colValues(p, 'gpu_temp');
  near(temp[0], 61.5, 1e-3, 'quoted decimal comma temp');
  near(temp[4], 65, 1e-3, 'temp row 4');
  const power = colValues(p, 'gpu_power');
  near(power[0], 250, 1e-3);
  assert(isNaN32(power[1]), 'N/A GPU power should be NaN');
  assert(isNaN32(colValues(p, 'gpu_hotspot')[1]), '-- hotspot should be NaN');
  assert(isNaN32(colValues(p, 'gpu_fan')[1]), 'empty fan should be NaN');
  near(colValues(p, 'gpu_usage')[1], 96, 1e-3);
  near(colValues(p, 'gpu_voltage')[0], 1100, 1e-3);
  near(colValues(p, 'gpu_sclk')[0], 2400, 1e-3);
  near(colValues(p, 'gpu_mclk')[0], 1000, 1e-3);
  near(colValues(p, 'gpu_vram')[0], 8000, 1e-3);
  near(colValues(p, 'ram_used')[0], 12000, 1e-3);
  near(colValues(p, 'cpu_freq')[0], 4.5, 1e-3, 'CPU clock MHz -> GHz');
  near(colValues(p, 'cpu_power')[0], 90, 1e-3);
  near(colValues(p, 'fps')[4], 62, 1e-3);

  const cpuFreqMeta = colMeta(p, 'cpu_freq');
  assert(cpuFreqMeta.unit === 'GHz' && cpuFreqMeta.decimals === 2 && cpuFreqMeta.color === '#2dd4bf', 'cpu_freq column metadata mismatch');
  const voltMeta = colMeta(p, 'gpu_voltage');
  assert(voltMeta.unit === 'mV' && voltMeta.decimals === 0, 'gpu_voltage metadata mismatch');
  const usageMeta = colMeta(p, 'gpu_usage');
  assert(usageMeta.chart === 'GPU utilization' && usageMeta.color === '#ff6b5e', 'gpu_usage metadata mismatch');
  assert(colIndex(p, 'frametime') < 0, 'unexpected frametime column in hardware log');

  // RunInfo summary sanity.
  assert(r.info.summary.gpuTempMax === 65, `gpuTempMax ${r.info.summary.gpuTempMax}`);
  near(r.info.summary.fpsAvg, 60, 1e-4, 'fpsAvg summary');

  // Explicit -format flag + unique id suffix for a duplicate import.
  const r2 = importRun(file, dataDir, ['-format', 'afterburner', '-label', 'Explicit format run']);
  state.abDup = r2;
  assert(r2.info.id === 'afterburner-20240612-142233-2', `duplicate id ${r2.info.id}`);
  assert(r2.info.label === 'Explicit format run', `override label ${r2.info.label}`);
});

test('Afterburner CSV with Framerate/Frametime columns stays a hardware log', () => {
  // Afterburner/RivaTuner hardware monitor logs can include Framerate/Frametime
  // alongside GPU sensors; auto-detection must not mistake them for frame logs.
  const header = ['"Date"', '"Time"', '"GPU temperature"', '"GPU usage"', '"Framerate"', '"Frametime"', '"GPU power"', '"GPU clock"'].join(',');
  const csv = [
    header,
    '"2024-06-12","16:00:00","65","90","60","16.6","220","2100"',
    '"2024-06-12","16:00:01","66","92","59","16.9","230","2110"',
    '"2024-06-12","16:00:02","67","91","60","16.7","225","2120"',
  ].join('\r\n') + '\r\n';
  const file = write(path.join(tmpRoot, 'ab_with_frametime.csv'), csv);
  const r = importRun(file, dataDir);
  state.abFt = r;
  assert(r.info.id === 'afterburner-20240612-160000', `unexpected id ${r.info.id}`);
  const p = parsePols(r.savedPath);
  assert(p.header.source === 'msi-afterburner', `source ${p.header.source}`);
  assert(JSON.stringify(keys(p)) === JSON.stringify(['fps', 'frametime', 'gpu_usage', 'gpu_temp', 'gpu_power', 'gpu_sclk']), `columns ${keys(p)}`);
  assert(p.count === 3 && p.header.durationMs === 2000, `count/duration ${p.count}/${p.header.durationMs}`);
  near(colValues(p, 'gpu_temp')[0], 65, 1e-3);
  near(colValues(p, 'gpu_usage')[1], 92, 1e-3);
  near(colValues(p, 'gpu_power')[0], 220, 1e-3);
  near(colValues(p, 'gpu_sclk')[2], 2120, 1e-3);
  near(colValues(p, 'fps')[1], 59, 1e-3);
  near(colValues(p, 'frametime')[0], 16.6, 1e-2);
});

test('HWiNFO CSV: semicolon, decimal comma, bracketed units, unit conversions', () => {
  const file = write(path.join(tmpRoot, 'hwinfo_synthetic.csv'), hwinfoCsv());
  const r = importRun(file, dataDir, ['-label', 'Synthetic HWiNFO']);
  state.hwinfo = r;
  assert(r.info.id === 'hwinfo-20240612-142233', `unexpected id ${r.info.id}`);
  const p = parsePols(r.savedPath);
  assert(p.header.source === 'hwinfo', `source ${p.header.source}`);
  assert(p.header.label === 'Synthetic HWiNFO', `label ${p.header.label}`);
  assert(p.count === 5 && p.header.sampler.intervalMs === 1000 && p.header.sampler.rateHz === 1, 'samples/sampler mismatch');
  assert(p.header.durationMs === 4000, `duration ${p.header.durationMs}`);
  assert(/^2024-06-12T14:22:33(?:Z|[+-]\d{2}:\d{2})$/.test(p.header.startedAt), `startedAt ${p.header.startedAt}`);
  assert(JSON.stringify(p.times) === JSON.stringify([0, 1000, 2000, 3000, 4000]), `times ${p.times}`);

  const expectedKeys = ['fps', 'gpu_usage', 'gpu_temp', 'gpu_hotspot', 'gpu_power', 'gpu_sclk', 'gpu_mclk', 'gpu_fan', 'gpu_voltage', 'gpu_vram', 'ram_pct', 'ram_used', 'cpu_usage', 'cpu_temp', 'cpu_power', 'cpu_freq'];
  assert(JSON.stringify(keys(p)) === JSON.stringify(expectedKeys), `columns ${keys(p)}`);

  near(colValues(p, 'cpu_temp')[0], 65.5, 1e-3);
  assert(isNaN32(colValues(p, 'cpu_temp')[1]), 'N/A CPU temp should be NaN');
  near(colValues(p, 'cpu_power')[0], 90, 1e-3);
  near(colValues(p, 'cpu_usage')[0], 55, 1e-3);
  near(colValues(p, 'cpu_freq')[0], 4.5, 1e-3, 'MHz -> GHz');
  near(colValues(p, 'gpu_temp')[0], 62.5, 1e-3, 'parenthesised °C unit');
  near(colValues(p, 'gpu_hotspot')[0], 85.5, 1e-3);
  near(colValues(p, 'gpu_usage')[0], 95, 1e-3);
  near(colValues(p, 'gpu_power')[0], 250, 1e-3);
  assert(isNaN32(colValues(p, 'gpu_power')[1]), 'empty GPU power should be NaN');
  near(colValues(p, 'gpu_sclk')[0], 2400, 1e-3);
  near(colValues(p, 'gpu_mclk')[0], 1000, 1e-3);
  near(colValues(p, 'gpu_fan')[0], 1200, 1e-3);
  near(colValues(p, 'gpu_voltage')[0], 1050, 1e-3, 'V -> mV');
  near(colValues(p, 'gpu_vram')[0], 8000, 1e-3);
  near(colValues(p, 'ram_used')[0], 12000, 1e-3);
  near(colValues(p, 'ram_pct')[0], 50.5, 1e-3);
  near(colValues(p, 'fps')[0], 60, 1e-3);
});

test('Hardware combined ISO timestamps, skip empty candidate columns, zero-data columns', () => {
  const csv = [
    'Timestamp;"GPU Temperature (°C)";"GPU Temperature [°C]";"GPU Usage [%]";"GPU Power [W]";"Unused Sensor [RPM]"',
    '2024-06-12T18:05:00.500;N/A;64,0;88,0;210,0;N/A',
    '2024-06-12T18:05:01.000;--;65,0;89,0;211,0;--',
  ].join('\r\n') + '\r\n';
  const file = write(path.join(tmpRoot, 'hw_combined_iso.csv'), csv);
  const r = importRun(file, dataDir);
  state.combined = r;
  assert(r.info.id === 'hwinfo-20240612-180500', `unexpected id ${r.info.id}`);
  const p = parsePols(r.savedPath);
  assert(p.header.source === 'hwinfo', `source ${p.header.source}`);
  assert(JSON.stringify(keys(p)) === JSON.stringify(['gpu_usage', 'gpu_temp', 'gpu_power']), `columns ${keys(p)}`);
  assert(p.count === 2, `count ${p.count}`);
  assert(JSON.stringify(p.times) === JSON.stringify([0, 500]), `times ${p.times}`);
  assert(p.header.durationMs === 500, `duration ${p.header.durationMs}`);
  assert(p.header.sampler.intervalMs === 500 && p.header.sampler.rateHz === 2, 'sampler mismatch');
  assert(/^2024-06-12T18:05:00(?:Z|[+-]\d{2}:\d{2})$/.test(p.header.startedAt), `startedAt ${p.header.startedAt}`);
  // First GPU temperature candidate column is all N/A -> second matching column with data is used.
  const temps = colValues(p, 'gpu_temp');
  near(temps[0], 64, 1e-3);
  near(temps[1], 65, 1e-3);
  near(colValues(p, 'gpu_usage')[0], 88, 1e-3);
  near(colValues(p, 'gpu_power')[1], 211, 1e-3);
});

test('PresentMon CSV: dominant process, 100 ms bins, fps/frame_ms/frametime, stats', () => {
  const file = write(path.join(tmpRoot, 'presentmon_synthetic.csv'), presentMonCsv());
  const r = importRun(file, dataDir);
  state.presentmon = r;
  assert(/^presentmon-[0-9a-f]{12}$/.test(r.info.id), `unexpected id ${r.info.id}`);
  const p = parsePols(r.savedPath);
  assert(p.header.source === 'presentmon', `source ${p.header.source}`);
  assert(p.header.label === 'SecretGame · PresentMon log', `label ${p.header.label}`);
  assert(p.header.startedAt === '' || p.header.startedAt === undefined, `startedAt should be empty, got ${p.header.startedAt}`);
  assert(JSON.stringify(keys(p)) === JSON.stringify(['fps', 'frame_ms', 'frametime']), `columns ${keys(p)}`);
  const fpsMeta = colMeta(p, 'fps');
  assert(fpsMeta.unit === 'FPS' && fpsMeta.decimals === 1 && fpsMeta.chart === 'Framerate', 'fps metadata');
  const avgMeta = colMeta(p, 'frame_ms');
  assert(avgMeta.unit === 'ms' && avgMeta.decimals === 2 && avgMeta.label === 'Avg frame time', 'frame_ms metadata');
  const peakMeta = colMeta(p, 'frametime');
  assert(peakMeta.unit === 'ms' && peakMeta.decimals === 2 && peakMeta.label === 'Peak frame time' && peakMeta.chart === 'Frame time', 'frametime metadata');
  assert(p.count === 2, `count ${p.count}`);
  assert(JSON.stringify(p.times) === JSON.stringify([0, 100]), `times ${p.times}`);
  assert(p.header.durationMs === 200, `durationMs ${p.header.durationMs}`);
  assert(p.header.sampler.intervalMs === 100 && p.header.sampler.rateHz === 10 && p.header.sampler.samples === 2, 'sampler mismatch');
  assert(/SecretGame\.exe/.test(p.header.notes || ''), `notes process: ${p.header.notes}`);
  assert(/12 frames/.test(p.header.notes || ''), `notes frames: ${p.header.notes}`);
  assert(/other process/.test(p.header.notes || ''), `notes other process: ${p.header.notes}`);

  const fps = colValues(p, 'fps');
  const fm = colValues(p, 'frame_ms');
  const ft = colValues(p, 'frametime');
  near(fps[0], 60, 1e-3); near(fps[1], 60, 1e-3);
  near(fm[0], 1000 / 60, 1e-2, 'avg frame time bin 0');
  near(fm[1], (5 * (1000 / 60) + 50) / 6, 1e-2, 'avg frame time bin 1');
  near(ft[0], 1000 / 60, 1e-2, 'peak frame time bin 0');
  near(ft[1], 50, 1e-3, 'peak frame time bin 1');

  const st = stats(p);
  near(st.frameCount, 12, 1e-6, 'frameCount');
  near(st.fpsAvgFrames, 1000 / ((11 * (1000 / 60) + 50) / 12), 1e-2, 'fpsAvgFrames');
  near(st.fps1Low, 20, 1e-2, 'fps1Low');
  near(st.fps01Low, 20, 1e-2, 'fps01Low');
  near(st.frameP99Ms, 50, 1e-3, 'frameP99Ms');
  near(st.frameP999Ms, 50, 1e-3, 'frameP999Ms');
  const statKeys = Object.keys(st);
  assert(JSON.stringify(statKeys) === JSON.stringify([...statKeys].sort()), `stats not sorted: ${statKeys}`);
});

test('CapFrameX CSV: metadata line, time unit auto-detect, CSV export', () => {
  const file = write(path.join(tmpRoot, 'CapFrameX_export.csv'), capFrameXCsv());
  const r = importRun(file, dataDir);
  state.capframex = r;
  assert(/^capframex-[0-9a-f]{12}$/.test(r.info.id), `unexpected id ${r.info.id}`);
  const p = parsePols(r.savedPath);
  assert(p.header.source === 'capframex', `source ${p.header.source}`);
  assert(/^CapFrameX log/.test(p.header.label), `label ${p.header.label}`);
  assert(JSON.stringify(keys(p)) === JSON.stringify(['fps', 'frame_ms', 'frametime']), `columns ${keys(p)}`);
  assert(p.count === 2, `count ${p.count}`);
  assert(JSON.stringify(p.times) === JSON.stringify([0, 100]), `times ${p.times}`);
  near(colValues(p, 'fps')[0], 60, 1e-3);
  near(colValues(p, 'frame_ms')[0], 16.666667, 1e-2);
  near(colValues(p, 'frametime')[1], 16.666667, 1e-2);
  near(stats(p).frameCount, 12, 1e-6);
  assert(p.header.durationMs === 200, `duration ${p.header.durationMs}`);
});

test('Fallback columns: MDY date order, CPUStartTime seconds auto-detect, msBetweenDisplayChange', () => {
  // Date order is inferred from an unambiguous row later in the file (06-25 => MDY)
  // and applied to earlier ambiguous rows (06-12 => 12 June, not 6 December).
  const hw = [
    'Date,Time,GPU temperature,GPU usage',
    '06-12-2024,10:00:00,60,90',
    '06-12-2024,10:00:01,61,91',
    '06-25-2024,10:00:02,62,92',
  ].join('\r\n') + '\r\n';
  const hwFile = write(path.join(tmpRoot, 'mdy_hw.csv'), hw);
  const hr = importRun(hwFile, dataDir);
  state.mdy = hr;
  assert(hr.info.id === 'afterburner-20240612-100000', `unexpected id ${hr.info.id}`);
  const hp = parsePols(hr.savedPath);
  assert(/^2024-06-12T10:00:00/.test(hp.header.startedAt), `startedAt ${hp.header.startedAt}`);
  assert(hp.times[0] === 0 && hp.times[1] === 1000 && hp.times[2] > 1000, `times ${hp.times}`);
  near(colValues(hp, 'gpu_temp')[0], 60, 1e-3);
  near(colValues(hp, 'gpu_temp')[1], 61, 1e-3);
  near(colValues(hp, 'gpu_temp')[2], 62, 1e-3);

  // CPUStartTime in seconds is auto-detected against the 20 ms frame times;
  // frame times fall back to msBetweenDisplayChange when msBetweenPresents is absent.
  const pm = [
    'Application,ProcessID,CPUStartTime,msBetweenDisplayChange',
    'Demo.exe,42,0.00,20',
    'Demo.exe,42,0.02,20',
    'Demo.exe,42,0.04,20',
    'Demo.exe,42,0.06,20',
    'Demo.exe,42,0.08,20',
    'Demo.exe,42,0.10,20',
  ].join('\r\n') + '\r\n';
  const pmFile = write(path.join(tmpRoot, 'presentmon_fallback.csv'), pm);
  const pr = importRun(pmFile, dataDir);
  state.pmFallback = pr;
  const pp = parsePols(pr.savedPath);
  assert(pp.header.source === 'presentmon', `source ${pp.header.source}`);
  assert(pp.header.label === 'Demo · PresentMon log', `label ${pp.header.label}`);
  assert(pp.count === 2, `count ${pp.count}`);
  assert(JSON.stringify(pp.times) === JSON.stringify([0, 100]), `times ${pp.times}`);
  near(colValues(pp, 'fps')[0], 50, 1e-3, 'bin0 fps');
  near(colValues(pp, 'fps')[1], 10, 1e-3, 'bin1 fps');
  near(colValues(pp, 'frame_ms')[0], 20, 1e-3);
  near(colValues(pp, 'frametime')[0], 20, 1e-3);
  near(stats(pp).frameCount, 6, 1e-6);
  near(stats(pp).fpsAvgFrames, 50, 1e-3);
});

test('CapFrameX JSON returns a clear unsupported-format error', () => {
  const file = write(path.join(tmpRoot, 'CapFrameX_capture.json'), JSON.stringify({ Info: { GameName: 'CapFrameX test' }, Runs: [] }));
  const r = runPols(['import', file, '-data', dataDir]);
  assert(r.status !== 0, 'JSON import should fail with nonzero exit');
  assert(/JSON/i.test(r.stderr) && /CSV/i.test(r.stderr), `stderr not clear: ${r.stderr}`);
  const r2 = runPols(['import', file, '-format', 'capframex', '-data', dataDir]);
  assert(r2.status !== 0 && /JSON/i.test(r2.stderr), `explicit capframex JSON stderr: ${r2.stderr}`);
});

test('Unsupported format and invalid arguments return nonzero with clear errors', () => {
  const file = write(path.join(tmpRoot, 'garbage.csv'), 'foo,bar\n1,2\n3,4\n');
  const r = runPols(['import', file, '-data', dataDir]);
  assert(r.status !== 0, 'garbage import should fail');
  assert(/unsupported/i.test(r.stderr), `stderr: ${r.stderr}`);
  const badFmt = runPols(['import', file, '-format', 'nope', '-data', dataDir]);
  assert(badFmt.status !== 0 && /format/i.test(badFmt.stderr), `bad format stderr: ${badFmt.stderr}`);
  const missing = runPols(['import', path.join(tmpRoot, 'does-not-exist.csv'), '-data', dataDir]);
  assert(missing.status !== 0, 'missing file should fail');
  const noFile = runPols(['import']);
  assert(noFile.status !== 0, 'missing positional should fail');
  const help = runPols(['help']);
  assert(help.status === 0 && /pols import /.test(help.stdout) && /pols sanitize /.test(help.stdout), 'help missing import/sanitize');
});

test('pols list loads all imported runs', () => {
  const r = runPols(['list', '-data', dataDir]);
  assert(r.status === 0, `list failed: ${r.stderr}`);
  const runs = JSON.parse(r.stdout);
  assert(Array.isArray(runs), 'list output not an array');
  const ids = runs.map(x => x.id);
  for (const id of [state.ab.info.id, state.abDup.info.id, state.abFt.info.id, state.hwinfo.info.id, state.combined.info.id, state.presentmon.info.id, state.capframex.info.id, state.mdy.info.id, state.pmFallback.info.id]) {
    assert(ids.includes(id), `list missing ${id}; have ${ids.join(',')}`);
  }
  assert(runs.length === 9, `expected 9 runs, got ${runs.length}`);
  const pm = runs.find(x => x.id === state.presentmon.info.id);
  assert(pm.source === 'presentmon' && pm.sampleCount === 2, 'presentmon list entry mismatch');
  const hw = runs.find(x => x.id === state.hwinfo.info.id);
  assert(hw.source === 'hwinfo' && hw.label === 'Synthetic HWiNFO', 'hwinfo list entry mismatch');
});

test('sanitize: redacts metadata, preserves telemetry, deterministic id, overwrite rules', () => {
  // Use the Afterburner run (has a real startedAt) and the PresentMon run (private label/notes/process).
  const abInput = path.join(shareDir, 'private_session.pols');
  fs.copyFileSync(state.ab.savedPath, abInput);
  const abOrigBuf = fs.readFileSync(abInput);
  const abOrig = parsePols(abInput);

  const s1 = sanitizeRun([abInput]);
  assert(s1.status === 0, `sanitize failed: ${s1.stderr}`);
  const outDefault = path.join(shareDir, 'private_session.shared.pols');
  assert(s1.json.output === outDefault, `default output ${s1.json.output}`);
  assert(fs.existsSync(outDefault), 'default sanitized output missing');
  assert(/^shared-[0-9a-f]{16}$/.test(s1.json.id), `sanitized id ${s1.json.id}`);
  assert(s1.json.bytes === fs.statSync(outDefault).size, 'summary bytes mismatch');
  assert(s1.json.samples === abOrig.count, 'summary samples mismatch');
  assert(JSON.stringify(s1.json.redactions) === JSON.stringify(['id', 'label', 'notes', 'startedAt']), `redactions ${s1.json.redactions}`);

  const san = parsePols(outDefault);
  assert(san.header.id === s1.json.id, 'header id != summary id');
  assert(san.header.label === 'Shared run', `sanitized label ${san.header.label}`);
  assert(!san.header.notes || san.header.notes === '', `sanitized notes not cleared: ${san.header.notes}`);
  assert(san.header.startedAt === '2024-06-12', `startedAt not date-only: ${san.header.startedAt}`);
  assert(san.header.source === abOrig.header.source, 'source not preserved');
  assert(san.header.gpu === abOrig.header.gpu || (!san.header.gpu && !abOrig.header.gpu), 'gpu not preserved');
  assert(san.header.gpuVramTotalMB === abOrig.header.gpuVramTotalMB, 'gpuVramTotalMB not preserved');
  assert(san.header.durationMs === abOrig.header.durationMs, 'duration not preserved');
  assert(JSON.stringify(san.header.sampler) === JSON.stringify(abOrig.header.sampler), 'sampler not preserved');
  assert(JSON.stringify(san.header.columns) === JSON.stringify(abOrig.header.columns), 'columns not preserved');
  assert(JSON.stringify(san.header.stats || {}) === JSON.stringify(abOrig.header.stats || {}), 'stats not preserved');
  assert(JSON.stringify(san.times) === JSON.stringify(abOrig.times), 'times not preserved');
  for (let i = 0; i < abOrig.count; i++) {
    for (let c = 0; c < abOrig.numCols; c++) {
      const a = abOrig.values[i][c], b = san.values[i][c];
      assert((Number.isNaN(a) && Number.isNaN(b)) || a === b, `sample value changed at ${i},${c}: ${a} -> ${b}`);
    }
  }
  const sanRaw = san.raw.toString('latin1');
  const origFullStarted = abOrig.header.startedAt;
  assert(!sanRaw.includes(abOrig.header.id.replace(/^afterburner-/, '')), 'sanitized file leaks original timestamp id fragment');
  assert(!sanRaw.includes('14:22:33'), 'sanitized file leaks time-of-day');
  assert(!sanRaw.includes(origFullStarted), 'sanitized file leaks full startedAt');
  assert(!sanRaw.includes('ab_private_run'), 'sanitized file leaks original label');
  assert(!sanRaw.includes('Afterburner log'), 'sanitized file leaks original label');
  assert(!sanRaw.includes('hardware log'), 'sanitized file leaks original notes');
  assert(!sanRaw.includes('afterburner-20240612'), 'sanitized file leaks original id');
  assert(fs.readFileSync(abInput).equals(abOrigBuf), 'sanitize modified the input file'); // never modify input

  // PresentMon private process name must not appear anywhere in sanitized file.
  const pmInput = path.join(shareDir, 'pm_private.pols');
  fs.copyFileSync(state.presentmon.savedPath, pmInput);
  const pmOrigBuf = fs.readFileSync(pmInput);
  const pmOrig = parsePols(pmInput);
  const sp = sanitizeRun([pmInput]);
  assert(sp.status === 0, `pm sanitize failed: ${sp.stderr}`);
  const pmOut = path.join(shareDir, 'pm_private.shared.pols');
  assert(sp.json.output === pmOut, `pm output ${sp.json.output}`);
  const pmSan = parsePols(pmOut);
  assert(pmSan.header.label === 'Shared run', 'pm label not redacted');
  assert(!pmSan.header.notes || pmSan.header.notes === '', 'pm notes not cleared');
  assert(pmSan.header.source === 'presentmon', 'pm source not preserved');
  assert(JSON.stringify(pmSan.header.stats) === JSON.stringify(pmOrig.header.stats), 'pm stats not preserved');
  assert(JSON.stringify(pmSan.times) === JSON.stringify(pmOrig.times), 'pm times not preserved');
  const pmRaw = pmSan.raw.toString('latin1');
  assert(!pmRaw.includes('SecretGame'), 'sanitized pm leaks process name / label');
  assert(!pmRaw.includes('explorer'), 'sanitized pm leaks process name');
  assert(!pmRaw.includes('PresentMon frame log'), 'sanitized pm leaks notes');
  assert(!pmRaw.includes(pmOrig.header.id), 'sanitized pm leaks original id');
  assert(fs.readFileSync(pmInput).equals(pmOrigBuf), 'sanitize modified pm input');

  // Overwrite refusal unless -force.
  const before = fs.readFileSync(outDefault);
  const refuse = sanitizeRun([abInput]);
  assert(refuse.status !== 0, 'expected overwrite refusal');
  assert(/exist/i.test(refuse.stderr) || /force/i.test(refuse.stderr), `refusal stderr: ${refuse.stderr}`);
  assert(fs.readFileSync(outDefault).equals(before), 'refused sanitize still modified output');

  const forced = sanitizeRun([abInput, '-force', '-label', 'Corpus run 42']);
  assert(forced.status === 0, `forced sanitize failed: ${forced.stderr}`);
  assert(forced.json.id === s1.json.id, 'sanitized id not deterministic across overwrite');
  const forcedParsed = parsePols(outDefault);
  assert(forcedParsed.header.label === 'Corpus run 42', `forced label ${forcedParsed.header.label}`);

  // Custom -out and deterministic id independent of label/output path.
  const customOut = path.join(shareDir, 'custom-out.pols');
  const sc = sanitizeRun([pmInput, '-out', customOut, '-label', 'Custom label']);
  assert(sc.status === 0, `custom sanitize failed: ${sc.stderr}`);
  assert(sc.json.output === customOut, 'custom output path mismatch');
  assert(sc.json.id === sp.json.id, 'sanitized id should depend only on input bytes');
  const customParsed = parsePols(customOut);
  assert(customParsed.header.label === 'Custom label', 'custom label mismatch');

  // Never overwrite the input file (even with -force), including via a relative path.
  const selfOverwrite = sanitizeRun([abInput, '-out', abInput, '-force']);
  assert(selfOverwrite.status !== 0, 'sanitize should refuse overwriting input');
  assert(/input/i.test(selfOverwrite.stderr), `self overwrite stderr: ${selfOverwrite.stderr}`);
  const relSelf = path.relative(root, abInput);
  const selfRel = sanitizeRun([abInput, '-out', relSelf, '-force']);
  assert(selfRel.status !== 0, 'sanitize should refuse overwriting input via relative path');
  assert(fs.readFileSync(abInput).equals(abOrigBuf), 'self-overwrite attempt changed input');

  // Legacy .npf extension is accepted and produces a .pols copy.
  const npfInput = path.join(shareDir, 'legacy.npf');
  fs.copyFileSync(state.presentmon.savedPath, npfInput);
  const sn = sanitizeRun([npfInput]);
  assert(sn.status === 0, `npf sanitize failed: ${sn.stderr}`);
  const npfOut = path.join(shareDir, 'legacy.shared.pols');
  assert(sn.json.output === npfOut, `npf output ${sn.json.output}`);
  const npfParsed = parsePols(npfOut);
  assert(npfParsed.magic === 'POLS' && npfParsed.count === pmOrig.count, 'npf sanitize output invalid');

  // Non-recording input fails cleanly.
  const bogus = write(path.join(shareDir, 'not-a-run.pols'), 'not a pols file at all, just text');
  const sb = sanitizeRun([bogus]);
  assert(sb.status !== 0, 'sanitize of non-recording should fail');
});

test('report route serves an imported run', async () => {
  // Verify a headless hub serves the report for one of the imported runs.
  const port = 20000 + Math.floor(Math.random() * 20000);
  const child = spawn(exe, ['serve', '-addr', `127.0.0.1:${port}`, '-data', dataDir], {
    cwd: root,
    windowsHide: true,
    stdio: ['ignore', 'pipe', 'pipe'],
    env: { ...process.env, POLS_NO_TRAY: '1' },
  });
  let stderr = '';
  child.stderr.on('data', (d) => { stderr += d.toString(); });
  try {
    let ready = false;
    for (let i = 0; i < 40 && !ready; i++) {
      await new Promise(r => setTimeout(r, 100));
      ready = await new Promise((resolve) => {
        const req = http.get({ host: '127.0.0.1', port, path: '/api/runs', timeout: 500 }, (res) => {
          res.resume();
          resolve(res.statusCode === 200);
        });
        req.on('error', () => resolve(false));
        req.on('timeout', () => { req.destroy(); resolve(false); });
      });
    }
    assert(ready, `hub did not start on port ${port}: ${stderr}`);
    const html = await new Promise((resolve, reject) => {
      const req = http.get({ host: '127.0.0.1', port, path: `/run/${encodeURIComponent(state.presentmon.info.id)}`, timeout: 3000 }, (res) => {
        let body = '';
        res.setEncoding('utf8');
        res.on('data', (c) => { body += c; });
        res.on('end', () => resolve({ status: res.statusCode, body }));
      });
      req.on('error', reject);
      req.on('timeout', () => { req.destroy(); reject(new Error('report request timeout')); });
    });
    assert(html.status === 200, `report status ${html.status}`);
    assert(html.body.includes('window.__RUN__'), 'report missing embedded run payload');
    assert(html.body.includes('"source":"presentmon"'), 'report payload missing source');
    assert(html.body.includes('"samples"'), 'report payload missing samples');
  } finally {
    child.kill();
    await new Promise(r => setTimeout(r, 100));
  }
});

// ---------------------------------------------------------------------------
// Runner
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
      console.error(`FAIL ${t.name}\n     ${e && e.stack ? e.stack.split('\n').slice(0, 3).join('\n     ') : e}`);
    }
  }
} finally {
  try { fs.rmSync(tmpRoot, { recursive: true, force: true }); } catch {}
}
console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
