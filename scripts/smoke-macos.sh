#!/usr/bin/env bash
# smoke-macos.sh — macOS bundle-level smoke gate for the Tauri wrapper.
#
# Reproduces and gates the "Application Damaged" failure mode from issue #7.
# Unlike smoke-tauri-unix.sh (which runs the raw debug binary), this operates
# on the packaged .app bundle:
#   1. verifies the bundle's code signature (codesign --verify --deep --strict);
#   2. clears the com.apple.quarantine attribute to emulate a fresh download;
#   3. launches the bundled executable with the smoke feature enabled and
#      asserts the same pass criteria the other smokes use (SPA mounted under
#      #root, no fatal console messages, no runtime errors / CSP violations).
#
# Inputs:
#   $1  Path to the bundled .app (built with the `smoke` cargo feature).
#   $2  Path to the mirrored site/ directory (optional, default: site).
#
# Optional env vars:
#   SMOKE_OUTPUT_DIR              default: smoke-out-macos
#   SMOKE_WAIT_MS                 default: 8000
#   SMOKE_HARD_TIMEOUT_MS         default: 60000
#   SMOKE_PROCESS_TIMEOUT_SEC     default: 90
#   SMOKE_MIN_DOM_NODES           default: 50
#   SMOKE_FATAL_CONSOLE_PATTERNS  default: (see below)
#
# Outputs (under $SMOKE_OUTPUT_DIR):
#   smoke-report.json     raw JSON report from the wrapper
#   smoke-summary.md      human-readable gate summary
#   codesign-verify.log   code signature verification output
#
# Exits non-zero on a signing failure, a launch failure, or any hard-gate failure.

set -euo pipefail

APP_BUNDLE="${1:-}"
SITE_DIR="${2:-site}"
SMOKE_OUTPUT_DIR="${SMOKE_OUTPUT_DIR:-smoke-out-macos}"
SMOKE_WAIT_MS="${SMOKE_WAIT_MS:-8000}"
SMOKE_HARD_TIMEOUT_MS="${SMOKE_HARD_TIMEOUT_MS:-60000}"
SMOKE_PROCESS_TIMEOUT_SEC="${SMOKE_PROCESS_TIMEOUT_SEC:-90}"
SMOKE_MIN_DOM_NODES="${SMOKE_MIN_DOM_NODES:-50}"
SMOKE_FATAL_CONSOLE_PATTERNS="${SMOKE_FATAL_CONSOLE_PATTERNS:-Refused to|Content Security Policy|Uncaught|SyntaxError|TypeError|ReferenceError}"

if [[ -z "$APP_BUNDLE" ]]; then
  echo "smoke-macos: usage: $0 <app-bundle-path> [<site-dir>]" >&2
  exit 1
fi
if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "smoke-macos: app bundle not found: $APP_BUNDLE" >&2
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$SMOKE_OUTPUT_DIR"
SMOKE_OUTPUT_DIR_ABS="$(cd "$SMOKE_OUTPUT_DIR" && pwd)"
REPORT_PATH="$SMOKE_OUTPUT_DIR_ABS/smoke-report.json"
SUMMARY_PATH="$SMOKE_OUTPUT_DIR_ABS/smoke-summary.md"
RUN_LOG="$SMOKE_OUTPUT_DIR_ABS/macos-run.log"
SIGN_LOG="$SMOKE_OUTPUT_DIR_ABS/codesign-verify.log"
rm -f "$REPORT_PATH" "$SUMMARY_PATH" "$RUN_LOG" "$SIGN_LOG"

APP_BUNDLE_ABS="$(cd "$(dirname "$APP_BUNDLE")" && pwd)/$(basename "$APP_BUNDLE")"

# 1. Verify the code signature. "Application Damaged" (issue #7) is a
#    Gatekeeper verdict whose deterministic root cause is a missing or invalid
#    signature; --deep --strict catches both.
echo "== codesign --verify --deep --strict ==" | tee "$SIGN_LOG"
if ! codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE_ABS" >> "$SIGN_LOG" 2>&1; then
  echo "smoke-macos: code signature verification FAILED. Full output:" >&2
  cat "$SIGN_LOG" >&2
  exit 1
fi
codesign -dv --verbose=4 "$APP_BUNDLE_ABS" >> "$SIGN_LOG" 2>&1 || true
echo "smoke-macos: code signature verification PASSED."

# 2. Emulate a fresh browser download by clearing any quarantine attribute.
#    A real download sets com.apple.quarantine; on a missing/invalid signature
#    Gatekeeper then shows "Damaged". Clearing it here is part of the test
#    fixture (matching what a user would have to do), not the fix — the ad-hoc
#    signature is what makes the app launchable afterward.
xattr -cr "$APP_BUNDLE_ABS" 2>/dev/null || true

# 3. Locate the bundled main executable.
BIN_PATH="$(find "$APP_BUNDLE_ABS/Contents/MacOS" -maxdepth 1 -type f -perm +111 | head -n1)"
if [[ -z "$BIN_PATH" || ! -x "$BIN_PATH" ]]; then
  echo "smoke-macos: no executable found under $APP_BUNDLE_ABS/Contents/MacOS" >&2
  exit 1
fi
echo "smoke-macos: launching $BIN_PATH"

# 4. Launch the bundled executable with the smoke probe and wait for its report.
set +e
TWEAKTRAK_SMOKE=1 \
TWEAKTRAK_SMOKE_REPORT="$REPORT_PATH" \
TWEAKTRAK_SMOKE_WAIT_MS="$SMOKE_WAIT_MS" \
TWEAKTRAK_SMOKE_HARD_TIMEOUT_MS="$SMOKE_HARD_TIMEOUT_MS" \
  "$BIN_PATH" > "$RUN_LOG" 2>&1 &
BIN_PID=$!

for _ in $(seq 1 "$SMOKE_PROCESS_TIMEOUT_SEC"); do
  [[ -f "$REPORT_PATH" ]] && break
  kill -0 "$BIN_PID" 2>/dev/null || break
  sleep 1
done

if kill -0 "$BIN_PID" 2>/dev/null; then
  kill -TERM "$BIN_PID" 2>/dev/null || true
  sleep 2
  kill -KILL "$BIN_PID" 2>/dev/null || true
fi
wait "$BIN_PID" 2>/dev/null || true
set -e

if [[ ! -f "$REPORT_PATH" ]]; then
  echo "smoke-macos: report not produced. Last 50 log lines:" >&2
  tail -n 50 "$RUN_LOG" >&2 || true
  exit 1
fi

# Evaluate the JSON report with Python 3 (available on all GitHub runners).
python3 - \
  "$REPORT_PATH" "$SUMMARY_PATH" \
  "$SMOKE_MIN_DOM_NODES" "$SMOKE_FATAL_CONSOLE_PATTERNS" \
  "${GITHUB_STEP_SUMMARY:-}" "${GITHUB_OUTPUT:-}" \
  <<'PY'
import json, re, sys
from pathlib import Path

report_path, summary_path, min_dom_str, fatal_pat, step_summary, gh_output = sys.argv[1:7]
data  = json.loads(Path(report_path).read_text(encoding='utf-8'))
min_dom = int(min_dom_str)

failures = []

probe = data.get('domProbe') or {}
desc  = int(probe.get('descendantCount') or 0)
if desc < min_dom:
    failures.append(
        f'SPA mount probe failed: {desc} descendants (threshold {min_dom})')

console   = data.get('consoleMessages') or []
fatal_re  = re.compile(fatal_pat, re.IGNORECASE) if fatal_pat else None
fatal_con = [m for m in console
             if m.get('level') == 'error' or (fatal_re and fatal_re.search(str(m.get('message', ''))))]
if fatal_con:
    failures.append(f'{len(fatal_con)} fatal console message(s)')

errors = data.get('runtimeErrors') or []
if errors:
    failures.append(f'{len(errors)} runtime error(s)')

lines = ['# macOS bundle smoke gate', '']
lines.append(f"- exitReason: `{data.get('exitReason')}`")
lines.append(f"- href: `{probe.get('url', '')}`")
if probe:
    lines.append(
        f"- DOM probe: root=`{probe.get('rootId')}` descendants=`{desc}` "
        f"bodyText=`{probe.get('bodyTextLength')}` chars")
lines.append(f"- console messages: `{len(console)}` (fatal: `{len(fatal_con)}`)")
if fatal_con:
    lines += ['', '<details><summary>Fatal console messages</summary>', '']
    for m in fatal_con[:50]:
        snip = str(m.get('message', ''))[:240].replace('`', "'")
        lines.append(f"- {m.get('level')}: `{snip}`")
    lines.append('</details>')
lines.append(f"- runtime errors: `{len(errors)}`")
if errors:
    lines += ['', '<details><summary>Runtime errors</summary>', '']
    for e in errors[:50]:
        snip = str(e.get('message', ''))[:240].replace('`', "'")
        lines.append(f"- {e.get('kind')}: `{snip}`")
    lines.append('</details>')
lines.append('')
if failures:
    lines.append('**Result: ❌ failed**')
    lines += [''] + [f'- {f}' for f in failures]
else:
    lines.append('**Result: ✅ passed**')

text = '\n'.join(lines) + '\n'
Path(summary_path).write_text(text, encoding='utf-8')
print(text)

if step_summary:
    with open(step_summary, 'a', encoding='utf-8') as f:
        f.write(text)
if gh_output:
    with open(gh_output, 'a', encoding='utf-8') as f:
        f.write(f"smoke_passed={'true' if not failures else 'false'}\n")

if failures:
    sys.exit(1)
PY
