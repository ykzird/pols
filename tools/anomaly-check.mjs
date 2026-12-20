#!/usr/bin/env node
// Regression + validation/benchmark harness for the client-side anomaly detector in web/report.html.
//
// Usage:
//   node tools/anomaly-check.mjs                              run built-in synthetic regression tests
//   node tools/anomaly-check.mjs --data <dir>                 run tests + detector over recordings + injection eval
//   node tools/anomaly-check.mjs --data <dir> --no-eval       run tests + detector over recordings only (no injection eval)
//   node tools/anomaly-check.mjs --data <dir> --no-synthetic  recordings (+ injection eval) without synthetic tests
//   node tools/anomaly-check.mjs --data <dir> --json          machine-readable JSON on stdout
//   node tools/anomaly-check.mjs --data <dir> --json --events include per-file eventList/episodeList details (scored impact, nulls for non-finite)
//   node tools/anomaly-check.mjs --data <dir> --sensitivity balanced|strict|sensitive  override detection preset (default balanced; invalid exits 2)
//   node tools/anomaly-check.mjs --data <dir> --max-ms 120    optional perf guard: fail if any detect call exceeds limit
//
// No dependencies. The detector source is extracted from web/report.html so the harness
// always tests exactly what the report runs. Injection evaluation mutates in-memory copies
// only; recordings on disk are never modified.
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
const detectorSrc = html.slice(start, end);
const detect = new Function('T', 'S', 'cols', 'run', detectorSrc + '\nreturn detectAnomalies(T,S,cols,run);');
const detectWithOpts = new Function('T', 'S', 'cols', 'run', 'opts', detectorSrc + '\nreturn detectAnomalies(T,S,cols,run,opts);');
const anHelpers = new Function(detectorSrc + '\nreturn { anScoreEvents, anBuildEpisodes, anImpactOf, anCauseLabel, anMetricRatio };')();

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

function resampleSeries(series, stride) {
  const n2 = Math.ceil(series.T.length / stride);
  const T = new Float64Array(n2);
  const S = series.S.map((arr) => {
    const o = new Float64Array(n2);
    for (let k = 0; k < n2; k++) o[k] = arr[k * stride];
    return o;
  });
  for (let k = 0; k < n2; k++) T[k] = series.T[k * stride];
  return {
    T, S, cols: series.cols,
    run: Object.assign({}, series.run, { durationMs: T[n2 - 1] - T[0] })
  };
}

const tests = [];
function test(name, fn) { tests.push({ name, fn }); }
function assert(cond, msg) { if (!cond) throw new Error(msg); }

// ---------------------------------------------------------------------------
// Existing synthetic regression tests (kept intact)
// ---------------------------------------------------------------------------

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

// ---------------------------------------------------------------------------
// v1 synthetic regression tests
// ---------------------------------------------------------------------------

test('relational hotspot delta spike is classified as cooling_anomaly', () => {
  const spike = (t) => t >= 8000 && t < 11000;
  const { T, S, cols, run } = makeSeries(400, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, 85],
    ['gpu_power', 'GPU power', 'W', 0, 220],
    ['gpu_sclk', 'GPU core clock', 'MHz', 0, 2100],
    ['gpu_temp', 'GPU temp', '°C', 1, 65],
    // Normal delta is 7°C (72 - 65); during the spike delta is 19°C (+12°C).
    ['gpu_hotspot', 'GPU hotspot', '°C', 1, (i, t) => spike(t) ? 84 : 72]
  ]);
  const res = detect(T, S, cols, run);
  const ev = res.events.find(e => e.type === 'cooling_anomaly' || (e.metrics || []).some(m => m.key === 'hotspot_delta'));
  assert(ev, 'expected cooling_anomaly, got: ' + (res.events.length ? res.events.map(e => e.type).join(',') : '(none)'));
  assert(ev.type === 'cooling_anomaly', 'expected cooling_anomaly type, got ' + ev.type);
  assert((ev.metrics || []).some(m => m.key === 'hotspot_delta' || m.key === 'gpu_hotspot' || m.key === 'gpu_temp'),
    'cooling event lacks hotspot_delta/gpu_hotspot/gpu_temp metric');
});

function slowDriftSeries(drifting) {
  const n = 300, dt = 1000;
  const defs = [
    ['gpu_usage', 'GPU utilization', '%', 1, 70],
    ['gpu_power', 'GPU power', 'W', 0, 170],
    ['gpu_sclk', 'GPU core clock', 'MHz', 0, 2000],
    ['gpu_temp', 'GPU temp', '°C', 1, 65],
    ['gpu_hotspot', 'GPU hotspot', '°C', 1, 72],
    ['gpu_vram', 'GPU VRAM', 'MB', 0, (i) => (drifting ? 8000 + (i / (n - 1)) * 1600 : 8000) + Math.sin(i * 0.9) * 5],
    ['ram_pct', 'RAM usage', '%', 1, 50]
  ];
  return makeSeries(n, dt, defs);
}

test('slow memory drift is detected as one slow_drift event', () => {
  const { T, S, cols, run } = slowDriftSeries(true);
  const res = detect(T, S, cols, run);
  const slow = res.events.filter(e => e.type === 'slow_drift');
  assert(slow.length === 1, 'expected 1 slow_drift event, got ' + slow.length +
    ' (all: ' + res.events.map(e => e.type).join(',') + ')');
});

test('flat memory does not trigger slow_drift', () => {
  const { T, S, cols, run } = slowDriftSeries(false);
  const res = detect(T, S, cols, run);
  const slow = res.events.filter(e => e.type === 'slow_drift');
  assert(slow.length === 0, 'expected 0 slow_drift events on flat VRAM, got ' + slow.length);
});

function makeGapSeries(withDrops) {
  const dt = 50, half = 240, n = half * 2;
  const gapMs = 30000;
  const T = new Float64Array(n);
  for (let i = 0; i < half; i++) T[i] = i * dt;
  const secondStart = T[half - 1] + gapMs + dt; // 11950 + 30050 = 42000 ms
  for (let j = 0; j < half; j++) T[half + j] = secondStart + j * dt;
  const cols = [];
  const S = [];
  const defs = [
    ['gpu_usage', 'GPU utilization', '%', 1, (i) => {
      const local = i % half;
      return withDrops && local >= 100 && local < 120 ? 0 : 85;
    }],
    ['gpu_power', 'GPU power', 'W', 0, 220],
    ['gpu_sclk', 'GPU core clock', 'MHz', 0, 2100]
  ];
  for (const [key, label, unit, decimals, fn] of defs) {
    cols.push(col(key, label, unit, decimals));
    const arr = new Float64Array(n);
    for (let i = 0; i < n; i++) arr[i] = typeof fn === 'function' ? fn(i) : fn;
    S.push(arr);
  }
  return {
    T, S, cols, n, half, secondStart,
    run: { columns: cols, durationMs: T[n - 1] - T[0] }
  };
}

test('session gap: drops detected on both sides with no event spanning the gap', () => {
  const g = makeGapSeries(true);
  const { T, S, cols, run, half, secondStart } = g;
  const gapA = T[half - 1], gapB = T[half];
  const overlaps = (ev, a, b, tol) => ev.end >= a - tol && ev.start <= b + tol;

  const res = detect(T, S, cols, run); // must not crash on timestamp discontinuity
  assert(Array.isArray(res.events), 'detector returned no events array');
  const spanEvents = res.events.filter(ev => ev.start < gapB && ev.end > gapA);
  assert(spanEvents.length === 0, 'found event(s) spanning the session gap: ' +
    spanEvents.map(ev => ev.type + '@' + ev.start + '-' + ev.end).join(', '));

  const side1 = res.events.filter(ev => overlaps(ev, 5000, 6000, 600) && ev.end <= gapA);
  const side2 = res.events.filter(ev => overlaps(ev, secondStart + 5000, secondStart + 6000, 600) && ev.start >= gapB);
  assert(side1.length >= 1, 'expected a drop event in first session, got events: ' +
    res.events.map(ev => ev.type + '@' + ev.start).join(','));
  assert(side2.length >= 1, 'expected a drop event in second session, got events: ' +
    res.events.map(ev => ev.type + '@' + ev.start).join(','));
  assert(side1.some(ev => (ev.metrics || []).some(m => m.key === 'gpu_usage')), 'first-session event lacks gpu_usage metric');
  assert(side2.some(ev => (ev.metrics || []).some(m => m.key === 'gpu_usage')), 'second-session event lacks gpu_usage metric');

  // Flat data with a gap must also be safe (no crash, no events).
  const flat = makeGapSeries(false);
  const flatRes = detect(flat.T, flat.S, flat.cols, flat.run);
  assert(flatRes.events.length === 0, 'expected 0 events on flat session-gap run, got ' + flatRes.events.length);
});

test('events carry numeric confidence in [0,1] and a non-empty cause', () => {
  const drop = (t) => t >= 8000 && t < 9500;
  const perf = makeSeries(400, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, (i, t) => drop(t) ? 5 : 90],
    ['gpu_power', 'GPU power', 'W', 0, (i, t) => drop(t) ? 60 : 240],
    ['gpu_sclk', 'GPU core clock', 'MHz', 0, (i, t) => drop(t) ? 700 : 2300]
  ]);
  const resPerf = detect(perf.T, perf.S, perf.cols, perf.run);
  assert(resPerf.events.length > 0, 'expected perf-drop event');

  const low = (i) => i >= 20 && i < 24;
  const cpu = makeSeries(80, 1000, [
    ['cpu_usage', 'CPU utilization', '%', 1, 70],
    ['cpu_temp', 'CPU temp', '°C', 1, 60],
    ['cpu_power', 'CPU package power', 'W', 0, (i) => low(i) ? 45 : 70],
    ['cpu_freq', 'CPU frequency', 'GHz', 2, (i) => low(i) ? 3.5 : 5.0]
  ]);
  const resCpu = detect(cpu.T, cpu.S, cpu.cols, cpu.run);
  assert(resCpu.events.length > 0, 'expected cpu_throttle event');

  for (const ev of resPerf.events.concat(resCpu.events)) {
    assert(typeof ev.confidence === 'number' && isFinite(ev.confidence) && ev.confidence >= 0 && ev.confidence <= 1,
      'event ' + ev.type + ' has invalid confidence: ' + JSON.stringify(ev.confidence));
    assert(typeof ev.cause === 'string' && ev.cause.trim().length > 0,
      'event ' + ev.type + ' has missing/empty cause: ' + JSON.stringify(ev.cause));
  }
});

test('drop survives resampling 20 Hz -> 10 Hz -> 5 Hz', () => {
  const drop = (t) => t >= 9000 && t < 10500;
  const s20 = makeSeries(420, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, (i, t) => drop(t) ? 5 : 90],
    ['gpu_power', 'GPU power', 'W', 0, (i, t) => drop(t) ? 60 : 240],
    ['gpu_sclk', 'GPU core clock', 'MHz', 0, (i, t) => drop(t) ? 700 : 2300],
    ['gpu_voltage', 'GPU voltage', 'mV', 0, (i, t) => drop(t) ? 950 : 1130]
  ]);
  for (const stride of [1, 2, 4]) {
    const rs = resampleSeries(s20, stride);
    const res = detect(rs.T, rs.S, rs.cols, rs.run);
    const hit = res.events.some(ev => ev.end >= 9000 - 500 && ev.start <= 10500 + 500 &&
      (ev.metrics || []).some(m => m.key === 'gpu_usage'));
    assert(hit, 'no gpu_usage event at stride ' + stride + ' (' + res.events.map(e => e.type).join(',') + ')');
  }
});

test('jittery 45% FPS drop is detected despite brief recoveries', () => {
  const drop = (t) => t >= 12000 && t < 13500;
  const { T, S, cols, run } = makeSeries(800, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, 90],
    ['gpu_power', 'GPU power', 'W', 0, 220],
    ['gpu_sclk', 'GPU core clock', 'MHz', 0, 2100],
    ['fps', 'FPS', 'FPS', 1, (i, t) => {
      const base = i % 5 === 2 ? 100 : 80 + (i % 3);
      return drop(t) ? base * 0.55 : base;
    }]
  ]);
  const res = detect(T, S, cols, run);
  const hit = res.events.some(ev => ev.end >= 12000 - 500 && ev.start <= 13500 + 500 &&
    (ev.type === 'fps_drop' || (ev.metrics || []).some(m => m.key === 'fps')));
  assert(hit, 'expected fps_drop event, got: ' + res.events.map(e => e.type).join(','));
});

function bimodalFpsSeries() {
  const drop = (t) => t >= 12000 && t < 13500;
  return makeSeries(800, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, 90],
    ['gpu_power', 'GPU power', 'W', 0, 220],
    ['gpu_sclk', 'GPU core clock', 'MHz', 0, 2100],
    ['fps', 'FPS', 'FPS', 1, (i, t) => {
      // Strongly bimodal poll-rate FPS: high/low modes alternate with slight jitter.
      const base = i % 2 === 0 ? 64 + (i % 3) : 85 - (i % 4);
      return drop(t) ? base * 0.55 : base;
    }]
  ]);
}

test('bimodal noisy 45% FPS drop is detected as fps_drop', () => {
  const { T, S, cols, run } = bimodalFpsSeries();
  const res = detect(T, S, cols, run);
  const hits = res.events.filter(ev => ev.type === 'fps_drop' &&
    ev.end >= 12000 - 500 && ev.start <= 13500 + 500 &&
    (ev.metrics || []).some(m => m.key === 'fps'));
  assert(hits.length === 1, 'expected 1 fps_drop on bimodal 45% drop, got ' + res.events.length +
    ' events: ' + res.events.map(e => e.type + '@' + e.start + '-' + e.end).join(','));
});

test('strict preset does not fragment a sustained noisy FPS drop', () => {
  const { T, S, cols, run } = bimodalFpsSeries();
  const bal = detectWithOpts(T, S, cols, run, { sensitivity: 'balanced' });
  const strict = detectWithOpts(T, S, cols, run, { sensitivity: 'strict' });
  const inDrop = ev => ev.end >= 12000 - 500 && ev.start <= 13500 + 500;
  const balFps = bal.events.filter(ev => ev.type === 'fps_drop' && inDrop(ev));
  const strictFps = strict.events.filter(ev => ev.type === 'fps_drop' && inDrop(ev));
  assert(balFps.length === 1, 'balanced expected 1 fps_drop, got ' + balFps.length);
  assert(strictFps.length <= 1, 'strict fragmented the noisy drop into ' + strictFps.length + ' fps_drop events');
  assert(strict.events.length <= bal.events.length, 'strict produced more events than balanced (' +
    strict.events.length + ' > ' + bal.events.length + ')');
});

test('normal gameplay patterns (noisy load, pauses, ramps, fan curves, low power, sparse 1 Hz) produce no events', () => {
  const jit = (t, k, amp) => amp * (Math.sin(t * 1.7 + k * 2.3) * 0.6 + Math.sin(t * 4.3 + k * 1.1) * 0.4);
  const gaming = (t) => t < 180 || (t >= 210 && t < 390) || t >= 420;
  const scenarios = [
    // steady noisy gaming with bimodal FPS and slow thermal soak + fan ramp
    [600, 50, [
      ['gpu_usage', 'GPU utilization', '%', 1, (i, t) => 93 + jit(t, 1, 5)],
      ['gpu_power', 'GPU power', 'W', 0, (i, t) => 245 + jit(t, 2, 10)],
      ['gpu_sclk', 'GPU core clock', 'MHz', 0, (i, t) => 2330 + jit(t, 3, 35)],
      ['gpu_voltage', 'GPU voltage', 'mV', 0, (i, t) => 1120 + jit(t, 4, 12)],
      ['gpu_temp', 'GPU temp', '°C', 1, (i, t) => 62 + 10 * (1 - Math.exp(-t / 120)) + jit(t, 5, 0.4)],
      ['gpu_hotspot', 'GPU hotspot', '°C', 1, (i, t) => 72 + 14 * (1 - Math.exp(-t / 120)) + jit(t, 6, 0.5)],
      ['gpu_fan', 'GPU fan', 'RPM', 0, (i, t) => 900 + 900 * (1 - Math.exp(-t / 120)) + jit(t, 7, 15)],
      ['gpu_vram', 'GPU VRAM', 'MB', 0, (i, t) => 9600 + Math.sin(t * 0.05) * 120 + jit(t, 8, 15)],
      ['cpu_usage', 'CPU utilization', '%', 1, (i, t) => 38 + jit(t, 9, 7)],
      ['ram_pct', 'RAM usage', '%', 1, (i, t) => 64 + jit(t, 10, 0.3)],
      ['fps', 'FPS', 'FPS', 1, (i) => (i % 5 === 0 ? 82 : 68) + jit(i * 0.05, 11, 2)]
    ]],
    // gaming with 30 s menu/loading pauses (transitions must be gated out, not flagged)
    [600, 50, [
      ['gpu_usage', 'GPU utilization', '%', 1, (i, t) => gaming(t) ? 92 + jit(t, 1, 4) : 12 + jit(t, 1, 2)],
      ['gpu_power', 'GPU power', 'W', 0, (i, t) => gaming(t) ? 244 + jit(t, 2, 8) : 38 + jit(t, 2, 3)],
      ['gpu_sclk', 'GPU core clock', 'MHz', 0, (i, t) => gaming(t) ? 2320 + jit(t, 3, 25) : 600 + jit(t, 3, 30)],
      ['gpu_temp', 'GPU temp', '°C', 1, (i, t) => 70 + jit(t, 4, 0.4)],
      ['gpu_hotspot', 'GPU hotspot', '°C', 1, (i, t) => 82 + jit(t, 5, 0.5)],
      ['fps', 'FPS', 'FPS', 1, (i, t) => gaming(t) ? 85 + jit(t, 6, 5) : 25 + jit(t, 6, 2)],
      ['gpu_vram', 'GPU VRAM', 'MB', 0, (i, t) => 9800 + jit(t, 7, 20)]
    ]],
    // gradual (4 s) load ramps between scenes
    [600, 50, [
      ['gpu_usage', 'GPU utilization', '%', 1, (i, t) => {
        let v = 55;
        if (t > 150 && t < 154) v += 38 * (t - 150) / 4; else if (t >= 154 && t < 300) v = 93;
        else if (t >= 300 && t < 304) v = 93 - 33 * (t - 300) / 4; else if (t >= 304 && t < 450) v = 60;
        else if (t >= 450 && t < 454) v = 60 + 33 * (t - 450) / 4; else if (t >= 454) v = 93;
        return v + jit(t, 1, 3);
      }],
      ['gpu_power', 'GPU power', 'W', 0, (i, t) => {
        let v = 150;
        if (t > 150 && t < 154) v += 95 * (t - 150) / 4; else if (t >= 154 && t < 300) v = 245;
        else if (t >= 300 && t < 304) v = 245 - 85 * (t - 300) / 4; else if (t >= 304 && t < 450) v = 160;
        else if (t >= 450 && t < 454) v = 160 + 85 * (t - 450) / 4; else if (t >= 454) v = 245;
        return v + jit(t, 2, 7);
      }],
      ['gpu_sclk', 'GPU core clock', 'MHz', 0, (i, t) => {
        let v = 1700;
        if (t > 150 && t < 154) v += 630 * (t - 150) / 4; else if (t >= 154 && t < 300) v = 2330;
        else if (t >= 300 && t < 304) v = 2330 - 560 * (t - 300) / 4; else if (t >= 304 && t < 450) v = 1770;
        else if (t >= 450 && t < 454) v = 1770 + 560 * (t - 450) / 4; else if (t >= 454) v = 2330;
        return v + jit(t, 3, 25);
      }],
      ['gpu_temp', 'GPU temp', '°C', 1, (i, t) => 64 + 7 * (1 - Math.exp(-t / 180)) + jit(t, 4, 0.3)],
      ['gpu_hotspot', 'GPU hotspot', '°C', 1, (i, t) => 75 + 9 * (1 - Math.exp(-t / 180)) + jit(t, 5, 0.4)],
      ['fps', 'FPS', 'FPS', 1, (i) => (i % 5 === 0 ? 82 : 68) + jit(i * 0.05, 6, 2)]
    ]],
    // zero-RPM idle that warms into gaming (normal fan curve)
    [600, 50, [
      ['gpu_usage', 'GPU utilization', '%', 1, (i, t) => t < 120 ? 8 + jit(t, 1, 1.5) : (t < 124 ? 8 + 84 * (t - 120) / 4 : 92 + jit(t, 1, 3))],
      ['gpu_power', 'GPU power', 'W', 0, (i, t) => t < 120 ? 30 + jit(t, 2, 2) : (t < 124 ? 30 + 214 * (t - 120) / 4 : 244 + jit(t, 2, 7))],
      ['gpu_temp', 'GPU temp', '°C', 1, (i, t) => 44 + 26 * (1 - Math.exp(-Math.max(0, t - 120) / 90)) + jit(t, 3, 0.25)],
      ['gpu_hotspot', 'GPU hotspot', '°C', 1, (i, t) => 50 + 31 * (1 - Math.exp(-Math.max(0, t - 120) / 90)) + jit(t, 4, 0.3)],
      ['gpu_fan', 'GPU fan', 'RPM', 0, (i, t) => {
        if (t < 120) return 0;
        const x = Math.min(1, (t - 120) / 120);
        return x > 0.15 ? 950 + 850 * x + jit(t, 5, 12) : 0;
      }]
    ]],
    // low-power GPU (40-60 W) with noisy FPS
    [600, 100, [
      ['gpu_usage', 'GPU utilization', '%', 1, (i, t) => 78 + jit(t, 1, 7)],
      ['gpu_power', 'GPU power', 'W', 0, (i, t) => 52 + jit(t, 2, 3)],
      ['gpu_temp', 'GPU temp', '°C', 1, (i, t) => 58 + jit(t, 3, 0.3)],
      ['gpu_hotspot', 'GPU hotspot', '°C', 1, (i, t) => 66 + jit(t, 4, 0.4)],
      ['fps', 'FPS', 'FPS', 1, (i) => (i % 4 === 0 ? 62 : 51) + jit(i * 0.1, 5, 1.5)]
    ]],
    // sparse Adrenalin 1 Hz log with occasional isolated normal frame-time sample
    [600, 1000, [
      ['fps', 'FPS', 'FPS', 1, (i, t) => 140 + jit(t, 1, 4)],
      ['fps99', '1% low FPS', 'FPS', 1, (i, t) => 105 + jit(t, 2, 3)],
      ['gpu_usage', 'GPU utilization', '%', 1, (i, t) => 96 + jit(t, 3, 2)],
      ['gpu_temp', 'GPU temp', '°C', 1, (i, t) => 68 + jit(t, 4, 0.3)],
      ['frametime', 'Frame time', 'ms', 2, (i) => i % 37 === 13 ? 19 : NaN],
      ['micro_stutter', 'Micro stutter', '%', 1, () => NaN],
      ['heavy_stutter', 'Heavy stutter', '%', 1, () => NaN]
    ]],
    // normal VRAM level streaming swings (fast rises, small slow wobble)
    [900, 50, [
      ['gpu_usage', 'GPU utilization', '%', 1, (i, t) => 90 + jit(t, 1, 3)],
      ['gpu_power', 'GPU power', 'W', 0, (i, t) => 240 + jit(t, 2, 7)],
      ['gpu_vram', 'GPU VRAM', 'MB', 0, (i, t) => 8200 + 300 * Math.sin(t * 0.02) + (t > 200 && t < 260 ? 1400 : 0) + (t > 500 && t < 560 ? 1200 : 0) + jit(t, 3, 20)],
      ['ram_pct', 'RAM usage', '%', 1, (i, t) => 55 + 2 * Math.sin(t * 0.01) + jit(t, 4, 0.15)]
    ]]
  ];
  for (let si = 0; si < scenarios.length; si++) {
    const [durS, dt, defs] = scenarios[si];
    const { T, S, cols, run } = makeSeries(Math.round(durS * 1000 / dt), dt, defs);
    const res = detectWithOpts(T, S, cols, run, { sensitivity: 'balanced' });
    assert(res.events.length === 0, 'normal scenario ' + si + ' produced ' + res.events.length +
      ' event(s): ' + res.events.map(e => e.type + '@' + e.start + '-' + e.end).join(','));
  }
});

test('low-power capped-FPS state with usage jitter does not emit GPU perf drops', () => {
  const low = (t) => t >= 20000;
  const usageDrop = (t) => low(t) && t >= 30000 && (t % 10000) < 1000;
  const { T, S, cols, run } = makeSeries(1600, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, (i, t) => low(t) ? (usageDrop(t) ? 5 : 80) : 90],
    ['gpu_power', 'GPU power', 'W', 0, (i, t) => low(t) ? 90 : 240],
    ['gpu_sclk', 'GPU core clock', 'MHz', 0, (i, t) => low(t) ? 650 : 2300],
    ['gpu_voltage', 'GPU voltage', 'mV', 0, (i, t) => low(t) ? 850 : 1130],
    ['fps', 'FPS', 'FPS', 1, (i, t) => low(t) ? 63 : 150]
  ]);
  const res = detect(T, S, cols, run);
  assert(res.events.length === 0, 'low-power capped-FPS state produced ' + res.events.length +
    ' event(s): ' + res.events.map(e => e.type + '@' + e.start + '-' + e.end).join(','));
});

test('VRAM staircase load-in with long plateau and unload is not slow_drift', () => {
  const vram = (i, t) => {
    if (t < 220000) return 8000 + Math.floor(t / 20000) * 135;
    if (t < 1100000) return 8000 + Math.floor(219999 / 20000) * 135;
    if (t < 1110000) return 8000 + Math.floor(219999 / 20000) * 135 - 130 * (t - 1100000) / 1000;
    return 8200;
  };
  const { T, S, cols, run } = makeSeries(1200, 1000, [
    ['gpu_usage', 'GPU utilization', '%', 1, 90],
    ['gpu_power', 'GPU power', 'W', 0, 240],
    ['gpu_sclk', 'GPU core clock', 'MHz', 0, 2300],
    ['gpu_vram', 'GPU VRAM', 'MB', 0, vram],
    ['ram_pct', 'RAM usage', '%', 1, 55]
  ]);
  const res = detect(T, S, cols, run);
  const slow = res.events.filter(e => e.type === 'slow_drift');
  assert(slow.length === 0, 'expected 0 slow_drift on staircase+plateau, got ' + slow.length);
});

test('mid-transition GPU downclock frame across FPS state change is rejected', () => {
  const hot = (t) => t >= 10000 && t < 10050;
  const { T, S, cols, run } = makeSeries(400, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, (i, t) => hot(t) ? 15 : 92],
    ['gpu_power', 'GPU power', 'W', 0, (i, t) => hot(t) ? 80 : 240],
    ['gpu_sclk', 'GPU core clock', 'MHz', 0, (i, t) => hot(t) ? 600 : 2300],
    ['gpu_voltage', 'GPU voltage', 'mV', 0, (i, t) => hot(t) ? 850 : 1120],
    ['fps', 'FPS', 'FPS', 1, (i, t) => t < 10000 ? 108 : 240]
  ]);
  const res = detect(T, S, cols, run);
  assert(res.events.length === 0, 'transition frame produced ' + res.events.length +
    ' event(s): ' + res.events.map(e => e.type + '@' + e.start + '-' + e.end).join(','));
});

test('voltage support does not create perf_dip and lone marginal GPU drops are suppressed', () => {
  const mk = (powerVal, voltageVal) => makeSeries(400, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, 90],
    ['gpu_power', 'GPU power', 'W', 0, (i, t) => t >= 10000 && t < 10500 ? powerVal : 240],
    ['gpu_sclk', 'GPU core clock', 'MHz', 0, 2300],
    ['gpu_voltage', 'GPU voltage', 'mV', 0, (i, t) => t >= 10000 && t < 10500 ? voltageVal : 1150],
    ['fps', 'FPS', 'FPS', 1, 200]
  ]);
  const strong = mk(100, 850);
  const resStrong = detect(strong.T, strong.S, strong.cols, strong.run);
  const ev = resStrong.events.find(e => e.start >= 9500 && e.start <= 10500);
  assert(ev, 'expected strong power drop event');
  assert(ev.type === 'gpu_power_drop', 'expected gpu_power_drop, got ' + ev.type);
  assert(ev.metrics.some(m => m.key === 'gpu_voltage'), 'expected gpu_voltage support metric');
  assert(!resStrong.events.some(e => e.type === 'perf_dip'), 'single primary + voltage must not be perf_dip');

  const weak = mk(180, 850);
  const resWeak = detect(weak.T, weak.S, weak.cols, weak.run);
  assert(resWeak.events.length === 0, 'expected marginal lone GPU drop suppressed, got ' +
    resWeak.events.length + ' event(s): ' + resWeak.events.map(e => e.type + '@' + e.start).join(','));
});

test('single 4 Hz thermal outlier frame is not a thermal_spike', () => {
  const { T, S, cols, run } = makeSeries(200, 250, [
    ['gpu_usage', 'GPU utilization', '%', 1, 80],
    ['gpu_power', 'GPU power', 'W', 0, 200],
    ['gpu_sclk', 'GPU core clock', 'MHz', 0, 2000],
    ['gpu_temp', 'GPU temp', '°C', 1, (i) => i === 20 ? 70 : 60],
    ['gpu_hotspot', 'GPU hotspot', '°C', 1, (i) => i === 20 ? 72 : 64]
  ]);
  const res = detect(T, S, cols, run);
  assert(res.events.length === 0, 'single 4 Hz thermal frame produced ' + res.events.length +
    ' event(s): ' + res.events.map(e => e.type + '@' + e.start + '-' + e.end).join(','));
});

test('timestamp jitter and short NaN holes are handled deterministically', () => {
  const drop = (t) => t >= 9000 && t < 10500;
  const base = makeSeries(400, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, (i, t) => drop(t) ? 5 : 90],
    ['gpu_power', 'GPU power', 'W', 0, (i, t) => drop(t) ? 60 : 240],
    ['gpu_sclk', 'GPU core clock', 'MHz', 0, (i, t) => drop(t) ? 700 : 2300]
  ]);
  const T = new Float64Array(base.T.length);
  for (let i = 0; i < T.length; i++) T[i] = base.T[i] + Math.sin(i * 1.7) * 20; // +/-20 ms jitter
  for (let i = 1; i < T.length; i++) {
    assert(T[i] > T[i - 1], 'jittered timestamps are not strictly increasing at ' + i);
  }
  const S = base.S.map(a => a.slice());
  for (const i of [60, 61, 62, 250, 251, 300]) S[0][i] = NaN; // gpu_usage holes
  for (const i of [70, 71, 320]) S[1][i] = NaN;               // gpu_power holes
  let a, b;
  try {
    a = JSON.stringify(detect(T, S, base.cols, base.run));
    b = JSON.stringify(detect(T, S, base.cols, base.run));
  } catch (e) {
    throw new Error('detector crashed on jitter/NaN input: ' + e.message);
  }
  assert(a === b, 'jitter/NaN run is not deterministic');
  const res = JSON.parse(a);
  const hit = res.events.some(ev => ev.end >= 8500 && ev.start <= 11000 &&
    (ev.metrics || []).some(m => m.key === 'gpu_usage'));
  assert(hit, 'drop not detected with jitter/NaN holes (events: ' + res.events.map(e => e.type).join(',') + ')');
});

test('missing-column run (gpu_usage only) does not crash and flags a drop', () => {
  const flat = makeSeries(200, 50, [['gpu_usage', 'GPU utilization', '%', 1, 50]]);
  let r0;
  try { r0 = detect(flat.T, flat.S, flat.cols, flat.run); }
  catch (e) { throw new Error('detector crashed on gpu_usage-only run: ' + e.message); }
  assert(r0 && Array.isArray(r0.events), 'flat gpu_usage-only run returned no events array');

  const { T, S, cols, run } = makeSeries(240, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, (i) => i >= 100 && i < 120 ? 0 : 50]
  ]);
  const res = detect(T, S, cols, run);
  assert(res.events.length === 1, 'expected 1 event for gpu_usage-only drop, got ' + res.events.length);
  assert(res.events[0].type === 'gpu_usage_drop', 'expected gpu_usage_drop, got ' + res.events[0].type);
});

// ---------------------------------------------------------------------------
// v1 event model: sensitivity presets, impact scoring, episode hierarchy
// ---------------------------------------------------------------------------

test('sensitivity presets: 4-arg call matches balanced; strict <= balanced <= sensitive', () => {
  // Baseline 90%; a subtle single-sample dip to 68 (delta 22) only clears the
  // sensitive threshold; a deeper two-sample dip to 40 (delta 50) clears all presets.
  const { T, S, cols, run } = makeSeries(600, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, (i) => i === 160 ? 68 : (i === 400 || i === 401) ? 40 : 90]
  ]);
  const base4 = detect(T, S, cols, run);
  const baseUndef = detectWithOpts(T, S, cols, run, undefined);
  const bal = detectWithOpts(T, S, cols, run, { sensitivity: 'balanced' });
  assert(JSON.stringify(base4) === JSON.stringify(baseUndef), '4-arg call differs from explicit undefined opts');
  assert(JSON.stringify(base4) === JSON.stringify(bal), '4-arg call differs from balanced preset');
  assert(!base4.events.some(ev => ev.impact !== undefined), 'detector 4-arg output gained impact field unexpectedly');

  const strictA = detectWithOpts(T, S, cols, run, { sensitivity: 'strict' });
  const strictB = detectWithOpts(T, S, cols, run, { sensitivity: 'strict' });
  assert(JSON.stringify(strictA) === JSON.stringify(strictB), 'strict preset is not deterministic');
  const sensA = detectWithOpts(T, S, cols, run, { sensitivity: 'sensitive' });
  const sensB = detectWithOpts(T, S, cols, run, { sensitivity: 'sensitive' });
  assert(JSON.stringify(sensA) === JSON.stringify(sensB), 'sensitive preset is not deterministic');

  assert(strictA.events.length <= base4.events.length, 'strict produced more events than balanced (' + strictA.events.length + ' > ' + base4.events.length + ')');
  assert(base4.events.length < sensA.events.length, 'sensitive did not detect the subtle dip (' + sensA.events.length + ' vs ' + base4.events.length + ')');
  assert(base4.events.length >= 1 && strictA.events.length >= 1, 'balanced/strict missed the deep dip');
  assert(sensA.events.length === 2, 'expected 2 sensitive events, got ' + sensA.events.length);
  for (const ev of strictA.events.concat(sensA.events)) {
    if (ev.type !== 'bad_sample') assert(ev.confidence >= 0 && ev.confidence <= 1, 'bad confidence in preset output');
  }
});

test('episodes merge nearby/overlapping events within 2 s and keep session gaps apart', () => {
  const n = 200, T = new Float64Array(n);
  for (let i = 0; i < n; i++) T[i] = i * 50;
  const mk = (id, type, start, end, sIdx, eIdx, sev, conf, cause, m) => ({
    id, type, title: type, severity: sev, color: '#fff', start, end, dur: end - start,
    startIdx: sIdx, endIdx: eIdx, cause, confidence: conf, summary: type + ' summary', metrics: m || []
  });
  const evs = [
    mk('ev1', 'perf_dip', 1000, 1200, 20, 24, 'med', 0.7, 'gpu', [{ key: 'gpu_usage', direction: 'down', base: 90, value: 40, delta: 50, thr: 27, rel: 0.55 }]),
    mk('ev2', 'bad_sample', 2400, 2450, 48, 49, 'low', 0.57, 'sensor', [{ key: 'fps', direction: 'bad', base: NaN, value: 9999, delta: NaN, thr: NaN, rel: NaN }]),
    mk('ev3', 'stutter', 5000, 5100, 100, 102, 'high', 0.85, 'stutter', [{ key: 'frametime', direction: 'up', base: 6, value: 120, delta: 114, thr: 10, rel: 19 }]),
    mk('ev4', 'stutter', 5050, 5300, 101, 106, 'med', 0.75, 'stutter', [{ key: 'heavy_stutter', direction: 'up', base: 0.3, value: 45, delta: 44.7, thr: 10, rel: 4.47 }])
  ];
  anHelpers.anScoreEvents(evs);
  const eps = anHelpers.anBuildEpisodes(evs, T);
  assert(eps.length === 2, 'expected 2 episodes, got ' + eps.length);
  assert(eps[0].children.length === 2 && eps[0].children[0].id === 'ev1' && eps[0].children[1].id === 'ev2',
    'micro-event should be contained under the nearby burst');
  assert(eps[0].start === 1000 && eps[0].end === 2450, 'episode bounds wrong: ' + eps[0].start + '-' + eps[0].end);
  assert(eps[0].severity === 'med' && eps[0].cause === 'gpu' && eps[0].causes.indexOf('sensor') >= 0, 'episode severity/causes wrong');
  assert(eps[1].children.length === 2 && eps[1].severity === 'high', 'overlapping stutter events should share a high-severity episode');
  assert(eps[1].impact >= 0 && eps[1].impact <= 100 && eps[0].impact >= 0 && eps[0].impact <= 100, 'episode impact out of range');
  for (const ep of eps) {
    const sum = ep.impactParts.severity + ep.impactParts.confidence + ep.impactParts.duration + ep.impactParts.magnitude + ep.impactParts.metrics;
    assert(sum === ep.impact, 'episode impact parts do not sum to score');
    for (const ev of ep.children) assert(typeof ev.impact === 'number' && ev.impact >= 0 && ev.impact <= 100, 'event impact not scored');
  }

  // Synthetic session-gap guard: opposite sides of a timestamp jump must never merge even if
  // event wall-clock ranges appear close.
  const Tg = new Float64Array(20);
  for (let i = 0; i < 10; i++) Tg[i] = i * 50;
  for (let i = 10; i < 20; i++) Tg[i] = 30000 + (i - 10) * 50;
  const ga = mk('ev5', 'perf_dip', 30500, 30600, 2, 4, 'med', 0.8, 'gpu', []);
  const gb = mk('ev6', 'perf_dip', 30400, 30500, 10, 12, 'med', 0.8, 'gpu', []);
  const geps = anHelpers.anBuildEpisodes([ga, gb], Tg);
  assert(geps.length === 2, 'episode spanned a session gap: got ' + geps.length);
});

test('impact scoring handles bad_sample and slow_drift gracefully', () => {
  const bad = { id: 'b1', type: 'bad_sample', severity: 'low', start: 0, end: 50, dur: 50, confidence: 0.45,
    metrics: [{ key: 'fps', direction: 'bad', base: NaN, value: 9999, delta: NaN, rel: NaN, thr: NaN }] };
  const slow = { id: 's1', type: 'slow_drift', severity: 'high', start: 0, end: 300000, dur: 300000, confidence: 0.8,
    metrics: [{ key: 'gpu_vram', direction: 'up', base: 8000, value: 9600, delta: 1600, rel: 0.2, thr: 800 }] };
  anHelpers.anScoreEvents([bad, slow]);
  for (const ev of [bad, slow]) {
    assert(Number.isInteger(ev.impact) && ev.impact >= 0 && ev.impact <= 100, 'invalid impact for ' + ev.type + ': ' + ev.impact);
    const p = ev.impactParts;
    assert(p && (p.severity + p.confidence + p.duration + p.magnitude + p.metrics) === ev.impact, 'impact parts mismatch for ' + ev.type);
  }
  assert(slow.impact > bad.impact, 'slow_drift should outrank a low-severity bad_sample');
  assert(anHelpers.anCauseLabel('gpu') === 'GPU' && anHelpers.anCauseLabel('sensor') === 'Sensor', 'cause label mapping broken');
});

// ---------------------------------------------------------------------------
// frame_ms-based stutter detection (Pols 20 Hz recordings)
// ---------------------------------------------------------------------------

test('Pols 20 Hz frame_ms stutter burst is detected as stutter', () => {
  const burstVals = [60, 80, 100, 75];
  const inBurst = (i) => i >= 200 && i < 204;
  const { T, S, cols, run } = makeSeries(400, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, 90],
    ['gpu_power', 'GPU power', 'W', 0, 220],
    ['fps', 'FPS', 'FPS', 1, (i) => inBurst(i) ? 1000 / burstVals[i - 200] : 100],
    ['frame_ms', 'Frame time', 'ms', 2, (i) => inBurst(i) ? burstVals[i - 200] : 10]
  ]);
  const res = detect(T, S, cols, run);
  const stutters = res.events.filter(ev => ev.type === 'stutter');
  assert(stutters.length >= 1, 'expected a stutter event, got: ' + res.events.map(e => e.type).join(','));
  const ev = stutters.find(e => e.end >= 10000 && e.start <= 10200);
  assert(ev, 'stutter event does not overlap the frame_ms burst: ' + res.events.map(e => e.type + '@' + e.start).join(','));
  assert(ev.metrics.some(m => m.key === 'frame_ms' && m.direction === 'up'), 'stutter event lacks frame_ms metric');
  assert(!res.events.some(e => e.type === 'fps_drop'), 'brief 200 ms burst must not be classified as sustained fps_drop');
});

test('normal noisy Pols 20 Hz fps/frame_ms produces no stutter events', () => {
  const fpsAt = (i, t) => {
    const base = i % 5 === 2 ? 108 : 80 + (i % 3);
    const jit = 3 * (Math.sin(t * 1.7) * 0.6 + Math.sin(t * 4.3) * 0.4);
    return Math.min(115, Math.max(60, base + jit));
  };
  const { T, S, cols, run } = makeSeries(600, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, 90],
    ['gpu_power', 'GPU power', 'W', 0, 220],
    ['gpu_sclk', 'GPU core clock', 'MHz', 0, 2100],
    ['fps', 'FPS', 'FPS', 1, fpsAt],
    ['frame_ms', 'Frame time', 'ms', 2, (i, t) => 1000 / fpsAt(i, t)]
  ]);
  const res = detect(T, S, cols, run);
  assert(res.events.filter(ev => ev.type === 'stutter').length === 0,
    'normal noisy frame_ms produced stutter: ' + res.events.map(e => e.type + '@' + e.start).join(','));
  assert(res.events.length === 0, 'normal noisy Pols run produced events: ' +
    res.events.map(e => e.type + '@' + e.start + '-' + e.end).join(','));
});

test('sparse Adrenalin stutter columns take precedence over frame_ms', () => {
  const stutter = (i) => (i === 25 || i === 26 || i === 27);
  const frameJitter = (i) => (i === 14 || i === 15 || i === 16);
  const { T, S, cols, run } = makeSeries(60, 1000, [
    ['fps', 'FPS', 'FPS', 1, 150],
    ['frame_ms', 'Frame time', 'ms', 2, (i) => frameJitter(i) ? 80 : 1000 / 150],
    ['frametime', 'Avg frame time', 'ms', 2, (i) => i < 10 || i > 40 ? null : stutter(i) ? 120 : 6.5],
    ['micro_stutter', 'Micro stutter', '', 2, (i) => i < 10 || i > 40 ? null : stutter(i) ? 90 : 0],
    ['heavy_stutter', 'Heavy stutter rate', '', 2, (i) => i < 10 || i > 40 ? null : stutter(i) ? 45 : 0.3],
    ['gpu_usage', 'GPU utilization', '%', 1, 96],
    ['gpu_power', 'GPU power', 'W', 0, 254]
  ]);
  const res = detect(T, S, cols, run);
  assert(res.events.length === 1, 'expected only the sparse stutter event, got ' + res.events.length +
    ': ' + res.events.map(e => e.type + '@' + e.start).join(','));
  const ev = res.events[0];
  assert(ev.type === 'stutter', 'expected stutter, got ' + ev.type);
  const keys = ev.metrics.map(m => m.key);
  for (const k of ['frametime', 'micro_stutter', 'heavy_stutter']) assert(keys.includes(k), 'missing ' + k);
  assert(!keys.includes('frame_ms'), 'frame_ms duplicated/merged into sparse stutter event');
});

test('isolated single-sample frame_ms jitter is not a stutter', () => {
  const spike = (i) => i === 200 || i === 220 || i === 300;
  const { T, S, cols, run } = makeSeries(400, 50, [
    ['gpu_usage', 'GPU utilization', '%', 1, 90],
    ['gpu_power', 'GPU power', 'W', 0, 220],
    ['fps', 'FPS', 'FPS', 1, (i) => spike(i) ? 12.5 : 100],
    ['frame_ms', 'Frame time', 'ms', 2, (i) => spike(i) ? 80 : 10]
  ]);
  const res = detect(T, S, cols, run);
  assert(res.events.filter(ev => ev.type === 'stutter').length === 0,
    'isolated single-sample jitter was flagged: ' + res.events.map(e => e.type + '@' + e.start).join(','));
});

// ---------------------------------------------------------------------------
// Recording loader + summary helpers
// ---------------------------------------------------------------------------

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

// Detailed per-event/episode JSON export for --events. Non-finite numbers (e.g. NaN baselines on
// bad samples) become null so the output is strict JSON without losing the existing result shape.
function numOrNull(v) {
  return typeof v === 'number' && isFinite(v) ? v : null;
}
function exportAnMetric(m) {
  const src = m && typeof m === 'object' ? m : {};
  const ratio = anHelpers.anMetricRatio(src);
  return {
    key: src.key !== undefined ? src.key : null,
    label: src.label !== undefined ? src.label : null,
    unit: src.unit !== undefined && src.unit !== null ? src.unit : '',
    decimals: numOrNull(src.decimals),
    direction: src.direction !== undefined ? src.direction : null,
    base: numOrNull(src.base),
    value: numOrNull(src.value),
    delta: numOrNull(src.delta),
    rel: numOrNull(src.rel),
    thr: numOrNull(src.thr),
    idx: numOrNull(src.idx),
    ratio: numOrNull(ratio)
  };
}
function exportImpactParts(p) {
  if (!p || typeof p !== 'object') return null;
  const out = {};
  for (const k of Object.keys(p)) out[k] = numOrNull(p[k]);
  return out;
}
function exportEventDetail(ev) {
  return {
    id: ev.id !== undefined ? ev.id : null,
    episodeId: ev.episodeId !== undefined ? ev.episodeId : null,
    type: ev.type !== undefined ? ev.type : null,
    title: ev.title !== undefined ? ev.title : null,
    severity: ev.severity !== undefined ? ev.severity : null,
    start: numOrNull(ev.start),
    end: numOrNull(ev.end),
    dur: numOrNull(ev.dur),
    startIdx: numOrNull(ev.startIdx),
    endIdx: numOrNull(ev.endIdx),
    confidence: numOrNull(ev.confidence),
    cause: ev.cause !== undefined ? ev.cause : null,
    causeLabel: ev.cause ? anHelpers.anCauseLabel(ev.cause) : null,
    impact: numOrNull(ev.impact),
    impactParts: exportImpactParts(ev.impactParts),
    summary: ev.summary !== undefined && ev.summary !== null ? ev.summary : '',
    metrics: Array.isArray(ev.metrics) ? ev.metrics.map(exportAnMetric) : []
  };
}
function exportEpisodeDetail(ep) {
  const children = Array.isArray(ep.children) ? ep.children : [];
  return {
    id: ep.id !== undefined ? ep.id : null,
    start: numOrNull(ep.start),
    end: numOrNull(ep.end),
    dur: numOrNull(ep.dur),
    severity: ep.severity !== undefined ? ep.severity : null,
    confidence: numOrNull(ep.confidence),
    cause: ep.cause !== undefined ? ep.cause : null,
    causeLabel: ep.cause ? anHelpers.anCauseLabel(ep.cause) : null,
    causes: Array.isArray(ep.causes) ? ep.causes.slice() : [],
    impact: numOrNull(ep.impact),
    impactParts: exportImpactParts(ep.impactParts),
    primaryId: ep.primaryId !== undefined ? ep.primaryId : null,
    primaryType: ep.primaryType !== undefined ? ep.primaryType : null,
    primaryTitle: ep.primaryTitle !== undefined ? ep.primaryTitle : null,
    title: ep.title !== undefined ? ep.title : null,
    count: numOrNull(ep.count),
    summary: ep.summary !== undefined && ep.summary !== null ? ep.summary : '',
    metrics: Array.isArray(ep.metrics) ? ep.metrics.map(exportAnMetric) : [],
    eventIds: children.map(ev => ev.id !== undefined ? ev.id : null),
    events: children.map(exportEventDetail)
  };
}
function buildEventDetailList(events, T) {
  anHelpers.anScoreEvents(events);
  const episodes = anHelpers.anBuildEpisodes(events, T);
  return {
    eventList: events.map(exportEventDetail),
    episodeList: episodes.map(exportEpisodeDetail)
  };
}

// ---------------------------------------------------------------------------
// Synthetic anomaly injection evaluation over real recordings
// ---------------------------------------------------------------------------
// Each injection type is applied to its own in-memory copy of one recording, at a
// deterministic active-load window away from run edges and existing baseline events.
// Feasibility depends on present columns / active load; infeasible types are skipped.
// Scoring: any detected event overlapping the injected interval (+/- 2 s tolerance)
// whose type or metrics are relevant counts as a detection.

const INJECTION_ORDER = ['gpu_perf_dip', 'fps_drop', 'vram_drop', 'thermal_spike', 'stutter', 'cpu_throttle', 'bad_sample'];
const INJECTION_LABELS = {
  gpu_perf_dip: 'GPU perf dip',
  fps_drop: 'FPS drop',
  vram_drop: 'VRAM drop',
  thermal_spike: 'Thermal spike',
  stutter: 'Stutter burst',
  cpu_throttle: 'CPU throttle',
  bad_sample: 'Bad sample'
};
const TOLERANCE_MS = 2000;

function evaluateRecording(rec, baseRes, fileName, notePerf, detectOpts) {
  const T = rec.T, S0 = rec.S, header = rec.header, N = rec.n;
  const cols = (header && header.columns) || [];
  const colIdx = {};
  cols.forEach((c, i) => { colIdx[c.key] = i; });
  const span = N > 1 ? T[N - 1] - T[0] : 0;
  const diffs = [];
  for (let i = 1; i < N; i++) {
    const d = T[i] - T[i - 1];
    if (d > 0 && isFinite(d)) diffs.push(d);
  }
  diffs.sort((a, b) => a - b);
  const dt = diffs.length ? diffs[diffs.length >> 1] : 50;

  const edgeMs = Math.max(3000, dt * 4);
  const marginMs = Math.max(4500, edgeMs + 1500, dt * 5);
  const avoidMs = Math.max(3000, dt * 3, 2000);

  // Merge baseline event intervals (expanded by avoidMs) so injections avoid existing anomalies.
  const blocks = (baseRes.events || [])
    .map(ev => ({ start: ev.start - avoidMs, end: ev.end + avoidMs }))
    .sort((a, b) => a.start - b.start || a.end - b.end);
  const merged = [];
  for (const b of blocks) {
    const p = merged[merged.length - 1];
    if (p && b.start <= p.end) {
      if (b.end > p.end) p.end = b.end;
    } else {
      merged.push({ start: b.start, end: b.end });
    }
  }
  function isBlocked(s, e) {
    for (let k = 0; k < merged.length; k++) {
      const b = merged[k];
      if (b.end < s) continue;
      if (b.start > e) break;
      return true;
    }
    return false;
  }

  function lb(t) {
    let lo = 0, hi = N;
    while (lo < hi) { const m = (lo + hi) >> 1; if (T[m] < t) lo = m + 1; else hi = m; }
    return lo;
  }
  function ub(t) {
    let lo = 0, hi = N;
    while (lo < hi) { const m = (lo + hi) >> 1; if (T[m] <= t) lo = m + 1; else hi = m; }
    return lo;
  }

  function medianRange(key, i0, i1, keep) {
    const ci = colIdx[key];
    if (ci === undefined) return NaN;
    const arr = S0[ci];
    const lo = Math.max(0, i0), hi = Math.min(N - 1, i1);
    if (hi < lo) return NaN;
    const vals = [];
    for (let i = lo; i <= hi; i++) {
      const v = arr[i];
      if (!(v === v && isFinite(v))) continue;
      if (keep && !keep(v)) continue;
      vals.push(v);
    }
    if (!vals.length) return NaN;
    vals.sort((a, b) => a - b);
    const m = vals.length >> 1;
    return (vals.length & 1) ? vals[m] : (vals[m - 1] + vals[m]) / 2;
  }
  const medianValid = (key, i0, i1, keep) => medianRange(key, i0, i1, keep);

  const prePostN = Math.max(1, Math.round(2000 / dt));
  function prePostMedians(key, i0, i1, keep) {
    const pre = medianRange(key, i0 - prePostN, i0 - 1, keep);
    const post = medianRange(key, i1 + 1, i1 + prePostN, keep);
    return [pre, post];
  }
  // Require pre/post medians to sit close to the window baseline (no load steps / ramps).
  function stableAround(key, i0, i1, b, frac, keep) {
    const pair = prePostMedians(key, i0, i1, keep);
    const pre = pair[0], post = pair[1];
    if (!isFinite(pre) || !isFinite(post)) return null;
    const limit = frac * Math.abs(b);
    if (Math.abs(pre - b) > limit || Math.abs(post - b) > limit) return null;
    return pair;
  }

  const p90Cache = new Map();
  function p90Key(key) {
    if (p90Cache.has(key)) return p90Cache.get(key);
    const ci = colIdx[key];
    if (ci === undefined) { p90Cache.set(key, 0); return 0; }
    const arr = S0[ci];
    const stride = Math.max(1, Math.floor(N / 4000));
    const vals = [];
    for (let i = 0; i < N; i += stride) {
      const v = arr[i];
      if (!(v === v && isFinite(v))) continue;
      if (key === 'fps' && (v <= 0 || v > 1000)) continue;
      vals.push(v);
    }
    if (!vals.length) { p90Cache.set(key, 0); return 0; }
    vals.sort((a, b) => a - b);
    const q = vals[Math.min(vals.length - 1, Math.floor((vals.length - 1) * 0.9))];
    p90Cache.set(key, q);
    return q;
  }

  // Require stable active GPU load across the injected window AND both bracket sides,
  // mirroring the detector's pre/post active gating so we don't inject on load transitions.
  function gpuActiveWindow(i0, i1) {
    const hasU = colIdx.gpu_usage !== undefined;
    const hasP = colIdx.gpu_power !== undefined;
    if (!hasU && !hasP) return true;
    const preA = Math.max(0, i0 - prePostN), preB = i0 - 1;
    const postA = i1 + 1, postB = Math.min(N - 1, i1 + prePostN);
    if (hasU) {
      const p90 = p90Key('gpu_usage');
      const m = medianRange('gpu_usage', i0, i1);
      const pre = medianRange('gpu_usage', preA, preB), post = medianRange('gpu_usage', postA, postB);
      const winMin = Math.max(25, 0.45 * p90), sideMin = Math.max(20, 0.40 * p90);
      if (!isFinite(m) || m < winMin || !isFinite(pre) || !isFinite(post) || pre < sideMin || post < sideMin) return false;
    }
    if (hasP) {
      const p90 = p90Key('gpu_power');
      const m = medianRange('gpu_power', i0, i1);
      const pre = medianRange('gpu_power', preA, preB), post = medianRange('gpu_power', postA, postB);
      const winMin = Math.max(45, 0.50 * p90), sideMin = Math.max(35, 0.50 * p90);
      if (!isFinite(m) || m < winMin || !isFinite(pre) || !isFinite(post) || pre < sideMin || post < sideMin) return false;
    }
    return true;
  }

  function cpuActiveWindow(i0, i1) {
    if (colIdx.cpu_usage === undefined) return true;
    const p90 = p90Key('cpu_usage');
    const m = medianRange('cpu_usage', i0, i1);
    const pre = medianRange('cpu_usage', i0 - prePostN, i0 - 1);
    const post = medianRange('cpu_usage', i1 + 1, i1 + prePostN);
    const winMin = Math.max(20, 0.45 * p90), sideMin = Math.max(15, 0.35 * p90);
    return isFinite(m) && m >= winMin && isFinite(pre) && pre >= sideMin && isFinite(post) && post >= sideMin;
  }

  const scanStep = Math.max(1, Math.round(1000 / dt));
  function scanWindows(durMs, check) {
    const first = lb(T[0] + marginMs);
    const limit = T[N - 1] - marginMs;
    for (let i = first; i < N; i += scanStep) {
      const s = T[i];
      if (s + durMs > limit) break;
      let j = ub(s + durMs) - 1;
      if (j < i) j = i;
      const e = T[j] + dt;
      if (e > limit) break;
      if (isBlocked(s, e)) continue;
      const info = check(i, j, s, e);
      if (info) return { i0: i, i1: j, start: s, end: e, info };
    }
    return null;
  }

  function scanPoints(check) {
    const first = lb(T[0] + marginMs);
    const limit = T[N - 1] - marginMs;
    for (let i = first; i < N; i += scanStep) {
      const s = T[i], e = s + dt;
      if (e > limit) break;
      if (isBlocked(s, e)) continue;
      const info = check(i, s, e);
      if (info) return { i0: i, i1: i, start: s, end: e, info };
    }
    return null;
  }

  function cloneCol(S2, key) {
    const ci = colIdx[key];
    if (S2[ci] === S0[ci]) S2[ci] = S0[ci].slice();
    return S2[ci];
  }

  // Detector-like local baseline noise floor (1 s block medians + rolling +/-20 s median/MAD)
  // computed from the unmodified recording, so we can avoid windows whose noise floor already
  // exceeds the injected delta (or whose 40 s baseline straddles a load step / ramp).
  const blockSamples = Math.max(1, Math.round(1000 / dt));
  const blockCount = Math.ceil(N / blockSamples);
  const blockMedCache = new Map();
  function getBlockMedians(key) {
    if (blockMedCache.has(key)) return blockMedCache.get(key);
    const ci = colIdx[key];
    if (ci === undefined) { blockMedCache.set(key, null); return null; }
    const arr = S0[ci];
    const med = new Float64Array(blockCount).fill(NaN);
    for (let k = 0; k < blockCount; k++) {
      const s = k * blockSamples, e = Math.min(N, s + blockSamples);
      const vals = [];
      for (let i = s; i < e; i++) {
        const v = arr[i];
        if (v === v && isFinite(v)) vals.push(v);
      }
      if (!vals.length) continue;
      vals.sort((a, b) => a - b);
      const m = vals.length >> 1;
      med[k] = (vals.length & 1) ? vals[m] : (vals[m - 1] + vals[m]) / 2;
    }
    blockMedCache.set(key, med);
    return med;
  }
  const localStatCache = new Map();
  function localBlockStat(key, k) {
    const ck = key + '|' + k;
    if (localStatCache.has(ck)) return localStatCache.get(ck);
    const bl = getBlockMedians(key);
    if (!bl) { localStatCache.set(ck, null); return null; }
    const win = 20;
    const lo = Math.max(0, k - win), hi = Math.min(blockCount - 1, k + win);
    const vals = [];
    for (let j = lo; j <= hi; j++) {
      const v = bl[j];
      if (v === v && isFinite(v)) vals.push(v);
    }
    if (vals.length < 3) { localStatCache.set(ck, null); return null; }
    vals.sort((a, b) => a - b);
    const n = vals.length;
    const med = (n & 1) ? vals[n >> 1] : (vals[(n >> 1) - 1] + vals[n >> 1]) / 2;
    for (let j = 0; j < n; j++) vals[j] = Math.abs(vals[j] - med);
    vals.sort((a, b) => a - b);
    const mad = (n & 1) ? vals[n >> 1] : (vals[(n >> 1) - 1] + vals[n >> 1]) / 2;
    const out = { med, mad };
    localStatCache.set(ck, out);
    return out;
  }
  // Require the injected absolute delta to clear the detector threshold with a little margin.
  // sigmaFactor > 1 prefers windows with a low local noise floor (used as a first pass).
  function noiseFeasible(key, i0, i1, delta, absMin, rel, sigmaFactor) {
    const sf = sigmaFactor || 1.02;
    const kMid = Math.min(blockCount - 1, Math.max(0, Math.floor(((i0 + i1) >> 1) / blockSamples)));
    const st = localBlockStat(key, kMid);
    const bfallback = medianRange(key, i0, i1);
    if (!st) return delta >= Math.max(absMin, rel * Math.abs(bfallback)) * 1.02;
    const baseThr = Math.max(absMin, rel * Math.abs(st.med));
    const sigmaThr = 3.5 * 1.4826 * st.mad;
    return delta >= baseThr * 1.02 && delta >= sigmaThr * Math.max(1.02, sf);
  }

  // --- injection planners (deterministic; return a plan or { skipReason }) ---

  const finiteKeyCache = new Map();
  function hasFiniteKey(key) {
    if (finiteKeyCache.has(key)) return finiteKeyCache.get(key);
    const ci = colIdx[key];
    let ok = false;
    if (ci !== undefined) {
      const arr = S0[ci];
      for (let i = 0; i < N; i++) {
        const v = arr[i];
        if (v === v && isFinite(v)) { ok = true; break; }
      }
    }
    finiteKeyCache.set(key, ok);
    return ok;
  }

  const GPU_MIN_BASE = { gpu_usage: 34, gpu_power: 70, gpu_sclk: 910, gpu_voltage: 800 };
  const GPU_NOISE = {
    gpu_usage: { mult: 0.25, absMin: 25, rel: 0.30 },
    gpu_power: { mult: 0.35, absMin: 45, rel: 0.22 },
    gpu_sclk: { mult: 0.45, absMin: 500, rel: 0.30 },
    gpu_voltage: { mult: 0.85, absMin: 120, rel: 0.10 }
  };

  function planGpuPerfDip() {
    const presentKeys = ['gpu_usage', 'gpu_power', 'gpu_sclk', 'gpu_voltage']
      .filter(k => colIdx[k] !== undefined && hasFiniteKey(k) && p90Key(k) >= GPU_MIN_BASE[k]);
    if (!presentKeys.length) return { skipReason: 'missing GPU columns' };
    let strict = true;
    const check = (i0, i1) => {
      if (!gpuActiveWindow(i0, i1)) return null;
      const target = [];
      let hasPrimary = false;
      for (const k of presentKeys) {
        const p90 = p90Key(k);
        let activeMin;
        if (k === 'gpu_usage') activeMin = Math.max(20, 0.50 * p90);
        else if (k === 'gpu_power') activeMin = Math.max(60, 0.45 * p90);
        else if (k === 'gpu_sclk') activeMin = Math.max(400, 0.60 * p90);
        else activeMin = Math.max(900, 0.70 * p90); // gpu_voltage (support only)
        const b = medianRange(k, i0, i1);
        if (!isFinite(b) || b < Math.max(GPU_MIN_BASE[k], activeMin)) return null;
        const pair = stableAround(k, i0, i1, b, 0.20);
        if (!pair) return null;
        const need = Math.max(activeMin, 0.85 * b);
        if (pair[0] < need || pair[1] < need) return null;
        if (k !== 'gpu_voltage') {
          const spec = GPU_NOISE[k];
          const delta = (1 - spec.mult) * b;
          if (!noiseFeasible(k, i0, i1, delta, spec.absMin, spec.rel, strict ? 1.5 : 1.02)) return null;
          hasPrimary = true;
        }
        target.push(k);
      }
      if (!hasPrimary) return null;
      return { target };
    };
    let found = scanWindows(1500, check);
    if (!found) { strict = false; found = scanWindows(1500, check); }
    if (!found) return { skipReason: 'no feasible active window' };
    const keys = found.info.target;
    return {
      type: 'gpu_perf_dip', start: found.start, end: found.end, i0: found.i0, i1: found.i1,
      keys, expectedTypes: ['perf_dip', 'gpu_usage_drop', 'gpu_power_drop', 'gpu_clock_drop', 'gpu_voltage_drop'],
      expectedKeys: keys,
      apply(S2) {
        for (const k of keys) {
          const arr = cloneCol(S2, k);
          for (let i = found.i0; i <= found.i1; i++) {
            const v = arr[i];
            if (v === v && isFinite(v)) arr[i] = v * GPU_NOISE[k].mult;
          }
        }
      }
    };
  }

  function planFpsDrop() {
    if (colIdx.fps === undefined || !hasFiniteKey('fps')) return { skipReason: 'missing fps column' };
    const validFps = (v) => v >= 1 && v <= 1000;
    let strict = true;
    const check = (i0, i1) => {
      if (!gpuActiveWindow(i0, i1)) return null;
      const arr = S0[colIdx.fps];
      for (let i = i0; i <= i1; i++) {
        const v = arr[i];
        if (v === v && isFinite(v) && v > 1000) return null; // avoid corrupt samples in window
      }
      const b = medianRange('fps', i0, i1, validFps);
      if (!isFinite(b) || b < 50) return null;
      const activeMin = Math.max(8, 0.15 * p90Key('fps'));
      const pair = stableAround('fps', i0, i1, b, 0.20, validFps);
      if (!pair) return null;
      const need = Math.max(activeMin, 0.85 * b);
      if (pair[0] < need || pair[1] < need) return null;
      if (!noiseFeasible('fps', i0, i1, 0.45 * b, 20, 0.40, strict ? 1.5 : 1.02)) return null;
      return { b };
    };
    let found = scanWindows(1500, check);
    if (!found) { strict = false; found = scanWindows(1500, check); }
    if (!found) return { skipReason: 'no feasible active window' };
    return {
      type: 'fps_drop', start: found.start, end: found.end, i0: found.i0, i1: found.i1,
      keys: ['fps'], expectedTypes: ['fps_drop'], expectedKeys: ['fps', 'fps99'],
      apply(S2) {
        const arr = cloneCol(S2, 'fps');
        for (let i = found.i0; i <= found.i1; i++) {
          const v = arr[i];
          if (v === v && isFinite(v) && validFps(v)) arr[i] = v * 0.55; // -45%
        }
      }
    };
  }

  function planVramDrop() {
    if (colIdx.gpu_vram === undefined || !hasFiniteKey('gpu_vram')) return { skipReason: 'missing gpu_vram column' };
    let strict = true;
    const check = (i0, i1) => {
      if (!gpuActiveWindow(i0, i1)) return null;
      const b = medianRange('gpu_vram', i0, i1);
      if (!isFinite(b) || b < 2600) return null; // 25% drop must clear absMin 600
      const activeMin = Math.max(500, 0.12 * p90Key('gpu_vram'));
      const pair = stableAround('gpu_vram', i0, i1, b, 0.15);
      if (!pair) return null;
      const need = Math.max(activeMin, 0.85 * b);
      if (pair[0] < need || pair[1] < need) return null;
      if (!noiseFeasible('gpu_vram', i0, i1, 0.25 * b, 600, 0.10, strict ? 1.5 : 1.02)) return null;
      return { b };
    };
    let found = scanWindows(1500, check);
    if (!found) { strict = false; found = scanWindows(1500, check); }
    if (!found) return { skipReason: 'no feasible active window' };
    return {
      type: 'vram_drop', start: found.start, end: found.end, i0: found.i0, i1: found.i1,
      keys: ['gpu_vram'], expectedTypes: ['vram_drop'], expectedKeys: ['gpu_vram'],
      apply(S2) {
        const arr = cloneCol(S2, 'gpu_vram');
        for (let i = found.i0; i <= found.i1; i++) {
          const v = arr[i];
          if (v === v && isFinite(v)) arr[i] = v * 0.75; // -25%
        }
      }
    };
  }

  function planThermalSpike() {
    const presentKeys = ['gpu_temp', 'gpu_hotspot'].filter(k => colIdx[k] !== undefined && hasFiniteKey(k));
    if (!presentKeys.length) return { skipReason: 'missing temperature columns' };
    const tempSpec = { gpu_temp: { absMin: 8, rel: 0.10 }, gpu_hotspot: { absMin: 10, rel: 0.12 } };
    let strict = true;
    const check = (i0, i1) => {
      if (!gpuActiveWindow(i0, i1)) return null;
      const target = [];
      for (const k of presentKeys) {
        const activeMin = Math.max(40, 0.40 * p90Key(k));
        const b = medianRange(k, i0, i1);
        if (!isFinite(b) || b < activeMin) return null;
        const [pre, post] = prePostMedians(k, i0, i1);
        if (!isFinite(pre) || !isFinite(post)) return null;
        if (pre < activeMin || post < activeMin) return null;
        if (Math.abs(pre - b) > 3 || Math.abs(post - b) > 3) return null; // stable load-step bracket
        if (!noiseFeasible(k, i0, i1, 12, tempSpec[k].absMin, tempSpec[k].rel, strict ? 1.5 : 1.02)) return null;
        target.push(k);
      }
      if (!target.length) return null;
      return { target };
    };
    let found = scanWindows(2000, check);
    if (!found) { strict = false; found = scanWindows(2000, check); }
    if (!found) return { skipReason: 'no feasible active window' };
    const keys = found.info.target;
    return {
      type: 'thermal_spike', start: found.start, end: found.end, i0: found.i0, i1: found.i1,
      keys, expectedTypes: ['thermal_spike'], expectedKeys: ['gpu_temp', 'gpu_hotspot'],
      apply(S2) {
        for (const k of keys) {
          const arr = cloneCol(S2, k);
          for (let i = found.i0; i <= found.i1; i++) {
            const v = arr[i];
            if (v === v && isFinite(v)) arr[i] = v + 12;
          }
        }
      }
    };
  }

  function planStutterBurst() {
    const sparseKeys = ['frametime', 'micro_stutter', 'heavy_stutter'].filter(k => colIdx[k] !== undefined && hasFiniteKey(k));
    const useFrameMs = !sparseKeys.length && colIdx.frame_ms !== undefined && hasFiniteKey('frame_ms');
    if (!sparseKeys.length && !useFrameMs) return { skipReason: 'missing stutter columns' };
    const presentKeys = useFrameMs ? ['frame_ms'] : sparseKeys;
    const frameSpan = Math.max(1, Math.round(2000 / dt));
    const hasFiniteIn = (arr, a, b) => {
      const lo = Math.max(0, a), hi = Math.min(N - 1, b);
      for (let i = lo; i <= hi; i++) { const v = arr[i]; if (v === v && isFinite(v)) return true; }
      return false;
    };
    const found = scanWindows(2 * dt + 1e-9, (i0, i1) => {
      if (!gpuActiveWindow(i0, i1)) return null;
      const target = [];
      for (const k of presentKeys) {
        const arr = S0[colIdx[k]];
        let cnt = 0;
        for (let i = i0; i <= i1; i++) {
          const v = arr[i];
          if (v === v && isFinite(v)) cnt++;
        }
        if (useFrameMs) {
          // Match detector evidence/bracket gates: three consecutive finite frame_ms
          // samples in the burst window and finite neighbours on both bracket sides.
          if (cnt < 3) return null;
          if (!hasFiniteIn(arr, i0 - frameSpan, i0 - 1) || !hasFiniteIn(arr, i1 + 1, i1 + frameSpan)) return null;
          target.push(k);
        } else if (cnt >= 2) target.push(k);
      }
      if (!target.length) return null;
      return { target };
    });
    if (!found) return { skipReason: 'no feasible active window' };
    const keys = found.info.target;
    return {
      type: 'stutter', start: found.start, end: found.end, i0: found.i0, i1: found.i1,
      keys, expectedTypes: ['stutter'], expectedKeys: keys,
      apply(S2) {
        for (const k of keys) {
          const arr = cloneCol(S2, k);
          for (let i = found.i0; i <= found.i1; i++) {
            const v = arr[i];
            if (!(v === v && isFinite(v))) continue;
            if (k === 'frametime') arr[i] = Math.max(v * 4, 150);
            else if (k === 'micro_stutter') arr[i] = Math.max(v * 4, 90);
            else if (k === 'heavy_stutter') arr[i] = Math.max(v * 4, 45);
            else arr[i] = Math.max(v * 4, 75);
          }
        }
      }
    };
  }

  function planCpuThrottle() {
    const presentKeys = ['cpu_freq', 'cpu_power'].filter(k => colIdx[k] !== undefined && hasFiniteKey(k));
    if (!presentKeys.length) return { skipReason: 'missing CPU frequency/power columns' };
    let strict = true;
    const check = (i0, i1) => {
      if (!cpuActiveWindow(i0, i1)) return null;
      const target = [];
      for (const k of presentKeys) {
        const p90 = p90Key(k);
        const b = medianRange(k, i0, i1);
        if (!isFinite(b) || b <= 0) return null;
        let activeMin, minBase, spec;
        if (k === 'cpu_freq') {
          activeMin = Math.max(0, 0.50 * p90); minBase = Math.max(1e-6, 0.55 * p90);
          spec = { mult: 0.70, absMin: 0, rel: 0.25 }; // -30% frequency
        } else {
          activeMin = Math.max(20, 0.35 * p90); minBase = 65;
          spec = { mult: 0.72, absMin: 15, rel: 0.25 }; // ~-28% power (clears rel .25 threshold)
        }
        if (b < Math.max(minBase, activeMin)) return null;
        const pair = stableAround(k, i0, i1, b, 0.25);
        if (!pair) return null;
        const need = Math.max(activeMin, 0.85 * b);
        if (pair[0] < need || pair[1] < need) return null;
        if (!noiseFeasible(k, i0, i1, (1 - spec.mult) * b, spec.absMin, spec.rel, strict ? 1.5 : 1.02)) return null;
        target.push(k);
      }
      if (!target.length) return null;
      return { target };
    };
    let found = scanWindows(3500, check);
    if (!found) { strict = false; found = scanWindows(3500, check); }
    if (!found) return { skipReason: 'no feasible active window' };
    const keys = found.info.target;
    // Use the same multipliers as the feasibility check: -30% frequency, -28% power.
    const mult = { cpu_freq: 0.70, cpu_power: 0.72 };
    return {
      type: 'cpu_throttle', start: found.start, end: found.end, i0: found.i0, i1: found.i1,
      keys, expectedTypes: ['cpu_throttle'], expectedKeys: ['cpu_freq', 'cpu_power'],
      apply(S2) {
        for (const k of keys) {
          const arr = cloneCol(S2, k);
          for (let i = found.i0; i <= found.i1; i++) {
            const v = arr[i];
            if (v === v && isFinite(v)) arr[i] = v * mult[k];
          }
        }
      }
    };
  }

  function planBadSample() {
    if (colIdx.fps === undefined) return { skipReason: 'missing fps column' };
    const found = scanPoints((i0) => {
      const v = S0[colIdx.fps][i0];
      if (!(v === v && isFinite(v) && v > 0 && v < 1000)) return null;
      return { v };
    });
    if (!found) return { skipReason: 'no feasible clean sample window' };
    return {
      type: 'bad_sample', start: found.start, end: found.end, i0: found.i0, i1: found.i1,
      keys: ['fps'], expectedTypes: ['bad_sample'], expectedKeys: [],
      apply(S2) {
        const arr = cloneCol(S2, 'fps');
        arr[found.i0] = 9999;
      }
    };
  }

  const planners = [
    ['gpu_perf_dip', planGpuPerfDip],
    ['fps_drop', planFpsDrop],
    ['vram_drop', planVramDrop],
    ['thermal_spike', planThermalSpike],
    ['stutter', planStutterBurst],
    ['cpu_throttle', planCpuThrottle],
    ['bad_sample', planBadSample]
  ];

  function relevant(plan, ev) {
    if (plan.expectedTypes && plan.expectedTypes.indexOf(ev.type) >= 0) return true;
    const keys = plan.expectedKeys || plan.keys || [];
    return (ev.metrics || []).some(m => keys.indexOf(m.key) >= 0 && m.direction !== 'bad');
  }

  const injections = [];
  let evalMs = 0;
  for (const [type, planner] of planners) {
    const label = INJECTION_LABELS[type];
    let plan;
    try {
      plan = planner();
    } catch (e) {
      plan = { skipReason: 'planner error: ' + e.message };
    }
    if (!plan || plan.skipReason) {
      injections.push({
        type, label, attempted: false, skipped: true,
        reason: plan && plan.skipReason ? plan.skipReason : 'no feasible window'
      });
      continue;
    }
    const S2 = S0.slice();
    plan.apply(S2);
    const t0 = process.hrtime.bigint();
    const res = detectWithOpts(T, S2, cols, header, detectOpts);
    const ms = Number(process.hrtime.bigint() - t0) / 1e6;
    evalMs += ms;
    if (notePerf) notePerf(fileName, 'eval:' + type, ms);

    const overlapping = (res.events || []).filter(ev =>
      ev.end >= plan.start - TOLERANCE_MS && ev.start <= plan.end + TOLERANCE_MS);
    const matches = overlapping.filter(ev => relevant(plan, ev));
    const overlapMs = ev => Math.max(0, Math.min(ev.end, plan.end) - Math.max(ev.start, plan.start));
    const ev = matches.slice().sort((a, b) => overlapMs(b) - overlapMs(a) || a.start - b.start)[0] || null;
    injections.push({
      type, label, attempted: true, skipped: false,
      start: plan.start, end: plan.end, keys: plan.keys,
      detected: matches.length > 0,
      latencyMs: ev ? +Math.max(0, ev.start - plan.start).toFixed(1) : null,
      matchedType: ev ? ev.type : null,
      matchedKeys: ev ? (ev.metrics || []).map(m => m.key) : [],
      overlappingEvents: overlapping.length,
      ms: +ms.toFixed(1)
    });
  }

  const hours = span > 0 ? span / 3600000 : 0;
  const baseCount = (baseRes.events || []).length;
  const baseBad = (baseRes.events || []).filter(e => e.type === 'bad_sample').length;
  const baseAnomaly = baseCount - baseBad;
  return {
    file: fileName,
    source: (header && header.source) || '',
    durationS: +(span / 1000).toFixed(1),
    dtMs: dt,
    baseline: {
      events: baseCount,
      badSampleEvents: baseBad,
      anomalyEvents: baseAnomaly,
      hours: +hours.toFixed(4),
      eventsPerHour: hours > 0 ? +(baseCount / hours).toFixed(2) : 0,
      anomalyEventsPerHour: hours > 0 ? +(baseAnomaly / hours).toFixed(2) : 0
    },
    injections,
    evalMs: +evalMs.toFixed(1)
  };
}

function latencyStats(latencies) {
  if (!latencies.length) return { avgLatencyMs: null, medianLatencyMs: null, maxLatencyMs: null };
  const sorted = latencies.slice().sort((a, b) => a - b);
  const avg = latencies.reduce((a, b) => a + b, 0) / latencies.length;
  const m = sorted.length >> 1;
  const med = (sorted.length & 1) ? sorted[m] : (sorted[m - 1] + sorted[m]) / 2;
  return {
    avgLatencyMs: +avg.toFixed(1),
    medianLatencyMs: +med.toFixed(1),
    maxLatencyMs: +sorted[sorted.length - 1].toFixed(1)
  };
}

function summarizeEval(evalFiles) {
  const byType = {};
  for (const type of INJECTION_ORDER) {
    byType[type] = {
      type, label: INJECTION_LABELS[type],
      attempted: 0, detected: 0, skipped: 0, skipReasons: {},
      latencies: []
    };
  }
  let baseEvents = 0, baseBad = 0, baseHours = 0, evalMs = 0;
  for (const f of evalFiles) {
    baseEvents += f.baseline.events;
    baseBad += f.baseline.badSampleEvents || 0;
    baseHours += f.baseline.hours;
    evalMs += f.evalMs || 0;
    for (const inj of f.injections) {
      const t = byType[inj.type];
      if (!t) continue;
      if (!inj.attempted) {
        t.skipped++;
        const r = inj.reason || 'skipped';
        t.skipReasons[r] = (t.skipReasons[r] || 0) + 1;
        continue;
      }
      t.attempted++;
      if (inj.detected) {
        t.detected++;
        if (typeof inj.latencyMs === 'number' && isFinite(inj.latencyMs)) t.latencies.push(inj.latencyMs);
      }
    }
  }
  const allLatencies = [];
  let attempted = 0, detected = 0;
  for (const type of INJECTION_ORDER) {
    const t = byType[type];
    attempted += t.attempted;
    detected += t.detected;
    allLatencies.push.apply(allLatencies, t.latencies);
    t.recall = t.attempted ? +(t.detected / t.attempted).toFixed(4) : null;
    Object.assign(t, latencyStats(t.latencies));
    delete t.latencies;
  }
  const overall = Object.assign(
    { attempted, detected, recall: attempted ? +(detected / attempted).toFixed(4) : null },
    latencyStats(allLatencies)
  );
  const baseAnomaly = baseEvents - baseBad;
  return {
    files: evalFiles.length,
    baseline: {
      events: baseEvents,
      badSampleEvents: baseBad,
      anomalyEvents: baseAnomaly,
      hours: +baseHours.toFixed(4),
      eventsPerHour: baseHours > 0 ? +(baseEvents / baseHours).toFixed(2) : 0,
      anomalyEventsPerHour: baseHours > 0 ? +(baseAnomaly / baseHours).toFixed(2) : 0
    },
    byType,
    overall,
    evalMs: +evalMs.toFixed(1),
    perFile: evalFiles
  };
}

function printEvalSummary(ev) {
  const b = ev.baseline;
  console.log('eval: synthetic anomaly injection (in-memory copies; baseline unmodified = ' +
    b.events + ' events (' + b.anomalyEvents + ' anomaly + ' + b.badSampleEvents + ' data-quality bad_sample) / ' +
    b.hours.toFixed(2) + ' h = ' + b.eventsPerHour.toFixed(1) + ' events/h, anomaly-only ' +
    b.anomalyEventsPerHour.toFixed(1) + ' events/h, may include real anomalies)');
  for (const type of INJECTION_ORDER) {
    const t = ev.byType[type];
    const recall = t.attempted ? (100 * t.detected / t.attempted).toFixed(1) + '%' : 'n/a';
    const lat = t.avgLatencyMs === null ? 'n/a' : t.avgLatencyMs.toFixed(0) + ' ms';
    console.log('  ' + type.padEnd(15) +
      ' try=' + String(t.attempted).padStart(2) +
      ' hit=' + String(t.detected).padStart(2) +
      ' recall=' + recall.padStart(6) +
      ' skip=' + String(t.skipped).padStart(2) +
      ' latency avg=' + lat);
  }
  const o = ev.overall;
  const recall = o.attempted ? (100 * o.detected / o.attempted).toFixed(1) + '%' : 'n/a';
  const lat = o.avgLatencyMs === null ? 'n/a' : o.avgLatencyMs.toFixed(0) + ' ms (max ' + o.maxLatencyMs.toFixed(0) + ' ms)';
  console.log('  ' + 'overall'.padEnd(15) +
    ' try=' + String(o.attempted).padStart(2) +
    ' hit=' + String(o.detected).padStart(2) +
    ' recall=' + recall.padStart(6) +
    ' latency avg=' + lat);
  console.log('  eval detect time: ' + ev.evalMs.toFixed(1) + ' ms');
}

// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------

let dataDir = null, json = false, runSynthetic = true, runEval = true, maxMs = null;
let sensitivity = 'balanced', eventsDetail = false;
const argv = process.argv.slice(2);
for (let i = 0; i < argv.length; i++) {
  const a = argv[i];
  if (a === '--data') {
    if (i + 1 >= argv.length || argv[i + 1].startsWith('--')) {
      console.error('missing value for --data');
      process.exit(2);
    }
    dataDir = argv[++i];
  } else if (a === '--json') {
    json = true;
  } else if (a === '--events') {
    eventsDetail = true;
  } else if (a === '--sensitivity') {
    const v = i + 1 < argv.length ? argv[++i] : '';
    if (v !== 'balanced' && v !== 'strict' && v !== 'sensitive') {
      console.error('invalid value for --sensitivity (expected balanced|strict|sensitive)');
      process.exit(2);
    }
    sensitivity = v;
  } else if (a === '--no-synthetic') {
    runSynthetic = false;
  } else if (a === '--eval') {
    runEval = true;
  } else if (a === '--no-eval') {
    runEval = false;
  } else if (a === '--max-ms') {
    const v = i + 1 < argv.length ? Number(argv[++i]) : NaN;
    if (!isFinite(v) || v <= 0) {
      console.error('invalid value for --max-ms');
      process.exit(2);
    }
    maxMs = v;
  } else {
    console.error('unknown argument: ' + a);
    process.exit(2);
  }
}
const detectOpts = { sensitivity };

const perfViolations = [];
function notePerf(file, kind, ms) {
  if (maxMs !== null && ms > maxMs) {
    perfViolations.push({ file, kind, ms: +ms.toFixed(1), limitMs: maxMs });
  }
}

let failed = 0;
const syntheticResults = [];
if (runSynthetic) {
  for (const t of tests) {
    const t0 = process.hrtime.bigint();
    let ok = true, error = null;
    try {
      t.fn();
    } catch (e) {
      ok = false;
      failed++;
      error = e && e.message ? e.message : String(e);
    }
    const ms = +(Number(process.hrtime.bigint() - t0) / 1e6).toFixed(1);
    syntheticResults.push({ name: t.name, ok, error, ms });
    if (!json) {
      if (ok) console.log('ok   ' + t.name);
      else console.error('FAIL ' + t.name + ': ' + error);
    }
  }
}

const results = [];
const evalFiles = [];
if (dataDir) {
  let files;
  try {
    files = fs.readdirSync(dataDir).filter(f => /\.(pols|npf)$/i.test(f)).sort();
  } catch (e) {
    console.error('could not read --data directory ' + dataDir + ': ' + e.message);
    process.exit(2);
  }
  for (const f of files) {
    const p = path.join(dataDir, f);
    const rec = loadRecording(p);
    const t0 = process.hrtime.bigint();
    const res = detectWithOpts(rec.T, rec.S, rec.header.columns, rec.header, detectOpts);
    const ms = Number(process.hrtime.bigint() - t0) / 1e6;
    notePerf(f, 'baseline', ms);
    const item = {
      file: f, source: rec.header.source || '', samples: rec.n,
      events: res.events.length, counts: res.counts, types: summarize(res.events), ms: +ms.toFixed(1)
    };
    if (eventsDetail) {
      const detail = buildEventDetailList(res.events, rec.T);
      item.eventList = detail.eventList;
      item.episodeList = detail.episodeList;
    }
    results.push(item);
    if (!json) {
      console.log(f.padEnd(28) + ' n=' + String(rec.n).padStart(6) + '  events=' + String(res.events.length).padStart(3) +
        '  ' + ms.toFixed(1) + ' ms  ' + JSON.stringify(item.types));
    }
    if (runEval) {
      evalFiles.push(evaluateRecording(rec, res, f, notePerf, detectOpts));
    }
  }
  if (!json) console.log('total: ' + files.length + ' runs, ' + results.reduce((a, r) => a + r.events, 0) + ' events');
}

let evalSummary = null;
if (dataDir && runEval) {
  evalSummary = summarizeEval(evalFiles);
  if (!json) printEvalSummary(evalSummary);
}

if (!json && perfViolations.length) {
  console.error('perf: ' + perfViolations.length + ' detect call(s) exceeded --max-ms ' + maxMs +
    ' (worst ' + Math.max.apply(null, perfViolations.map(v => v.ms)).toFixed(1) + ' ms)');
}

if (json) {
  const payload = {
    syntheticFailed: failed,
    synthetic: {
      ran: runSynthetic,
      total: runSynthetic ? tests.length : 0,
      passed: runSynthetic ? tests.length - failed : 0,
      failed,
      tests: syntheticResults
    },
    results
  };
  if (evalSummary) payload.eval = evalSummary;
  if (maxMs !== null) payload.perf = { limitMs: maxMs, violations: perfViolations };
  console.log(JSON.stringify(payload, null, 2));
}
process.exit(failed || perfViolations.length ? 1 : 0);
