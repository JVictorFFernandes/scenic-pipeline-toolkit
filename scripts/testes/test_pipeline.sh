#!/bin/bash
#
# Testes rápidos do generate_configs.py e dos scripts run_pyscenic_*.sh. Usa um
# 'pyscenic' falso, então não precisa do ambiente conda nem de dados (roda na CI).
#
# Uso:
#   bash scripts/testes/test_pipeline.sh
#
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK" || exit 1
FAILED=0

# check <descrição> <esperado> <obtido>
check() {
    if [ "$2" = "$3" ]; then
        echo "[ OK ] $1"
    else
        echo "[FAIL] $1: esperado '$2', obtido '$3'"
        FAILED=1
    fi
}

# pyscenic falso. FAKE=empty grava só o cabeçalho; FAKE=crash grava uma saída
# parcial e falha. Sempre consome o stdin, como um comando descuidado.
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

# gen <projeto> [flags]: define GRN e CTX com os CSVs gerados
gen() {
    local project="$1"; shift
    GRN="$project.grn.csv"; CTX="$project.ctx.csv"
    python3 "$REPO/scripts/generate_configs.py" --data-dir data --project "$project" --run-id e \
        --grn-csv "$GRN" --ctx-csv "$CTX" "$@" > gen.log 2>&1
}
# run <grn|ctx> <csv> [flags]: define RC, e STATUSES a partir do resumo mais recente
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
check "FTs com hífen e os dois nomes de .tbl são encontrados" "NKX2-1 SOX2" "$(tail -n +2 "$CTX" | cut -d, -f2 | sort -u | xargs)"
gen b --replicates 2 --replicate-start 16
check "--replicate-start numera os IDs e as seeds" "e_rep16,16 e_rep17,17" "$(tail -n +2 "$GRN" | cut -d, -f1,7 | xargs)"
gen c --run-id a/b; check "ID da execução com '/' é recusado" 2 $?
echo x > data/pptf_SOX2.tbl; gen c; check "dois arquivos .tbl para um FT são recusados" 1 $?; rm data/pptf_SOX2.tbl
cp -r data "da,ta"; gen c --data-dir "da,ta"; check "vírgula em um caminho é recusada" 1 $?
mv data/pptf_NKX2-1.tbl keep.tbl
gen d; check "FT com arquivo faltando para o gerador" "1 nada" "$? $([ -e d.ctx.csv ] && echo gravou || echo nada)"
gen d --skip-incomplete; check "--skip-incomplete segue sem ele" "0 SOX2" "$? $(tail -n +2 "$CTX" | cut -d, -f2 | xargs)"
mv keep.tbl data/pptf_NKX2-1.tbl
for f in genes_vs_motifs.rankings.feather tbl; do echo x > "data/motifs_plus_GATA2_v2.$f"; done
gen f; check "par por FT com nome errado não vira o baseline" "1 2" "$? $(grep -c '^    data/.*GATA2_v2' gen.log)"
rm data/motifs_plus_GATA2_v2.*
BAD=""
for flags in "--num-workers 0" "--nes-threshold abc" "--nes-threshold 2,5" "--method grnbost2" "--mode dask"; do
    # shellcheck disable=SC2086
    gen f $flags; BAD+="$? "
done
check "valores inválidos são recusados" "2 2 2 2 2 " "$BAD"

echo "--- scripts de execução"
gen p --replicates 2
bash "$REPO/scripts/run_pyscenic_grn.sh" > run.log 2>&1; check "a falta do CSV é explicada" "2 1" "$? $(grep -c 'falta o CSV de configuração' run.log)"
run ctx "$CTX" --dry-run; check "ctx --dry-run funciona antes do grn" "0 4 DRY_RUN" "$RC $STATUSES"
FAKE_HELP_RC=1 run grn "$GRN"; check "para logo no início se o pyscenic não inicia" "2 " "$RC $STATUSES"
FAKE=crash run grn "$GRN"; check "falha é informada em cada linha" "1 2 FAIL_RUN" "$RC $STATUSES"
check "uma execução que falhou não deixa saída" "" "$(find artefatos -type f -name '*e_rep*')"
run ctx "$CTX"; check "ctx não usa a rede de um grn que falhou" "1 4 FAIL_INPUT" "$RC $STATUSES"
FAKE_LOG="Retry (10/10)" run grn "$GRN"; check "grn que desistiu de um gene falha" "1 2 FAIL_RUN" "$RC $STATUSES"
run grn "$GRN"; check "saída de uma execução que falhou é refeita" "0 2 OK" "$RC $STATUSES"
run grn "$GRN"; check "mesmos parâmetros são ignorados" "0 2 SKIPPED" "$RC $STATUSES"
FAKE=empty run grn "$GRN" --force; check "grn sem arestas falha" "1 2 FAIL_OUTPUT" "$RC $STATUSES"
run grn "$GRN"
run ctx "$CTX"; check "ctx executa todas as linhas" "0 4 OK" "$RC $STATUSES"
check "motivos e regulons são contados" "3,2" "$(tail -q -n 1 logs/ctx_summary_* | cut -d, -f4,5)"
check "FT que não está na rede é informado" 2 "$(grep -c "NKX2-1 não é um regulador" run.log)"
FAKE_LOG="ran out of memory" run ctx "$CTX" --force; check "ctx que ficou sem memória falha" "1 4 FAIL_RUN" "$RC $STATUSES"
FAKE_LOG="Skipping this module" run ctx "$CTX"; check "módulos descartados são contados" "0 4 OK 1" "$RC $STATUSES $(tail -q -n 1 logs/ctx_summary_* | cut -d, -f14)"
run ctx "$CTX" --quiet; check "ctx com os mesmos parâmetros é ignorado" "0 4 SKIPPED" "$RC $STATUSES"
sed 's/,2\.5,/,4.0,/' "$CTX" > nes.csv
run ctx nes.csv; check "outro limiar de NES não é ignorado" "1 4 FAIL_PARAMS" "$RC $STATUSES"
check "a mensagem mostra os valores antigo e novo" 4 "$(grep -c "nes_threshold='2.5', mas a configuração pede '4.0'" run.log)"
FAKE=empty run ctx nes.csv --force; check "ctx sem motivos é EMPTY, não uma falha" "0 4 EMPTY" "$RC $STATUSES"
run ctx nes.csv; check "EMPTY continua avisado ao ser ignorado" "0 4 SKIPPED 1" "$RC $STATUSES $(grep -c 'Algumas execuções não encontraram motivos enriquecidos' run.log)"
touch artefatos/p/outs/adj/e_rep01.tsv
run ctx nes.csv; check "data nova com o mesmo conteúdo é ignorada" "0 4 SKIPPED" "$RC $STATUSES"
echo changed >> artefatos/p/outs/adj/e_rep01.tsv
run ctx nes.csv; check "ctx gerado de outro adj é sinalizado" "1 2 FAIL_PARAMS 2 SKIPPED" "$RC $STATUSES"
echo y > data/a.loom
run grn "$GRN"; check "mudança no conteúdo do loom é sinalizada" "1 2 FAIL_PARAMS" "$RC $STATUSES"
echo x > data/a.loom
printf '{"run_id":"e_rep01","status":"RUNNING"}\n' > logs/grn_e_rep01.meta.json
rm logs/grn_e_rep02.meta.json
run grn "$GRN"; check "execução interrompida é refeita, saída sem registro é mantida" "0 1 OK 1 SKIPPED" "$RC $STATUSES"
FAKE_SLEEP=3 bash "$REPO/scripts/run_pyscenic_grn.sh" "$GRN" --force > first.log 2>&1 &
sleep 1
run grn "$GRN" --force; check "uma execução em andamento não é iniciada duas vezes" 1 "$(grep -c 'outro processo já está trabalhando' run.log)"
wait

echo
if [ "$FAILED" -eq 1 ]; then
    echo "Alguns testes FALHARAM."
    exit 1
fi
echo "Todos os testes passaram."
