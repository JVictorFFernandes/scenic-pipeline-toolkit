#!/bin/bash
#
# Runs "pyscenic ctx" for each row of a configuration CSV (one TF per row),
# with input/output validation, per-run logging, and a final summary.
#
# Usage:
#   bash scripts/run_pyscenic_ctx.sh <config.csv> [--dry-run] [--force] [--quiet]
#
#   config.csv   path to the CSV (generate it with scripts/generate_configs.py,
#                don't hand-write it)
#   --dry-run    only validate paths and print the command, without calling pyscenic
#   --force      reprocess runs even if output_path already exists
#   --quiet      don't stream pyscenic's output live, only the log file (good for nohup/cron)
#
# Expected CSV (with header), columns:
#   run_id,tf_name,adj_path,feather_path,tbl_path,loom_path,nes_threshold,mode,num_workers,output_path
#
set -uo pipefail  # no -e: each CSV row is handled individually

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/common.sh"

CONFIG_CSV=""
DRY_RUN=0
FORCE=0
QUIET=0

for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        --force) FORCE=1 ;;
        --quiet) QUIET=1 ;;
        *.csv) CONFIG_CSV="$arg" ;;
        *) log_error "unknown argument: $arg"; exit 2 ;;
    esac
done

if [ -z "$CONFIG_CSV" ]; then
    log_error "missing the config CSV. Usage: bash scripts/run_pyscenic_ctx.sh <config.csv> (generate_configs.py prints the exact command)"
    exit 2
fi
if [ ! -f "$CONFIG_CSV" ]; then
    log_error "config file not found: $CONFIG_CSV"
    exit 2
fi

# Skipped on --dry-run, which must work without pyscenic installed.
if [ "$DRY_RUN" -eq 0 ] && ! pyscenic_preflight; then
    exit 2
fi

# generate_configs.py writes CSVs into .../<project>/<cell-line>/configs/;
# logs go into .../<project>/<cell-line>/logs/, a sibling of that configs/
# folder (not one global logs/) — so everything about one project/cell-line
# (its configs, its outputs, and what happened when it ran) stays together.
# A CSV that isn't inside a configs/ folder (e.g. artifacts/examples/*.csv,
# the smoke test) falls back to a logs/ folder right next to it instead.
CSV_DIR="$(dirname "$CONFIG_CSV")"
if [ "$(basename "$CSV_DIR")" = "configs" ]; then
    ARTIFACT_DIR="$(dirname "$CSV_DIR")"
else
    ARTIFACT_DIR="$CSV_DIR"
fi
LOGS_DIR="$ARTIFACT_DIR/logs"
mkdir -p "$LOGS_DIR"

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
SUMMARY_CSV="$LOGS_DIR/ctx_summary_${TIMESTAMP}.csv"
echo "run_id,tf_name,status,n_motifs,n_regulons,elapsed_seconds,output_size_bytes,num_workers,nes_threshold,mode,started_at,finished_at,log_file,n_skipped_modules" > "$SUMMARY_CSV"

# Total data rows, for the "[i/N]" progress indicator below.
TOTAL_ROWS=$(tail -n +2 "$CONFIG_CSV" | grep -c '[^[:space:]]')

log_info "Using config: $CONFIG_CSV ($TOTAL_ROWS run(s))"
[ "$DRY_RUN" -eq 1 ] && log_warn "--dry-run mode: no pyscenic command will actually be executed."

ANY_FAILED=0
ANY_EMPTY=0
ROW_NUM=0

while IFS=',' read -r run_id tf_name adj_path feather_path tbl_path loom_path nes_threshold mode num_workers output_path || [ -n "$run_id" ]; do
    ROW_NUM=$((ROW_NUM + 1))
    [ "$ROW_NUM" -eq 1 ] && continue  # skip header
    [ -z "$run_id" ] && continue      # skip blank lines

    echo
    log_info "=== [$((ROW_NUM - 1))/$TOTAL_ROWS] [$run_id] Running $tf_name ==="

    LOGFILE="$LOGS_DIR/ctx_${run_id}.log"
    METAFILE="$LOGS_DIR/ctx_${run_id}.meta.json"
    STATUS=""
    NMOTIFS=""
    NREGULONS=""
    NSKIPPED=""
    RUN_ELAPSED_SECONDS=0
    RUN_STARTED_AT=""
    RUN_FINISHED_AT=""

    if [ "$DRY_RUN" -eq 0 ] && ! lock_run "$LOGS_DIR/.ctx_${run_id}.lock"; then
        log_error "[$run_id] another process is already working on this run, leaving it alone"
        STATUS="FAIL_BUSY"
    fi

    for pair in "adj_path:$adj_path" "feather_path:$feather_path" "tbl_path:$tbl_path" "loom_path:$loom_path"; do
        field="${pair%%:*}"; value="${pair#*:}"
        # Allows checking a ctx config before spending hours on grn.
        if [ "$DRY_RUN" -eq 1 ] && [ "$field" = "adj_path" ] && [ ! -e "$value" ]; then
            log_warn "[$run_id] adj_path doesn't exist yet (run grn first): $value"
            continue
        fi
        if [ -z "$STATUS" ] && ! require_file "$value" "[$run_id] $field"; then
            STATUS="FAIL_INPUT"
        fi
    done

    if [ -z "$STATUS" ] && [ "$DRY_RUN" -eq 0 ]; then
        file_sha256 "$adj_path"; ADJ_SHA256="$FILE_SHA256"
        file_sha256 "$feather_path"; FEATHER_SHA256="$FILE_SHA256"
        file_sha256 "$tbl_path"; TBL_SHA256="$FILE_SHA256"
        file_sha256 "$loom_path"; LOOM_SHA256="$FILE_SHA256"
    fi

    # -s (not just -f): a previous run that crashed mid-write can leave a
    # 0-byte output file, which should be retried, not treated as done.
    if [ -z "$STATUS" ] && [ -s "$output_path" ] && [ "$FORCE" -eq 0 ]; then
        check_existing_output "$run_id" "$METAFILE" "$output_path" \
            adj_sha256 "$ADJ_SHA256" feather_sha256 "$FEATHER_SHA256" tbl_sha256 "$TBL_SHA256" \
            loom_sha256 "$LOOM_SHA256" nes_threshold "$nes_threshold"
        case $? in
            0) STATUS="SKIPPED"
               if [ -f "$METAFILE" ]; then
                   META=$(< "$METAFILE")
                   NMOTIFS=$(metadata_get "$META" n_motifs)
                   NREGULONS=$(metadata_get "$META" n_regulons)
                   NSKIPPED=$(metadata_get "$META" n_skipped_modules)
                   if metadata_has "$META" status EMPTY; then
                       log_warn "[$run_id] that output has no enriched motifs"
                       ANY_EMPTY=1
                   fi
               fi ;;
            1) STATUS="FAIL_PARAMS" ;;
        esac
    fi

    if [ -z "$STATUS" ]; then
        PARTIAL_OUTPUT=$(partial_path "$output_path")
        nproc_check "$num_workers"
        mkdir -p "$(dirname "$output_path")"

        CMD=(pyscenic ctx "$adj_path" "$feather_path"
             --annotations_fname "$tbl_path"
             --expression_mtx_fname "$loom_path"
             --nes_threshold "$nes_threshold"
             --mode "$mode"
             --output "$PARTIAL_OUTPUT"
             --num_workers "$num_workers"
             --mask_dropouts)

        CMD_TEXT="${CMD[*]}"
        CMD_TEXT="${CMD_TEXT/"$PARTIAL_OUTPUT"/"$output_path"}"

        if [ "$DRY_RUN" -eq 1 ]; then
            log_info "[$run_id] (dry-run) command: $CMD_TEXT"
            STATUS="DRY_RUN"
        else
            log_info "[$run_id] running: $CMD_TEXT"
            # Replaced when the run ends; if it's killed, this is what tells
            # the next attempt that the output can't be trusted.
            write_run_metadata_json "$METAFILE" run_id "$run_id" status RUNNING
            # Whatever is there is being replaced: if this run fails, nothing
            # must be left that looks like its result.
            rm -f "$output_path"
            if ! run_and_log "$LOGFILE" -- "${PYSCENIC_ENV[@]}" "${CMD[@]}"; then
                STATUS="FAIL_RUN"
                log_error "[$run_id] 'pyscenic ctx' exited with an error, see $LOGFILE"
            # pyscenic drops what it can't process, mentions it only in the
            # log, and still exits normally.
            elif grep -qF 'ran out of memory' "$LOGFILE"; then
                STATUS="FAIL_RUN"
                log_error "[$run_id] the result is incomplete: pyscenic ran out of memory on some modules (try fewer workers), see $LOGFILE"
            else
                validate_csv_output "$PARTIAL_OUTPUT" 3 "TF" "MotifID" "AUC"
                case $? in
                    0)  STATUS="OK"
                        # One row per TF+motif pair; pyscenic merges all rows of
                        # a TF into one regulon (ctx keeps activating ones only).
                        NMOTIFS="$VALIDATE_NROWS"
                        NREGULONS=$(tail -n +4 "$PARTIAL_OUTPUT" | cut -d, -f1 | sort -u | wc -l)
                        log_ok "[$run_id] finished in ${RUN_ELAPSED_SECONDS}s, $NMOTIFS enriched motifs in $NREGULONS regulon(s)" ;;
                    # A legitimate result, not a failure: pyscenic ran fine
                    # but nothing passed the NES threshold.
                    2)  STATUS="EMPTY"
                        NMOTIFS=0
                        NREGULONS=0
                        ANY_EMPTY=1
                        log_warn "[$run_id] finished in ${RUN_ELAPSED_SECONDS}s, but no enriched motifs passed nes_threshold=$nes_threshold" ;;
                    *)  STATUS="FAIL_OUTPUT" ;;
                esac
            fi

            if [[ "$STATUS" != FAIL* ]]; then
                NSKIPPED=$(grep -oF 'Skipping this module' "$LOGFILE" | wc -l)
                if [ "$NSKIPPED" -gt 0 ]; then
                    log_warn "[$run_id] $NSKIPPED module(s) skipped: 20% or more of their genes aren't in the feather. Check that it uses the same gene names as the loom."
                fi
                if [ "$tf_name" != "ALL" ] && ! awk -F'\t' -v tf="$tf_name" '$1 == tf {found=1; exit} END {exit !found}' "$adj_path"; then
                    log_warn "[$run_id] $tf_name isn't a regulator in the grn network, so it can't have a regulon"
                elif [ "$tf_name" != "ALL" ] && ! awk -F, -v tf="$tf_name" 'NR > 3 && $1 == tf {found=1; exit} END {exit !found}' "$PARTIAL_OUTPUT"; then
                    log_warn "[$run_id] $tf_name has no regulon in the output. If that's unexpected, check that the tbl is the one for $tf_name."
                fi
            fi

            if [[ "$STATUS" == FAIL* ]]; then
                rm -f "$PARTIAL_OUTPUT"
            else
                mv -f "$PARTIAL_OUTPUT" "$output_path"
            fi

            write_run_metadata_json "$METAFILE" \
                run_id "$run_id" tf_name "$tf_name" status "$STATUS" command "$CMD_TEXT" \
                adj_path "$adj_path" adj_sha256 "$ADJ_SHA256" feather_path "$feather_path" feather_sha256 "$FEATHER_SHA256" \
                tbl_path "$tbl_path" tbl_sha256 "$TBL_SHA256" loom_path "$loom_path" loom_sha256 "$LOOM_SHA256" \
                num_workers "$num_workers" nes_threshold "$nes_threshold" mode "$mode" output_path "$output_path" \
                n_motifs "${NMOTIFS:-0}" n_regulons "${NREGULONS:-0}" n_skipped_modules "${NSKIPPED:-0}" output_size_bytes "$(file_size_bytes "$output_path")" \
                started_at "$RUN_STARTED_AT" finished_at "$RUN_FINISHED_AT" \
                elapsed_seconds "$RUN_ELAPSED_SECONDS" hostname "$(hostname)" log_file "$LOGFILE"
        fi
    fi

    if [[ "$STATUS" == FAIL* ]]; then
        ANY_FAILED=1
    fi

    OUTPUT_SIZE=$(file_size_bytes "$output_path")
    echo "$run_id,$tf_name,$STATUS,$NMOTIFS,$NREGULONS,$RUN_ELAPSED_SECONDS,$OUTPUT_SIZE,$num_workers,$nes_threshold,$mode,$RUN_STARTED_AT,$RUN_FINISHED_AT,$LOGFILE,$NSKIPPED" >> "$SUMMARY_CSV"
    [ "$DRY_RUN" -eq 0 ] && [ "$STATUS" != "FAIL_BUSY" ] && unlock_run
done < "$CONFIG_CSV"

echo
log_info "Summary saved to: $SUMMARY_CSV"
column -s, -t "$SUMMARY_CSV" 2>/dev/null || cat "$SUMMARY_CSV"

if [ "$ANY_FAILED" -eq 1 ]; then
    log_error "One or more runs failed. Check the 'status' column in the summary and the logs in $LOGS_DIR/."
    exit 1
fi

[ "$ANY_EMPTY" -eq 1 ] && log_warn "Some runs found no enriched motifs (status EMPTY in the summary)."
log_ok "All runs processed successfully (or skipped because they already existed)."