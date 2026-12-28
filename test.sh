#!/bin/bash
#
# test.sh — render every stub, build it, run it, and prove the languages agree.
#
# Three things are checked, in order of how badly they fail:
#
#   1. Every file `stubs.json` names exists, and no stub file is missing from
#      the contract. A stub an implementation cannot find is a scaffold that
#      silently produces an incomplete project.
#   2. Every stub BUILDS and RUNS. `manifest` is the subcommand the host itself
#      calls (capdag dev install reads it), so a stub that cannot answer it is
#      not installable.
#   3. Every stub's manifest is BYTE-IDENTICAL to the others'. This is the
#      parity contract: the languages implement one cap, and a difference here
#      is a mirror whose cap builder or URN canonicalization has drifted.
#
# A language whose toolchain is absent is SKIPPED and named in the summary —
# never silently passed, because "nothing ran" and "everything passed" must not
# look the same.
#
# Usage: ./test.sh [--prepare] [language]...   (default: every language in stubs.json)
#
#   --prepare  Render and BUILD every stub, then stop — no assertions past the
#              build. A cold stub build compiles the whole capdag dependency
#              tree (~7 minutes), which overran the harness's test timeout and
#              killed the run mid-compile. The harness runs this as the suite's
#              BUILD step, which is uncapped, so the test step that follows
#              starts with a warm cache and only has to assert.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=localize-deps.sh
source "$ROOT/localize-deps.sh"
NAME="stubcheck"          # the project name every stub is rendered under

if [[ -t 1 ]]; then
    RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'; DIM=$'\033[2m'; NC=$'\033[0m'
else
    RED=""; GREEN=""; YELLOW=""; DIM=""; NC=""
fi

PASS=0; FAIL=0; SKIPPED=()
ok()   { PASS=$((PASS + 1)); echo "  ${GREEN}ok${NC}   — $1"; }
bad()  { FAIL=$((FAIL + 1)); echo "  ${RED}FAIL${NC} — $1"; }
skip() { SKIPPED+=("$1"); echo "  ${DIM}skip — $1${NC}"; }

# The interpreter this script itself runs, for reading stubs.json and the
# manifests. PYTHON is what the build tool exports; falling back to python3 is
# for running this standalone.
#
# The name `python3` is not assumed to exist. On Windows it does not: the
# harness bootstrap there reports "fingerprinting with py", and MSYS2's login
# shell carries no `python3` at all — so a bare `command -v python3` reported
# "python3 is required" on a machine that had Python all along, and both stub
# suites failed before running a single check.
PY="${PYTHON:-}"
if [ -z "$PY" ]; then
    # `py` is Windows's launcher and the name that actually exists there —
    # the harness bootstrap resolves `py -3` then `python`, and never
    # `python3`. Tried last so a POSIX machine still prefers its own names.
    for candidate in python3 python py; do
        if command -v "$candidate" >/dev/null 2>&1 \
           && "$candidate" -c "import sys; sys.exit(0 if sys.version_info[0] == 3 else 1)" >/dev/null 2>&1; then
            PY="$candidate"; break
        fi
    done
fi
if [ -z "$PY" ] || ! "$PY" -c "import sys" >/dev/null 2>&1; then
    echo "no usable Python 3 to read stubs.json: \$PYTHON is '${PYTHON:-unset}' \
and none of python3, python or py runs from here" >&2
    exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Each stub is rendered into a fresh temp directory, so a compiled language
# rebuilds its whole dependency tree every run — for Rust that is the entire
# capdag crate, ~7 minutes cold, which overran the suite timeout on macOS and
# killed the run mid-build.
#
# Point the compilers at a cache that OUTLIVES the temp dir. The stub is still
# built from scratch as a project; only its dependencies are reused, and the
# build is proving nothing about those.
#
# Under MachineFabric the caller passes STUB_BUILD_DIR rooted in its build
# tree, so the artifacts land where that tree keeps them. Standalone — a clone of just this repo — there is no such tree, so the
# cache goes beside the checkout rather than into a shared temp directory that
# another checkout could collide with.
STUB_CACHE="${STUB_BUILD_DIR:-$ROOT/.build-cache}"
mkdir -p "$STUB_CACHE"
#
# The cache is reached through a SYMLINK at the project's own `target/`: the
# contract declares the entry as `target/release/<name>`, the path the host
# launches, and its build command names that directory (`--target-dir target`),
# so the build puts it there under any cargo.
STUB_CARGO_CACHE="$STUB_CACHE/cargo"
mkdir -p "$STUB_CARGO_CACHE"
# Swift has the same problem and takes the same treatment: its declared entry is
# `.build/release/<name>`, so the cache is reached through a symlink at `.build`.
STUB_SWIFT_CACHE="$STUB_CACHE/swift"
mkdir -p "$STUB_SWIFT_CACHE"

# jq is not assumed; stubs.json is read through the resolved interpreter,
# which the Python stub's own toolchain needs anyway.
# Python opens stdout in TEXT mode, which on Windows turns every \n into
# \r\n. Those carriage returns then travel into shell variables: `case
# "python\r"` matches none of the language patterns and fell through to "no
# toolchain known for 'python'", and `comm` reported the same fifteen files as
# both declared-but-absent and present-but-undeclared, because one side had
# the \r and the other did not.
#
# So the interpreter is told to end lines with \n on every platform. Done
# here, at the one place these values are produced, rather than by stripping
# \r from each caller.
CONTRACT_PRELUDE='import sys; sys.stdout.reconfigure(newline="\n")
'
contract() { "$PY" -c "$CONTRACT_PRELUDE$1" "$ROOT/stubs.json" "${@:2}"; }

# macOS ships bash 3.2, which has neither `mapfile` nor `declare -A` nor
# `${var^^}`. This file must run on the same machine the stubs are tested on.
PREPARE=false
REQUESTED=()
for arg in "$@"; do
    case "$arg" in
        --prepare) PREPARE=true ;;
        -*)        echo "unknown argument: $arg" >&2; exit 2 ;;
        *)         REQUESTED+=("$arg") ;;
    esac
done

LANGUAGES=(${REQUESTED[@]+"${REQUESTED[@]}"})
if [[ ${#LANGUAGES[@]} -eq 0 ]]; then
    # Unquoted on purpose: language names are identifiers with no whitespace,
    # and TEST "CONTRACT" above fails if stubs.json ever disagrees.
    LANGUAGES=($(contract '
import json,sys
print("\n".join(json.load(open(sys.argv[1]))["languages"]))'))
fi

PLACEHOLDER=$(contract '
import json,sys
print(json.load(open(sys.argv[1]))["placeholder"])')

# ---------------------------------------------------------------------------
# 1. The contract covers exactly the files on disk.
# ---------------------------------------------------------------------------
echo "CONTRACT — stubs.json names every stub file, and only files that exist"
# LC_ALL=C on both sides: `comm` compares byte-wise, so a locale-collated sort
# feeds it input it considers unsorted and it reports nonsense.
declared=$(contract '
import json,sys
c=json.load(open(sys.argv[1]))
for lang in c["languages"].values():
    for f in lang["files"]:
        print(f["source"])' | LC_ALL=C sort)
# `*.wstemplate` files are SOURCES for the stubs beside them, not stubs
# themselves: `wsb` renders each one over its declared counterpart to stamp the
# runtime version pins, so the rendered file is what stubs.json declares and
# what a scaffolder writes. Counting the template as an undeclared stub would
# report the mechanism that keeps the pins honest as a defect.
on_disk=$(cd "$ROOT" && find stubs -type f ! -name '*.wstemplate' | LC_ALL=C sort)
missing=$(LC_ALL=C comm -23 <(echo "$declared") <(echo "$on_disk"))
extra=$(LC_ALL=C comm -13 <(echo "$declared") <(echo "$on_disk"))
if [[ -z "$missing" ]]; then ok "every declared file exists"
else bad "declared but absent: $(echo "$missing" | tr '\n' ' ')"; fi
if [[ -z "$extra" ]]; then ok "every file on disk is declared"
else bad "present but undeclared (an implementation would never write it): $(echo "$extra" | tr '\n' ' ')"; fi

# The Rust stub's `.cargo/config.toml` pins the fabric manifest and the
# cartridge registry regime the capdag it depends on is built against. Those
# are the workspace's own pins; a stub that disagrees scaffolds a cartridge
# that asks for a fabric or a registry its capdag does not speak.
WORKSPACE_ROOT="$(cd "$ROOT/../.." && pwd)"
for pin in "MFR_FABRIC_MANIFEST_VERSION fabric/manifest-version.txt" \
           "MFR_CARTRIDGE_REGISTRY_VERSION schemas/cartridge-registry/registry-version.txt"; do
    set -- $pin
    want=$(tr -d '[:space:]' < "$WORKSPACE_ROOT/$2")
    have=$(grep -E "^$1 = \"[0-9]+\"$" "$ROOT/stubs/rust/cargo-config.toml" | grep -oE '[0-9]+')
    if [[ -n "$want" && "$have" == "$want" ]]; then ok "rust: $1 is the workspace's ($want)"
    else bad "rust: $1 is '${have}' in stubs/rust/cargo-config.toml, and $2 says '${want}'"; fi
done

# ---------------------------------------------------------------------------
# 2 + 3. Render, build, run, compare.
# ---------------------------------------------------------------------------
MANIFEST_LANGS=()

render() {   # render <language> <target-dir>
    local lang="$1" target="$2"
    contract '
import json,os,stat,sys
contract_path, lang, target, name = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
c = json.load(open(contract_path))
ph = c["placeholder"]
root = os.path.dirname(os.path.abspath(contract_path))
for f in c["languages"][lang]["files"]:
    dest = os.path.join(target, f["dest"].replace(ph, name))
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    body = open(os.path.join(root, f["source"]), encoding="utf-8").read().replace(ph, name)
    open(dest, "w", encoding="utf-8").write(body)
    if f["executable"]:
        os.chmod(dest, os.stat(dest).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
' "$lang" "$target" "$NAME"
}

entry_of() { contract '
import json,sys
c=json.load(open(sys.argv[1]))
print(c["languages"][sys.argv[2]]["entry"].replace(c["placeholder"], sys.argv[3]))' "$1" "$NAME"; }

build_cmds_of() { contract '
import json,sys
c=json.load(open(sys.argv[1]))
for cmd in c["languages"][sys.argv[2]]["build"]:
    print(cmd.replace(c["placeholder"], sys.argv[3]))' "$1" "$NAME"; }

# The interpreter the Python stub is rendered against: the same one resolved
# above. The build tool exports PYTHON, which is the project's environment and
# the one that has the `capdag` runtime.
#
# Without this the stub would be run by whatever `python3` is first on PATH —
# on macOS /usr/bin/python3, which has no cartridge runtime and never will, so
# the stub would be reported broken because of the caller's PATH.
STUB_PYTHON="$PY"

toolchain_for() {
    case "$1" in
        python) echo "$STUB_PYTHON" ;;
        go)     echo go ;;
        rust)   echo cargo ;;
        swift)  echo swift ;;
        *)      echo "" ;;
    esac
}

# Probe the exact driver the build will invoke, not a sibling that may be
# independently healthy: `swift --version` answers happily on a swiftly install
# whose `swift-build` cannot load its shared libraries, and `swift build` is what
# the stub actually runs. A toolchain that cannot start is an absent toolchain,
# not a capdag defect, so it must skip rather than fail.
toolchain_runs() {   # toolchain_runs <tool>
    command -v "$1" >/dev/null 2>&1 || return 1
    case "$1" in
        go)     go version >/dev/null 2>&1 ;;
        swift)  swift build --help >/dev/null 2>&1 ;;
        cargo)  cargo --version >/dev/null 2>&1 ;;
        *)      "$1" --version >/dev/null 2>&1 ;;
    esac
}

# What this stub imports, and how to get it — printed on any failure, because
# "No module named 'capdag'" and "unknown revision v1.333.2790" both mean the
# same thing (the runtime is not resolvable here) and neither says so.
runtime_hint() {
    local lang="$1"
    contract '
import json,sys
c=json.load(open(sys.argv[1]))
r=c["languages"][sys.argv[2]]["runtime"]
setup=c["languages"][sys.argv[2]]["setup"]["unix"]
print("        runtime: %s from %s — installed by %s" % (r["package"], r["registry"], "; ".join(setup) if setup else "the build"))' "$lang"
}

for lang in "${LANGUAGES[@]}"; do
    echo "$(printf '%s' "$lang" | tr '[:lower:]' '[:upper:]') — renders, builds, runs, and answers \`manifest\`"

    tool=$(toolchain_for "$lang")
    if [[ -z "$tool" ]]; then
        bad "no toolchain known for '$lang' — add it to toolchain_for() before adding the stub"
        continue
    fi
    if ! toolchain_runs "$tool"; then
        skip "$lang ($tool not installed, or its toolchain cannot start)"
        continue
    fi

    dir="$WORK/$lang/$NAME"
    mkdir -p "$dir"
    if ! render "$lang" "$dir"; then
        bad "$lang: rendering failed"
        continue
    fi
    ok "$lang: renders"

    if grep -rqF "$PLACEHOLDER" "$dir"; then
        bad "$lang: the rendered project still contains $PLACEHOLDER"
    else
        ok "$lang: no placeholder survives rendering"
    fi

    # Build against the sibling WORKING COPIES, not the release the stub pins
    # (which this checkout has not tagged yet) — see localize-deps.sh. After
    # the byte checks above: what a scaffolder writes was already judged.
    if ! localize_stub_deps "$lang" "$dir" "$(dirname "$ROOT")"; then
        bad "$lang: could not point the rendered project at the working copies"
        continue
    fi

    # Reuse the compiled dependency tree across runs (see STUB_CACHE above).
    [[ "$lang" == "rust" ]]  && ln -sfn "$STUB_CARGO_CACHE" "$dir/target"
    if [[ "$lang" == "swift" ]]; then
        ln -sfn "$STUB_SWIFT_CACHE" "$dir/.build"
        # The clang MODULE cache is the one part that cannot be shared, and it
        # lives inside the scratch directory the symlink above reuses.
        #
        # A `.pcm` records the module-cache path it was compiled under, and
        # clang refuses one whose recorded path is not the current one. Each
        # run builds in a fresh `mktemp -d`, so every run after the first was
        # handed modules stamped with the PREVIOUS run's temp directory:
        #
        #   error: precompiled file '…/tmp.RdJ…/ModuleCache/…_AvailabilityInternal-….pcm'
        #   was compiled with module cache path '…/tmp.roW…/ModuleCache/…'
        #
        # and the failure surfaced three modules deep, as `could not build
        # module '_DarwinFoundation1'` — which reads like a broken SDK.
        #
        # Removed rather than moved out of the shared tree: it is a CACHE, the
        # dependency objects beside it are what makes reuse worth having, and
        # rebuilding the system modules costs seconds against the minutes those
        # objects save.
        rm -rf "$STUB_SWIFT_CACHE"/*/*/ModuleCache "$STUB_SWIFT_CACHE"/*/*/*/ModuleCache
        # SwiftPM's record of what it resolved is the other part. It names each
        # binary dependency (lungo-swift's LungoRuntime.xcframework) by an
        # absolute path through the project it was resolved in, and that project
        # was a temp directory that is gone: `There is no XCFramework found at
        # '…/tmp.ghtG…/.build/artifacts/…'`. Without the record SwiftPM resolves
        # again, from the checkouts and objects it keeps beside it.
        rm -f "$STUB_SWIFT_CACHE/workspace-state.json"
    fi

    build_failed=false
    while IFS= read -r cmd; do
        [[ -n "$cmd" ]] || continue
        if ! ( cd "$dir" && eval "$cmd" ) >"$WORK/$lang.build.log" 2>&1; then
            bad "$lang: build step failed: $cmd"
            # The LAST lines, not the first. A compiler reports progress and
            # then says what went wrong, so `head` showed fifteen lines of
            # "Compiling …" and cut off the error every time — every Swift
            # failure here read as a build that simply stopped.
            sed 's/^/        /' "$WORK/$lang.build.log" | tail -25
            runtime_hint "$lang"
            build_failed=true
            break
        fi
    done < <(build_cmds_of "$lang")
    [[ "$build_failed" == true ]] && continue

    if [[ "$PREPARE" == true ]]; then
        # The point of this pass is the compile that just happened; the caches
        # it filled are what the test pass will reuse.
        ok "$lang: dependencies compiled"
        continue
    fi

    entry="$dir/$(entry_of "$lang")"
    if [[ ! -x "$entry" ]]; then
        bad "$lang: entry '$(entry_of "$lang")' is missing or not executable after the build"
        continue
    fi
    ok "$lang: builds an executable entry"

    # For an interpreted entry the shebang would pick its own interpreter,
    # which is not necessarily the one this run is testing.
    run_entry() {   # run_entry <dir> <args...>
        local d="$1"; shift
        if [[ "$lang" == "python" ]]; then
            ( cd "$d" && "$STUB_PYTHON" "./$(entry_of "$lang")" "$@" )
        else
            ( cd "$d" && "./$(entry_of "$lang")" "$@" )
        fi
    }

    if ! run_entry "$dir" manifest >"$WORK/$lang.manifest.json" 2>"$WORK/$lang.manifest.err"; then
        bad "$lang: \`manifest\` failed"
        sed 's/^/        /' "$WORK/$lang.manifest.err" | head -10
        runtime_hint "$lang"
        continue
    fi
    if ! "$PY" -c "import json,sys; json.load(open(sys.argv[1]))" "$WORK/$lang.manifest.json" 2>/dev/null; then
        bad "$lang: \`manifest\` did not print valid JSON"
        continue
    fi
    ok "$lang: \`manifest\` prints valid JSON"
    MANIFEST_LANGS+=("$lang")

    # The cap must be REACHED — the entry must dispatch to the registered
    # handler, not fail before it on a bad alias or an unparsed manifest.
    #
    # These stubs delegate the judgment to a model cartridge over a PEER CALL,
    # and peer calls are routed by the capdag host. Run directly, the entry has
    # no host, so the handler is reached and then fails there with the peer
    # error. That precise failure is the assertion: it proves dispatch worked
    # AND that the cartridge is honestly refusing rather than inventing an
    # answer. Real end-to-end inference belongs to a scenario with a host and a
    # model, not to a contract test that must stay fast and offline.
    out=$( echo "I love this" | run_entry "$dir" "$NAME" 2>&1 )
    if grep -qi "peer" <<<"$out"; then
        ok "$lang: the cap is reached, and refuses without a host (peer call unrouted)"
    elif [[ "$out" == "positive" ]]; then
        # A host WAS present (the suite is running inside one). The delegation
        # then really ran, which is a stronger result than the offline case.
        ok "$lang: the cap runs against a live host (\"I love this\" -> positive)"
    else
        # The LAST lines, not the first 200 characters.
        #
        # A traceback puts the exception on its final line and the frames above
        # it; `${out:0:200}` showed the header and two file paths, cut off at
        # "Traceback (most recent call last):" — the one part that says nothing
        # about what went wrong. This failure was undiagnosable from a Windows
        # log for exactly that reason.
        bad "$lang: expected the peer call to be reported as unroutable without a host, got:"
        printf '%s\n' "$out" | tail -12 | sed 's/^/        /' >&2
    fi
done

# ---------------------------------------------------------------------------
# The parity contract.
# ---------------------------------------------------------------------------
if [[ "$PREPARE" == true ]]; then
    echo
    echo "prepared: ${LANGUAGES[*]} — $PASS built, $FAIL failed"
    if [[ ${#SKIPPED[@]} -gt 0 ]]; then
        echo "${YELLOW}skipped: ${SKIPPED[*]}${NC}"
    fi
    [[ "$FAIL" -eq 0 ]] || exit 1
    exit 0
fi

echo "PARITY — every language's manifest is identical"
compared=(${MANIFEST_LANGS[@]+"${MANIFEST_LANGS[@]}"})
if [[ ${#compared[@]} -lt 2 ]]; then
    # One manifest compares equal to itself trivially. Say that no comparison
    # happened rather than print a green line that means nothing.
    bad "only ${#compared[@]} language(s) produced a manifest — parity was NOT tested"
else
    base="${compared[0]}"
    for other in "${compared[@]:1}"; do
        if "$PY" -c '
import json,sys
a=json.load(open(sys.argv[1])); b=json.load(open(sys.argv[2]))
sys.exit(0 if a==b else 1)' "$WORK/$base.manifest.json" "$WORK/$other.manifest.json"; then
            ok "$base and $other agree"
        else
            bad "$base and $other disagree:"
            "$PY" -c '
import json,sys
def flat(d,p=""):
    out={}
    if isinstance(d,dict):
        for k,v in d.items(): out.update(flat(v,f"{p}.{k}"))
    elif isinstance(d,list):
        for i,v in enumerate(d): out.update(flat(v,f"{p}[{i}]"))
    else: out[p]=d
    return out
a=flat(json.load(open(sys.argv[1]))); b=flat(json.load(open(sys.argv[2])))
for k in sorted(set(a)|set(b)):
    if a.get(k)!=b.get(k):
        print(f"        {k}\n          {sys.argv[3]}={a.get(k)!r}\n          {sys.argv[4]}={b.get(k)!r}")
' "$WORK/$base.manifest.json" "$WORK/$other.manifest.json" "$base" "$other"
        fi
    done
fi

echo
echo "capdag stub cartridges: $PASS passed, $FAIL failed"
if [[ ${#SKIPPED[@]} -gt 0 ]]; then
    echo "${YELLOW}skipped: ${SKIPPED[*]}${NC}  (a skipped language was NOT verified)"
fi
[[ "$FAIL" -eq 0 ]] || exit 1
