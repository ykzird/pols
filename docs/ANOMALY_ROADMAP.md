# Anomaly Detection Roadmap

This document tracks the evolution of Pols' client-side anomaly detection framework.
Recordings stay out of the repository; this file describes goals, interfaces, and validation expectations.

## v1 goal — deterministic anomaly detection framework

A deterministic, explainable, validated detection framework built from the existing telemetry columns
(no learned model). It should be portable across GPUs/games, quiet on idle/normal runs, and measurable
against a repeatable benchmark.

### Already shipped

- Adaptive run-relative activity gates instead of fixed GPU/power cutoffs (session 6, PR #2).
- Sparse Adrenalin stutter signals (`frametime`, `micro_stutter`, `heavy_stutter`), CPU throttle/thermal
  signals, 1%-low support signal.
- Zero-RPM fan-stop gating and load-step thermal false-positive suppression.
- `tools/anomaly-check.mjs` baseline synthetic regression tests.
- Two-pass masked rolling baselines, session-gap handling, cooling-delta relational signal,
  slow memory drift, and per-event `confidence`/`cause` metadata (PR #5).
- Injection evaluation harness, invariance tests, JSON output and performance guard
  (PR #5; 20 synthetic tests including presets/episodes/impact).
- Report UX: deterministic episode/burst hierarchy, 0–100 impact scoring, confidence/cause
  display and threshold explanations, Strict/Balanced/Sensitive presets, type/severity/cause/
  confidence filters, Time/Impact sorting, and client-side JSON/CSV export (PR #6).
- Data evolution: `pols import` for Afterburner/RivaTuner, HWiNFO, PresentMon and CapFrameX
  CSVs; `pols sanitize` redacted-share export; `tools/import-check.mjs`; contribution checklist
  in `docs/CONTRIBUTING_LOGS.md` (PR #7).
- Hub/CLI integration: shared `/anomaly-core.js` detector endpoint extracted from the report
  template; client-side dashboard anomaly summaries, sortable anomaly/rate columns, anomaly
  filter chips and historical peer-baseline comparison; `tools/anomaly-check.mjs`
  `--events`/`--sensitivity` detailed JSON export (PR #8).
- Validation hardening: short moving-average smoothing for noisy/bimodal FPS signals (balanced
  FPS-drop injection recall 8/12 → 12/12); Strict fragmentation/ordering fixed (strict events
  ≤ balanced on every development recording); false-alarm hardening from a real-recording audit
  (GPU active-regime gating, conservative regime-shift transition suppression, `slow_drift`
  tail-persistence/plateau rejection, `perf_dip` requiring ≥2 primary GPU metrics, suppression
  of lone marginal GPU power/usage/clock noise, and minimum-duration rejection of single-frame
  thermal outliers); normal-gameplay synthetic false-alarm regression suite; harness baseline
  split into `anomalyEvents` vs data-quality `badSampleEvents`.
- Feature extensions (post-validation): local report anomaly feedback (`Correct` / `False
  positive` / `Wrong type` + `Clear`, localStorage persistence, badges/count, `Export feedback`
  JSON and additive JSON/CSV feedback fields) and optional chart-drawn baseline/threshold
  overlay guides; `frame_ms`-based stutter detection for Pols 20 Hz recordings when sparse
  Adrenalin stutter columns are absent; hub side-by-side `/compare?a=<id>&b=<id>` view with
  dashboard compare selection, summary/anomaly/per-type comparisons and report links; 10 s
  hub connection I/O timeout via compact WinSock HTTP/1.1 transport; direct Ryu shortest-f32
  report formatting (~3× faster render, byte-identical output); source-level filtering of
  ADLX `fps=9999` resume sentinels and impossible fan RPM glitches; normal-gameplay stutter
  regression tests.

### v1 status notes

- Deterministic framework workstreams 1–5 are implemented. Validation currently has 32 synthetic
  detector tests + 12 importer/sanitize tests, balanced injection recall 100% (archive 69/69;
  3-run local development set 21/21; FPS-drop 12/12; stutter 12/12 combined) and 0 perf
  violations at `--max-ms 150` (typical worst ~120 ms on a 68k-sample run). Strict thermal
  injection recall is 9/10 because a single 4 Hz thermal outlier frame is intentionally rejected
  by the 500 ms minimum duration; balanced thermal recall remains 10/10.
- A false-alarm audit on 3 recent local recordings plus 12 unique archive recordings (duplicates
  collapsed; ~4.3 h total) found structural false-positive mechanisms — low-power/frame-capped
  usage jitter, VRAM load-in staircases misclassified as slow drift, scene/fps state-transition
  frames, near-threshold single-metric power noise amplified by normal voltage toggling, and a
  physically impossible single-frame temperature outlier. Hardening reduced balanced events on
  those development recordings by ~30% (unique-run total 433 → 302; harness raw total including
  duplicate archive copies 459 → 322) while raising balanced injection recall to 100%. The
  subsequent `frame_ms` stutter extension adds standalone stutter events on Pols recordings
  (unique total 302 → 324; all pre-existing non-stutter events unchanged) and raises combined
  balanced injection recall to 90/90. These recordings still contain real anomalies (including
  poor-performing gameplay), sensor glitches (`bad_sample`) and state transitions, so their
  baseline rate (~75 events/h unique, ~61/h total / ~56/h anomaly-only on the new runs) is
  **not** a clean false-alarm estimate.
- Remaining open v1 exit criterion: measure false alarms on **clean normal gameplay/community
  data** (target ≤ ~1/hour at balanced sensitivity). Protocol: ≥10 h of unique normal sessions
  (≥20 sessions × 30 min across ≥2 games and multiple GPU/driver combinations), recorded with
  menus/loading/scene changes kept in, deduplicated by content hash, split from the tuning set by
  game/GPU, and reported as anomaly events/h and episodes/h with `bad_sample` data-quality flags
  separate (95% CI upper bound ≤ ~1/h; rule of three: 0 events in ≥3 h gives ~1/h, ≥10 h gives
  ~0.3/h). Note that GPU telemetry cadence (1 Hz held frames vs 4 Hz early archive runs) changes
  raw event duration/rate comparisons; normalize/report per cadence or align detection blocks to
  telemetry-frame boundaries in future work. Archive metadata repeats one Adrenalin capture three
  times; deduplicate before corpus statistics. Optional live detection during recording is
  deferred.

### v1 workstreams

1. **Validation harness (`tools/anomaly-check.mjs`)**
   - Synthetic anomaly injection into real recordings with labeled ground truth.
   - Recall per anomaly type, false-alarm rate per hour, detection latency.
   - Invariance tests: sample-rate changes, timestamp jitter, NaN holes, missing columns.
   - Golden/regression output and performance tracking.

2. **Detector core (`web/report.html`)**
   - Two-pass baseline estimation: mask pass-1 anomalies, re-estimate rolling median/MAD, re-detect.
   - Relational derived signals, starting with cooling delta (`gpu_hotspot - gpu_temp`).
   - Slow-drift/leak detection over long windows (`gpu_vram`, `ram_pct`).
   - Session-gap handling (suspend/resume, multi-session recordings).
   - Event metadata: confidence score, cause attribution, impact-oriented severity.

3. **Event model and report UX (shipped, PR #6)**
   - Two-level hierarchy: episodes/bursts containing micro-events, reducing alert fatigue.
   - Threshold explanation details/presets, event filters/export, confidence/cause display,
     optional chart-drawn baseline/threshold overlay guides, and local feedback annotations/export
     (shipped in the feature extensions pass).

4. **Hub and CLI integration (shipped, PR #8)**
   - Shared detector entry point / JSON output for hub and CLI.
   - Hub sorting/filtering by anomalies and run-to-run comparison against historical baselines.
   - Optional live detection during recording (deferred).

5. **Data evolution (see below)**
   - Importers for logs people already have (Afterburner/RivaTuner, HWiNFO, PresentMon, CapFrameX).
   - Sanitized export and contribution workflow for a community benchmark corpus.

### v1 exit criteria

- All synthetic regression and injection-evaluation tests pass with deterministic output.
- Measured recall/false-alarm rate on the archive plus community corpus; target false alarms <= ~1/hour
  on normal gameplay at balanced sensitivity.
- Detector runtime within budget on 50k+ sample runs (~150 ms target in Node/browser).
- No recordings, personal paths, or telemetry in the public repo.
- New event types and fields documented in README; archive recordings still render cleanly.

## v2 milestone — tiny learned residual model

Only after v1 is measurable and stable:

- A small self-supervised residual/one-class model (offline-trained, quantized weights <= 100 KB)
  embedded in the self-contained report.
- Predict per-block metric vectors from recent context/relational features; use prediction residual
  as one additional anomaly score alongside deterministic detectors (not a replacement).
- No ground-truth labels required; validated against the same v1 benchmark and must improve
  precision/recall without increasing false alarms. Deterministic inference, no runtime deps.

## Community data strategy

The goal is more diverse recordings (games, GPUs, drivers, sample rates) without turning Pols into a
telemetry service or committing personal data.

### Principles

- **No automatic upload.** Users explicitly export/contribute files.
- **Sanitized by default.** Export tool strips/redacts labels, notes, and exact timestamps; keep only
  what detection needs plus optional hardware/game/driver metadata supplied by the contributor.
- **Recordings stay out of the main repo.** Use a separate corpus location (e.g. `pols-corpus` repo,
  release assets, or an opt-in shared folder) with a manifest, hashes, license (e.g. CC0/CC-BY), and
  removal process.
- **Provenance and splits.** Record source tool/format, GPU model/vendor/driver, game/version, settings,
  sample interval, and whether anomalies were user-labeled or synthetically injected. Split evaluation
  by GPU/game so tuning doesn't overfit one machine.

### Low-friction collection options

1. **Import existing logs first.** Many players already have MSI Afterburner/RivaTuner hardware logs,
   HWiNFO CSVs, PresentMon CSVs, CapFrameX exports, or Adrenalin CSV/FrameTime logs. Importers let them
   contribute without installing Pols. (Adrenalin import already exists.)
2. **GitHub Discussions / issue form.** A "Share a log" template with privacy checklist and upload
   instructions; maintainers normalize accepted logs into the corpus.
3. **Community outreach.** Hardware/performance and game-specific communities where users already post
   stutter/thermal logs; ask for anonymized logs and offer a short summary of what Pols found.
4. **Opt-in labeled feedback in reports.** Local feedback (correct / false positive / wrong type)
   exported on demand gives real labels without a backend. The report now includes local feedback
   buttons and `Export feedback` JSON; reviewers can pair that file with a sanitized recording.

### Candidate communities and sources

- Reddit: r/AMD, r/pcgaming, r/PCGamingTechSupport, r/OptimizedGaming, r/buildapc, r/overclocking,
  r/Starfield and other game-specific subreddits.
- Forums: Guru3D, Overclock.net, TechPowerUp, AMD Community, Linus Tech Tips, HWiNFO forum.
- Tool communities: CapFrameX, PresentMon, MSI Afterburner/RivaTuner, HWiNFO users (often share logs
  when troubleshooting stutter/cooling issues).
- Modding/PC tuning Discords and small benchmarking creators; direct outreach yields higher-quality,
  labeled recordings than cold posts.
- Public data: Kaggle FPS benchmarks exist (mostly summary hardware/FPS tables, not per-sample
  telemetry), so raw time-series logs will mostly need to come from contributors and tool communities.
