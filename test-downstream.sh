#!/usr/bin/env bash
# test-downstream.sh — Validate nanvix-zutil against downstream consumers.
#
# Builds a wheel from the current branch, resolves consumer repos from the
# local bare-repo / worktree layout, installs the wheel into a fresh venv per
# consumer, and runs setup / build / test.
#
# Supports two platforms:
#   linux   — runs directly via python3 + Docker (default on Linux/macOS)
#   windows — launches pwsh.exe from WSL to run on the Windows host
#
# Usage:
#   bash test-downstream.sh [options] [consumer...]
#
# Options:
#   --platform linux|windows|both   Platform to test (default: auto-detect)
#   --repos-root DIR                Local repos root (default: ~/repos/nanvix)
#   --win-repos-root DIR            Windows-side repos root for native NTFS perf
#                                   (default: /mnt/c/Users/$USER/repos/nanvix)
#   --force-fallback                Force dependency version fallback (exit 7)
#   --setup-only                    Only run setup (no Docker needed)
#   --skip-build                    Skip wheel build (reuse existing)
#   -h, --help                      Show this help
#
# Examples:
#   bash test-downstream.sh                            # Auto-detect, all consumers
#   bash test-downstream.sh --setup-only sqlite        # Setup only, sqlite
#   bash test-downstream.sh --force-fallback sqlite    # Test fallback reporting
#   bash test-downstream.sh --platform both            # Run on both platforms
#   bash test-downstream.sh --platform windows cpython # Windows only, cpython
#
# Requirements:
#   - Python 3.12+, git, gh (GitHub CLI), GH_TOKEN env var
#   - Docker (only for build/test phases, not needed with --setup-only)
#   - Windows mode: WSL with pwsh.exe accessible, Docker Desktop on host

set -euo pipefail

# --- Configuration -----------------------------------------------------------

ALL_CONSUMERS=(sqlite cpython)
ZUTILS_ROOT="$(pwd)"
REPOS_ROOT="${NANVIX_REPOS_ROOT:-$HOME/repos/nanvix}"
WIN_REPOS_ROOT="${NANVIX_WIN_REPOS_ROOT:-/mnt/c/Users/$USER/repos/nanvix}"

PLATFORM=""
SETUP_ONLY=false
SKIP_BUILD=false
FORCE_FALLBACK=false
CONSUMERS=()

# --- Parse args ---------------------------------------------------------------

while [[ $# -gt 0 ]]; do
    case "$1" in
    --platform)
        PLATFORM="$2"
        shift 2
        ;;
    --repos-root)
        REPOS_ROOT="$2"
        shift 2
        ;;
    --win-repos-root)
        WIN_REPOS_ROOT="$2"
        shift 2
        ;;
    --setup-only)
        SETUP_ONLY=true
        shift
        ;;
    --skip-build)
        SKIP_BUILD=true
        shift
        ;;
    --force-fallback)
        FORCE_FALLBACK=true
        SETUP_ONLY=true
        shift
        ;;
    --help | -h)
        head -35 "$0" | grep '^#' | sed 's/^# \?//'
        exit 0
        ;;
    *)
        CONSUMERS+=("$1")
        shift
        ;;
    esac
done

if [[ ${#CONSUMERS[@]} -eq 0 ]]; then
    CONSUMERS=("${ALL_CONSUMERS[@]}")
fi

# Auto-detect platform if not specified
if [[ -z "$PLATFORM" ]]; then
    if grep -qi microsoft /proc/version 2>/dev/null; then
        PLATFORM="windows"
    else
        PLATFORM="linux"
    fi
fi

# --- Helpers ------------------------------------------------------------------

log() { echo -e "\033[1;34m>>>\033[0m $*"; }
ok() { echo -e "\033[1;32m OK\033[0m $*"; }
fail() { echo -e "\033[1;31mFAIL\033[0m $*"; }

TOTAL_FAILED=0

# --- Wheel build (shared) ----------------------------------------------------

build_wheel() {
    local work_dir="$1"
    local wheel_dir="$work_dir/wheel"

    if [[ "$SKIP_BUILD" == true ]]; then
        WHEEL_FILE="$(find "$wheel_dir" -name '*.whl' -print -quit 2>/dev/null || true)"
        if [[ -z "$WHEEL_FILE" ]]; then
            fail "No wheel found in $wheel_dir. Run without --skip-build first."
            exit 1
        fi
        ok "Reusing: $(basename "$WHEEL_FILE")"
        return
    fi

    log "Building nanvix-zutil wheel from $ZUTILS_ROOT"
    mkdir -p "$wheel_dir"
    rm -f "$wheel_dir"/*.whl

    if command -v pip &>/dev/null; then
        pip wheel --no-deps --wheel-dir "$wheel_dir" "$ZUTILS_ROOT" 2>&1 | tail -3
    elif command -v uv &>/dev/null; then
        uv pip wheel --no-deps --wheel-dir "$wheel_dir" "$ZUTILS_ROOT" 2>&1 | tail -3
    else
        python3 -m pip wheel --no-deps --wheel-dir "$wheel_dir" "$ZUTILS_ROOT" 2>&1 | tail -3
    fi

    WHEEL_FILE="$(find "$wheel_dir" -name '*.whl' -print -quit)"
    if [[ -z "$WHEEL_FILE" ]]; then
        fail "Wheel build produced no .whl file"
        exit 1
    fi
    ok "Built: $(basename "$WHEEL_FILE")"
}

# --- Resolve local repos (bare-repo / worktree layout) -----------------------

# resolve_repo_dir <consumer> [repos_root]
#   Prints the worktree path for the consumer's default branch.
#   Creates the worktree if it doesn't exist yet.
#   Uses $REPOS_ROOT if repos_root is not provided.
resolve_repo_dir() {
    local consumer="$1"
    local repos_root="${2:-$REPOS_ROOT}"
    local bare_root="$repos_root/$consumer"

    if [[ ! -d "$bare_root" ]]; then
        fail "  $consumer: no repo at $bare_root"
        return 1
    fi

    # Look for an existing nanvix/v* worktree directory.
    local candidates
    candidates=("$bare_root"/nanvix/v*)
    if [[ -d "${candidates[0]}" ]]; then
        # Pick the last match (highest version by sort order).
        echo "${candidates[-1]}"
        return 0
    fi

    # No worktree yet — determine the default branch and create one.
    local default_ref
    default_ref=$(git -C "$bare_root" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null || true)
    default_ref="${default_ref#refs/remotes/origin/}"

    if [[ -z "$default_ref" ]]; then
        fail "  $consumer: no nanvix/v* worktree and cannot determine default branch"
        return 1
    fi

    local wt_dir="$bare_root/$default_ref"
    log "  $consumer: creating worktree for $default_ref"
    git -C "$bare_root" worktree add "$wt_dir" "$default_ref" 2>&1
    echo "$wt_dir"
}

# export_fallback_env <repo_dir>
#   Reads [dependencies] from nanvix.toml and exports
#   NANVIX_VERSION_<NAME>=<version>-nanvix-99.99.99 for each dep.
#   This forces resolve_release_with_fallback() to miss the exact tag
#   and fall back to the best available release.
export_fallback_env() {
    local repo_dir="$1"
    local manifest="$repo_dir/.nanvix/nanvix.toml"

    if [[ ! -f "$manifest" ]]; then
        fail "  No nanvix.toml at $manifest"
        return 1
    fi

    # Parse lines like: zlib = "1.3.1"
    # between [dependencies] and the next section header.
    local in_deps=false
    while IFS= read -r line; do
        if [[ "$line" =~ ^\[dependencies\] ]]; then
            in_deps=true
            continue
        fi
        if [[ "$line" =~ ^\[ ]]; then
            in_deps=false
            continue
        fi
        if $in_deps && [[ "$line" =~ ^([a-zA-Z0-9_-]+)[[:space:]]*=[[:space:]]*\"([^\"]+)\" ]]; then
            local name="${BASH_REMATCH[1]}"
            local version="${BASH_REMATCH[2]}"
            local env_key="NANVIX_VERSION_${name^^}"
            local env_val="${version}-nanvix-99.99.99"
            export "$env_key=$env_val"
            log "  $env_key=$env_val"
        fi
    done <"$manifest"
}

# =============================================================================
# Linux runner
# =============================================================================

run_linux() {
    local work_dir="${DOWNSTREAM_WORK_DIR:-/tmp/nanvix-downstream-test}"
    local failed=0
    local results=()

    log "=== Linux Downstream Test ==="
    build_wheel "$work_dir"

    echo ""
    log "Wheel: $WHEEL_FILE"
    log "Repos root: $REPOS_ROOT"
    log "Consumers: ${CONSUMERS[*]}"
    log "Setup only: $SETUP_ONLY"
    echo ""

    for consumer in "${CONSUMERS[@]}"; do
        log "--- Testing nanvix/$consumer ---"

        local repo_dir
        if ! repo_dir=$(resolve_repo_dir "$consumer"); then
            results+=("$consumer: FAIL (not found)")
            failed=$((failed + 1))
            continue
        fi
        log "  Using: $repo_dir"

        # Clean and recreate venv
        local venv_dir="$repo_dir/.nanvix/venv"
        [[ -d "$venv_dir" ]] && rm -rf "$venv_dir"

        log "  Creating venv and installing local wheel..."
        if ! python3 -m venv "$venv_dir" 2>&1; then
            fail "  $consumer: venv creation failed"
            results+=("$consumer: FAIL (venv)")
            failed=$((failed + 1))
            continue
        fi

        local venv_python="$venv_dir/bin/python"
        [[ ! -x "$venv_python" ]] && venv_python="$venv_dir/Scripts/python"

        if ! "$venv_python" -m pip install --quiet "$WHEEL_FILE" 2>&1; then
            "$venv_python" -m ensurepip --default-pip 2>/dev/null || true
            if ! "$venv_python" -m pip install --quiet "$WHEEL_FILE" 2>&1; then
                fail "  $consumer: wheel install failed"
                results+=("$consumer: FAIL (pip install)")
                failed=$((failed + 1))
                continue
            fi
        fi

        local ver
        ver=$("$venv_python" -c "import nanvix_zutil; print('OK')" 2>&1)
        log "  nanvix_zutil import: $ver"

        # Phase 1: setup
        local phases=""
        local setup_env=()
        if [[ "$FORCE_FALLBACK" == true ]]; then
            log "  Forcing dependency fallback..."
            # Clean cached artifacts so downloads are forced.
            rm -rf "$repo_dir/.nanvix/buildroot" "$repo_dir/.nanvix/cache"
            log "  Cleaned buildroot and cache"
            export_fallback_env "$repo_dir"
        fi
        log "  Running: nanvix-zutil setup"
        local setup_rc=0
        local setup_output
        setup_output=$(cd "$repo_dir" && "$venv_python" -m nanvix_zutil setup 2>&1) || setup_rc=$?
        echo "$setup_output"

        if [[ "$FORCE_FALLBACK" == true ]]; then
            # Detect fallback via exit code (base-class setup returns 7)
            # OR via log output (consumer overrides that do their own
            # fallback resolution log "fallback for" messages).
            local fallback_detected=false
            if [[ $setup_rc -eq 7 ]]; then
                fallback_detected=true
            elif echo "$setup_output" | grep -qi "fallback for"; then
                fallback_detected=true
            fi

            if [[ "$fallback_detected" == true ]]; then
                ok "  $consumer setup: fallback detected (exit $setup_rc)"
                results+=("$consumer: OK (fallback verified)")
            elif [[ $setup_rc -eq 0 ]]; then
                fail "  $consumer setup: no fallback detected (exit 0, no fallback log)"
                results+=("$consumer: FAIL (fallback not triggered)")
                failed=$((failed + 1))
            else
                fail "  $consumer setup: unexpected exit $setup_rc (no fallback log)"
                results+=("$consumer: FAIL (setup exit $setup_rc)")
                failed=$((failed + 1))
            fi
            continue
        fi

        if [[ $setup_rc -ne 0 ]]; then
            fail "  $consumer setup failed"
            results+=("$consumer: FAIL (setup)")
            failed=$((failed + 1))
            continue
        fi
        ok "  $consumer setup: OK"
        phases="setup"

        if [[ "$SETUP_ONLY" == true ]]; then
            log "  (skipping build/test — setup-only mode)"
            results+=("$consumer: OK ($phases)")
            continue
        fi

        if ! command -v docker &>/dev/null; then
            log "  Docker not available — skipping build/test"
            results+=("$consumer: OK ($phases, no docker)")
            continue
        fi

        # Phase 2: build
        log "  Running: nanvix-zutil --with-docker build"
        if (cd "$repo_dir" && "$venv_python" -m nanvix_zutil --with-docker build 2>&1); then
            ok "  $consumer build: OK"
            phases="$phases,build"
        else
            fail "  $consumer build failed"
            results+=("$consumer: FAIL (build)")
            failed=$((failed + 1))
            continue
        fi

        # Phase 3: test
        log "  Running: nanvix-zutil --with-docker test"
        if (cd "$repo_dir" && "$venv_python" -m nanvix_zutil --with-docker test 2>&1); then
            ok "  $consumer test: OK"
            phases="$phases,test"
        else
            fail "  $consumer test failed"
            results+=("$consumer: FAIL (test)")
            failed=$((failed + 1))
            continue
        fi

        results+=("$consumer: OK ($phases)")
    done

    echo ""
    log "=== Linux Results ==="
    for r in "${results[@]}"; do echo "  $r"; done
    echo ""

    if [[ $failed -gt 0 ]]; then
        fail "Linux: $failed consumer(s) FAILED"
    else
        ok "Linux: All consumers passed!"
    fi
    TOTAL_FAILED=$((TOTAL_FAILED + failed))
}

# =============================================================================
# Windows runner (via WSL → pwsh.exe)
# =============================================================================

run_windows() {
    local work_dir="/mnt/c/tmp/nanvix-downstream-test"

    log "=== Windows Downstream Test ==="
    log "Windows repos root: $WIN_REPOS_ROOT"
    build_wheel "$work_dir"

    # Resolve each consumer's repo path from the Windows-side repos root
    # and convert to Windows paths for native NTFS performance.
    local repo_dirs_win=()
    local valid_consumers=()
    for consumer in "${CONSUMERS[@]}"; do
        local repo_dir
        if ! repo_dir=$(resolve_repo_dir "$consumer" "$WIN_REPOS_ROOT"); then
            fail "  $consumer: skipping (not found)"
            continue
        fi
        log "  $consumer: $repo_dir"
        repo_dirs_win+=("$(wslpath -w "$repo_dir")")
        valid_consumers+=("$consumer")
    done

    if [[ ${#valid_consumers[@]} -eq 0 ]]; then
        fail "No consumers resolved — nothing to test"
        TOTAL_FAILED=$((TOTAL_FAILED + 1))
        return
    fi

    local wheel_win
    wheel_win=$(wslpath -w "$WHEEL_FILE")

    # Generate PowerShell test script
    local ps_script="$work_dir/run-tests.ps1"
    local results_file="$work_dir/results.json"
    local results_win
    results_win=$(wslpath -w "$results_file")

    # Copy the PowerShell script next to the bash script into the work dir.
    local ps_src
    ps_src="$(dirname "$(readlink -f "$0")")/test-downstream.ps1"
    local ps_script="$work_dir/run-tests.ps1"
    cp "$ps_src" "$ps_script"

    ok "Copied $ps_script"

    # Launch PowerShell
    log "Launching pwsh.exe..."
    log "Consumers: ${valid_consumers[*]}"
    log "Setup only: $SETUP_ONLY"
    echo ""

    local ps_script_win
    ps_script_win=$(wslpath -w "$ps_script")

    local setup_flag=""
    [[ "$SETUP_ONLY" == true ]] && setup_flag="-SetupOnly"

    local fallback_flag=""
    [[ "$FORCE_FALLBACK" == true ]] && fallback_flag="-ForceFallback"

    pwsh.exe -NoProfile -ExecutionPolicy Bypass -File "$ps_script_win" \
        -WheelPath "$wheel_win" \
        -Consumers "${valid_consumers[@]}" \
        -RepoPaths "${repo_dirs_win[@]}" \
        -ResultsFile "$results_win" \
        $setup_flag $fallback_flag

    local rc=$?
    echo ""
    if [[ $rc -eq 0 ]]; then
        ok "Windows: All consumers passed!"
    else
        fail "Windows: Some consumers failed. See $results_file"
        TOTAL_FAILED=$((TOTAL_FAILED + 1))
    fi
}

# =============================================================================
# Main dispatch
# =============================================================================

case "$PLATFORM" in
linux)
    run_linux
    ;;
windows)
    run_windows
    ;;
both)
    run_linux
    echo ""
    echo "================================================================"
    echo ""
    run_windows
    ;;
*)
    fail "Unknown platform: $PLATFORM (use linux, windows, or both)"
    exit 1
    ;;
esac

echo ""
if [[ $TOTAL_FAILED -gt 0 ]]; then
    fail "Overall: $TOTAL_FAILED failure(s)"
    exit 1
else
    ok "Overall: All platforms passed!"
    exit 0
fi
