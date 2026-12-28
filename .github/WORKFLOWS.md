# CI / CD Workflows

This document describes how the two GitHub Actions workflows in this repository work.

---

## `build.yml` — build, verify, smoke-test, and release

### Triggers

| Event | When it fires |
|---|---|
| `push` to `main` | Every merge |
| `pull_request` targeting `main` | Every PR open / update |
| `workflow_dispatch` | Manual run from the Actions tab. Tick **scan_only** to run just `fetch-site` (fresh fetch + verify + delta security scan) and skip all build / smoke / release jobs. |
| `schedule` (`0 3 * * *`) | Daily at 03:00 UTC — catches upstream site changes even when no code changed |

Concurrent runs on the same ref cancel each other (`concurrency: cancel-in-progress: true`).

---

### Job pipeline

```
check-changes ──┬── fetch-site ──┬── smoke-tauri ────────┬── pr-gate (PRs only)
                │                ├── smoke-macos ────────┤
                │                ├── build-tauri ────────┤
                │                ├── build-tauri-android ─┤── release-gate ── release-publish
                │                └── smoke-android ───────┘
```

---

### `check-changes`

Runs on `ubuntu-latest`. Three things happen here:

1. **Path filtering** — uses `dorny/paths-filter` to set boolean outputs for whether `src-tauri/`, `.github/workflows/`, or `.github/site-baseline.json` changed. Downstream build jobs use these flags to skip rebuilds when nothing relevant was touched.

2. **Change-flag normalization** — `dorny/paths-filter` has no push `before` SHA on `schedule` / `workflow_dispatch` events, so it falls back to "changes in the last commit" and the per-path flags would otherwise stay stuck at their last-merged values. Those flags are zeroed for scheduled/manual runs, which rely on the site signature + committed baseline instead of stale path flags.

3. **Remote site signature** — fetches the body of `https://tweaktrak.ibiza.dev/` and hashes it. (Upstream serves no `ETag`/`Last-Modified` and sends `cache-control: max-age=0, must-revalidate`, so header-based signatures were a constant.) This hash is included in the `fetch-site` cache key so a real change to the live site invalidates the cached mirror.

---

### `fetch-site`

Runs on `ubuntu-latest`. This is the security and integrity hub for the whole pipeline.

1. **Cache check** — looks up a cache keyed on the fetch script hash + remote site signature. A cache hit means the site hasn't changed since the last successful run and the mirror is reused, skipping the actual download.

2. **Mirror** — on a cache miss, `scripts/fetch-site.sh` uses `wget` to produce a self-contained offline copy of the site under `site/`. External CDN scripts and stylesheets are inlined into `index.html` so the wrapper can serve everything from `file://` with no outbound requests.

3. **Integrity check** — `scripts/verify-site.sh` compares the SHA-256 of `index.html` and the main JS bundle against the committed baseline in `.github/site-baseline.json`. Outputs `hash_changed=true` if they differ.

4. **Delta security scan** (hard gate, only when `hash_changed == true`) — `scripts/scan-delta.sh` submits the changed files to VirusTotal and runs `retire.js` against the bundle. Either tool reporting a detection fails the workflow immediately — no binary is built or published until a human reviews the finding. The poll deadline is 600 s to allow VT's full engine set to finish.

5. **Issue creation** — if the site hash changed, an issue is automatically opened containing the hash diff and the full scan report, prompting a human review before the baseline is refreshed. The release stays blocked until this review happens.

6. **Artifact upload** — the mirrored `site/` directory is uploaded as the `mirrored-site` artifact so all downstream build and smoke jobs share exactly the same snapshot.

---

### `smoke-tauri`

Runs on `windows-latest`, `ubuntu-latest`, and `macos-latest` (one matrix leg per OS). Builds a debug Tauri binary with the `smoke` Cargo feature enabled. That feature injects `src-tauri/src/smoke_bootstrap.js` at page-load time to capture console output and runtime errors and report them back over Tauri IPC. `scripts/smoke-tauri.ps1` (Windows) and `scripts/smoke-tauri-unix.sh` (Linux/macOS) then assert:

> The smoke build caches only downloaded dependencies (`~/.cargo/registry` + `~/.cargo/git`), never `src-tauri/target`. Tauri embeds `frontendDist` (`../site`) into the binary when `generate_context!()` expands, so a cached `target/` could reuse a stale exe with empty/outdated embedded assets and intermittently fail with `asset not found: index.html`. A fresh target forces the freshly-mirrored site to be re-embedded every run.

- The SPA root (`#root`) gains real DOM content (i.e. the app actually mounted).
- No CSP violations appear in the console.
- No fatal JS errors are logged.

Tauri is the only wrapper shipped, so this is the canonical runtime smoke gate for all platforms. A failure here blocks both the PR gate and the release gate.

---

### `smoke-macos`

Runs on `macos-latest`. This is a **bundle-level** smoke gate that reproduces the "Application Damaged" failure reported in issue #7 — the binary-level `smoke-tauri` job runs the raw executable and therefore cannot catch a broken/missing code signature or a quarantine issue.

Steps:

1. Download the shared `mirrored-site` artifact.
2. Build the macOS `.app` bundle with the `smoke` Cargo feature (`npx @tauri-apps/cli build --features smoke --bundles app`).
3. `codesign --verify --deep --strict` the bundle — this deterministically catches the invalid/missing-signature root cause of "Application Damaged".
4. Clear any `com.apple.quarantine` attribute (emulating a fresh download), launch the bundled executable, and assert the same SPA-mount / console / runtime-error criteria as `smoke-tauri`.

The `.app` is **ad-hoc signed** (`bundle.macOS.signingIdentity = "-"` in `src-tauri/tauri.conf.json`), which requires no Apple Developer account and produces a valid signature that passes strict verification. Full notarization is not possible without a paid account, so the app is not notarized; this job gates the signing fix that makes the app launchable instead of showing "Damaged". A failure here blocks both the PR gate and the release gate.

---

### `build-tauri`

Runs on `windows-latest`, `ubuntu-latest`, and `macos-latest` (one matrix leg per OS):

1. Download the shared `mirrored-site` artifact.
2. Build the release bundle (`tweaktrak-wrapper.exe`, `.AppImage` + `.deb` + `.rpm`, or `.dmg`).
3. Upload the bundles as a named artifact — **skipped on PRs** to avoid producing release-quality binaries from unreviewed code.

A build job is **skipped entirely** (its `if:` condition evaluates false) when none of the relevant source directories changed and the site cache was hit, i.e. nothing that would affect the binary is different from the last run.

### `build-tauri-android`

Builds per-ABI APKs (`arm64-v8a`, `armeabi-v7a`, `x86`, `x86_64`) signed with the release keystore stored as a GitHub secret. It is release-blocking and included in both the PR gate and the release gate.

### `smoke-android`

Advisory Android smoke test: installs the `x86_64` APK on an emulator and verifies the app process launches without crashing. `continue-on-error` — emulator flakiness does **not** block releases; a failure here triggers investigation, not a block.

---

### `pr-gate`

Runs only on pull requests. Requires `fetch-site`, `smoke-tauri`, `smoke-macos`, and `build-tauri-android` to all be `success`. This is the single required-status check used for branch protection — one anchor instead of three separate required checks.

---

### `release-gate`

Runs on every non-PR event. Requires `fetch-site`, `smoke-tauri`, `smoke-macos`, `build-tauri`, and `build-tauri-android` to pass and additionally blocks the release if `hash_changed == true` (baseline drift means a human must review and refresh before anything ships). The delta security scan is advisory context for that review — a clean VirusTotal result does **not** auto-accept a changed upstream snapshot.

---

### `release-publish`

Runs only when `release-gate` passes **and** at least one source area actually changed (`tauri_changed`, `android_changed`, `baseline_changed`, or `workflow_changed`). This prevents a no-op daily cron run from cutting a duplicate release.

Steps:

1. **Stage assets** — copies the platform binaries into `release-assets/` with consistent names (`TweakTrak-windows-x64.exe`, etc.) and generates `SHA256SUMS.txt`.
2. **CalVer tag** — computes a tag in the format `vYYYY.M.D`, bumping to `vYYYY.M.D.1`, `.2`, etc. if a tag for today already exists.
3. **Release notes** — generates a markdown release body with a download table, SHA-256 checksums, and platform notes.
4. **Publish** — creates a public GitHub Release with all files attached.

---

## `update-baseline.yml` — refresh the site hash baseline

### Trigger

`workflow_dispatch` only — run manually from the Actions tab. There is no automatic trigger.

### When to run it

Run this workflow after reviewing a site-hash-drift issue and confirming that the upstream TweakTrak site changed legitimately (a planned update, not a supply-chain compromise).

### What it does

1. Fetches a fresh mirror of the site (same `fetch-site.sh` logic as `build.yml`).
2. Runs the full delta security scan (VT + retire.js, same hard gate). If the scan fails, the workflow stops and opens a tracking issue — the baseline is **not** updated.
3. On a clean scan, computes the new SHA-256 hashes and writes them to `.github/site-baseline.json`.
4. Auto-commits and pushes the updated baseline under the `github-actions[bot]` identity.

After this workflow succeeds, the next `build.yml` run will see `hash_changed == false` and the release pipeline will proceed normally.

---

## Secrets and permissions

| Secret | Used by | Purpose |
|---|---|---|
| `VT_API_KEY` | `fetch-site`, `update-baseline` | Authenticate to the VirusTotal API for delta scans |
| `GITHUB_TOKEN` | `release-publish`, `update-baseline`, issue creation | Built-in token; write access is only requested by jobs that need it |

All jobs default to `permissions: contents: read`. Individual jobs request additional permissions (`contents: write`, `issues: write`, `pull-requests: read`) only where necessary.
