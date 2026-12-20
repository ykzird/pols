# Contributing logs to the community corpus

Pols never uploads anything automatically. Sharing a recording is **opt-in** and always goes
through a separate corpus workflow — raw logs and personal recordings must never be committed
to the main Pols repository or attached to ordinary issues.

## Quick checklist

1. **Import your existing log locally** (or record a fresh run with Pols):
   ```powershell
   bin\pols.exe import C:\path\to\log.csv -format auto -label "Game (optional)"
   # supported: MSI Afterburner/RivaTuner hardware CSV, HWiNFO sensor CSV,
   #            PresentMon CSV, CapFrameX CSV export (JSON captures are not supported)
   ```
2. **Sanitize a copy for sharing** (never share the raw `.pols` unless maintainers ask privately):
   ```powershell
   bin\pols.exe sanitize C:\path\to\run.pols -label "Game / preset"
   # writes run.shared.pols next to the input by default; -out <path> to choose a location
   ```
   `sanitize` replaces the id with a deterministic `shared-<hash>`, resets the label to
   `Shared run` (or `-label`), clears notes, and truncates the start timestamp to date-only.
   Columns, samples, duration, sampler, stats, source and GPU metadata stay intact. The input
   file is never modified.
3. **Review the sanitized file** before sending it anywhere:
   - Open it locally / check that the label/notes contain nothing personal.
   - Remember that sample data still describes your GPU/game telemetry, and the start date
     (date-only) is preserved.
   - Do not add game paths, usernames, driver install paths, or other personal context to
     labels/notes; keep labels generic (e.g. `Starfield 1440p high`).
4. **Contribute through the separate corpus, not the main repo**:
   - Preferred: open a maintainer-arranged share (dedicated `pols-corpus` repository, release
     asset, or opt-in shared folder) and include a short manifest entry (format/tool, game or
     synthetic label, GPU model/driver if known, sample interval, license such as CC0/CC-BY).
   - Do not open a PR against the main Pols repository containing recordings. If you are unsure
     where to upload, ask in a GitHub Discussion/issue first and wait for instructions.
5. **License and removal:** only contribute logs you are allowed to share, and agree to the
   corpus license stated by the maintainers. Contributors can request removal of their files
   by referencing the file id/hash in the corpus manifest.

## What makes a useful contribution

- Diverse hardware (AMD/NVIDIA/Intel GPUs, different CPU/RAM) and games/scenes.
- A few minutes of normal gameplay plus, when available, a known stutter/thermal/loading event
  (label anomalies as user-observed vs synthetic).
- Clean baseline sessions are especially valuable for v1 false-alarm validation: record normal
  play with no known performance problem, keep menus/loading/scene transitions in (they are
  normal behavior), and aim for longer sessions (e.g. 30 min) with optional phase/scene labels.
  Recordings are deduplicated by content hash before evaluation; sensor-glitch `bad_sample` flags
  are reported separately from gameplay anomaly counts.
- Preserve the source format details in the manifest: tool name/version, log type, sample rate
  or bin size, and any unit conversions you noticed.
- Synthetic/injected anomalies and normal baseline logs are both valuable for validation; see
  `tools/anomaly-check.mjs` for how recordings are evaluated locally.
- Optional labels: open a report locally and mark events with the built-in **Correct** /
  **False positive** / **Wrong type** feedback buttons, then use **Export feedback** to download
  a `pols-feedback` JSON file. Feedback stays browser-local unless you choose to share it; pair it
  with the sanitized `.pols` copy and avoid adding personal notes.

## What not to share

- Raw logs with usernames, paths, game account names, chat text, or exact timestamps.
- `.pols` files before running `pols sanitize`.
- CapFrameX JSON captures (export as CSV first).
- Any recording made without the consent of the person playing/recording.
