#!/usr/bin/env bash
#
# mayhem/build.sh — build this repo's fuzz harness(es). EDIT per repo.
#
# Runs inside the commit image (mayhem/Dockerfile) as `mayhem` in /mayhem. The base image
# (ghcr.io/savantenvs/base) already exports the build contract — use these, don't redefine:
#   CC, CXX             stock clang / clang++
#   LIB_FUZZING_ENGINE  -fsanitize=fuzzer   (link into each harness that has a LLVMFuzzer entry)
#   SANITIZER_FLAGS     -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer
#                       (ASan + UBSan, both set to HALT — so Mayhem catches memory AND UB defects)
#   DEBUG_FLAGS         -g -gdwarf-3   (DWARF debug info — always on for fuzz/standalone builds,
#                       independent of the sanitizer off-switch; DWARF version must be < 4)
#   RUST_DEBUG_FLAGS    -C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3
#                       (thread through RUSTFLAGS on every cargo-fuzz build)
#   GO_DEBUG_FLAGS      -gcflags=all=-N -l
#                       (thread through go build / go-fuzz-build so the linked ELF keeps symbols)
#   SRC                 /mayhem (the repo source)
#
# Contract: build EVERYTHING here — one runnable binary per fuzz harness, AND the project's test
# suite (so mayhem/test.sh only has to RUN it, never compile). Keep it ADDITIVE (build upstream as
# upstream documents; don't edit upstream files). IMPORTANT: build the PROJECT ITSELF with
# $SANITIZER_FLAGS and $DEBUG_FLAGS (not just the harness) so the fuzzed code is instrumented
# AND carries DWARF < 4 symbols — otherwise ASan/UBSan only see the harness, not the library
# you're trying to find bugs in, and backtraces won't resolve project source lines. Build the TEST
# suite with the project's NORMAL flags (a clean, independent build) so test.sh stays an honest
# functional oracle and won't false-fail on benign UB. Leave the test binary/runner where test.sh
# expects it.
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' (empty) — it must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

# Build knobs come from the ENVIRONMENT (overridable), with sane defaults — no if-statements,
# just parameter-expansion fallbacks. Default sanitizers are the base's ASan+UBSan (halting); override
# per build via the Dockerfile's `--build-arg SANITIZER_FLAGS="..."`.
# NB: SANITIZER_FLAGS uses `=` (no colon) on purpose — `=` only fills when the var is UNSET, so an
# explicit EMPTY value (`--build-arg SANITIZER_FLAGS=`) is honored and builds with NO sanitizers
# (useful when you want the program's natural crash / full backtrace, not an ASan report). The other
# knobs use `:=` (default on empty too). MAYHEM_JOBS sets build parallelism (falls back to nproc).
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
# DEBUG_FLAGS carries DWARF debug info INDEPENDENTLY of the sanitizer off-switch (so an empty
# SANITIZER_FLAGS still yields DWARF symbols). DWARF MUST be < 4 (Mayhem triage can't read >=4); clang-19's
# plain `-g` emits DWARF-5, so `-gdwarf-3` is explicit. Apply $DEBUG_FLAGS to the fuzz/harness/standalone
# builds (NOT the test/oracle build). Rust/Go carry the same intent via their language flags below.
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${RUST_DEBUG_FLAGS:=-C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3}"
: "${GO_DEBUG_FLAGS:=-gcflags=all=-N -l}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
# COVERAGE_FLAGS: empty by default → no effect on the normal oracle build. Set it via the Dockerfile's
# `--build-arg COVERAGE_FLAGS="-fprofile-instr-generate -fcoverage-mapping"` to instrument the TEST
# build for source-coverage measurement (how much of the project the test suite actually exercises —
# a quality signal for the oracle; complements the anti-reward-hack sabotage check). APPEND it to the
# test build's compile+link flags in step 3 (NOT the fuzz build); after `test.sh` runs, merge with
# `llvm-profdata` and report with `llvm-cov`. Empty value is honored (`=`, not `:=`).
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS RUST_DEBUG_FLAGS GO_DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"

# sra-tools is a set of CLI tools over ncbi-vdb. Every target is a wrapped CLI tool fed a file, so
# both ncbi-vdb (the KAR/KDB/VDB readers) and sra-tools are compiled with the sanitizers and DWARF 3,
# but WITHOUT compile-time SanCov/AFL instrumentation: these are raw file-input targets, and Mayhem
# instruments and executes the plain sanitized ELF with its own engine. With -fsanitize=fuzzer-no-link
# every target failed Mayhem's smoke test ("does not seem to use the file input", 0 edges), the same
# failure savantenvs/dasm documents for compile-time instrumentation on a raw target.
VDB_SRC=/opt/toolchains/deps/ncbi-vdb-3.4.1/src
OUT="$SRC/mayhem/out"              # gitignored by mayhem/.gitignore
# ncbi-vdb/sra-tools dispatch through C vtables whose slots are cast function pointers; UBSan's
# `function` check fires on every call (kfs/directory.c, kfs/file.c); the schema AST downcasts
# (libs/schema/AST_Expr.cpp: vptr/object-size) and NULL+0 path arithmetic (vfs/path.c:
# pointer-overflow), memcpy(NULL,NULL,0) in klib/vector.c (nonnull-attribute), sign-bit shifts in
# vfs/remote-services.c (shift) and the trailing-array idiom in klib/pbstree-impl.c (bounds) fire on
# every run too, as do the packed KAR TOC reads (kfs/tocentry.c, klib/pbstree-impl.c: alignment) and
# kdb/wmetadatanode.c:1710 (null member access) on every latf-load run. Only these checks are
# relaxed; ASan and the rest of
# UBSan stay on and halting.
UBSAN_RELAX=""
case "$SANITIZER_FLAGS" in *undefined*) UBSAN_RELAX="-fno-sanitize=function,vptr,object-size,pointer-overflow,nonnull-attribute,shift,bounds,alignment,null" ;; esac
FLAGS="$SANITIZER_FLAGS $UBSAN_RELAX $DEBUG_FLAGS"
# lsan_off.c: leaks are not this fleet's bug class (SPEC §6.2 item 15); linked into every tool.
mkdir -p "$OUT"
$CC $SANITIZER_FLAGS $DEBUG_FLAGS -c "$SRC/mayhem/lsan_off.c" -o "$OUT/lsan_off.o"
LINK="$OUT/lsan_off.o"
COMMON=(-DCMAKE_BUILD_TYPE=Release
        "-DCMAKE_C_FLAGS=$FLAGS" "-DCMAKE_CXX_FLAGS=$FLAGS"
        "-DCMAKE_EXE_LINKER_FLAGS=$LINK" "-DCMAKE_SHARED_LINKER_FLAGS="
        -DCMAKE_DISABLE_FIND_PACKAGE_FLEX=ON -DCMAKE_DISABLE_FIND_PACKAGE_BISON=ON
        -DCMAKE_DISABLE_FIND_PACKAGE_Java=ON -DCMAKE_DISABLE_FIND_PACKAGE_Python3=ON)

# 1) ncbi-vdb (libraries only), out of tree.
cmake -S "$VDB_SRC" -B "$OUT/vdb" "${COMMON[@]}" -DLIBS_ONLY=ON
cmake --build "$OUT/vdb" -j"$MAYHEM_JOBS"

# 2) sra-tools: external tools + loaders + internal tools (copycat) + test tools.
cmake -S "$SRC" -B "$OUT/sra" "${COMMON[@]}" \
      -DVDB_LIBDIR="$OUT/vdb/lib" -DVDB_INCDIR="$VDB_SRC/interfaces" \
      -DTOOLS_ONLY=ON -DBUILD_TOOLS_LOADERS=ON -DBUILD_TOOLS_INTERNAL=ON -DBUILD_TOOLS_TEST_TOOLS=ON \
      -DNO_JAVA=ON
cmake --build "$OUT/sra" -j"$MAYHEM_JOBS"

# 3) Runtime config: loaders need the schema search path (the same kfg upstream's tests use).
mkdir -p "$OUT/cfg"
printf '/vdb/schema/paths = "%s:%s"\n' "$SRC/libs/schema" "$VDB_SRC/interfaces" > "$OUT/cfg/schema.kfg"
ls "$OUT/sra/bin"
