#!/bin/bash
# Funções compartilhadas de log e validação para os scripts run_pyscenic_*.sh.
# Este arquivo deve ser incluído (source), não executado diretamente.

# Cores (desativadas automaticamente quando a saída não é um terminal)
if [ -t 1 ]; then
    C_RED='\033[0;31m'; C_GREEN='\033[0;32m'; C_YELLOW='\033[0;33m'; C_BLUE='\033[0;34m'; C_RESET='\033[0m'
else
    C_RED=''; C_GREEN=''; C_YELLOW=''; C_BLUE=''; C_RESET=''
fi

log_info()  { echo -e "${C_BLUE}[INFO]${C_RESET} $*"; }
log_ok()    { echo -e "${C_GREEN}[ OK ]${C_RESET} $*"; }
log_warn()  { echo -e "${C_YELLOW}[WARN]${C_RESET} $*"; }
log_error() { echo -e "${C_RED}[FAIL]${C_RESET} $*" >&2; }

# require_file <caminho> <descrição>
# Retorna 1 (sem abortar o script) se o arquivo não existir ou estiver vazio.
require_file() {
    local path="$1" desc="$2"
    if [ -z "$path" ]; then
        log_error "$desc: caminho vazio no CSV"
        return 1
    fi
    if [ ! -f "$path" ]; then
        log_error "$desc não encontrado: $path"
        return 1
    fi
    if [ ! -s "$path" ]; then
        log_error "$desc está vazio (0 bytes): $path"
        return 1
    fi
    return 0
}

# validate_csv_output <caminho> <linhas_cabecalho> <col1> [col2 ...]
# Verifica se o arquivo de saída existe, não está vazio e contém as colunas
# esperadas no cabeçalho (correspondência por substring, ordem não é exigida).
# linhas_cabecalho é 1 para o grn e 3 para o ctx (cabeçalho MultiIndex do pandas).
# Retorna o número de linhas de dados (excluindo o cabeçalho) por meio da
# variável global VALIDATE_NROWS. Código de saída: 0 = tem dados, 1 = arquivo
# inválido, 2 = cabeçalho válido, mas sem linhas de dados (quem chama decide
# se isso é um erro).
validate_csv_output() {
    local path="$1" header_lines="$2"; shift 2
    local expected_cols=("$@")

    if [ ! -f "$path" ]; then
        log_error "a saída não foi criada: $path"
        return 1
    fi
    if [ ! -s "$path" ]; then
        log_error "a saída está vazia (0 bytes): $path"
        return 1
    fi

    local header
    header=$(head -n "$header_lines" "$path")
    local col
    for col in "${expected_cols[@]}"; do
        if [[ "$header" != *"$col"* ]]; then
            log_error "coluna esperada '$col' não encontrada no início de $path"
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

# Linhas correspondentes aqui são removidas apenas do stream AO VIVO no
# terminal — a saída completa e sem filtros sempre vai integralmente para o
# arquivo de log. São avisos que o pyscenic/ctxcore imprimem de forma
# idêntica em toda execução (avisos de depreciação de dependências, uma nota
# estática sobre cálculo de correlação) e não agregam nada depois que você já
# os viu uma vez, mas ficam muito repetitivos ao longo de várias linhas de um CSV.
NOISY_LIVE_PATTERN='pkg_resources is deprecated|from pkg_resources import|Note on correlation calculation|Previously, the default was to calculate|current default is now to use all cells|The original settings can be retained|Dropout masking is currently set to'

# run_and_log <arquivo_log> -- <comando...>
# Executa o comando, salvando stdout+stderr no arquivo de log. Por padrão,
# também transmite ao vivo para o terminal (filtrando NOISY_LIVE_PATTERN
# apenas do que é exibido ao vivo, não do arquivo de log), e retorna o
# código de saída do comando (deliberadamente sem usar 'set -e' aqui — quem
# chama decide o que fazer em caso de falha). O comando recebe um stdin
# vazio: os scripts leem o CSV pelo stdin, então um comando que o lesse
# consumiria as próximas linhas.
#
# Transmitir ao vivo importa aqui: com --mode dask_multiprocessing, o
# "pyscenic ctx" já imprime uma barra de progresso percentual real
# (dask.diagnostics.ProgressBar) no stdout, e o "pyscenic grn" imprime
# mensagens de marco (milestone) ("Loading expression matrix.", "Inferring
# regulatory networks.", ...) — ambas ficavam ocultas até o fim da execução,
# pois a saída ia apenas para o arquivo de log.
#
# Defina QUIET=1 (veja --quiet nos scripts que chamam esta função) para
# voltar ao comportamento antigo: nenhuma saída ao vivo, apenas o arquivo de
# log — útil para execuções não supervisionadas (nohup/cron) onde ninguém
# está observando o terminal.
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
# Confirma que o 'pyscenic' realmente inicia antes de um lote (que pode levar
# dias), para que um ambiente quebrado falhe uma única vez, logo no início, em
# vez de falhar em cada linha do CSV.
#
# Também define PYSCENIC_ENV, o prefixo usado em toda chamada ao pyscenic.
# Ele pré-carrega a libstdc++ do próprio ambiente conda: sem isso, o
# numba/llvmlite instalados via pip carregam primeiro a do SISTEMA e, em
# máquinas onde ela é mais antiga, o ICU (via sqlite3/loompy) quebra com
# "CXXABI_1.3.15 not found". O caminho vem do próprio binário do pyscenic, e
# não do hook activate.d do conda, então não depende de como o shell foi
# configurado.
PYSCENIC_ENV=(env)
pyscenic_preflight() {
    local bin lib output
    if ! bin=$(command -v pyscenic); then
        log_error "'pyscenic' não encontrado no PATH. Execute 'conda activate scenic' primeiro."
        return 1
    fi

    lib="$(dirname "$(dirname "$bin")")/lib/libstdc++.so.6"
    if [ -e "$lib" ]; then
        PYSCENIC_ENV=(env "LD_PRELOAD=$lib${LD_PRELOAD:+:$LD_PRELOAD}")
    fi

    log_info "Verificando se o pyscenic inicia ($bin)..."
    if ! output=$("${PYSCENIC_ENV[@]}" pyscenic --help 2>&1 < /dev/null); then
        log_error "o pyscenic não inicia, então nada foi executado. Últimas linhas do erro:"
        tail -n 5 <<< "$output" >&2
        if [[ "$output" == *CXXABI* || "$output" == *GLIBCXX* ]]; then
            log_error "Este é um conflito de libstdc++. Execute novamente scripts/instalacao/install_pyscenic_pycistarget.sh para reparar o ambiente."
        else
            log_error "Execute scripts/instalacao/verify_installation.sh para diagnosticar o ambiente."
        fi
        return 1
    fi
    return 0
}

# nproc_check <num_workers>
# Apenas avisa (não bloqueia) se num_workers exceder os núcleos disponíveis.
nproc_check() {
    local requested="$1"
    local available
    available=$(nproc 2>/dev/null || echo "?")
    if [ "$available" != "?" ] && [ "$requested" -gt "$available" ]; then
        log_warn "num_workers=$requested é maior que os $available núcleos disponíveis nesta máquina"
    fi
}

# file_size_bytes <caminho>
# Imprime o tamanho do arquivo em bytes, ou 0 se o arquivo não existir. Usado
# para a telemetria leve nos CSVs de resumo e no JSON de metadados por execução.
file_size_bytes() {
    local path="$1"
    if [ -f "$path" ]; then
        stat -c%s "$path" 2>/dev/null || wc -c < "$path"
    else
        echo 0
    fi
}

# json_escape <string>
# Escape mínimo de string JSON (barras invertidas e aspas duplas — suficiente
# para os caminhos/hostnames/comandos que de fato colocamos nos arquivos de
# metadados).
json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '%s' "$s"
}

# json_field <chave> <valor>
# Imprime um par '"chave":valor'. Valores com aparência numérica são gravados
# sem aspas; todo o resto é colocado entre aspas e escapado.
json_field() {
    if [[ "$2" =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; then
        printf '"%s":%s' "$1" "$2"
    else
        printf '"%s":"%s"' "$1" "$(json_escape "$2")"
    fi
}

# metadata_has <json> <chave> <valor>
# Verdadeiro se os metadados têm exatamente este valor para esta chave.
metadata_has() {
    local field
    field=$(json_field "$2" "$3")
    [[ "$1" == *"$field,"* || "$1" == *"$field}"* ]]
}

# metadata_get <json> <chave>
# Imprime o valor de uma chave, ou nada se ela não existir.
metadata_get() {
    sed -nE "s/.*[{,]\"$2\":\"?([^\",}]*).*/\1/p" <<< "$1"
}

# file_sha256 <caminho>
# Define FILE_SHA256 com o checksum do conteúdo de um arquivo. Cada arquivo é
# lido só uma vez por lote, a menos que mude nesse meio-tempo.
declare -A SHA256_CACHE=()
file_sha256() {
    local key
    key="$1|$(stat -Lc '%s|%Y|%i' "$1")"
    if [ -z "${SHA256_CACHE[$key]:-}" ]; then
        SHA256_CACHE[$key]=$(sha256sum < "$1" | cut -d' ' -f1)
    fi
    FILE_SHA256="${SHA256_CACHE[$key]}"
}

# partial_path <caminho_saida>
# Onde o pyscenic grava durante a execução. O arquivo só recebe o nome final
# quando a execução termina bem, então um arquivo em output_path está sempre
# completo.
partial_path() {
    echo "$(dirname "$1")/.partial_$(basename "$1")"
}

# lock_run <arquivo_de_trava> / unlock_run
# Impede que dois processos trabalhem na mesma execução. O sistema libera a
# trava sozinho se o processo morrer.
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

# check_existing_output <run_id> <caminho_json> <caminho_saida> [<chave> <valor> ...]
# Decide o que fazer com uma saída que já existe, comparando o que afeta o
# resultado (parâmetros e checksums dos arquivos de entrada) com o que está
# registrado em seus metadados.
# Código de saída: 0 = mesmos parâmetros e dados, ignorar; 1 = gerada com
# outros, não mexer; 2 = deixada por uma execução que falhou ou foi
# interrompida, refazer.
check_existing_output() {
    local run_id="$1" json_path="$2" output_path="$3"; shift 3
    local meta="" old changed=0
    [ -f "$json_path" ] && meta=$(< "$json_path")

    if [[ "$meta" == *'"status":"RUNNING"'* || "$meta" == *'"status":"FAIL'* ]]; then
        log_warn "[$run_id] a execução anterior falhou ou foi interrompida, refazendo: $output_path"
        return 2
    fi
    if ! metadata_has "$meta" output_path "$output_path" || [[ "$meta" != *'_sha256":'* ]]; then
        log_warn "[$run_id] a saída já existe, ignorando, mas não há registro dos parâmetros e dados que a geraram (use --force para reprocessar): $output_path"
        return 0
    fi
    while [ "$#" -ge 2 ]; do
        if ! metadata_has "$meta" "$1" "$2"; then
            old=$(metadata_get "$meta" "$1")
            if [[ "$1" == *_sha256 ]]; then
                log_error "[$run_id] o conteúdo do arquivo ${1%_sha256} mudou desde que a saída existente foi gerada"
            else
                log_error "[$run_id] a saída existente foi gerada com $1='$old', mas a configuração pede '$2'"
            fi
            changed=1
        fi
        shift 2
    done
    if [ "$changed" -eq 1 ]; then
        log_error "[$run_id] mantida como está: $output_path. Use outro --run-id para manter os dois resultados, ou --force para substituí-la."
        return 1
    fi
    log_warn "[$run_id] a saída já existe, ignorando (use --force para reprocessar): $output_path"
    return 0
}

# write_run_metadata_json <caminho_json> <chave1> <valor1> [<chave2> <valor2> ...]
# Grava um pequeno objeto JSON com metadados da execução (parâmetros,
# timestamps, tamanho da saída, etc.) ao lado do arquivo de log, para análise
# programática posterior (ex.: agregar estatísticas entre várias réplicas).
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
