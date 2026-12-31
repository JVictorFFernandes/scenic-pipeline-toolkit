#!/bin/bash
#
# Fast tests for generate_configs.py and the run_pyscenic_*.sh scripts. Uses a
# fake 'pyscenic', so it needs no conda environment or data (runs in CI).
#
# Usage:
#   bash scripts/tests/test_pipeline.sh
#
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK" || exit 1
FAILED=0

# check <description> <expected> <actual>
check() {
    if [ "$2" = "$3" ]; then
        echo "[ OK ] $1"
    else
        echo "[FAIL] $1: expected '$2', got '$3'"
        FAILED=1
    fi
}

# Fake pyscenic. FAKE=empty writes only the header; FAKE=crash writes a
# partial output and fails. Always drains stdin, like a careless command.
mkdir bin
cat > bin/pyscenic <<'EOF'
#!/bin/bash
cat > /dev/null
[ "$1" = "--help" ] && exit "${FAKE_HELP_RC:-0}"
cmd="$1"
[ -n "${FAKE_LOG:-}" ] && echo "$FAKE_LOG"
[ -n "${FAKE_SLEEP:-}" ] && sleep "$FAKE_SLEEP"
while [ "$#" -gt 0 ]; do [ "$1" = "--output" ] && out="$2"; shift; done
if [ "$cmd" = "grn" ]; then
    printf 'TF\ttarget\timportance\n' > "$out"
    row='SOX2\tB\t1\n'
else
    printf ',,Enrichment,Enrichment\n,,AUC,NES\nTF,MotifID,,\n' > "$out"
    row='SOX2,m1,0.1,3\nSOX2,m2,0.1,3\nB,m1,0.1,3\n'
fi
[ "${FAKE:-}" = "empty" ] || printf "$row" >> "$out"
[ "${FAKE:-}" != "crash" ]
EOF
chmod +x bin/pyscenic
export PATH="$WORK/bin:$PATH"

mkdir data
echo x > data/a.loom
echo SOX2 > data/my_tfs.txt
for tf in SOX2 NKX2-1; do echo x > "data/hg38__motifs_plus_$tf.genes_vs_motifs.rankings.feather"; done
echo x > data/motifs_plus_SOX2.tbl
echo x > data/pptf_NKX2-1.tbl

# gen <project> [flags]: sets GRN and CTX to the generated CSVs
gen() {
    local project="$1"; shift
    GRN="$project.grn.csv"; CTX="$project.ctx.csv"
    python3 "$REPO/scripts/generate_configs.py" --data-dir data --project "$project" --run-id e \
        --grn-csv "$GRN" --ctx-csv "$CTX" "$@" > gen.log 2>&1
}
# run <grn|ctx> <csv> [flags]: sets RC, and STATUSES from the newest summary
run() {
    local kind="$1"; shift
    rm -f logs/"${kind}"_summary_*
    bash "$REPO/scripts/run_pyscenic_$kind.sh" "$@" > run.log 2>&1
    RC=$?
    local col=2; [ "$kind" = "ctx" ] && col=3
    STATUSES=$(tail -q -n +2 logs/"${kind}"_summary_* 2>/dev/null | cut -d, -f"$col" | sort | uniq -c | xargs)
}

echo "--- generate_configs.py"
gen a --replicates 2
check "hyphenated TFs and both .tbl names are found" "NKX2-1 SOX2" "$(tail -n +2 "$CTX" | cut -d, -f2 | sort -u | xargs)"
gen b --replicates 2 --replicate-start 16
check "--replicate-start numbers run IDs and seeds" "e_rep16,16 e_rep17,17" "$(tail -n +2 "$GRN" | cut -d, -f1,7 | xargs)"
gen c --run-id a/b; check "run ID with '/' is rejected" 2 $?
echo x > data/pptf_SOX2.tbl; gen c; check "two .tbl files for one TF are rejected" 1 $?; rm data/pptf_SOX2.tbl
cp -r data "da,ta"; gen c --data-dir "da,ta"; check "comma in a path is rejected" 1 $?
mv data/pptf_NKX2-1.tbl keep.tbl
gen d; check "TF missing a file stops the generator" "1 no" "$? $([ -e d.ctx.csv ] && echo written || echo no)"
gen d --skip-incomplete; check "--skip-incomplete goes on without it" "0 SOX2" "$? $(tail -n +2 "$CTX" | cut -d, -f2 | xargs)"
mv keep.tbl data/pptf_NKX2-1.tbl
for f in genes_vs_motifs.rankings.feather tbl; do echo x > "data/motifs_plus_GATA2_v2.$f"; done
gen f; check "misnamed per-TF pair doesn't become the baseline" "1 2" "$? $(grep -c '^    data/.*GATA2_v2' gen.log)"
rm data/motifs_plus_GATA2_v2.*
BAD=""
for flags in "--num-workers 0" "--nes-threshold abc" "--nes-threshold 2,5" "--method grnbost2" "--mode dask"; do
    # shellcheck disable=SC2086
    gen f $flags; BAD+="$? "
done
check "invalid values are rejected" "2 2 2 2 2 " "$BAD"

echo "--- run scripts"
gen p --replicates 2
bash "$REPO/scripts/run_pyscenic_grn.sh" > run.log 2>&1; check "missing CSV argument is explained" "2 1" "$? $(grep -c 'missing the config CSV' run.log)"
run ctx "$CTX" --dry-run; check "ctx --dry-run works before grn" "0 4 DRY_RUN" "$RC $STATUSES"
FAKE_HELP_RC=1 run grn "$GRN"; check "stops up front if pyscenic can't start" "2 " "$RC $STATUSES"
FAKE=crash run grn "$GRN"; check "crash is reported on every row" "1 2 FAIL_RUN" "$RC $STATUSES"
check "a failed run leaves no output behind" "" "$(find artifacts -type f -name '*e_rep*')"
run ctx "$CTX"; check "ctx doesn't use the network of a failed grn" "1 4 FAIL_INPUT" "$RC $STATUSES"
FAKE_LOG="Retry (10/10)" run grn "$GRN"; check "grn that gave up on a gene fails" "1 2 FAIL_RUN" "$RC $STATUSES"
run grn "$GRN"; check "output of a failed run is redone" "0 2 OK" "$RC $STATUSES"
run grn "$GRN"; check "same parameters are skipped" "0 2 SKIPPED" "$RC $STATUSES"
FAKE=empty run grn "$GRN" --force; check "grn without edges fails" "1 2 FAIL_OUTPUT" "$RC $STATUSES"
run grn "$GRN"
run ctx "$CTX"; check "ctx runs every row" "0 4 OK" "$RC $STATUSES"
check "motifs and regulons are counted" "3,2" "$(tail -q -n 1 logs/ctx_summary_* | cut -d, -f4,5)"
check "TF that isn't in the network is reported" 2 "$(grep -c "NKX2-1 isn't a regulator" run.log)"
FAKE_LOG="ran out of memory" run ctx "$CTX" --force; check "ctx that ran out of memory fails" "1 4 FAIL_RUN" "$RC $STATUSES"
FAKE_LOG="Skipping this module" run ctx "$CTX"; check "skipped modules are counted" "0 4 OK 1" "$RC $STATUSES $(tail -q -n 1 logs/ctx_summary_* | cut -d, -f14)"
run ctx "$CTX" --quiet; check "ctx with the same parameters is skipped" "0 4 SKIPPED" "$RC $STATUSES"
sed 's/,2\.5,/,4.0,/' "$CTX" > nes.csv
run ctx nes.csv; check "another NES threshold is not skipped" "1 4 FAIL_PARAMS" "$RC $STATUSES"
check "the message shows old and new values" 4 "$(grep -c "nes_threshold='2.5', but the config asks for '4.0'" run.log)"
FAKE=empty run ctx nes.csv --force; check "ctx without motifs is EMPTY, not a failure" "0 4 EMPTY" "$RC $STATUSES"
run ctx nes.csv; check "EMPTY is still reported when skipped" "0 4 SKIPPED 1" "$RC $STATUSES $(grep -c 'Some runs found no enriched motifs' run.log)"
touch artifacts/p/outs/adj/e_rep01.tsv
run ctx nes.csv; check "new date with the same content is skipped" "0 4 SKIPPED" "$RC $STATUSES"
echo changed >> artifacts/p/outs/adj/e_rep01.tsv
run ctx nes.csv; check "ctx from another adj is flagged" "1 2 FAIL_PARAMS 2 SKIPPED" "$RC $STATUSES"
echo y > data/a.loom
run grn "$GRN"; check "changed loom content is flagged" "1 2 FAIL_PARAMS" "$RC $STATUSES"
echo x > data/a.loom
printf '{"run_id":"e_rep01","status":"RUNNING"}\n' > logs/grn_e_rep01.meta.json
rm logs/grn_e_rep02.meta.json
run grn "$GRN"; check "interrupted run is redone, output without a record is kept" "0 1 OK 1 SKIPPED" "$RC $STATUSES"
FAKE_SLEEP=3 bash "$REPO/scripts/run_pyscenic_grn.sh" "$GRN" --force > first.log 2>&1 &
sleep 1
run grn "$GRN" --force; check "a run in progress isn't started twice" 1 "$(grep -c 'another process is already working' run.log)"
wait

echo
if [ "$FAILED" -eq 1 ]; then
    echo "Some tests FAILED."
    exit 1
fi
echo "All tests passed."
