# Auto-tracked games and automatic recording

Status: **MVP implemented** for issue #11 (`docs/AUTO_TRACKED_GAMES.md` is the design contract).
Phase 2 (tray icon, Windows-login startup, more launchers) is intentionally out of scope for this
pass.

## Goal

Let a user keep a list of auto-tracked games in the local Pols Hub. When an enabled game starts,
Pols starts a recording automatically; when the game exits, recording stops and the run is uploaded
to the hub. The frontend remains part of the single self-contained Zig binary and its embedded web
UI (no Electron/Tauri, no extra runtime dependencies).

## Scope

### MVP (this pass)

- Local web UI at `/games` plus a navigation link from the dashboard.
- Manual add by executable name/path; best-effort discovery of installed Steam and Epic games.
- Persistent game list stored in `<data>/games.json`.
- Background supervisor inside `pols serve` that polls processes, starts/stops a hidden `pols record`
  child, and exposes live recording status.
- Graceful recorder stop via a Windows named event (`record --stop-event`).
- Loopback-only control endpoints and JSON Content-Type checks for mutating control requests.
- End-to-end automation tests in `tools/games-check.mjs`.

### Out of scope (later)

- Tray icon, notifications, Windows-login autostart, installer.
- GOG / Xbox / EA / Ubisoft discovery (manual add still covers them).
- Game icons/artwork, live telemetry streaming in the browser, multiple simultaneous recordings.
- Manual "record now" override button (only auto start + Stop; can be added later if needed).

## Architecture

```
pols serve
  ├─ embedded web UI: / (runs), /games, /run/<id>, /compare
  ├─ HTTP API: existing run routes + /api/games*, /api/recording*
  └─ Supervisor thread (new src/supervisor.zig)
       ├─ owns <data>/games.json game list (mutex-protected)
       ├─ polls running processes (~500 ms, case-insensitive exe basename)
       ├─ spawns hidden child: pols record --label ... --watch <exe> --upload <hub-url> --stop-event <name>
       └─ tracks child handles/status; signals named event to stop gracefully
```

Why a child process: the recorder already owns ADLX initialization, sampling, run writing and
WinHTTP upload; keeping it separate preserves crash isolation, keeps the hub responsive, and reuses
the existing `.pols` upload path. The supervisor starts the child only **after** it observes a game
launch, so the recorder does not capture pre-game time. `--watch <exe>` remains the recorder-side
stop guard on game exit; the hub Stop action uses the named event so the child can finalize and upload
the run instead of being terminated.

Important nuance in the existing recorder: `pols record --watch <exe>` samples immediately while
waiting for the process. The supervisor therefore waits for the launch edge itself before spawning
the child; it does not run `--watch` while the game is not running.

Single active recording rule: if two enabled games are running, the first launch starts recording;
launches of other games while a recording is active are ignored (no overlapping recordings).

## Data model and persistence

File: `<data>/games.json` (same `-data` root as `runs/`; default `<exe dir>/data`).

```json
{
  "version": 1,
  "games": [
    {
      "id": "steam-12345",
      "label": "Starfield",
      "exe": "Starfield.exe",
      "source": "steam",
      "enabled": true
    }
  ]
}
```

- `exe` is always a basename (no directory) ending in `.exe`, matched case-insensitively against
  running process names.
- `source` is `manual`, `steam` or `epic`.
- `id` is a stable, URL-safe identifier. Scanned entries use source/app ids when available and a
  deterministic slug/hash fallback; manual entries use a deterministic slug of the exe name, with a
  suffix if needed.
- Duplicate `exe` values (case-insensitive) are not allowed; adding/scanning an already tracked exe
  is a no-op that returns the existing entry.
- No full install paths are persisted (only the exe basename, display label, source, enabled flag),
  keeping the config portable and privacy-light.
- Saves are atomic: write `games.json.tmp`, then rename over `games.json`.
- A missing config loads as an empty list. A malformed config is tolerated at startup (warning,
  empty list) so the hub still starts; the next save replaces it.

## Game discovery

### Manual add

`POST /api/games` with `{"label": "...", "exe": "Game.exe"}`. `exe` may be a full path; it is
normalized to its basename and must end in `.exe`. `label` is optional and defaults to the exe stem.
Labels are trimmed, stripped of control characters, and length-limited. Invalid input returns 400.

### Steam (best effort)

- Root: `POLS_STEAM_DIR` env override if set; otherwise standard Steam locations (e.g.
  `%ProgramFiles(x86)%\Steam`, `%ProgramFiles%\Steam`, `%LOCALAPPDATA%\Steam`, if present).
- Parse `steamapps\libraryfolders.vdf` for `"path"` library entries (include the root library too).
- Read `steamapps\appmanifest_*.acf` for `appid`, `name`, `installdir`.
- Look in `<library>\steamapps\common\<installdir>` for a likely game executable (bounded
  recursive search, depth <= 3): prefer an exe whose stem matches the game name, otherwise the
  largest plausible exe; skip obvious uninstallers/redistributables/crash helpers/launchers.
- Source `steam`; label from manifest `name`; id `steam-<appid>` when present.

### Epic (best effort)

- Manifest dir: `POLS_EPIC_MANIFESTS_DIR` env override if set; otherwise
  `%PROGRAMDATA%\Epic\EpicGamesLauncher\Data\Manifests` (`*.item` JSON files).
- Read `DisplayName`, `LaunchExecutable`, `InstallLocation` (and catalog/app id if present).
- Exe basename from `LaunchExecutable` when valid; otherwise apply the same heuristic search under
  `InstallLocation`.
- Source `epic`; id `epic-<catalog/app id>` or deterministic slug fallback.

Discovery is best effort: unreadable roots/manifests are skipped, scan never fails because one
launcher is missing, and the user can always add/fix a game manually. `POLS_STEAM_DIR` and
`POLS_EPIC_MANIFESTS_DIR` double as test seams.

## Supervisor behavior

- Runs as a detached background thread started by `pols serve` after the listener is bound.
- Poll interval: ~500 ms. Matches each enabled game's `exe` via the existing Toolhelp snapshot
  logic (`win.processRunning`, case-insensitive).
- **Startup baseline:** games already running when the supervisor starts are marked as running but
  are not auto-started. Only a not-running -> running transition triggers recording. This avoids
  recordings starting mid-session or duplicating one after a hub restart.
- Launch edge: when enabled game is not running previously, is running now, no recording is active,
  and the game is not suppressed -> create named stop event + spawn the recorder.
- Game exit: `record --watch <exe>` stops the child; the supervisor may also signal the stop event
  when it sees the active game process gone. The run is finalized and uploaded by the child to
  `http://127.0.0.1:<port>/api/runs`.
- Stop suppression: after a manual Stop (`POST /api/recording/stop`), F9, or a non-zero/early child
  exit while the game is still running, that game is suppressed and will not restart until its
  process disappears. This prevents restart loops while the game is still open.
- Child spawn: same `pols.exe` path, hidden (`CREATE_NO_WINDOW`), no process output inheritance;
  args: `record --label <label> --watch <exe> --upload <upload-url> --stop-event <event-name>`.
  The child keeps its normal local run output (default `Documents\pols\runs\<id>\`) and also
  uploads to the hub.
- Stop event name: `Local\PolsStop-<hub-pid>-<counter>`, manual-reset Win32 event created before
  spawn. `pols record --stop-event <name>` opens the existing event and checks it non-blockingly in
  its sample loop; when signaled it breaks cleanly, finalizes/writes/uploads the run, closes the
  event and exits. If the event cannot be opened when the flag is given, the recorder exits with a
  clear error.
- Child lifecycle: supervisor keeps process handle and stop-event handle; reaps with non-blocking
  wait in its poll loop, records exit code, closes handles and updates status
  (`lastExitCode`, `lastFinishedAt`, `lastError` on spawn failure or non-zero exit).
- Disabling or deleting a game prevents future auto-starts but does not terminate an already active
  recording (Stop remains available).
- Hub lifetime note: if `pols serve` is killed while recording, the detached recorder continues
  until the game exits/F9; graceful hub-shutdown coordination is deferred to the tray/agent phase.

## HTTP API

All new `/api/games*` and `/api/recording*` routes are **loopback-only**: requests from non-loopback
peers return `403 {"error":"local requests only"}`. Mutating new routes require
`Content-Type: application/json` (415 otherwise); this also blocks simple cross-site form/fetch
requests. No CORS headers are added.

| Method | Path | Body | Response |
|---|---|---|---|
| `GET` | `/games` | - | Embedded games UI HTML (`Cache-Control: no-store`) |
| `GET` | `/api/games` | - | `{"games":[Game,...]}` |
| `POST` | `/api/games` | `{"label":"...","exe":"Game.exe"}` | `{"game":Game,"added":true\|false}` (duplicates return existing, `added:false`) |
| `PATCH` | `/api/games/<id>` | `{"enabled":false}` | `{"game":Game}`; 404 unknown |
| `DELETE` | `/api/games/<id>` | - | `{"deleted":"<id>"}`; 404 unknown |
| `POST` | `/api/games/scan` | `{}` | `{"scanned":N,"added":M,"updated":U,"games":[Game,...]}` |
| `GET` | `/api/recording` | - | status JSON below |
| `POST` | `/api/recording/stop` | `{}` | status JSON below (idle is a 200 no-op) |

Game object: `{"id":"...","label":"...","exe":"...","source":"manual|steam|epic","enabled":true}`.

Recording status JSON:

```json
{
  "active": true,
  "state": "recording",
  "gameId": "g-game",
  "label": "Game",
  "exe": "Game.exe",
  "pid": 1234,
  "startedAt": "2026-12-20T21:00:00+01:00",
  "lastError": null,
  "lastExitCode": null,
  "lastFinishedAt": null
}
```

`state` is `idle`, `recording` or `stopping`. When idle, `active` is false and
`gameId`/`label`/`exe`/`pid`/`startedAt` are null. Error responses use the existing
`{"error":"..."}` shape; validation failures 400, unknown game 404, wrong method 405.

Existing hub routes (`/`, `/run/<id>`, `/compare`, `/api/runs*`, `/api/import-amd`,
`/anomaly-core.js`) are unchanged.

## Frontend (`/games`)

Single embedded HTML file `web/games.html`, same visual language as the dashboard, no external
assets or frameworks:

- Header with brand + `Runs` (`/`) and `Games` (`/games`) navigation.
- Active recording status panel: idle/recording/stopping, label, exe, start time/elapsed, Stop
  button (disabled when idle), last finished/error info when present. Polls `/api/recording` every
  ~1.5 s and refreshes after Stop.
- Games toolbar: count, `Scan installed games`, `Refresh`.
- Manual add form: label input + exe input (placeholder `Game.exe`), `Add game`.
- Games list/table: enabled checkbox/toggle, label, exe, source badge (`Steam` / `Epic` / `Manual`),
  delete action; active recording game is visually highlighted; empty state explains adding or
  scanning. Toggle calls PATCH, delete calls DELETE, scan calls POST scan. Errors toast inline in the
  page style.
- Dashboard header gains a `Games` link to `/games`.

## Source layout / module contracts

- `src/games.zig` (new): game model, JSON load/save, exe/label normalization, add/remove/toggle,
  Steam/Epic discovery. Uses `win.getEnvUtf8` for env overrides. Exposes:
  `Game`, `GameList` (with `init`/`deinit` and `.games`), `ScanResult`,
  `load(alloc, data_dir)`, `save(alloc, data_dir, games)`,
  `normalizeExe(alloc, raw)`, `addGame(alloc, list, label, exe_raw, source)` (returns bool added),
  `removeGame(list, id)`, `findGame(list, id)`, `setEnabled(list, id, enabled)`,
  `scanInstalled(alloc, list)`.
- `src/supervisor.zig` (new): owns the mutex-protected game list + active child lifecycle +
  polling thread; all mutable state uses a thread-safe allocator (not the hub's request/serve
  arena); per-request JSON output uses the caller-provided allocator. Exposes:
  `Supervisor`, `create(alloc, data_dir, runs_dir, upload_url)`, `start(self)`, `stop(self)`,
  `listGamesJson(alloc)`, `addGameJson(alloc, label, exe_raw)`,
  `patchGameJson(alloc, id, body)`, `deleteGameJson(alloc, id)`, `scanGamesJson(alloc)`,
  `statusJson(alloc)`, `stopRecordingJson(alloc)`, with error set including
  `NotFound`/`InvalidInput`/`Io`/`OutOfMemory`.
- `src/record.zig` + `src/win.zig`: add `--stop-event <name>` and Win32 event/process-spawn helpers
  (`CreateEventW`, `OpenEventW`, `SetEvent`, `WaitForSingleObject`, `CreateProcessW`,
  `GetExitCodeProcess`, `GetCurrentProcessId`, hidden console flag, self exe path; ASCII/Unicode
  command-line quoting for labels/paths).
- `src/hub.zig`: embed `games.html`; add `Supervisor` pointer to `Hub`; create/start supervisor in
  `serve`; build upload URL from listen port; route new GET/POST/PATCH/DELETE endpoints; enforce
  loopback-only + JSON Content-Type guards on control routes.
- `web/games.html` (new), `web/index.html` (Games nav link), `build.ps1` (copy/embed games.html),
  `.gitignore` (`src/games.html`), `README.md` (games page/API/config/env overrides/tests).

## Testing

`node tools/games-check.mjs` — self-contained end-to-end tests using a temp hub data dir, free
loopback port, fake launcher directories via env overrides, and a renamed copy of the Windows
`ping.exe` as a fake game process:

1. Manual add CRUD + validation + duplicate handling + `games.json` persistence across reload.
2. Steam/Epic scan from fake manifests: sources/labels/exe detection, dedupe on repeat scan, no
   duplicate with manual entries.
3. Auto start: start hub, launch fake game, status becomes `recording`, run is uploaded and appears
   in `/api/runs`; Stop endpoint stops gracefully and state returns to idle.
4. Auto stop: launching fake game then killing it stops the child and finalizes/uploads the run.
5. Disabled game does not auto-start; no recording for untracked processes.
6. Security/API guards: non-JSON mutating request rejected; loopback enforcement where testable.

Existing `tools/anomaly-check.mjs` and `tools/import-check.mjs` must continue to pass. Manual
browser smoke test: dashboard -> Games -> add/toggle/scan/delete -> active recording banner updates
-> Stop -> completed run visible in Runs.

## Implementation sequence

1. `games.zig` config + discovery.
2. `win.zig`/`record.zig` stop event + `supervisor.zig` process watcher/lifecycle.
3. Hub routes + `/games` UI + dashboard link + end-to-end tests/docs.
