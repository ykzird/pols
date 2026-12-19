#!/usr/bin/env node
// Regression + inspection harness for the client-side anomaly detector in web/report.html.
//
// Usage:
//   node tools/anomaly-check.mjs                    run built-in synthetic regression tests
//   node tools/anomaly-check.mjs --data <dir>       also run the detector over *.pols / *.npf files
//   node tools/anomaly-check.mjs --data <dir> --json
//   node tools/anomaly-check.mjs --no-synthetic --data <dir>
//
// No dependencies. The detector source is extracted from web/report.html so the harness
// always tests exactly what the report runs.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const reportPath = path.join(root, 'web', 'report.html');
const html = fs.readFileSync(reportPath, 'utf8');
const start = html.indexOf('  function anFmtVal');
const end = html.indexOf('  const rgba =');
if (start < 0 || end < 0 || end <= start) {
  console.error('Could not locate anomaly detector in web/report.html');
  process.exit(2);
}
const detect = new Function('T', 'S', 'cols', 'run', html.slice(start, end) + '\nreturn detectAnomalies(T,S,cols,run);');

function col(key, label, unit, decimals) {
  return { key, label: label || key, unit: unit || '', decimals: decimals === undefined ? 1 : decimals, chart: true };
}

function makeSeries(n, dt, defs) {
  const cols = [];
  const T = new Float64Array(n);
  for (let i = 0; i < n; i++) T[i] = i * dt;
  const S = [];
  for (const [key, label, unit, decimals, fn] of defs) {
    cols.push(col(key, label, unit, decimals));
    const arr = new Float64Array(n);
    for (let i = 0; i < n; i++) {
      const v = typeof fn === 'function' ? fn(i, i * dt) : fn;
      arr[i] = v === null || v === undefined ? NaN : v;
    }
    S.push(arr);
  }
  return { T, S, cols, run: { columns: cols, durationMs: (n - 1) * dt } };
}

const tests = [];
function test(name, fn) { tests.push({ name, fn }); }
function assert(cond, msg) { if (!cond) throw new Error(msg); }

test('flat idle run produces no events', () => {
  const { T, S, cols, run } = makeSeries(400, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, 2],
    ['gpu_power', 'GPU power', 'W', 0, 45],
    ['gpu_temp', 'GPU temp', '°C', 1, 50],
    ['gpu_hotspot', 'GPU hotspot', '°C', 1, 55],
    ['gpu_fan', 'GPU fan', 'RPM', 0, 0]
  ]);
  const res = detect(T, S, cols, run);
  assert(res.events.length === 0, 'expected 0 events, got ' + res.events.length);
});

test('adaptive gate catches a drop on a low-power GPU', () => {
  const { T, S, cols, run } = makeSeries(400, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, (i) => i >= 160 && i < 180 ? 0 : 35],
    ['gpu_power', 'GPU power', 'W', 0, 55]
  ]);
  const res = detect(T, S, cols, run);
  assert(res.events.length === 1, 'expected 1 event, got ' + res.events.length);
  assert(res.events[0].type === 'gpu_usage_drop', 'expected gpu_usage_drop, got ' + res.events[0].type);
  assert(res.events[0].metrics.some(m => m.key === 'gpu_usage'), 'missing gpu_usage metric');
});

test('zero-RPM fan stop at low temperature is not an anomaly', () => {
  const { T, S, cols, run } = makeSeries(400, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, 55],
    ['gpu_power', 'GPU power', 'W', 0, 85],
    ['gpu_temp', 'GPU temp', '°C', 1, 52],
    ['gpu_hotspot', 'GPU hotspot', '°C', 1, 56],
    ['gpu_fan', 'GPU fan', 'RPM', 0, (i) => i >= 160 && i < 240 ? 0 : 760]
  ]);
  const res = detect(T, S, cols, run);
  assert(res.events.length === 0, 'expected 0 events, got ' + res.events.length);
});

test('fan stall under warm load is flagged', () => {
  const { T, S, cols, run } = makeSeries(400, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, 55],
    ['gpu_power', 'GPU power', 'W', 0, 85],
    ['gpu_temp', 'GPU temp', '°C', 1, 73],
    ['gpu_hotspot', 'GPU hotspot', '°C', 1, 90],
    ['gpu_fan', 'GPU fan', 'RPM', 0, (i) => i >= 160 && i < 240 ? 0 : 760]
  ]);
  const res = detect(T, S, cols, run);
  assert(res.events.length === 1, 'expected 1 event, got ' + res.events.length);
  assert(res.events[0].type === 'fan_anomaly', 'expected fan_anomaly, got ' + res.events[0].type);
});

test('sparse Adrenalin stutter burst is detected', () => {
  const stutter = (i) => (i === 25 || i === 26 || i === 27);
  const { T, S, cols, run } = makeSeries(60, 1000, [
    ['frametime', 'Avg frame time', 'ms', 2, (i) => i < 10 || i > 40 ? null : stutter(i) ? 120 : 6.5],
    ['micro_stutter', 'Micro stutter', '', 2, (i) => i < 10 || i > 40 ? null : stutter(i) ? 90 : 0],
    ['heavy_stutter', 'Heavy stutter rate', '', 2, (i) => i < 10 || i > 40 ? null : stutter(i) ? 45 : 0.3],
    ['gpu_usage', 'GPU utilization', '%', 1, 96],
    ['gpu_power', 'GPU power', 'W', 0, 254]
  ]);
  const res = detect(T, S, cols, run);
  assert(res.events.length === 1, 'expected 1 event, got ' + res.events.length);
  const ev = res.events[0];
  assert(ev.type === 'stutter', 'expected stutter, got ' + ev.type);
  const keys = ev.metrics.map(m => m.key);
  for (const k of ['frametime', 'micro_stutter', 'heavy_stutter']) assert(keys.includes(k), 'missing ' + k);
});

test('sustained CPU frequency/power drop is classified as cpu_throttle', () => {
  const low = (i) => i >= 20 && i < 24;
  const { T, S, cols, run } = makeSeries(80, 1000, [
    ['cpu_usage', 'CPU utilization', '%', 1, 70],
    ['cpu_temp', 'CPU temp', '°C', 1, 60],
    ['cpu_power', 'CPU package power', 'W', 0, (i) => low(i) ? 45 : 70],
    ['cpu_freq', 'CPU frequency', 'GHz', 2, (i) => low(i) ? 3.5 : 5.0]
  ]);
  const res = detect(T, S, cols, run);
  assert(res.events.length === 1, 'expected 1 event, got ' + res.events.length);
  const ev = res.events[0];
  assert(ev.type === 'cpu_throttle', 'expected cpu_throttle, got ' + ev.type);
  const keys = ev.metrics.map(m => m.key);
  assert(keys.includes('cpu_freq') && keys.includes('cpu_power'), 'expected cpu_freq + cpu_power metrics');
});

test('load-step hotspot rise is not a thermal anomaly', () => {
  const high = (t) => (t >= 20000 && t < 25000) || t >= 40000;
  const { T, S, cols, run } = makeSeries(60, 1000, [
    ['gpu_usage', 'GPU utilization', '%', 1, (i, t) => high(t) ? 80 : 35],
    ['gpu_power', 'GPU power', 'W', 0, (i, t) => high(t) ? 230 : 85],
    ['gpu_sclk', 'GPU core clock', 'MHz', 0, (i, t) => high(t) ? 2200 : 1200],
    ['gpu_temp', 'GPU temp', '°C', 1, (i, t) => high(t) ? 59 : 52],
    ['gpu_hotspot', 'GPU hotspot', '°C', 1, (i, t) => high(t) ? 76 : 55]
  ]);
  const res = detect(T, S, cols, run);
  assert(res.events.length === 0, 'expected 0 events, got ' + res.events.length + ' (' + res.events.map(e => e.type).join(',') + ')');
});

test('detector output is deterministic', () => {
  const { T, S, cols, run } = makeSeries(400, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, (i) => i >= 160 && i < 180 ? 10 : 95],
    ['gpu_power', 'GPU power', 'W', 0, (i) => i >= 160 && i < 180 ? 80 : 240],
    ['gpu_sclk', 'GPU core clock', 'MHz', 0, (i) => i >= 160 && i < 180 ? 800 : 2300],
    ['gpu_voltage', 'GPU voltage', 'mV', 0, (i) => i >= 160 && i < 180 ? 900 : 1130]
  ]);
  const a = JSON.stringify(detect(T, S, cols, run));
  const b = JSON.stringify(detect(T, S, cols, run));
  assert(a === b, 'two identical runs produced different JSON');
});

function loadRecording(file) {
  const buf = fs.readFileSync(file);
  const magic = buf.toString('ascii', 0, 4);
  if (magic !== 'POLS' && magic !== 'NPF1') throw new Error('bad magic ' + JSON.stringify(magic));
  const hlen = buf.readUInt32LE(8), n = buf.readUInt32LE(12), nc = buf.readUInt16LE(16);
  const header = JSON.parse(buf.toString('utf8', 20, 20 + hlen));
  const off = 20 + hlen, rec = 4 + nc * 4;
  if (off + n * rec > buf.length) throw new Error('truncated recording');
  const T = new Float64Array(n);
  const S = Array.from({ length: nc }, () => new Float64Array(n));
  for (let i = 0; i < n; i++) {
    T[i] = buf.readUInt32LE(off + i * rec);
    for (let c = 0; c < nc; c++) S[c][i] = buf.readFloatLE(off + i * rec + 4 + c * 4);
  }
  return { T, S, header, n };
}

function summarize(events) {
  const counts = {};
  for (const ev of events) counts[ev.type] = (counts[ev.type] || 0) + 1;
  return counts;
}

let dataDir = null, json = false, runSynthetic = true;
const argv = process.argv.slice(2);
for (let i = 0; i < argv.length; i++) {
  if (argv[i] === '--data') dataDir = argv[++i];
  else if (argv[i] === '--json') json = true;
  else if (argv[i] === '--no-synthetic') runSynthetic = false;
  else { console.error('unknown argument: ' + argv[i]); process.exit(2); }
}

let failed = 0;
if (runSynthetic) {
  for (const t of tests) {
    try { t.fn(); if (!json) console.log('ok   ' + t.name); }
    catch (e) { failed++; console.error('FAIL ' + t.name + ': ' + e.message); }
  }
}

let results = [];
if (dataDir) {
  const files = fs.readdirSync(dataDir).filter(f => /\.(pols|npf)$/i.test(f)).sort();
  for (const f of files) {
    const p = path.join(dataDir, f);
    const rec = loadRecording(p);
    const t0 = process.hrtime.bigint();
    const res = detect(rec.T, rec.S, rec.header.columns, rec.header);
    const ms = Number(process.hrtime.bigint() - t0) / 1e6;
    const item = {
      file: f, source: rec.header.source || '', samples: rec.n,
      events: res.events.length, counts: res.counts, types: summarize(res.events), ms: +ms.toFixed(1)
    };
    results.push(item);
    if (!json) {
      console.log(f.padEnd(28) + ' n=' + String(rec.n).padStart(6) + '  events=' + String(res.events.length).padStart(3) +
        '  ' + ms.toFixed(1) + ' ms  ' + JSON.stringify(item.types));
    }
  }
  if (!json) console.log('total: ' + files.length + ' runs, ' + results.reduce((a, r) => a + r.events, 0) + ' events');
}
if (json) console.log(JSON.stringify({ syntheticFailed: failed, results }, null, 2));
process.exit(failed ? 1 : 0);
