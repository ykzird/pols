# Pols

Tiny native telemetry recorder for AMD Radeon (via **ADLX**) + local hub with interactive HTML reports — all in **one** self-contained binary. Live recording currently requires an AMD Radeon GPU; the hub, reports, importers, Library, Settings and game tracking work on any Windows GPU (see [Hardware support](#hardware-support)).

> **Pols** is Dutch for both *pulse* and *wrist* — *polshoogte nemen* means to check in / take the pulse. (Renamed from the working title NovaPerf; recordings use the new `.pols` format, while legacy `.npf` files remain readable.)

| Binary | Size | What it does |
|---|---|---|
| `bin\pols.exe` | ~1.8 MB, static, zero runtime dependencies | `record` (ADLX + Win32 polling), `serve` (dashboard + Library + reports + comparison + auto-tracked games + settings + tray), `import-amd`, `import`, `sanitize`, `list` — HTML/CSS/JS and brand assets embedded at compile time |

Built with **Zig 0.14.1** (C-level speed and tiny size, manual Win32/ADLX COM bindings, no external packages). The binary is not checked in — build it locally with `build.ps1` (see [Build](#build)).

## Hardware support

- **Live recording requires AMD Radeon + ADLX** (`amdadlx64.dll`). On NVIDIA/Intel systems `pols record` exits with code 3 (`amdadlx64.dll not found` / `ADLX init failed` / `no AMD GPU found via ADLX`). Auto-tracked game launches are still detected, but the recording child fails immediately, sets the recorder error/exit code in status, and uploads no run.
- **Everything else works on any Windows GPU**: `pols serve` (dashboard, `/library`, `/games`, `/compare`, Settings, tray, game-launch detection), the report viewer and client-side anomaly detection, and `pols import` for PresentMon, CapFrameX, Afterburner/RivaTuner and HWiNFO logs.
- On hybrid AMD iGPU + NVIDIA dGPU systems, ADLX may initialize on the Radeon iGPU and record that GPU rather than the NVIDIA one.
- Cross-vendor live recording (NVIDIA / Intel / generic Windows telemetry backend) is tracked in [#17](https://github.com/ykzird/pols/issues/17).

## Quick start

```powershell
# from the repo root (build first — see Build)
# terminal 1 — start the local hub (http://127.0.0.1:8787)
bin\pols.exe serve

# terminal 2 — start recording (ideally before / while <Game> is running)
bin\pols.exe record --label <Game> --watch <Game>.exe --upload http://127.0.0.1:8787/api/runs
```

- `pols serve` also exposes an auto-tracked **Games** page at `http://127.0.0.1:8787/games` (linked from the dashboard header). Add games manually, scan supported launchers, or use **Record now**; enabled games start recording automatically when launched and the run is uploaded to the hub. See [`docs/AUTO_TRACKED_GAMES.md`](docs/AUTO_TRACKED_GAMES.md).
- The experimental **Library** workspace at `http://127.0.0.1:8787/library` groups sessions by game, shows client-side performance charts and anomaly summaries, and includes hub settings. `/` remains the default dashboard.
- Stop recording with **F9**, `Ctrl+C`, or let `--watch <Game>.exe` stop it automatically when the game exits.
- `--seconds 60` records for a fixed duration.
- `--interval 50` sets the sample interval in ms (default 50 ms = 20 Hz; ADLX itself refreshes metrics every 250 ms, timestamps are QPC-stamped).
- `--upload <url>` (or env `POLS_UPLOAD`) POSTs `metrics.pols` to the hub after the run; the hub also serves the report at `/run/<id>`.
- Optional `--game-id <id>` and `--game-exe <exe>` flags attach a game association to a recording for deterministic Library grouping.
- `--out <dir>` default: `%USERPROFILE%\Documents\pols\runs\<run-id>\`.
- For backwards compatibility `bin\pols.exe --label ...` (old poller flags without the `record` subcommand) still works.

Files per run in the output folder:

- `metrics.pols` — compact binary (magic `POLS`, version 1, header JSON + `[u32 t_ms, f32 * columns]` records; legacy `NPF1` `.npf` files are still accepted by the hub)
- `metrics.csv` — same samples, human-readable
- `report.html` — self-contained interactive report (works offline, no CDN)

### CLI

```text
pols record [options]                        record an ADLX run (see: pols record --help)
pols serve [-addr host:port] [-data dir] [--hidden] [--no-tray]
                                              serve dashboard + reports (default 127.0.0.1:8787, data = <exe dir>\data)
pols import-amd [dir] [-data dir]            import Adrenalin CSV/FrameTime logs (default dir %LOCALAPPDATA%\AMD\CN)
pols import <file> [-format auto|afterburner|hwinfo|presentmon|capframex] [-label text] [-data dir]
                                             import an existing Afterburner/RivaTuner, HWiNFO, PresentMon or CapFrameX log
pols sanitize <file> [-out path] [-label text] [-force]
                                             write a redacted .pols copy for sharing
pols list [-data dir]                        list runs as JSON
```

Flags accept both `-flag` and `--flag` forms (e.g. `-addr 127.0.0.1:8787`, `-data <dir>`).

### What gets recorded

GPU (ADLX): FPS / frame time (when AMD reports FPS for the game), utilization, temperature, hotspot, power, core clock, VRAM clock, fan RPM, voltage, VRAM used / %.  
CPU / system (Win32): CPU utilization (`GetSystemTimes`), CPU frequency (`CallNtPowerInformation`), RAM used / %.

### Report controls

- **Global timeline tool** under the metrics strip: drag the selection window to pan all graphs, drag its edges to zoom, click the track to jump, use `−` / `+` / `Reset all`, or focus it and use arrow keys / `+` / `-` / `Home`. It controls every graph that is following the global range.
- **Per-graph adjustment:** click a graph's **Adjust** button to select it (accent left bar). Only then does wheel = zoom (anchored at cursor) and drag = pan apply — to that graph only. `Esc` releases the graph, double-click resets its range, or use **Use global** / a custom-range badge to return it to the shared timeline.
- **Threshold overlays:** the optional **Thresholds** toggle in the timeline controls draws dotted baseline / dashed threshold guides for anomaly metrics on affected charts (off by default so charts stay clean until requested).
- **Local anomaly feedback & export:** expand an anomaly event's detail row to mark it **Correct**, **False positive**, or **Wrong type** (click the active status again or use **Clear** to reset). Feedback is stored locally in the browser per run (`localStorage`, with in-memory fallback if unavailable), keyed by a stable event signature so it survives filtering/sorting/sensitivity changes. Rows show a small status badge and the toolbar shows a feedback count; **Export feedback** downloads a `pols-feedback` JSON file with run info, status counts, and full event metadata/metrics (including stored items not present in the current sensitivity preset). Existing anomaly JSON/CSV exports additively include a `feedback` field/column.
- **Anomaly detection** (built into every report, client-side, deterministic, tuned on real runs): adaptive run-relative activity gates (instead of fixed GPU/power cutoffs) plus a two-pass masked baseline flag isolated active-stretch drops in GPU usage / power / clocks / voltage, correlated multi-metric performance dips, sustained FPS drops, VRAM drops, fan/thermal excursions, cooling-delta spikes (`gpu_hotspot - gpu_temp`), slow memory growth/leaks, CPU throttle/thermal spikes (Adrenalin imports), sparse frame-time / micro- and heavy-stutter bursts, and implausible samples (e.g. FPS > 1000, fan > 4000 RPM). Large timestamp gaps split recordings into sessions. Idle/menu/loading transitions, normal zero-RPM fan stops at low temperature, and run edges are gated out. Events carry `confidence` and `cause` metadata, a deterministic 0–100 `impact` score (severity, confidence, duration, magnitude/threshold ratio, affected metric count) and are grouped into deterministic episodes/bursts (events within 2 s merge, never across session gaps); episodes are expandable top-level table rows containing child events, with cause labels, confidence percentages and baseline → observed / threshold explanations in detail rows and tooltips. The report also offers Strict / Balanced / Sensitive sensitivity presets (thresholds ×1.3 with a 35% confidence floor / standard / ×0.75), interactive type/severity/cause/confidence filters, Time/Impact sorting, and client-side Export JSON/CSV of the visible/filtered events and episodes. Events appear as colored bands + markers on charts, a count badge beside each graph title, tick marks on the timeline, and a summary table (counts by severity/type, click an episode/event or timeline tick to zoom the timeline to it); hovering an affected chart sample adds the anomaly callout with cause, confidence and threshold details to the tooltip. Detector hardening includes short moving-average smoothing for noisy/bimodal FPS signals, GPU active-regime gating (rejecting low-power/frame-capped usage jitter), conservative regime-shift transition suppression, tail-persistence checks so VRAM load-in staircases/plateaus are not reported as slow leaks, `perf_dip` requiring at least two primary GPU metrics (voltage is support only), mild suppression of lone marginal GPU power/usage/clock noise, and a minimum-duration guard against single-frame thermal sensor outliers. Pols 20 Hz recordings also get `frame_ms`-based stutter detection (brief frame-time hitches) when the Adrenalin sparse stutter columns are absent; sparse Adrenalin telemetry takes precedence. Run `node tools\anomaly-check.mjs` for synthetic regression tests (32 built-in cases) and optional recording inspection + in-memory anomaly-injection evaluation (`--data <dir>`, `--no-eval`, `--json`, `--events`, `--sensitivity balanced|strict|sensitive`, `--max-ms <ms>`). See [`docs/ANOMALY_ROADMAP.md`](docs/ANOMALY_ROADMAP.md) for the v1/v2 roadmap and current v1 validation status.
- Wheel over an unselected graph scrolls the page normally.
- Hover gives synchronized tooltip + crosshair; legend chips toggle series; **Download JSON** exports the embedded payload.
- Main metrics are a single condensed flat strip: hero columns for Avg FPS (+1% low), GPU temp peak (+avg/hotspot), GPU util and CPU util, plus a fifth `.summary-more` column on the right holding the smaller secondary metrics (0.1% low, frame time, GPU power, fan peak, peak VRAM, system RAM, duration). Avg / 1% low come from frame times when Adrenalin `*.FrameTime` was imported, otherwise from sampled FPS.

### Anomaly detection harness

`tools\anomaly-check.mjs` runs the report's deterministic detector (extracted from `web\report.html` using the same markers as the hub) without a browser or dependencies:

```powershell
# built-in synthetic regression tests (default; no recordings needed)
node tools\anomaly-check.mjs

# inspect recordings + injection eval, machine-readable, with per-event/episode detail
node tools\anomaly-check.mjs --data <runs-dir> --json --events --sensitivity balanced

# other options
node tools\anomaly-check.mjs --data <runs-dir> --sensitivity strict --no-eval --max-ms 150
node tools\anomaly-check.mjs --data <runs-dir> --no-synthetic --eval
```

- `--data <dir>` runs the detector over `.pols`/`.npf` recordings in `<dir>` (in-memory only; files are never modified) and, unless `--no-eval`, evaluates synthetic anomaly injections.
- `--json` emits machine-readable JSON (`synthetic`, `results`, optional `eval`/`perf`). The `eval.baseline` block reports total `events`/`eventsPerHour` plus `badSampleEvents`, `anomalyEvents` and `anomalyEventsPerHour` so data-quality `bad_sample` flags are separated from gameplay anomaly counts; per-file entries include the same split. The baseline is not a clean false-alarm estimate when recordings contain real anomalies or sensor glitches.
- `--events` adds to each per-file JSON result an `eventList` (each scored event with `id`, `type`, `title`, `severity`, `start`, `end`, `dur`, `confidence`, `cause`, `impact`, `impactParts`, `summary`, `metrics`) and an `episodeList` (deterministic episodes with child event ids and events). Non-finite metric values are emitted as `null`; the existing numeric `events`, `counts` and `types` fields are unchanged.
- `--sensitivity balanced|strict|sensitive` (default `balanced`) selects the detector preset for per-file detection and injection evaluation; invalid values exit with status 2.
- `--no-synthetic`, `--no-eval`, `--eval` and `--max-ms <ms>` keep their existing behavior.

Dashboard integration (served by `pols serve`):

- `GET /anomaly-core.js` serves the shared detector core extracted at runtime from `web/report.html` between the `function anFmtVal` and `const rgba =` markers (single source of truth, no duplicated detector code), wrapped as an IIFE exposing `window.PolsAnomaly = { detectAnomalies, anScoreEvents, anBuildEpisodes, anCauseLabel }`. Response: `application/javascript; charset=utf-8`, `Cache-Control: no-store`.
- The dashboard loads `/anomaly-core.js` and analyzes runs client-side at balanced sensitivity from the raw `/api/runs/<id>/pols` bytes, caching summaries in memory per run identity (`id`, sample count, duration) and updating rows progressively with an `Analyzing X/Y runs…` / `N runs analyzed` status.
- The runs table adds sortable **Anomalies** (`event count · episode count`, a high-severity pill when present, tooltip with severity totals, top types and peak impact) and **Anomaly rate** (`events/h` plus a compact comparison against the historical peer baseline: same source-group peers when at least 2 analyzed peers exist, otherwise all other analyzed runs; labels such as `1.4× typical`, `below typical`, `≈ typical`, `above typical`, or `no baseline`, with peer count, grouping and median rate in the tooltip).
- Anomaly filter chips **All**, **Flagged** (events > 0), **High severity** (high > 0) and **Clean** (events == 0) show counts, combine with the existing source-tag filters, and treat pending/error runs as matching only **All** until resolved. Failed analyses show a `Failed` cell placeholder with the error in its tooltip.

### Importing existing Adrenalin logs

Hub dashboard → **Import latest Adrenalin log** button, or CLI:

```powershell
bin\pols.exe import-amd [optional-folder] [-data <hub-data-dir>]
```

Default folder is `%LOCALAPPDATA%\AMD\CN`; it pairs the newest `Hardware.<ts>.CSV` + `FPS.Latency.<ts>.CSV` + nearest `*.FrameTime`. The FrameTime file is treated as microseconds (used for true avg / 1% low / 0.1% low FPS cards); Hardware is 1 Hz and FPS.Latency is merged by nearest timestamp.

### Importing existing logs (Afterburner, HWiNFO, PresentMon, CapFrameX)

```powershell
bin\pols.exe import <file> [-format auto|afterburner|hwinfo|presentmon|capframex] [-label "text"] [-data <hub-data-dir>]
```

`-format auto` (default) detects the format from the filename and CSV header (bracketed units/filename hint for HWiNFO, presence of PresentMon columns/process columns, CapFrameX metadata/filename, generic frame-time headers as CapFrameX, otherwise hardware sensor logs as Afterburner). Hardware sensor columns take precedence over an accompanying `Framerate`/`Frametime` column, so Afterburner/RivaTuner logs that include FPS/frame-time alongside GPU sensors still import as hardware logs. Unsupported files and CapFrameX JSON captures exit nonzero with a clear error. The imported run is saved into `<data>\runs\<id>.pols`, appears in `pols list`, and renders in the hub report. The command prints the run info JSON and `run saved in <path>` like `import-amd`.

**CSV handling (all importers):** UTF-8 BOM, CRLF/LF, quoted fields (including embedded commas/newlines), comma/semicolon/tab delimiter auto-detection, locale decimal commas (where unambiguous), and `N/A` / empty / `-` / `--` / `NaN` / `Inf` values mapped to missing (`NaN f32`). Malformed rows are skipped safely. Dates accept ISO `YYYY-MM-DD`, compact `YYYYMMDD`, and locale orders with `-`, `/` or `.`; when the order is ambiguous the parser prefers day-first for `.`/`-` and month-first for `/` (unambiguous day/month values anywhere in the file override the default). Naive timestamps are treated as local time and emitted as RFC3339 via `win.formatRfc3339Local`. Hardware timestamps use separate `Date`+`Time` or a combined timestamp column; HWiNFO fractional seconds are preserved to millisecond precision.

**Hardware logs (Afterburner/RivaTuner, HWiNFO):**
- Sensor columns are matched case-insensitively and unit-tolerantly (text plus trailing `[unit]` or `(unit)`): GPU usage/utilization, GPU temp (edge), GPU hotspot/hot spot/junction, GPU power, GPU core clock, GPU memory clock, GPU fan speed/RPM, GPU voltage, GPU memory usage (VRAM MB or %), CPU total usage, CPU package power, CPU temp (`CPU (Tctl/Tdie)`, `CPU Package`, core/die temps), CPU core/effective clock, physical memory used/load (RAM MB or %), and FPS/framerate/frame time if present. The **first matching column with data** (left-to-right) wins; columns with no finite data are skipped.
- Obvious unit conversions are applied: CPU clock MHz→GHz (matching the Adrenalin importer convention) or GHz kept as GHz; GPU clocks GHz/kHz→MHz; voltage V→mV; memory GB/KB/TB/bytes→MB (binary, 1 GB = 1024 MB); power kW/mW→W; temperature °F→°C. Unitless columns use the tool conventions (temperatures °C, power W, clocks MHz for GPU / MHz-or-magnitude for CPU, voltage mV-or-magnitude, memory MB, fan RPM).
- Column keys/labels/units/decimals/charts/colors follow `src/amd.zig`/`src/record.zig` (`fps`, `gpu_usage`, `gpu_temp`, `gpu_hotspot`, `gpu_power`, `gpu_sclk`, `gpu_mclk`, `gpu_fan`, `gpu_voltage`, `gpu_vram`, `ram_pct`/`ram_used`, `cpu_usage`, `cpu_temp`, `cpu_power`, `cpu_freq`, plus `gpu_vram_pct` if only percent VRAM is logged). Unsupported sensor types are ignored.
- Header metadata: deterministic id `afterburner-YYYYMMDD-HHMMSS` / `hwinfo-YYYYMMDD-HHMMSS` from the first valid row (the hub appends `-2`, `-3`, … on collisions), source `msi-afterburner` / `hwinfo`, label override or `<Tool> log · <file stem>`, notes describing sample/skip counts, `durationMs` from first to last sample, sampler interval/rate from the median positive timestamp delta, and empty `stats` (the report derives sampled FPS/1% low from the `fps` column).

**Frame-time logs (PresentMon 1.x/2.x, CapFrameX CSV):**
- Time column: `TimeInSeconds` (seconds), `TimeInMs`/`TimeMs` (ms), or `CPUStartTime`/`Time`/`Timestamp` (auto-detected by comparing timestamp deltas against frame times; if no time column exists, time is synthesized from cumulative frame times).
- Frame time column preference: `msBetweenPresents`, then `FrameTime`/`FrameTimeMs`, then `msBetweenDisplayChange` (first candidate with positive data wins). Non-finite, zero and negative frame times are skipped.
- Multiple processes (`Application`/`ProcessName`/`Process`): the **dominant process by count of valid frames** is imported (ties broken lexicographically by process name) so the result is deterministic; other processes are ignored and mentioned in notes.
- Aggregation uses deterministic **100 ms bins** (10 Hz) anchored at the first selected frame (`TimeInSeconds` may start at any offset; relative timestamps start at 0). Each non-empty bin emits the columns `fps` (frames ÷ bin duration, i.e. frames × 10 for 100 ms bins), `frame_ms` (average frame time in ms), and `frametime` (**maximum** frame time in the bin so stutter stays detectable; labelled `Peak frame time`). Empty bins are omitted so long gaps remain visible as timestamp jumps. `durationMs` is the covered bin span (last bin index + 1 × 100 ms). The report summary prefers `stats` frame-time aggregates:
  `fpsAvgFrames = 1000 / mean(frame ms)`, `fps1Low = 1000 / p99`, `fps01Low = 1000 / p999`, `frameP99Ms`, `frameP999Ms`, `frameCount` (same percentile convention as `src/amd.zig`), all sorted by key.
- Header metadata: deterministic id `presentmon-<sha256-prefix>` / `capframex-<sha256-prefix>` (or timestamp suffix when an absolute Unix-epoch time column is detected), source `presentmon` / `capframex`, label override or `<process> · <Tool> log` (fallback `<Tool> log · <file stem>`), `startedAt` RFC3339 only when an absolute epoch timestamp is detected (relative logs leave it empty), sampler `intervalMs=100`, `rateHz=10`, samples = emitted bins.
- CapFrameX: CSV exports with PresentMon-like or `Time`/`FrameTime` columns are supported (metadata/title lines before the header are skipped). **CapFrameX JSON captures are not supported** and return a clear error — export the capture as CSV from CapFrameX.

Run `node tools\import-check.mjs` for dependency-free synthetic regression tests covering all importers, BOM/quotes/decimal commas/N/A, multiple processes, sanitize redaction/overwrite rules, and unsupported formats (no real recordings needed; temp files are cleaned up).

### Sanitized export for sharing

```powershell
bin\pols.exe sanitize <file .pols|.npf> [-out <path>] [-label "text"] [-force]
```

Reads an existing Pols recording and writes a sanitized `.pols` copy (the input is never modified):

- **Default output:** `<stem>.shared.pols` next to the input. Refuses to overwrite an existing file unless `-force` is passed; refuses `-out` pointing at the input even with `-force`.
- **Id:** deterministic pseudonymous `shared-<16 hex chars>` = first 8 bytes of SHA-256 over the original input bytes (stable for the same file, no personal data).
- **Label:** cleared to `Shared run` (override with `-label`). **Notes:** cleared.
- **StartedAt:** truncated to date-only `YYYY-MM-DD` (time-of-day and timezone offset removed); cleared if it does not begin with an ISO date.
- **Preserved:** columns (keys/labels/units/decimals/chart/colors), sampler, duration, samples/timestamps/values, stats, source, and GPU model/VRAM total metadata (useful for corpus provenance; no timestamps or process names remain in the header).
- **Output:** prints a JSON summary `{ "output", "id", "bytes", "samples", "redactions": ["id","label","notes","startedAt"] }` to stdout and exits nonzero with a clear error on invalid input or overwrite refusal.

**Privacy rules for recordings:**
- Contributions are **opt-in only** — no automatic upload or telemetry.
- **Never commit personal recordings** (raw or sanitized) to the main Pols repository or attach them to ordinary issues.
- Share only sanitized copies via the separate corpus workflow (e.g. a dedicated `pols-corpus` repo/release assets or maintainer-arranged folder; see [`docs/CONTRIBUTING_LOGS.md`](docs/CONTRIBUTING_LOGS.md) for the checklist).
- Review a sanitized file before sharing: it still contains hardware model, source tool, date-only start, and generic sensor columns — game/process names, user labels, notes, and time-of-day are removed by `pols sanitize`.

### Hub API

- `GET /` dashboard (brand/logo link back to home; runs rendered as a sortable table with tag filters, anomaly columns/filter chips and peer-baseline rate comparison; drop/import actions stay quiet until hover/focus; per-row compare checkboxes select up to two runs and enable the **Compare** button)
- `GET /library` game-centric Library workspace (experimental; grouped sessions, client-side charts/anomaly summaries and Settings; `/` remains the default home)
- `GET /favicon.ico`, `GET /icon.png`, `GET /wordmark.png` embedded brand assets (app icon / favicon and wordmark used by the hub pages)
- `GET /compare?a=<id>&b=<id>` side-by-side run comparison page (A/B selectors + swap, summary metric table with Δ, anomaly events/episodes/high/rate and per-type event breakdown via the shared client-side detector, report links)
- `GET /anomaly-core.js` shared anomaly detector core extracted from the report template at runtime (no-store; exposes `window.PolsAnomaly`)
- `GET /api/runs` list runs with summaries
- `POST /api/runs` upload raw `.pols` (or legacy `.npf`) (`Content-Type: application/octet-stream`); optional `gameId` / `gameExe` header metadata is exposed by list and detail responses
- `GET /run/<id>` interactive report (also `/run/<id>/report.html`)
- `GET /api/runs/<id>/pols` download log (legacy alias: `/api/runs/<id>/npf`)
- `DELETE /api/runs/<id>` delete run
- `POST /api/import-amd` import latest Adrenalin logs on the server machine
- `GET /games` embedded auto-tracked games page (`Cache-Control: no-store`)
- `GET /api/games` list tracked games (`{"games":[Game,...]}`)
- `POST /api/games` add a game (`{"label":"...","exe":"Game.exe"}`; label optional, `exe` may be a full path; returns `{"game":Game,"added":true|false}`)
- `PATCH /api/games/<id>` enable/disable a tracked game (`{"enabled":false}`; returns `{"game":Game}`)
- `DELETE /api/games/<id>` remove a tracked game (returns `{"deleted":"<id>"}`)
- `POST /api/games/scan` best-effort Steam/Epic/GOG/EA/Ubisoft discovery (`{}`; returns `{"scanned":N,"added":M,"updated":U,"games":[...]}`; re-scan updates an existing scanned entry if exe selection improved)
- `GET /api/recording` live recording status JSON (`active`, `state` = `idle|recording|stopping`, `gameId`, `label`, `exe`, `pid`, `startedAt`, `lastError`, `lastExitCode`, `lastFinishedAt`)
- `POST /api/recording/start` start a tracked game now (`{"gameId":"..."}`) or an ad-hoc executable (`{"label":"...","exe":"Game.exe"}`); returns status JSON, `404` for unknown game and `409` if a recording is active/stopping
- `POST /api/recording/stop` gracefully stop the active recording (`{}`; idle is a 200 no-op; returns status JSON)
- `GET /api/autostart` get Windows-login autostart status (`{"enabled":bool,"command":"..."}`); `PUT /api/autostart` with `{"enabled":true|false}` sets it and returns the status
- `GET /api/settings` get persisted settings and `dataDir`; `PUT /api/settings` partially updates the five boolean options (`notifyStarted`, `notifyFinished`, `notifyErrors`, `showTrayIcon`, `startMinimized`)
- `POST /api/settings/open-data` open the hub data folder in Explorer (`POLS_NO_OPEN=1` is a test seam)
- `POST /api/shutdown` request graceful hub shutdown (`{}`; returns `{"shuttingDown":true}`)
- Hub data lives in `bin\data\runs\*.pols` by default (`-data` flag to change); legacy `*.npf` runs are listed alongside them.
- Settings are stored at `<data>\settings.json`. `/api/settings*`, games, recording, autostart and shutdown control routes are loopback-only (non-loopback peers get `403 {"error":"local requests only"}`); mutating control routes require `Content-Type: application/json` (`415` otherwise, blocking simple cross-site form/fetch requests). No CORS headers are added.
- The hub uses a compact WinSock-based HTTP/1.1 connection handler with a 10 s per-read/write connection timeout (idle/partial clients are dropped instead of pinning worker threads); supports `Content-Length`, chunked uploads, `Expect: 100-continue`, and `HEAD`.

### Auto-tracked games

`pols serve` runs a background supervisor that watches enabled games' executable basenames (~500 ms polling, case-insensitive), starts a hidden `pols record` child on a launch edge, and stops it cleanly on game exit or via the Games page **Stop** button. **Record now** can start a tracked or ad-hoc game immediately. Only one recording runs at a time; games already running when the hub starts are not auto-started, and a game is not restarted after a manual stop until it exits (see [`docs/AUTO_TRACKED_GAMES.md`](docs/AUTO_TRACKED_GAMES.md) for the full contract).

- Tracked games persist in `<data>\games.json` (same `-data` root as `runs\`; version 1, atomic saves, only exe basename/label/source/enabled are stored). Missing or malformed config loads as an empty list.
- Game discovery includes Steam, Epic, GOG, EA and Ubisoft Connect. `POLS_STEAM_DIR` and `POLS_EPIC_MANIFESTS_DIR` override Steam/Epic roots; `POLS_GOG_REG_KEY`, `POLS_EA_REG_KEY` and `POLS_UBISOFT_REG_KEY` replace their registry roots with HKCU subkeys for tests. `POLS_AUTOSTART_REG_KEY` similarly redirects autostart's Run key for tests. These seams should not normally be set by users. Xbox/Game Pass installs under protected `WindowsApps` are not scanned; add those games manually.
- Tray icon is enabled by default; double-click opens the dashboard and the context menu offers **Open Pols Hub**, **Stop recording** and **Quit**. Settings can hide the icon or filter recording-start, completion and error notifications. `serve --no-tray` or `POLS_NO_TRAY=1` disables the tray; `serve --hidden` hides the console (the tray remains enabled unless disabled separately).
- **Start with Windows** stores a quoted `pols.exe serve --hidden` command in the current user's Windows Run key by default. The `startMinimized` setting rewrites the command to `serve` when disabled. `POST /api/shutdown`, Ctrl+C/Break/Close and tray **Quit** use graceful shutdown: the hub asks the recorder to finalize and upload before exiting (bounded wait; a hard-killed hub cannot coordinate recorder shutdown).
- Run `node tools\games-check.mjs` for dependency-free end-to-end tests (temporary hub, fake launcher roots/registry keys and renamed `ping.exe` executables). Recorder start/stop/shutdown cases invoke the real ADLX recorder and need a compatible AMD machine with the built `bin\pols.exe`; hubs run with `POLS_NO_TRAY=1`. On non-AMD machines those recorder cases are expected to fail until a cross-vendor backend lands (#17); `tools\library-check.mjs` uses synthetic recordings and does not need ADLX.
- Run `node tools\library-check.mjs` for synthetic Library/API end-to-end checks. It seeds temporary recordings and settings, uses isolated registry/launcher paths, and runs an optional headless Edge smoke test when Edge and Node's built-in WebSocket are available.

### Game-centric Library and recording metadata

`/library` is an experimental workspace; the existing runs dashboard at `/` stays the default home. The responsive Library page groups recordings under tracked games, displays recent sessions, FPS charts and anomaly summaries, and includes an in-page Settings view. Runs are grouped first by `gameId`, then by a matching `gameExe` basename, then by normalized label/exe stem. Runs with no tracked match are shown under untracked game groups.

- `pols record --game-id <id> --game-exe <exe>` accepts optional game metadata (either flag can be used alone). New `.pols` headers may contain string fields `gameId` and `gameExe`; `/api/runs` and `/api/runs/<id>` include these fields when present. Existing recordings without them remain valid and omit the fields.
- The supervisor supplies both values for tracked auto-recording and tracked **Record now** sessions. Ad-hoc **Record now** sessions carry `gameExe` only. Standalone recordings can pass either flag directly.

The Library Settings view controls Windows startup, start-minimized behavior, recording notifications, the tray icon, hub address and data-folder actions. Settings persist in `<data>/settings.json` (default values enable all five options):

- `GET /api/settings` returns `version`, `notifyStarted`, `notifyFinished`, `notifyErrors`, `showTrayIcon`, `startMinimized` and the read-only `dataDir`.
- `PUT /api/settings` accepts one or more boolean fields from that list, excluding `version` and `dataDir`. Unknown fields, empty objects and invalid values are rejected.
- `POST /api/settings/open-data` opens the hub data directory in Explorer. The test-only `POLS_NO_OPEN=1` seam skips Explorer and still returns `{"opened":true}`.
- `startMinimized` controls the autostart command: enabled autostart is `"<pols.exe>" serve --hidden` when true and `"<pols.exe>" serve` when false. Changing it rewrites an existing autostart entry.
- `showTrayIcon` adds or removes the tray icon at runtime. `notifyStarted`, `notifyFinished` and `notifyErrors` independently control the matching tray notifications.

## Build

Requirements: **Zig 0.14.1** (no Go, no Visual Studio required). The build script uses `zig` from `PATH`, or set `ZIG` to the full path of `zig.exe` (e.g. `$env:ZIG = 'C:\path\to\zig.exe'`).

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\build.ps1
```

`build.ps1` copies `web\report.html`, `web\index.html`, `web\compare.html`, `web\games.html` and `web\library.html` plus the brand assets (`assets\pulse-app-icon.ico`, `pulse-app-icon-256.png`, `pols-wordmark-640.png`) into `src\` (so `@embedFile` can pick them up), compiles `assets\pols.rc` with `zig rc` for the Windows executable/tray icon, and builds `bin\pols.exe` with `-O ReleaseSmall -fstrip`. If `bin\pols.exe` is still running, stop it first, then rebuild (otherwise the script writes the fresh build to `bin\pols.new.exe` and warns).

Source layout:

| Path | Role |
|---|---|
| `src/main.zig` | CLI dispatch (`record` / `serve` / `import-amd` / `import` / `sanitize` / `list`) |
| `src/adlx.zig` | Dynamic ADLX binding (manual COM vtables) |
| `src/win.zig` | Win32 process/event/registry/shell helpers, WinHTTP upload, timing, CPU/RAM, hotkey helpers |
| `src/format.zig` | `POLS`/`NPF1` recording parse/encode, header JSON, report HTML, summaries |
| `src/record.zig` | `record` command (including `--stop-event` graceful stop) |
| `src/hub.zig` | HTTP server, routes, dashboard/Library/reports, upload/download/delete, games/settings APIs + supervisor wiring |
| `src/games.zig` | Auto-tracked games model, JSON persistence, exe/label normalization, launcher discovery |
| `src/settings.zig` | Hub settings model and `<data>\settings.json` persistence |
| `src/supervisor.zig` | Background game watcher: process polling, recorder child lifecycle, recording status, manual start/graceful shutdown |
| `src/tray.zig` | Hidden-window Windows tray icon, context menu, tooltip and balloon notifications |
| `src/autostart.zig` | Windows-login autostart (`HKCU\...\Run` value) read/write helpers |
| `src/amd.zig` | Adrenalin CSV / FrameTime importer |
| `src/importers.zig` | Afterburner/RivaTuner, HWiNFO, PresentMon and CapFrameX CSV importers + sanitized export |
| `web/report.html` | Source of truth for the report viewer (single file, placeholder `__POLS_DATA__`, inline CSS/JS, no CDN/deps) |
| `web/index.html` | Source of truth for the hub dashboard |
| `web/compare.html` | Source of truth for the hub side-by-side run comparison page |
| `web/games.html` | Source of truth for the hub auto-tracked games page (`/games`) |
| `web/library.html` | Source of truth for the experimental game-centric Library and Settings UI (`/library`) |
| `tools/anomaly-check.mjs` | Node regression, recording-inspection and synthetic-injection harness for the report anomaly detector |
| `tools/import-check.mjs` | Dependency-free synthetic tests for `pols import` formats and `pols sanitize` |
| `tools/games-check.mjs` | End-to-end tests for auto-tracked games (hub API, discovery, manual start, graceful shutdown, tray/autostart, supervisor start/stop) |
| `tools/library-check.mjs` | End-to-end tests for Library routes, recording metadata, settings/autostart and optional headless Edge smoke |
| `assets/` | Brand source images (`pulse-app-icon.png`, `pols-wordmark.png`), derived `.ico` / 256px / 640px assets and `pols.rc` resource script |
| `docs/ANOMALY_ROADMAP.md` | v1 (deterministic framework) / v2 (tiny learned residual model) roadmap and data strategy |
| `docs/AUTO_TRACKED_GAMES.md` | Auto-tracked games / automatic recording design, API, UI and testing contract |
| `docs/LIBRARY_UI.md` | Game-centric Library route and Settings design, API and responsive UI contract |
| `docs/CONTRIBUTING_LOGS.md` | Checklist for contributing sanitized logs via the separate corpus workflow |
| `build.ps1` | Copies web assets, runs `zig build-exe` to `bin\pols.exe` |

## License

Pols is **source-available** under the [MIT + NO CLAUDE License (MITNC-1.0)](LICENSE) — MIT-style permissive terms for everyone except Anthropic, PBC and its affiliates. This is not an OSI-approved open-source license; see [`LICENSE`](LICENSE) for the full terms.

The ADLX SDK definitions the ADLX binding is derived from remain under their own MIT license (`ADLX-LICENSE.txt`).

## Notes

- Loads `amdadlx64.dll` from System32 (`LoadLibraryEx`) and calls `ADLXInitialize2` directly; no installer or admin required. The registry is changed only if you opt in to Windows-login autostart; recording metrics stay buffered in memory until a run stops.
- Measured on RX 6800 XT / Adrenalin driver 32.0.21045.35002: 50 ms polling ≈ 3% of one core, ~20 MB working set (mostly ADLX DLLs), 20 samples/s; `--interval 250` matches ADLX's refresh and cuts CPU further.
- Rebuild reports after changing `web\report.html`: `build.ps1` re-embeds the template into the binary.
- Report HTML generation uses direct Ryu shortest-f32 formatting / pre-reserved buffers (~3× faster than the earlier generic formatter; byte-identical output on existing recordings).
- The poller filters obvious ADLX telemetry glitches at source: implausible FPS readings above 1000 (e.g. the `9999` resume sentinel) and fan readings outside `0..10000 RPM` are stored as missing (`NaN`) instead of polluting the run with bogus spikes.
- New recordings use the `.pols` extension and `POLS` magic (version 1, same layout as before). Legacy `NPF1` / `.npf` recordings from the NovaPerf era stay readable, listed, downloadable and deletable; run headers from the current poller use `"source":"pols"`.
- The ADLX interface definitions were derived from the MIT-licensed GPUOpen ADLX SDK headers (see `ADLX-LICENSE.txt`).
