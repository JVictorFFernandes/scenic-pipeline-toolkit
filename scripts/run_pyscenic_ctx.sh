#!/bin/bash
#
# Executa "pyscenic ctx" para cada linha de um CSV de configuração (um FT por
# linha), com validação de entrada/saída, log por execução e um resumo final.
#
# Uso:
#   bash scripts/run_pyscenic_ctx.sh <config.csv> [--dry-run] [--force] [--quiet]
#
#   config.csv   caminho do CSV (gere-o com scripts/generate_configs.py,
#                não o escreva manualmente)
#   --dry-run    apenas valida os caminhos e imprime o comando, sem chamar o pyscenic
#   --force      reprocessa execuções mesmo se output_path já existir
#   --quiet      não transmite a saída do pyscenic ao vivo, apenas no arquivo de log (bom para nohup/cron)
#
# CSV esperado (com cabeçalho), colunas:
#   run_id,tf_name,adj_path,feather_path,tbl_path,loom_path,nes_threshold,mode,num_workers,output_path
#
set -uo pipefail  # sem -e: cada linha do CSV é tratada individualmente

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
        *) log_error "argumento desconhecido: $arg"; exit 2 ;;
    esac
done

if [ -z "$CONFIG_CSV" ]; then
    log_error "falta o CSV de configuração. Uso: bash scripts/run_pyscenic_ctx.sh <config.csv> (o generate_configs.py mostra o comando exato)"
    exit 2
fi
if [ ! -f "$CONFIG_CSV" ]; then
    log_error "arquivo de configuração não encontrado: $CONFIG_CSV"
    exit 2
fi

# Ignorado no --dry-run, que precisa funcionar sem o pyscenic instalado.
if [ "$DRY_RUN" -eq 0 ] && ! pyscenic_preflight; then
    exit 2
fi

# generate_configs.py grava os CSVs em .../<projeto>/<linhagem>/configs/;
# os logs vão para .../<projeto>/<linhagem>/logs/, uma pasta irmã dessa
# pasta configs/ (não um logs/ global único) — assim, tudo sobre um
# projeto/linhagem celular (suas configurações, suas saídas e o que
# aconteceu durante a execução) fica reunido. Um CSV que não esteja dentro
# de uma pasta configs/ (ex.: artefatos/exemplos/*.csv, o smoke test) usa em
# vez disso uma pasta logs/ bem ao lado dele.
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

# Total de linhas de dados, para o indicador de progresso "[i/N]" abaixo.
TOTAL_ROWS=$(tail -n +2 "$CONFIG_CSV" | grep -c '[^[:space:]]')

log_info "Usando configuração: $CONFIG_CSV ($TOTAL_ROWS execução(ões))"
[ "$DRY_RUN" -eq 1 ] && log_warn "modo --dry-run: nenhum comando pyscenic será executado de fato."

ANY_FAILED=0
ANY_EMPTY=0
ROW_NUM=0

while IFS=',' read -r run_id tf_name adj_path feather_path tbl_path loom_path nes_threshold mode num_workers output_path || [ -n "$run_id" ]; do
    ROW_NUM=$((ROW_NUM + 1))
    [ "$ROW_NUM" -eq 1 ] && continue  # pula o cabeçalho
    [ -z "$run_id" ] && continue      # pula linhas em branco

    echo
    log_info "=== [$((ROW_NUM - 1))/$TOTAL_ROWS] [$run_id] Executando $tf_name ==="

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
        log_error "[$run_id] outro processo já está trabalhando nesta execução, nada foi feito"
        STATUS="FAIL_BUSY"
    fi

    for pair in "adj_path:$adj_path" "feather_path:$feather_path" "tbl_path:$tbl_path" "loom_path:$loom_path"; do
        field="${pair%%:*}"; value="${pair#*:}"
        # Permite conferir uma configuração do ctx antes de gastar horas no grn.
        if [ "$DRY_RUN" -eq 1 ] && [ "$field" = "adj_path" ] && [ ! -e "$value" ]; then
            log_warn "[$run_id] adj_path ainda não existe (execute o grn primeiro): $value"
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

    # -s (não apenas -f): uma execução anterior que travou no meio da
    # gravação pode deixar um arquivo de saída de 0 bytes, que deve ser
    # reprocessado, não tratado como concluído.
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
                       log_warn "[$run_id] essa saída não tem motivos enriquecidos"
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
            log_info "[$run_id] (dry-run) comando: $CMD_TEXT"
            STATUS="DRY_RUN"
        else
            log_info "[$run_id] executando: $CMD_TEXT"
            # Substituído ao fim da execução; se ela for interrompida, é isto que
            # avisa à próxima tentativa que a saída não é confiável.
            write_run_metadata_json "$METAFILE" run_id "$run_id" status RUNNING
            # O que estiver ali está sendo substituído: se esta execução falhar,
            # não pode sobrar nada que pareça ser o resultado dela.
            rm -f "$output_path"
            if ! run_and_log "$LOGFILE" -- "${PYSCENIC_ENV[@]}" "${CMD[@]}"; then
                STATUS="FAIL_RUN"
                log_error "[$run_id] 'pyscenic ctx' encerrou com erro, veja $LOGFILE"
            # O pyscenic descarta o que não consegue processar, avisa só no
            # log e encerra normalmente mesmo assim.
            elif grep -qF 'ran out of memory' "$LOGFILE"; then
                STATUS="FAIL_RUN"
                log_error "[$run_id] o resultado está incompleto: faltou memória ao pyscenic em alguns módulos (tente menos workers), veja $LOGFILE"
            else
                validate_csv_output "$PARTIAL_OUTPUT" 3 "TF" "MotifID" "AUC"
                case $? in
                    0)  STATUS="OK"
                        # Uma linha por par FT+motivo; o pyscenic junta todas as
                        # linhas de um FT em um regulon (o ctx mantém só os ativadores).
                        NMOTIFS="$VALIDATE_NROWS"
                        NREGULONS=$(tail -n +4 "$PARTIAL_OUTPUT" | cut -d, -f1 | sort -u | wc -l)
                        log_ok "[$run_id] concluído em ${RUN_ELAPSED_SECONDS}s, $NMOTIFS motivos enriquecidos em $NREGULONS regulon(s)" ;;
                    # Um resultado legítimo, não uma falha: o pyscenic rodou
                    # bem, mas nada passou do limiar de NES.
                    2)  STATUS="EMPTY"
                        NMOTIFS=0
                        NREGULONS=0
                        ANY_EMPTY=1
                        log_warn "[$run_id] concluído em ${RUN_ELAPSED_SECONDS}s, mas nenhum motivo enriquecido passou de nes_threshold=$nes_threshold" ;;
                    *)  STATUS="FAIL_OUTPUT" ;;
                esac
            fi

            if [[ "$STATUS" != FAIL* ]]; then
                NSKIPPED=$(grep -oF 'Skipping this module' "$LOGFILE" | wc -l)
                if [ "$NSKIPPED" -gt 0 ]; then
                    log_warn "[$run_id] $NSKIPPED módulo(s) descartado(s): 20% ou mais dos genes deles não estão no feather. Confira se ele usa os mesmos nomes de genes que o loom."
                fi
                if [ "$tf_name" != "ALL" ] && ! awk -F'\t' -v tf="$tf_name" '$1 == tf {found=1; exit} END {exit !found}' "$adj_path"; then
                    log_warn "[$run_id] $tf_name não é um regulador na rede do grn, então não pode ter um regulon"
                elif [ "$tf_name" != "ALL" ] && ! awk -F, -v tf="$tf_name" 'NR > 3 && $1 == tf {found=1; exit} END {exit !found}' "$PARTIAL_OUTPUT"; then
                    log_warn "[$run_id] $tf_name não tem regulon na saída. Se isso for inesperado, confira se o tbl é o de $tf_name."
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
log_info "Resumo salvo em: $SUMMARY_CSV"
column -s, -t "$SUMMARY_CSV" 2>/dev/null || cat "$SUMMARY_CSV"

if [ "$ANY_FAILED" -eq 1 ]; then
    log_error "Uma ou mais execuções falharam. Verifique a coluna 'status' no resumo e os logs em $LOGS_DIR/."
    exit 1
fi

[ "$ANY_EMPTY" -eq 1 ] && log_warn "Algumas execuções não encontraram motivos enriquecidos (status EMPTY no resumo)."
log_ok "Todas as execuções foram processadas com sucesso (ou ignoradas por já existirem)."
