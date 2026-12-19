# Pols

Tiny native telemetry recorder for AMD Radeon (via **ADLX**) + local hub with interactive HTML reports — all in **one** self-contained binary.

> **Pols** is Dutch for both *pulse* and *wrist* — *polshoogte nemen* means to check in / take the pulse. (Renamed from the working title NovaPerf; recordings use the new `.pols` format, while legacy `.npf` files remain readable.)

| Binary | Size | What it does |
|---|---|---|
| `bin\pols.exe` | ~2.2 MB, static, zero runtime dependencies | `record` (ADLX + Win32 polling), `serve` (dashboard + reports), `import-amd`, `list` — HTML/CSS/JS embedded at compile time |

Built with **Zig 0.14.1** (C-level speed and tiny size, manual Win32/ADLX COM bindings, no external packages). The binary is not checked in — build it locally with `build.ps1` (see [Build](#build)).

## Quick start

```powershell
# from the repo root (build first — see Build)
# terminal 1 — start the local hub (http://127.0.0.1:8787)
bin\pols.exe serve

# terminal 2 — start recording (ideally before / while <Game> is running)
bin\pols.exe record --label <Game> --watch <Game>.exe --upload http://127.0.0.1:8787/api/runs
```

- Stop recording with **F9**, `Ctrl+C`, or let `--watch <Game>.exe` stop it automatically when the game exits.
- `--seconds 60` records for a fixed duration.
- `--interval 50` sets the sample interval in ms (default 50 ms = 20 Hz; ADLX itself refreshes metrics every 250 ms, timestamps are QPC-stamped).
- `--upload <url>` (or env `POLS_UPLOAD`) POSTs `metrics.pols` to the hub after the run; the hub also serves the report at `/run/<id>`.
- `--out <dir>` default: `%USERPROFILE%\Documents\pols\runs\<run-id>\`.
- For backwards compatibility `bin\pols.exe --label ...` (old poller flags without the `record` subcommand) still works.

Files per run in the output folder:

- `metrics.pols` — compact binary (magic `POLS`, version 1, header JSON + `[u32 t_ms, f32 * columns]` records; legacy `NPF1` `.npf` files are still accepted by the hub)
- `metrics.csv` — same samples, human-readable
- `report.html` — self-contained interactive report (works offline, no CDN)

### CLI

```text
pols record [options]                        record an ADLX run (see: pols record --help)
pols serve [-addr host:port] [-data dir]     serve dashboard + reports (default 127.0.0.1:8787, data = <exe dir>\data)
pols import-amd [dir] [-data dir]            import Adrenalin CSV/FrameTime logs (default dir %LOCALAPPDATA%\AMD\CN)
pols list [-data dir]                        list runs as JSON
```

Flags accept both `-flag` and `--flag` forms (e.g. `-addr 127.0.0.1:8787`, `-data <dir>`).

### What gets recorded

GPU (ADLX): FPS / frame time (when AMD reports FPS for the game), utilization, temperature, hotspot, power, core clock, VRAM clock, fan RPM, voltage, VRAM used / %.  
CPU / system (Win32): CPU utilization (`GetSystemTimes`), CPU frequency (`CallNtPowerInformation`), RAM used / %.

### Report controls

- **Global timeline tool** under the metrics strip: drag the selection window to pan all graphs, drag its edges to zoom, click the track to jump, use `−` / `+` / `Reset all`, or focus it and use arrow keys / `+` / `-` / `Home`. It controls every graph that is following the global range.
- **Per-graph adjustment:** click a graph's **Adjust** button to select it (accent left bar). Only then does wheel = zoom (anchored at cursor) and drag = pan apply — to that graph only. `Esc` releases the graph, double-click resets its range, or use **Use global** / a custom-range badge to return it to the shared timeline.
- **Anomaly detection** (built into every report, client-side, deterministic, tuned on real runs): adaptive run-relative activity gates (instead of fixed GPU/power cutoffs) plus a two-pass masked baseline flag isolated active-stretch drops in GPU usage / power / clocks / voltage, correlated multi-metric performance dips, sustained FPS drops, VRAM drops, fan/thermal excursions, cooling-delta spikes (`gpu_hotspot - gpu_temp`), slow memory growth/leaks, CPU throttle/thermal spikes (Adrenalin imports), sparse frame-time / micro- and heavy-stutter bursts, and implausible samples (e.g. FPS > 1000, fan > 4000 RPM). Large timestamp gaps split recordings into sessions. Idle/menu/loading transitions, normal zero-RPM fan stops at low temperature, and run edges are gated out. Events carry `confidence` and `cause` metadata, a deterministic 0–100 `impact` score (severity, confidence, duration, magnitude/threshold ratio, affected metric count) and are grouped into deterministic episodes/bursts (events within 2 s merge, never across session gaps); episodes are expandable top-level table rows containing child events, with cause labels, confidence percentages and baseline → observed / threshold explanations in detail rows and tooltips. The report also offers Strict / Balanced / Sensitive sensitivity presets (thresholds ×1.3 with a 35% confidence floor / standard / ×0.75), interactive type/severity/cause/confidence filters, Time/Impact sorting, and client-side Export JSON/CSV of the visible/filtered events and episodes. Events appear as colored bands + markers on charts, a count badge beside each graph title, tick marks on the timeline, and a summary table (counts by severity/type, click an episode/event or timeline tick to zoom the timeline to it); hovering an affected chart sample adds the anomaly callout with cause, confidence and threshold details to the tooltip. Run `node tools\anomaly-check.mjs` for synthetic regression tests and optional recording inspection + in-memory anomaly-injection evaluation (`--data <dir>`, `--no-eval`, `--json`, `--max-ms <ms>`). See [`docs/ANOMALY_ROADMAP.md`](docs/ANOMALY_ROADMAP.md) for the v1/v2 roadmap.
- Wheel over an unselected graph scrolls the page normally.
- Hover gives synchronized tooltip + crosshair; legend chips toggle series; **Download JSON** exports the embedded payload.
- Main metrics are a single condensed flat strip: hero columns for Avg FPS (+1% low), GPU temp peak (+avg/hotspot), GPU util and CPU util, plus a fifth `.summary-more` column on the right holding the smaller secondary metrics (0.1% low, frame time, GPU power, fan peak, peak VRAM, system RAM, duration). Avg / 1% low come from frame times when Adrenalin `*.FrameTime` was imported, otherwise from sampled FPS.

### Importing existing Adrenalin logs

Hub dashboard → **Import latest Adrenalin log** button, or CLI:

```powershell
bin\pols.exe import-amd [optional-folder] [-data <hub-data-dir>]
```

Default folder is `%LOCALAPPDATA%\AMD\CN`; it pairs the newest `Hardware.<ts>.CSV` + `FPS.Latency.<ts>.CSV` + nearest `*.FrameTime`. The FrameTime file is treated as microseconds (used for true avg / 1% low / 0.1% low FPS cards); Hardware is 1 Hz and FPS.Latency is merged by nearest timestamp.

### Hub API

- `GET /` dashboard (brand/logo link back to home; runs rendered as a sortable table with tag filters; drop/import actions stay quiet until hover/focus)
- `GET /api/runs` list runs with summaries
- `POST /api/runs` upload raw `.pols` (or legacy `.npf`) (`Content-Type: application/octet-stream`)
- `GET /run/<id>` interactive report (also `/run/<id>/report.html`)
- `GET /api/runs/<id>/pols` download log (legacy alias: `/api/runs/<id>/npf`)
- `DELETE /api/runs/<id>` delete run
- `POST /api/import-amd` import latest Adrenalin logs on the server machine
- Hub data lives in `bin\data\runs\*.pols` by default (`-data` flag to change); legacy `*.npf` runs are listed alongside them.

## Build

Requirements: **Zig 0.14.1** (no Go, no Visual Studio required). The build script uses `zig` from `PATH`, or set `ZIG` to the full path of `zig.exe` (e.g. `$env:ZIG = 'C:\path\to\zig.exe'`).

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\build.ps1
```

`build.ps1` copies `web\report.html` and `web\index.html` into `src\` (so `@embedFile` can pick them up) and builds `bin\pols.exe` with `-O ReleaseSmall -fstrip`. If `bin\pols.exe` is still running, stop it first, then rebuild (otherwise the script writes the fresh build to `bin\pols.new.exe` and warns).

Source layout:

| Path | Role |
|---|---|
| `src/main.zig` | CLI dispatch (`record` / `serve` / `import-amd` / `list`) |
| `src/adlx.zig` | Dynamic ADLX binding (manual COM vtables) |
| `src/win.zig` | Win32, WinHTTP upload, timing, CPU/RAM, process watch, hotkey helpers |
| `src/format.zig` | `POLS`/`NPF1` recording parse/encode, header JSON, report HTML, summaries |
| `src/record.zig` | `record` command |
| `src/hub.zig` | HTTP server, routes, dashboard/reports, upload/download/delete |
| `src/amd.zig` | Adrenalin CSV / FrameTime importer |
| `web/report.html` | Source of truth for the report viewer (single file, placeholder `__POLS_DATA__`, inline CSS/JS, no CDN/deps) |
| `web/index.html` | Source of truth for the hub dashboard |
| `tools/anomaly-check.mjs` | Node regression, recording-inspection and synthetic-injection harness for the report anomaly detector |
| `docs/ANOMALY_ROADMAP.md` | v1 (deterministic framework) / v2 (tiny learned residual model) roadmap and data strategy |
| `build.ps1` | Copies web assets, runs `zig build-exe` to `bin\pols.exe` |

## License

Pols is **source-available** under the [MIT + NO CLAUDE License (MITNC-1.0)](LICENSE) — MIT-style permissive terms for everyone except Anthropic, PBC and its affiliates. This is not an OSI-approved open-source license; see [`LICENSE`](LICENSE) for the full terms.

The ADLX SDK definitions the ADLX binding is derived from remain under their own MIT license (`ADLX-LICENSE.txt`).

## Notes

- Loads `amdadlx64.dll` from System32 (`LoadLibraryEx`) and calls `ADLXInitialize2` directly; no installer, no admin, no registry changes, no files touched until a run stops (metrics are buffered in memory per run).
- Measured on RX 6800 XT / Adreno driver 32.0.21045.35002: 50 ms polling ≈ 3% of one core, ~20 MB working set (mostly ADLX DLLs), 20 samples/s; `--interval 250` matches ADLX's refresh and cuts CPU further.
- Rebuild reports after changing `web\report.html`: `build.ps1` re-embeds the template into the binary.
- New recordings use the `.pols` extension and `POLS` magic (version 1, same layout as before). Legacy `NPF1` / `.npf` recordings from the NovaPerf era stay readable, listed, downloadable and deletable; run headers from the current poller use `"source":"pols"`.
- The ADLX interface definitions were derived from the MIT-licensed GPUOpen ADLX SDK headers (see `ADLX-LICENSE.txt`).
