# Game-centric Library route (`/library`)

Status: **experimental UI route** implemented behind `GET /library`; the existing runs dashboard at `/`
remains the default home. The design is Option B from the FigCraft prototype (persistent game rail +
continuous detail workspace, Settings screen, active nav, responsive layouts).

## Goals and visual rules

- Single embedded HTML file `web/library.html`; same single Zig binary, no external assets, fonts,
  CSS frameworks or runtime dependencies. Shared anomaly detector comes from `/anomaly-core.js` and
  the page loads data only from the existing local hub APIs.
- **No cards, no dividers:** no bordered panel/card boxes and no UI separator rules in the main
  workspace or rail. Sections are grouped with whitespace, alignment, typographic hierarchy and
  subtle tonal background differences. Only chart grid/data lines use strokes.
- **Game tiles:** deterministic monogram tile with a clipped 45-degree diagonal stripe pattern
  (no circles/blobs). Tile/logo corners are 6 px.
- **Small radii:** controls, buttons, inputs, search field, toggles, status badges, pills and selected
  row highlights use 3-4 px corners. No full-capsule/pill shapes. Nothing fully square.
- **Copy:** no em dashes (`—`), en dash separators (`–`), middle dots (`·`) or bullet separators
  (`•`) in visible UI strings. Use commas, colons, line breaks or spacing instead. Normal hyphens
  such as `Auto-record`, `frame-time`, `1% low` are fine.
- **Palette:** background `#080a0f`, rail surface slightly distinct (`#0b0e15`), raised surface
  `#10141d`, lines `#232a38`, text `#e8edf7`, muted `#8290a8`, dim `#63718a`, accent `#ff5c4d`,
  accent2 `#5ec8ff`, green `#6ee7b7`, amber `#fbbf24`, warning text `#ffb0a6`. Font: Segoe UI
  (Consolas for executable names).
- **Responsive:**
  - Desktop (`>= 1180px`): 300 px rail + main pane with two-column detail (main column + right
    column, roughly 676 px + 392 px at 1440 px).
  - Mid width (`821px..1179px`, e.g. 1024 px): collapsed ~72 px rail (monogram buttons + short text
    nav labels, selected indicator, Settings at bottom); content adapts to two compact columns
    (roughly 540 px + 340 px at 1024 px) without clipping or horizontal scroll.
  - Compact (`<= 820px`, e.g. 720 px): top app bar with brand, nav tabs (Library / Sessions /
    Tracking), Settings entry and a game switcher; single-column flow, 2x2 KPI grid, two-line
    session rows; page scrolls naturally; no horizontal scroll.

## Routing and navigation

- `GET /library` and `GET /library/` serve embedded `web/library.html` with
  `Cache-Control: no-store`; other methods return 405.
- Dashboard `/` and `/games` headers gain a `Library` link to `/library` (keep existing links and
  behavior unchanged).
- Library rail navigation:
  - **Library** -> `/library` (active on the workspace view)
  - **Sessions** -> `/` (existing runs dashboard)
  - **Tracking** -> `/games` (existing auto-tracked games management page)
  - **Settings** -> library Settings view via hash `#settings` (active on Settings; no game row
    selected there)
- Exactly one nav destination is active. Active nav and selected game rows use a subtle tonal
  highlight + coral text/left accent, not a bordered card.
- Browser back/forward works for `#settings` via `hashchange`; no other routing required.
- Settings view: the rail stays visible on desktop/mid layouts; Settings shows the startup,
  notification/tray and Hub/data controls described below.

## Recording metadata (`gameId`, `gameExe`)

New recordings can carry optional game association metadata in the `.pols` header so grouping is
deterministic even when labels are edited:

- `pols record` flags: `--game-id <id>` and `--game-exe <exe>` (both optional; existing flags and
  behavior unchanged). Usage/help updated.
- Header JSON optional string fields: `"gameId"` and `"gameExe"` (omitted when empty). `format.Header`,
  `encodeHeaderJson` and `parseNpf` carry them; existing recordings without them remain valid and
  produce no new fields.
- `GET /api/runs` / `/api/runs/<id>` JSON gains optional `"gameId"` and `"gameExe"` fields when
  present on the recording (`RunInfo` + `writeRunInfoJson` + `makeRunInfo`). Other run fields
  unchanged.
- Supervisor passes `--game-id <tracked game id> --game-exe <exe basename>` for tracked recordings
  (auto-start and manual tracked start); ad-hoc manual recordings pass `--game-exe <exe>` only.
  Standalone `pols record` runs can pass either flag manually.
- Frontend grouping of runs:
  1. `run.gameId` equals a tracked game's `id` -> that game.
  2. `run.gameExe` basename matches a tracked game's `exe` (case-insensitive) -> that game.
  3. Normalized `run.label` matches a tracked game's label or exe stem -> that game.
  4. Otherwise group by a cleaned/normalized run label as an **untracked** game group. Strip common
     import suffixes such as `Adrenalin log` / `Adrenalin log ...` with separators so e.g.
     `Starfield — Adrenalin log` groups under `Starfield`. Untracked groups are listed after
     tracked games under an "Untracked" label; they have no auto-record toggle or Record now, and
     their Add game action links to `/games`.

## Settings backend

New module `src/settings.zig` owns persisted hub settings at `<data>/settings.json` (version 1,
atomic tmp+rename saves, missing/malformed file loads defaults with a warning). Fields:

```json
{
  "version": 1,
  "notifyStarted": true,
  "notifyFinished": true,
  "notifyErrors": true,
  "showTrayIcon": true,
  "startMinimized": true
}
```

- `GET /api/settings` -> settings fields plus read-only `"dataDir"` (the hub data directory), e.g.
  `{"version":1,"notifyStarted":true,"notifyFinished":true,"notifyErrors":true,"showTrayIcon":true,"startMinimized":true,"dataDir":"..."}\n`.
- `PUT /api/settings` (loopback-only, JSON `Content-Type` required) accepts a JSON object with one
  or more of the five boolean fields (`notifyStarted`, `notifyFinished`, `notifyErrors`,
  `showTrayIcon`, `startMinimized`). Unknown keys, non-boolean values, non-object JSON or an empty
  object -> 400. Saves and returns the full status JSON.
- `POST /api/settings/open-data` (loopback-only, JSON `Content-Type` required; empty or `{}` body)
  opens the data directory in Explorer and returns `{"opened":true}\n`. Test seam: when env
  `POLS_NO_OPEN` is set to a non-empty value, skip the Explorer spawn and still return success.
- All `/api/settings*` routes are loopback-only (`403 {"error":"local requests only"}` otherwise).
- `startMinimized` controls the autostart command: when true `"<quoted exe>" serve --hidden`, when
  false `"<quoted exe>" serve`. `/api/autostart` GET/PUT uses this setting; changing
  `startMinimized` through `PUT /api/settings` rewrites the `HKCU\...\Run\Pols Hub` value when
  autostart is currently enabled. Test seam `POLS_AUTOSTART_REG_KEY` unchanged.
- Tray (`src/tray.zig`) receives the settings object:
  - `showTrayIcon=false` removes/hides the tray icon at runtime; true re-adds it. Tray still does not
    start at all when `--no-tray` / `POLS_NO_TRAY=1` is set.
  - `notifyStarted`, `notifyFinished`, `notifyErrors` filter the corresponding balloon notifications
    (started, saved, failed/error). Tooltip/status tracking continues regardless.
- `--hidden` / `--no-tray` / `POLS_NO_TRAY` behavior stays otherwise unchanged.

## Library page behavior

Data sources: `/api/games`, `/api/runs`, `/api/recording`, `/api/autostart`, `/api/settings`,
`/api/runs/<id>/pols`, `/anomaly-core.js`. Mutations: `PATCH /api/games/<id>`, `POST
/api/recording/start`, `POST /api/recording/stop`, `POST /api/games/scan`, `PUT /api/autostart`,
`PUT /api/settings`, `POST /api/settings/open-data`.

### Shell / rail

- Brand: coral square `P` logo (6 px radius) + "Pols Hub" + small "game workspace" subtitle.
- Nav group: Library, Sessions, Tracking; Settings utility entry anchored at the bottom (desktop/mid)
  or in the compact top bar/list; active state as above.
- Search input filters the game list by title/exe (no results state).
- `Games, N tracked` count label; tracked game rows (34 px monogram tile, title, subline such as
  session count + total time or recording state, state badge): selected row has tonal highlight +
  coral left stripe; live recording game shows a coral `Live` badge (`Recording: MM:SS` subline);
  rows with analyzed sessions show anomaly state (Clean green, N episode(s) amber/coral), unplayed
  tracked games show `No runs` muted. Untracked groups appear below under `Untracked, N`.
- Footer actions: `+ Add game` (links/navigates to `/games`), `Scan installed games` (POST
  `/api/games/scan`, refresh games/runs, toast), and Settings entry.
- On compact layout: brand + Settings in top row, nav tabs (Library active), game switcher control
  (select or menu) to pick tracked/untracked games, then main content.

### Workspace header and live state

- Selected game header: tile (64-72 px), title, source badge (Steam/Epic/GOG/EA/Ubisoft/Manual from
  tracked game, or `Untracked`/`Imported` for run-derived groups), executable (Consolas when known),
  meta line `N sessions, total time, last played ...`.
- Controls for tracked games: green tonal `Auto-record on/off` toggle (PATCH game `enabled`),
  `Record now` (POST `/api/recording/start` `{"gameId": id}`; disabled while a recording is active
  or starting), `Open latest report` primary coral button (latest session `/run/<id>`). Untracked
  groups show an Add game link instead.
- Recording status polled from `/api/recording` (~1.5 s; elapsed timer updates more often):
  - Active recording (any game): live row under the header with coral dot, `Recording: <label>,
    MM:SS elapsed`, started time/exe, hint `Stops automatically when the game exits`, and tonal
    coral `Stop recording` button (POST `/api/recording/stop`). Rail rows show `Live` for the active
    game.
  - Idle and tracked game enabled: subtle green armed row `Armed: waiting for <game> to launch` and
    `Auto-record starts the session when the game launches.`
  - Idle and disabled: muted row noting auto-record is off and Record now can start manually.
  - When recording transitions active -> idle, refresh runs/games and re-analyze so the new session
    appears without manual reload.
- Actions show toasts on success/error; write requests send `Content-Type: application/json`.

### Sessions / analysis

- Build per-game session lists from `/api/runs` sorted newest first. Analyze runs client-side with
  `/anomaly-core.js` at balanced sensitivity, reusing the dashboard's `parsePolsBuffer` +
  `summarizeAnomalies` approach (fetch `/api/runs/<id>/pols`, events -> score -> episodes, counts,
  types, rate, peak impact). Cache by run id + sampleCount + durationMs; use limited concurrency
  (~2) and re-run when runs change. Show pending/error states gracefully; never let one bad file
  break the page.
- **Last session** section: last finished session timestamp range + duration; open typographic
  metric columns:
  - Average FPS = `summary.fpsAvg`; 1% low = `summary.fps1Low`.
  - Frame p99 = computed client-side p99 of `frame_ms` samples (or `n/a` when column unavailable).
  - Anomaly episodes = episode count + high-impact note when present.
  - Delta hints vs game average/previous when finite (green/red/coral). Missing values `n/a`.
  - FPS-over-session SVG chart: gridlines + axis labels, FPS polyline (downsampled to a bounded
    number of points), anomaly bands/markers mapped by time, legend FPS + Anomaly episode, footer
    stats and `Open full report ->` link to `/run/<id>`.
- **Across sessions** section: latest up to 5 sessions oldest->newest; headline Avg FPS and 1% low
  with delta vs previous session; dual-line SVG trend chart with dots and legend; footnote mean;
  if fewer than 2 sessions show placeholder (`Needs 2+ sessions`, `Trend lines appear from session
  2`).
- **Anomaly breakdown** section: aggregate anomaly counts by type across the game's analyzed
  sessions (episode/event counts derived from the shared detector; top 4 types) with friendly
  labels, count bars scaled to max, count number, and last-session summary line + `View all ->`
  (latest report or sessions list when no report). When no anomalies exist show zero rows/clean
  message consistent with empty state.
- **Session history** section: borderless aligned rows/no row divider lines; compare checkbox
  (select exactly two enables Compare -> `/compare?a=<id>&b=<id>`), started date/time, duration,
  avg FPS, 1% low, anomaly badge (`Clean` green, `N episode(s)` amber/coral, checking/error
  states), Open report link `/run/<id>`; footer `Showing X of Y sessions` and View all sessions link
  to `/`. Cap visible rows to ~5 with an expand/show-all option or link.
- **Empty state** (tracked game with no sessions, e.g. Call of Duty): header + controls remain;
  `No sessions yet` heading, explanatory copy, 3-step how-it-works (Launch the game -> Auto-record
  starts -> Session appears here) using typographic columns (no boxes/dividers), Record now CTA,
  note that exe is already tracked; Last session / Session history / Across sessions / Anomaly
  breakdown show intentional placeholders (`n/a`, `No sessions recorded yet`, etc.).
- Page handles no tracked games / no runs at all: still renders shell, rail and an appropriate empty
  workspace with link to `/games` to add/scan games.

### Settings view (`#settings`)

Two-column typographic rows (section label + note on the left, rows/controls on the right; no
cards/dividers), header `Settings`, description and `Changes save automatically` note:

- **Startup**: `Start with Windows` toggle backed by `GET/PUT /api/autostart` (description: starts
  hidden in the tray when signing in); `Start minimized to tray` toggle backed by
  `PUT /api/settings {"startMinimized":...}` (description: open without a window; recording/alerts
  keep running).
- **Notifications**: `Recording started`, `Recording finished`, `Recording errors`, `Show tray icon`
  toggles backed by `PUT /api/settings` (`notifyStarted`, `notifyFinished`, `notifyErrors`,
  `showTrayIcon`).
- **Hub and data**: local hub address (`window.location.origin + "/"`) with Copy and Open text
  actions (client-side); Data folder path from `GET /api/settings` `dataDir` with Copy and
  `Open folder` (POST `/api/settings/open-data`) actions; Recorded sessions count from `/api/runs`;
  footer line `Everything stays on this PC. Pols Hub does not upload recordings.`
- Toggles save immediately via the API; disabled while request in flight; on failure revert and
  toast the error. Accessible labels/checkboxes with `role="switch"` or native checkbox styled,
  keyboard focus visible.

## Source layout and build

- New `web/library.html` source of truth; `build.ps1` copies it to `src/library.html` for
  `@embedFile`; `.gitignore` ignores `src/library.html`.
- Brand assets live in `assets/`: `pulse-app-icon.png` / `pols-wordmark.png` are the source images,
  with derived `pulse-app-icon.ico`, `pulse-app-icon-256.png` and `pols-wordmark-640.png`.
  `build.ps1` copies the derived assets into `src/` and compiles `assets/pols.rc` with `zig rc` so
  the executable and tray icon use the app icon. The hub serves `/favicon.ico`, `/icon.png` and
  `/wordmark.png` from the embedded assets; hub pages use the wordmark, favicon and compact icon
  (collapsed rail) consistently.
- `src/hub.zig`: embed `library.html`; `GET /library` + `/library/`; `/api/settings*` routes and
  loopback guards; create/start settings pointer and pass to tray; open-data endpoint.
- `src/settings.zig` (new); `src/tray.zig`/`src/autostart.zig`/`src/win.zig` updates; metadata in
  `src/format.zig`/`src/record.zig`/`src/supervisor.zig`.
- `web/index.html` and `web/games.html`: add Library nav link only (keep existing behavior/tests).

## Testing

- `tools/library-check.mjs` (new, no npm deps): hub temp data dir + free loopback port, env
  `POLS_NO_TRAY=1` and HKCU test keys; verifies `/library` route/guards + nav links, metadata
  roundtrip (`gameId`/`gameExe` survive upload/list/read; old files without them work), settings
  GET/PUT/persistence/validation/guards, startMinimized <-> autostart command rewrite using test
  registry key, open-data guards (without opening Explorer), and a headless Edge smoke test of
  `/library` when Edge is available (renders real seeded runs/games, rail selection, settings
  view, no console errors). Skip browser smoke gracefully if Edge is unavailable.
- Existing `tools/games-check.mjs` updated for new run metadata fields (tracked starts have
  `gameId`/`gameExe`; ad-hoc has `gameExe` only) and Library nav link; existing tests remain
  passing. `tools/import-check.mjs` and `tools/anomaly-check.mjs` continue passing.
- Zig tests: format header roundtrip for `gameId`/`gameExe`, settings persistence/defaults/malformed,
  tray event filter settings, autostart hidden flag command; existing suites green.
- README documents `/library`, grouping/metadata, settings API/toggles, open-data endpoint, build
  copy, source layout, tests; no personal paths or telemetry.
