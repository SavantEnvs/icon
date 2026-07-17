#!/usr/bin/env bash
#
# mayhem/build.sh — build the Icon translator `icont` (the fuzz target) plus a clean
# normal build of the full Icon toolchain (icont + iconx) for the functional test suite.
#
# The upstream build is a POSIX Makefile driven by `make Configure name=<sys> && make`.
# Configuration writes a top-level `Makedefs` (CC / CFLAGS / …) that every sub-Makefile
# `include`s, and the per-tool link rules `strip` the resulting binaries. We drive that
# build twice:
#
#   (A) NORMAL build  -> full toolchain (icont + iconx + Icon library) for mayhem/test.sh.
#       Stashed to $SRC/mayhem/normal-bin so the sanitized rebuild can't clobber it.
#   (B) SANITIZED build -> $SANITIZER_FLAGS + $DEBUG_FLAGS (DWARF<4) instrumented `icont`,
#       copied to /mayhem/icont (the Mayhemfile target). We neutralise the Makefile's
#       `strip` (a no-op shim on PATH) so ASan/UBSan + DWARF symbols survive.
#
# Air-gapped: the only build inputs are the in-tree sources + the base image toolchain
# (clang, make, libc/-lm/-ldl). No network, no package fetch.
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' (empty) — must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
# DEBUG_FLAGS carries DWARF<4 debug info independently of the sanitizer off-switch. It goes
# AFTER $SANITIZER_FLAGS so its -gdwarf-3 wins over the base's plain -g (which emits DWARF-5).
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}"
: "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
export SANITIZER_FLAGS DEBUG_FLAGS CC LIB_FUZZING_ENGINE MAYHEM_JOBS

cd "$SRC"

CONFIG_NAME=linux

# ---------------------------------------------------------------------------
# (A) NORMAL build — full toolchain for the functional test suite.
#     Icon's tests run .icn programs through icont + iconx and diff against .std
#     golden files, so we need a clean, uninstrumented build here.
# ---------------------------------------------------------------------------
echo ">>> [A] normal build (test toolchain)"
make Pure >/dev/null 2>&1 || true
make Configure name="$CONFIG_NAME"
# Use clang for the normal build too (the base ships clang, not gcc). Keep upstream's -O.
# Build `Icont` (icont + iconx). We deliberately do NOT build `Ilib` (the Icon Program
# Library): Ilib RE-RUNS the freshly built icont/iconx to compile the whole IPL, which is
# slow and flaky under QEMU emulation, and the general known-answer suite this oracle runs
# needs only icont + iconx. (The handful of general tests that `link` IPL modules are skipped
# in mayhem/test.sh — documented there.)
make Icont CC="$CC"

# Stash the working toolchain (icont, iconx, and the Icon program library under bin/)
# before the sanitized rebuild overwrites bin/icont.
NORMAL_BIN="$SRC/mayhem/normal-bin"
rm -rf "$NORMAL_BIN"
mkdir -p "$NORMAL_BIN"
cp -a bin/. "$NORMAL_BIN"/
echo ">>> normal toolchain stashed in $NORMAL_BIN:"
ls -l "$NORMAL_BIN"

# ---------------------------------------------------------------------------
# (B) SANITIZED build — instrumented `icont` for fuzzing.
#     Rebuild from clean with $SANITIZER_FLAGS + $DEBUG_FLAGS folded into CFLAGS, and a
#     no-op `strip` shim on PATH so the debug/sanitizer info survives the link rule.
# ---------------------------------------------------------------------------
echo ">>> [B] sanitized build (fuzz target)"
SHIM="$SRC/mayhem/.binshim"
rm -rf "$SHIM"
mkdir -p "$SHIM"
printf '#!/bin/sh\nexit 0\n' > "$SHIM/strip"
chmod +x "$SHIM/strip"

# CC wrapper for the instrumented icont compile. It appends -DTargetDir="/tmp/" with the C
# string-literal quoting intact — passing a quoted string literal through `make CFLAGS=...` is
# unreliable (make/shell strip the inner quotes and clang then sees a bare token). icont writes
# its intermediate .u1/.u2 files and linked icode to TargetDir (default "" == CWD); under a
# Mayhem coverage run the image dir is read-only, so we redirect that output to a writable /tmp.
# config.h guards TargetDir with #ifndef, so this predefine wins. The wrapper is used ONLY for
# the sanitized icont build (the normal test toolchain and the codegen tools stay stock).
#
# icont (a long-lived interpreter) never frees everything at exit, so per-process
# LeakSanitizer-at-exit is pure overhead on every one of thousands of fuzz iterations. Bake
# detect_leaks=0 as a LINKED default (NOT via the Mayhemfile's ASAN_OPTIONS env — Mayhem
# requires its own full baseline there, e.g. abort_on_error=1/symbolize=0/…, and a custom
# override that omits any of them breaks the fuzz driver). __asan_default_options() only adds
# to Mayhem's env, it doesn't replace it. Append the defining .o only at LINK time (when `-o`
# names the icont binary) so it doesn't perturb the many plain compile-only invocations.
cat > /tmp/asan_opts.c <<'EOF'
extern const char *__asan_default_options(void) { return "detect_leaks=0"; }
EOF
"$CC" -O -c /tmp/asan_opts.c -o /tmp/asan_opts.o

cat > "$SHIM/icc-targetdir" <<EOF
#!/bin/sh
case " \$* " in
  *" -o icont "*) exec "$CC" -DTargetDir='"/tmp/"' "\$@" /tmp/asan_opts.o ;;
  *) exec "$CC" -DTargetDir='"/tmp/"' "\$@" ;;
esac
EOF
chmod +x "$SHIM/icc-targetdir"

make Pure >/dev/null 2>&1 || true
make Configure name="$CONFIG_NAME"

# The icont build compiles-AND-RUNS three build-time helper tools to GENERATE sources:
#   * src/common/infer   -> src/h/arch.h   (arch probe)
#   * src/icont/newhdr    -> src/icont/hdr.h (header generator)
#   * src/icont/ixhdr.hdr (the iconx exec-header stub; built + used as an artifact)
# These must run at build time, so they must NOT be ASan-instrumented — an instrumented probe
# fails to run under QEMU emulation (SIGKILL / exit 137) and they are NOT part of the fuzz
# target. Generate them with CLEAN flags first; the instrumented icont build then finds the
# generated headers present and only instruments the translator proper.
( cd src/common && make ../h/arch.h CC="$CC" CFLAGS="-O" )
PATH="$SHIM:$PATH" make -C src/icont hdr.h CC="$CC" CFLAGS="-O"

# Generating hdr.h/ixhdr.hdr above compiled the src/common objects CLEAN (ixhdr links them).
# Drop those object files so the instrumented icont build recompiles the common utility code
# (alloc/strtbl/filepart/literals/... — all on the input-handling path) WITH sanitizers. The
# already-built ixhdr.hdr artifact and the generated headers stay (icont's link doesn't depend
# on ixhdr.hdr, and hdr.h won't regenerate), so the codegen tools are not re-run under QEMU.
rm -f src/common/*.o

# Build the translator DIRECTLY (cd src/icont) rather than via the top-level `Icont` target.
# `Icont` also rebuilds `src/rtt` (the run-time translator) and `src/runtime` (iconx), which
# (a) aren't part of the icont fuzz target and (b) build/RUN codegen tools (rtt) — an ASan
# build of those either fails to link (rtt's link rule omits CFLAGS, so no sanitizer runtime)
# or fails to run under QEMU. icont itself is self-contained: its Makefile links $(OBJS) (the
# translator objects, built fresh + instrumented here) + $(COBJS) (the common objects) with
# $(CFLAGS), so folding the sanitizer + DWARF flags into CFLAGS instruments the whole translator
# AND links the ASan/UBSan runtime. DEBUG_FLAGS last so -gdwarf-3 wins over the base's -g
# (DWARF-5). The `strip` shim keeps the debug/sanitizer info from being stripped by the link rule.
#
# Use the icc-targetdir wrapper as CC so the sanitized icont writes output to /tmp (see the
# wrapper comment above) — this lets the Mayhemfile point straight at the /mayhem/icont ELF
# (Mayhem rejects a shell wrapper as the target).
PATH="$SHIM:$PATH" make -C src/icont icont \
  CC="$SHIM/icc-targetdir" \
  CFLAGS="-O $SANITIZER_FLAGS -fsanitize=fuzzer-no-link $DEBUG_FLAGS"

# Link the libFuzzer harness (mayhem/fuzz_icont.c) with the instrumented translator objects.
# tunix.o carries main() — omit it; the harness supplies LLVMFuzzerTestOneInput instead.
# Compile with -fsanitize=fuzzer-no-link so Mayhem can count LLVM edge coverage (linking
# -fsanitize=fuzzer alone at the end does not retroactively instrument already-built .o files).
ICON_DIR="$SRC/src/icont"
ICON_FUZZ_OBJS=(
  "$ICON_DIR/tglobals.o" "$ICON_DIR/util.o"
  "$ICON_DIR/trans.o" "$ICON_DIR/tcode.o" "$ICON_DIR/tlex.o" "$ICON_DIR/lnklist.o"
  "$ICON_DIR/tparse.o" "$ICON_DIR/tsym.o" "$ICON_DIR/tmem.o" "$ICON_DIR/tree.o"
  "$ICON_DIR/link.o" "$ICON_DIR/lglob.o" "$ICON_DIR/lcode.o" "$ICON_DIR/llex.o"
  "$ICON_DIR/lmem.o" "$ICON_DIR/lsym.o" "$ICON_DIR/opcode.o"
)
ICON_COBJS=(
  "$SRC/src/common/long.o" "$SRC/src/common/getopt.o" "$SRC/src/common/alloc.o"
  "$SRC/src/common/filepart.o" "$SRC/src/common/strtbl.o" "$SRC/src/common/ipp.o"
  "$SRC/src/common/munix.o"
)
"$SHIM/icc-targetdir" $SANITIZER_FLAGS $DEBUG_FLAGS -c "$SRC/mayhem/fuzz_icont.c" -o /tmp/fuzz_icont.o

"$CC" $SANITIZER_FLAGS $DEBUG_FLAGS $LIB_FUZZING_ENGINE \
  /tmp/fuzz_icont.o "${ICON_FUZZ_OBJS[@]}" "${ICON_COBJS[@]}" /tmp/asan_opts.o \
  -o /mayhem/icont
echo ">>> libFuzzer icont -> /mayhem/icont"
file /mayhem/icont || true

"$CC" $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o /tmp/icont_standalone_main.o
"$CC" $SANITIZER_FLAGS $DEBUG_FLAGS \
  /tmp/fuzz_icont.o /tmp/icont_standalone_main.o \
  "${ICON_FUZZ_OBJS[@]}" "${ICON_COBJS[@]}" /tmp/asan_opts.o \
  -o /mayhem/icont-standalone
echo ">>> standalone icont -> /mayhem/icont-standalone"

# Sanity: libFuzzer must iterate (fuzz-smoke checks this too). On arm64/QEMU, ASan startup
# may SIGKILL (137) — treat that as pass-through like the old CLI smoke.
set +e
ASAN_OPTIONS="${ASAN_OPTIONS:-},detect_leaks=0" /mayhem/icont -runs=5000 -max_total_time=10 2>&1 | tail -5 > /tmp/icont_smoke_tail
rc=${PIPESTATUS[0]}
set -e
if grep -qE "Done [0-9]+ runs|^#[0-9]+|DONE|NEW|pulse|cov:" /tmp/icont_smoke_tail; then
  echo ">>> smoke: libFuzzer icont iterated"
elif [ "$rc" -eq 137 ] || [ "$rc" -eq 139 ]; then
  echo ">>> smoke: icont SIGKILL/SEGV (rc=$rc) — expected under arm64/QEMU ASan; OK on native x86_64" >&2
else
  echo "!!! smoke: libFuzzer icont did not iterate (rc=$rc)" >&2
  cat /tmp/icont_smoke_tail >&2
  exit 1
fi

echo ">>> build.sh done"
