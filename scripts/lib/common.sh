#!/bin/bash
# Shared logging and validation functions for the run_pyscenic_*.sh scripts.
# This file is meant to be sourced, not executed directly.

# Colors (automatically disabled when output isn't a terminal)
if [ -t 1 ]; then
    C_RED='\033[0;31m'; C_GREEN='\033[0;32m'; C_YELLOW='\033[0;33m'; C_BLUE='\033[0;34m'; C_RESET='\033[0m'
else
    C_RED=''; C_GREEN=''; C_YELLOW=''; C_BLUE=''; C_RESET=''
fi

log_info()  { echo -e "${C_BLUE}[INFO]${C_RESET} $*"; }
log_ok()    { echo -e "${C_GREEN}[ OK ]${C_RESET} $*"; }
log_warn()  { echo -e "${C_YELLOW}[WARN]${C_RESET} $*"; }
log_error() { echo -e "${C_RED}[FAIL]${C_RESET} $*" >&2; }

# require_file <path> <description>
# Returns 1 (without aborting the script) if the file doesn't exist or is empty.
require_file() {
    local path="$1" desc="$2"
    if [ -z "$path" ]; then
        log_error "$desc: empty path in CSV"
        return 1
    fi
    if [ ! -f "$path" ]; then
        log_error "$desc not found: $path"
        return 1
    fi
    if [ ! -s "$path" ]; then
        log_error "$desc is empty (0 bytes): $path"
        return 1
    fi
    return 0
}

# validate_csv_output <path> <header_lines> <col1> [col2 ...]
# Checks that the output file exists, isn't empty, and contains the expected
# columns in the header (substring match, order not required).
# header_lines is 1 for grn and 3 for ctx (pandas MultiIndex header).
# Returns the number of data rows (excluding header) via the global variable
# VALIDATE_NROWS. Exit code: 0 = has data, 1 = invalid file, 2 = valid header
# but no data rows (the caller decides whether that's an error).
validate_csv_output() {
    local path="$1" header_lines="$2"; shift 2
    local expected_cols=("$@")

    if [ ! -f "$path" ]; then
        log_error "output was not created: $path"
        return 1
    fi
    if [ ! -s "$path" ]; then
        log_error "output is empty (0 bytes): $path"
        return 1
    fi

    local header
    header=$(head -n "$header_lines" "$path")
    local col
    for col in "${expected_cols[@]}"; do
        if [[ "$header" != *"$col"* ]]; then
            log_error "expected column '$col' not found at the start of $path"
            return 1
        fi
    done

    VALIDATE_NROWS=$(( $(wc -l < "$path") - header_lines ))
    if [ "$VALIDATE_NROWS" -le 0 ]; then
        VALIDATE_NROWS=0
        return 2
    fi
    return 0
}

# Lines matched here are dropped from the LIVE terminal stream only — the
# full, unfiltered output always still goes to the log file. These are
# warnings that pyscenic/ctxcore print identically on every single run
# (dependency deprecation notices, a static note about correlation
# calculation) and add nothing after you've seen them once, but get very
# repetitive across many rows in a CSV.
NOISY_LIVE_PATTERN='pkg_resources is deprecated|from pkg_resources import|Note on correlation calculation|Previously, the default was to calculate|current default is now to use all cells|The original settings can be retained|Dropout masking is currently set to'

# run_and_log <log_file> -- <command...>
# Runs the command, saving stdout+stderr to the log file. By default also
# streams live to the terminal (filtering out NOISY_LIVE_PATTERN from what's
# shown live, not from the log file), and returns the command's exit code
# (deliberately not using 'set -e' here — the caller decides what to do on
# failure). The command gets an empty stdin: the calling scripts read their
# CSV through stdin, so a command reading it would swallow the next rows.
#
# Streaming live matters here: with --mode dask_multiprocessing, "pyscenic
# ctx" already prints a real percentage progress bar (dask.diagnostics.
# ProgressBar) to stdout, and "pyscenic grn" prints milestone messages
# ("Loading expression matrix.", "Inferring regulatory networks.", ...) —
# both were previously hidden until the run finished because output went
# only to the log file.
#
# Set QUIET=1 (see --quiet in the calling scripts) to go back to the old
# behavior: no live output at all, only the log file — useful for
# unattended runs (nohup/cron) where nobody is watching the terminal.
run_and_log() {
    local logfile="$1"; shift
    if [ "$1" == "--" ]; then shift; fi
    local start_ts end_ts
    RUN_STARTED_AT=$(date -Iseconds)
    start_ts=$(date +%s)
    if [ "${QUIET:-0}" -eq 1 ]; then
        "$@" > "$logfile" 2>&1 < /dev/null
        local rc=$?
    else
        "$@" 2>&1 < /dev/null | tee "$logfile" | grep -Ev "$NOISY_LIVE_PATTERN"
        local rc=${PIPESTATUS[0]}
    fi
    end_ts=$(date +%s)
    RUN_FINISHED_AT=$(date -Iseconds)
    RUN_ELAPSED_SECONDS=$(( end_ts - start_ts ))
    return $rc
}

# pyscenic_preflight
# Confirms 'pyscenic' actually starts before a (possibly days-long) batch, so
# a broken environment fails once, up front, instead of on every CSV row.
#
# Also sets PYSCENIC_ENV, the prefix every pyscenic call must be run with.
# It preloads the conda environment's own libstdc++: pip-installed
# numba/llvmlite otherwise load the SYSTEM one first, and on machines where
# that is older, ICU (via sqlite3/loompy) then dies with "CXXABI_1.3.15 not
# found". The path comes from the pyscenic binary itself rather than from
# conda's activate.d hook, so it doesn't depend on how the shell was set up.
PYSCENIC_ENV=(env)
pyscenic_preflight() {
    local bin lib output
    if ! bin=$(command -v pyscenic); then
        log_error "'pyscenic' not found on PATH. Run 'conda activate scenic' first."
        return 1
    fi

    lib="$(dirname "$(dirname "$bin")")/lib/libstdc++.so.6"
    if [ -e "$lib" ]; then
        PYSCENIC_ENV=(env "LD_PRELOAD=$lib${LD_PRELOAD:+:$LD_PRELOAD}")
    fi

    log_info "Checking that pyscenic starts ($bin)..."
    if ! output=$("${PYSCENIC_ENV[@]}" pyscenic --help 2>&1 < /dev/null); then
        log_error "pyscenic can't start, so no run was attempted. Last lines of the error:"
        tail -n 5 <<< "$output" >&2
        if [[ "$output" == *CXXABI* || "$output" == *GLIBCXX* ]]; then
            log_error "This is a libstdc++ conflict. Re-run scripts/install/install_pyscenic_pycistarget.sh to repair the environment."
        else
            log_error "Run scripts/install/verify_installation.sh to diagnose the environment."
        fi
        return 1
    fi
    return 0
}

# nproc_check <num_workers>
# Only warns (doesn't block) if num_workers exceeds the cores available.
nproc_check() {
    local requested="$1"
    local available
    available=$(nproc 2>/dev/null || echo "?")
    if [ "$available" != "?" ] && [ "$requested" -gt "$available" ]; then
        log_warn "num_workers=$requested is higher than the $available cores available on this machine"
    fi
}

# file_size_bytes <path>
# Prints the file size in bytes, or 0 if the file doesn't exist. Used for
# the lightweight telemetry in the summary CSVs and per-run metadata JSON.
file_size_bytes() {
    local path="$1"
    if [ -f "$path" ]; then
        stat -c%s "$path" 2>/dev/null || wc -c < "$path"
    else
        echo 0
    fi
}

# json_escape <string>
# Minimal JSON string escaping (backslashes and double quotes — enough for
# the paths/hostnames/commands we actually put in the metadata files).
json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '%s' "$s"
}

# json_field <key> <value>
# Prints one '"key":value' pair. Numeric-looking values are written
# unquoted; everything else is quoted and escaped.
json_field() {
    if [[ "$2" =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; then
        printf '"%s":%s' "$1" "$2"
    else
        printf '"%s":"%s"' "$1" "$(json_escape "$2")"
    fi
}

# metadata_has <json> <key> <value>
# True if the metadata has exactly this value for this key.
metadata_has() {
    local field
    field=$(json_field "$2" "$3")
    [[ "$1" == *"$field,"* || "$1" == *"$field}"* ]]
}

# metadata_get <json> <key>
# Prints the value of a key, or nothing if it isn't there.
metadata_get() {
    sed -nE "s/.*[{,]\"$2\":\"?([^\",}]*).*/\1/p" <<< "$1"
}

# file_sha256 <path>
# Sets FILE_SHA256 to the checksum of a file's content. Each file is read
# only once per batch, unless it changes in the meantime.
declare -A SHA256_CACHE=()
file_sha256() {
    local key
    key="$1|$(stat -Lc '%s|%Y|%i' "$1")"
    if [ -z "${SHA256_CACHE[$key]:-}" ]; then
        SHA256_CACHE[$key]=$(sha256sum < "$1" | cut -d' ' -f1)
    fi
    FILE_SHA256="${SHA256_CACHE[$key]}"
}

# partial_path <output_path>
# Where pyscenic writes while it runs. The file only gets its final name once
# the run succeeded, so a file at output_path is always a complete one.
partial_path() {
    echo "$(dirname "$1")/.partial_$(basename "$1")"
}

# lock_run <lock_file> / unlock_run
# Keeps two processes from working on the same run. The system releases the
# lock by itself if the process dies.
lock_run() {
    exec {LOCK_FD}> "$1"
    if ! flock -n "$LOCK_FD"; then
        exec {LOCK_FD}>&-
        return 1
    fi
}
unlock_run() {
    exec {LOCK_FD}>&-
}

# check_existing_output <run_id> <json_path> <output_path> [<key> <value> ...]
# Decides what to do with an output that already exists, by comparing what
# affects the result (parameters, and checksums of the input files) with what
# is recorded in its metadata.
# Exit code: 0 = same parameters and data, skip it; 1 = produced with other
# ones, don't touch it; 2 = left by a failed/interrupted run, redo it.
check_existing_output() {
    local run_id="$1" json_path="$2" output_path="$3"; shift 3
    local meta="" old changed=0
    [ -f "$json_path" ] && meta=$(< "$json_path")

    if [[ "$meta" == *'"status":"RUNNING"'* || "$meta" == *'"status":"FAIL'* ]]; then
        log_warn "[$run_id] the previous run failed or was interrupted, redoing it: $output_path"
        return 2
    fi
    if ! metadata_has "$meta" output_path "$output_path" || [[ "$meta" != *'_sha256":'* ]]; then
        log_warn "[$run_id] output already exists, skipping, but there's no record of the parameters and data that produced it (use --force to reprocess): $output_path"
        return 0
    fi
    while [ "$#" -ge 2 ]; do
        if ! metadata_has "$meta" "$1" "$2"; then
            old=$(metadata_get "$meta" "$1")
            if [[ "$1" == *_sha256 ]]; then
                log_error "[$run_id] the content of the ${1%_sha256} file changed since the existing output was produced"
            else
                log_error "[$run_id] existing output was produced with $1='$old', but the config asks for '$2'"
            fi
            changed=1
        fi
        shift 2
    done
    if [ "$changed" -eq 1 ]; then
        log_error "[$run_id] kept as is: $output_path. Use another --run-id to keep both results, or --force to replace it."
        return 1
    fi
    log_warn "[$run_id] output already exists, skipping (use --force to reprocess): $output_path"
    return 0
}

# write_run_metadata_json <json_path> <key1> <value1> [<key2> <value2> ...]
# Writes a small JSON object of run metadata (parameters, timestamps,
# output size, etc.) next to the log file, for later programmatic analysis
# (e.g. aggregating stats across many replicates).
write_run_metadata_json() {
    local json_path="$1"; shift
    local out="{" first=1
    while [ "$#" -ge 2 ]; do
        [ "$first" -eq 1 ] && first=0 || out+=","
        out+="$(json_field "$1" "$2")"
        shift 2
    done
    out+="}"
    printf '%s\n' "$out" > "$json_path"
}