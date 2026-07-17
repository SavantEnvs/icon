#!/usr/bin/env bash
#
# mayhem/test.sh — RUN Icon's functional test suite (built by mayhem/build.sh's NORMAL,
# uninstrumented toolchain in mayhem/normal-bin). This is a known-answer suite: each
# tests/general/<t>.icn is translated + executed and its output is diff'd against the
# golden tests/general/<t>.std. A PATCH that neuters the translator/interpreter to a
# no-op (exit(0), empty output) FAILS these golden diffs — so this is a real behavior
# oracle, not an exit-status check.
#
# Does NOT compile anything — it uses the toolchain build.sh already produced; if that
# toolchain is missing, fail loudly (a build.sh bug).
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
cd "$SRC"

NORMAL_BIN="$SRC/mayhem/normal-bin"
ICONT="$NORMAL_BIN/icont"
ICONX="$NORMAL_BIN/iconx"

emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

# The runner must exist — otherwise build.sh failed to produce the normal toolchain.
if [ ! -x "$ICONT" ] || [ ! -x "$ICONX" ]; then
  echo "FATAL: normal Icon toolchain not found at $NORMAL_BIN (icont/iconx) — build.sh must build it" >&2
  emit_ctrf "icon-general" 0 1 0
  exit 1
fi

# Run the general known-answer suite from a writable scratch copy so intermediate .u/icode
# files (written to CWD) don't touch the source tree.
WORK=$(mktemp -d /tmp/icon-tests.XXXXXX)
cp "$ICONT" "$ICONX" "$WORK"/
cp tests/general/*.icn tests/general/*.std "$WORK"/ 2>/dev/null || true
cp tests/general/*.dat "$WORK"/ 2>/dev/null || true
cp tests/general/features.icn "$WORK"/ 2>/dev/null || true
cd "$WORK"

# icont bakes the iconx path into the icode it produces; since we run the toolchain from a
# relocated $WORK dir, point ICONX at our copy so the produced executables find the matching
# interpreter (upstream's own Test-icon does the same). Also put $WORK on PATH.
export PATH="$WORK:$PATH"
export ICONX="$WORK/iconx"

passed=0 failed=0 skipped=0
declare -a FAILED_TESTS=()

# Some general programs are intentionally environment/timing/feature dependent or need the
# Icon Program Library (which build.sh does not build — see there) — skip them explicitly
# (documented, not silent).
declare -A SKIP=(
  # --- need the IPL (these `link` library procedures build.sh doesn't build) ---
  [cfuncs]=1 [extlvals]=1 [ilib]=1 [mega]=1 [spellnum]=1 [techo]=1 [tprintf]=1
  # --- non-deterministic / env- or resource-dependent golden output ---
  [iobig]=1     # multi-GB I/O stress — not a headless golden case
  [large]=1     # very large-integer stress; slow/allocation heavy
  [gc1]=1       # forces GC with size knobs; env-dependent output
  [gc2]=1       # forces GC with size knobs; env-dependent output
  [kwds]=1      # prints keyword values incl. &host/&clock/&time — non-deterministic
  [errors]=1    # deliberately triggers runtime errors incl. paths/line noise — env-dependent
  [recent]=1    # exercises remove()/rename() temp-file I/O + args() reflection — env-dependent
)

for icn in *.icn; do
  t=$(basename "$icn" .icn)
  [ "$t" = "features" ] && continue
  [ -f "$t.std" ] || continue
  if [ -n "${SKIP[$t]:-}" ]; then
    skipped=$((skipped+1)); continue
  fi

  # Translate .icn -> icode (silent). On translation failure, that's a test failure.
  if ! "./icont" -s "$t.icn" >/dev/null 2>&1; then
    failed=$((failed+1)); FAILED_TESTS+=("$t(translate)"); continue
  fi

  # Determine the produced executable name (icont names it <t> with no ext by default).
  exe="$t"
  [ -x "$t.exe" ] && exe="$t.exe"
  if [ ! -x "$exe" ]; then
    failed=$((failed+1)); FAILED_TESTS+=("$t(no-exe)"); continue
  fi

  # Execute, feeding <t>.dat as stdin when present, and diff against the golden .std.
  if [ -r "$t.dat" ]; then
    "./$exe" <"$t.dat" >"$t.out" 2>&1
  else
    "./$exe" </dev/null >"$t.out" 2>&1
  fi

  if diff -q "$t.std" "$t.out" >/dev/null 2>&1; then
    passed=$((passed+1))
  else
    failed=$((failed+1)); FAILED_TESTS+=("$t")
  fi
  rm -f "$exe" "$t.out"
done

echo ""
echo "Icon general suite: passed=$passed failed=$failed skipped=$skipped"
if [ "$failed" -gt 0 ]; then
  echo "FAILED: ${FAILED_TESTS[*]}"
fi

emit_ctrf "icon-general" "$passed" "$failed" "$skipped"
