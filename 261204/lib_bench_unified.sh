#!/bin/bash
# lib_bench_unified.sh — 三方对照压测公共采集库（零硬编码，修复 mktemp stop bug，含 CPU% 与异常计数）
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${BENCH_ENV:-${SCRIPT_DIR}/bench_env.sh}"
if [ ! -f "${ENV_FILE}" ]; then
    echo "错误: 找不到配置文件 ${ENV_FILE}" >&2
    exit 1
fi
# shellcheck disable=SC1090
source "${ENV_FILE}"

[ -n "${WORK_DIR}" ] || { echo "错误: WORK_DIR 未设置" >&2; exit 1; }
[ -n "${AISBENCH_TOOLS_DIR}" ] || { echo "错误: AISBENCH_TOOLS_DIR 未设置" >&2; exit 1; }
[ -n "${PARSE_SCRIPT}" ] || { echo "错误: PARSE_SCRIPT 未设置" >&2; exit 1; }

DATASET_DIR="${WORK_DIR}/datasets"
CSV="${WORK_DIR}/bench_results.csv"
METRICS_DIR="${WORK_DIR}/metrics"
LOGS_DIR="${WORK_DIR}/logs"
mkdir -p "${METRICS_DIR}" "${LOGS_DIR}"

HEADER="timestamp,store_mode,backend,protocol,use_layerwise,dspark,case_name,phase,prefix_num,input_len,output_len,concurrency,data_num,dataset,repeat_rate,success_req,cc_actual,tpot_avg_ms,tpot_p90_ms,ttft_avg_ms,ttft_min_ms,ttft_p90_ms,itl_avg_ms,itl_p90_ms,e2el_avg_ms,e2el_p90_ms,e2e_wall_s,out_tps,card_tps,qps,prompt_tok_delta,prompt_tps,prefix_q_delta,prefix_h_delta,l1_hbm_hit_pct,ext_hit_tokens_delta,ext_query_delta,l2_hit_tokens,l2_hit_reqs,l2_get_keys_delta,l2_get_sec_sum,l2_get_sec_count,host_mem_start_gb,host_mem_used_gb,host_cpu_max_pct,max_running,max_waiting,max_kv_usage,preempt_delta,anomaly_count,status"
[ -s "${CSV}" ] || echo "${HEADER}" > "${CSV}"

mode_meta() {
    case "$1" in
        off)                echo "none|none|false" ;;
        mooncake)           echo "mooncake|ascend|false" ;;
        memcache_rdma)      echo "memcache|device_rdma|false" ;;
        memcache_shm)       echo "memcache|host_shm|false" ;;
        memcache_layerwise) echo "memcache|${MMC_LAYERWISE_PROTO:-memcache_rdma}|true" ;;
        *)                  echo "unknown|unknown|false" ;;
    esac
}

hused() {
    awk '/MemTotal/{t=$2} /MemAvailable/{a=$2} END{printf "%.1f", (t-a)/1048576}' /proc/meminfo
}

cpu_stat() {
    awk '/^cpu /{t=$2+$3+$4+$5+$6+$7+$8+$9; i=$5+$6; print t, i; exit}' /proc/stat
}

mval() {
    printf '%s\n' "$2" | awk -v p="$1" 'index($1,p)==1 && $1 !~ /_bucket$/ {s+=$2} END{printf "%.3f", s+0}'
}

snap() {
    local b
    b=$(curl -s --max-time 8 "${VLLM_API}/metrics" 2>/dev/null || true)
    echo "$(mval vllm:prompt_tokens_total "$b") $(mval vllm:generation_tokens_total "$b") $(mval vllm:prefix_cache_queries_total "$b") $(mval vllm:prefix_cache_hits_total "$b") $(mval vllm:num_preemptions_total "$b") $(mval vllm:num_requests_running "$b") $(mval vllm:num_requests_waiting "$b") $(mval vllm:kv_cache_usage_perc "$b") $(mval vllm:ascend_store_load_get_keys_total "$b") $(mval vllm:ascend_store_load_get_duration_seconds_sum "$b") $(mval vllm:ascend_store_load_get_duration_seconds_count "$b") $(mval vllm:external_prefix_cache_queries_total "$b") $(mval vllm:external_prefix_cache_hits_total "$b")"
}

# 1Hz 采样（使用未创建的 ${mfile}.stop 标记，避免 mktemp 空文件坑）
sample_metrics() {
    local out="$1" stop="$2"
    echo "ts,host_used_gb,host_cpu_pct,running,waiting,kv_usage,preemptions,prompt_tokens,prefix_q,prefix_h,l2_keys,l2_get_sum,l2_get_count" > "${out}"
    local prev_stat p_tot p_idle c_stat c_tot c_idle cpu_pct b t
    prev_stat=$(cpu_stat)
    p_tot=${prev_stat%% *}
    p_idle=${prev_stat##* }
    while [ ! -f "${stop}" ]; do
        sleep 1
        [ -f "${stop}" ] && break
        b=$(curl -s --max-time 3 "${VLLM_API}/metrics" 2>/dev/null || true)
        t=$(date +%s)
        c_stat=$(cpu_stat)
        c_tot=${c_stat%% *}
        c_idle=${c_stat##* }
        cpu_pct=$(awk -v ct="${c_tot}" -v pt="${p_tot}" -v ci="${c_idle}" -v pi="${p_idle}" \
            'BEGIN{dt=ct-pt; di=ci-pi; printf "%.1f", (dt>0)?((dt-di)*100.0/dt):0}')
        p_tot=${c_tot}
        p_idle=${c_idle}
        echo "${t},$(hused),${cpu_pct},$(mval vllm:num_requests_running "$b"),$(mval vllm:num_requests_waiting "$b"),$(mval vllm:kv_cache_usage_perc "$b"),$(mval vllm:num_preemptions_total "$b"),$(mval vllm:prompt_tokens_total "$b"),$(mval vllm:prefix_cache_queries_total "$b"),$(mval vllm:prefix_cache_hits_total "$b"),$(mval vllm:ascend_store_load_get_keys_total "$b"),$(mval vllm:ascend_store_load_get_duration_seconds_sum "$b"),$(mval vllm:ascend_store_load_get_duration_seconds_count "$b")" >> "${out}"
    done
}

maxcol() { awk -F, -v c="$1" 'NR>1 && ($c+0)>m {m=$c+0} END{printf "%.3f", m+0}' "$2"; }
delt()   { echo "$PRE $POST" | awk -v i="$1" '{printf "%.3f", $(i+13)-$i}'; }
getv()   { printf '%s\n' "$1" | awk -F= -v k="$2" '$1==k{print $2; exit}'; }

wait_idle() {
    local i s r w
    for i in $(seq 1 120); do
        s=$(snap)
        r=$(echo "$s" | awk '{print $6}')
        w=$(echo "$s" | awk '{print $7}')
        if [ "$(awk -v a="$r" -v b="$w" 'BEGIN{print (a<0.5 && b<0.5)?1:0}')" = "1" ]; then
            return 0
        fi
        sleep 2
    done
    return 1
}

preflight() {
    local mode="$1"
    echo "[preflight] mode=${mode} $(date '+%F %T')"
    local code
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${VLLM_API}/health" 2>/dev/null || echo 000)
    [ "${code}" = "200" ] || { echo "[preflight] FAIL health=${code}"; return 2; }
    curl -s --max-time 5 "${VLLM_API}/v1/models" | grep -q "${SERVED_MODEL_NAME}" || {
        echo "[preflight] FAIL model ${SERVED_MODEL_NAME} 未就绪"; return 2
    }

    local args
    args=$(docker exec "${SERVE_CONTAINER}" bash -c "ps -eo args | grep '[v]llm serve'" 2>/dev/null || true)
    local dspark_cnt conn mml bs pc
    dspark_cnt=$(printf '%s\n' "${args}" | grep -cE 'speculative-config|dspark' || true)
    conn=$(printf '%s\n' "${args}" | grep -c 'AscendStoreConnector' || true)
    mml=$(printf '%s\n' "${args}" | grep -c "max-model-len ${MAX_MODEL_LEN}" || true)
    bs=$(printf '%s\n' "${args}" | grep -c "block-size ${BLOCK_SIZE}" || true)
    pc=$(printf '%s\n' "${args}" | grep -c 'enable-prefix-caching' || true)

    echo "[preflight] dspark=${dspark_cnt} AscendStoreConnector=${conn} max_len=${mml} block_size=${bs} prefix_cache=${pc}"
    [ "${dspark_cnt}" -eq 0 ] || { echo "[preflight] FAIL 检测到 DSpark/speculative-config"; return 2; }
    if [ "${mml}" -lt 1 ] || [ "${bs}" -lt 1 ] || [ "${pc}" -lt 1 ]; then
        echo "[preflight] FAIL 基线引擎参数与 bench_env.sh 不一致"; return 2
    fi

    local met
    met=$(curl -s --max-time 5 "${VLLM_API}/metrics" 2>/dev/null || true)
    if [ "${mode}" = "off" ]; then
        [ "${conn}" -eq 0 ] || { echo "[preflight] FAIL off 模式出现 AscendStoreConnector"; return 2; }
    else
        [ "${conn}" -ge 1 ] || { echo "[preflight] FAIL ${mode} 模式缺少 AscendStoreConnector"; return 2; }
        local meta expected_backend
        meta=$(mode_meta "${mode}")
        expected_backend=${meta%%|*}
        printf '%s\n' "${args}" | grep -q "\"backend\":\"${expected_backend}\"" || {
            echo "[preflight] FAIL 进程参数 backend 与 ${expected_backend} 不符"; return 2
        }
        printf '%s\n' "${met}" | grep -q '^vllm:ascend_store_' || {
            echo "[preflight] WARN /metrics 尚未暴露 vllm:ascend_store_ 指标（如为首测先留意日志）"
        }
    fi
    free -g || true
    return 0
}

is_done() { # mode case phase outlen cc dataset
    [ -s "${CSV}" ] || return 1
    awk -F, -v m="$1" -v c="$2" -v p="$3" -v o="$4" -v cc="$5" -v d="$6" '
        NR>1 && $2==m && $7==c && $8==p && $11==o && $12==cc && $14==d && $NF=="OK" {f=1}
        END{exit(f?0:1)}' "${CSV}"
}

# run_phase CASE STORE_MODE PHASE CONC OUTLEN DS DN TO PREFIX_NUM
run_phase() {
    local case_name="$1" mode="$2" phase="$3" conc="$4" outlen="$5" ds="$6" dn="$7" to="$8" pfx="$9"
    local tag="${mode}_${case_name}_${phase}"
    local serve_log="${WORK_DIR}/serve_${mode}.log"
    local mfile="${METRICS_DIR}/${tag}.csv"
    local clog="${LOGS_DIR}/${tag}.console.log"

    if [ "${SKIP_DONE:-1}" = "1" ] && is_done "${mode}" "${case_name}" "${phase}" "${outlen}" "${conc}" "${ds}"; then
        echo "[skip] ${tag} 已完成"
        return 0
    fi

    echo "[phase] ${tag} start=$(date '+%F %T') cc=${conc} out=${outlen} n=${dn} pfx=${pfx} ds=$(basename "${ds}")"
    wait_idle || echo "[phase] warn: 引擎未完全 idle"
    sleep "${SETTLE}"

    local h0 l0 marker sampler t0 rc t1 h1 l1
    h0=$(hused)
    PRE=$(snap)
    l0=0
    [ -f "${serve_log}" ] && l0=$(wc -l < "${serve_log}")
    marker="${mfile}.stop"
    rm -f "${marker}"
    sample_metrics "${mfile}" "${marker}" &
    sampler=$!
    t0=$(date +%s)

    docker exec -w "${AISBENCH_TOOLS_DIR}" "${BENCH_CONTAINER}" timeout "${to}" python3 aisbench_test.py \
        --dataset_type normal --dataset "${ds}" --input_len "${INPUT_LEN}" --output_len "${outlen}" \
        --data_num "${dn}" --concurrency "${conc}" --request_rate 0 --prefix_num "${pfx}" \
        --repeat_rate "${REPEAT_RATE}" --repeat 1 --test_type stream --seed "${SEED}" > "${clog}" 2>&1
    rc=$?
    t1=$(date +%s)

    touch "${marker}"
    wait "${sampler}" 2>/dev/null || true
    POST=$(snap)
    h1=$(hused)
    sleep 1

    l1=0
    [ -f "${serve_log}" ] && l1=$(wc -l < "${serve_log}")
    local l2info="0|0" anomaly_cnt=0
    if [ -f "${serve_log}" ] && [ "${l1}" -gt "${l0}" ]; then
        if [ "${mode}" != "off" ]; then
            l2info=$(sed -n "$((l0 + 1)),${l1}p" "${serve_log}" 2>/dev/null | grep -oE 'kvpool hit tokens: [0-9]+' | awk '{s+=$4; if($4+0>0)c++} END{printf "%d|%d", s+0, c+0}')
        fi
        anomaly_cnt=$(sed -n "$((l0 + 1)),${l1}p" "${serve_log}" 2>/dev/null | grep -cE 'EI0009|timeout|NotImplementedError|evict|Traceback|Failed to load' || true)
    fi
    local l2tok=${l2info%%|*} l2req=${l2info##*|}

    cp -f "${AISBENCH_TOOLS_DIR}/aisbench.log" "${LOGS_DIR}/${tag}.aisbench.log" 2>/dev/null || true

    local pout pstat succ ccact tpot tpotp90 ttft ttftp90 e2el e2elp90 e2es otps qps itl itlp90 ttftmin
    pout=$(python3 "${PARSE_SCRIPT}" "${AISBENCH_TOOLS_DIR}/aisbench.log" 2>/dev/null || true)
    pstat=$(getv "$pout" PARSE_STATUS)
    succ=$(getv "$pout" SUCCESS)
    ccact=$(getv "$pout" CC)
    tpot=$(getv "$pout" TPOT_AVG)
    tpotp90=$(getv "$pout" TPOT_P90)
    ttft=$(getv "$pout" TTFT_AVG)
    ttftp90=$(getv "$pout" TTFT_P90)
    e2el=$(getv "$pout" E2EL_AVG)
    e2elp90=$(getv "$pout" E2EL_P90)
    e2es=$(getv "$pout" E2E_TIME_S)
    otps=$(getv "$pout" OUT_TPS)
    qps=$(getv "$pout" QPS)
    itl=$(getv "$pout" ITL_AVG)
    itlp90=$(getv "$pout" ITL_P90)
    ttftmin=$(grep -E '^[[:space:]]*[│|][[:space:]]*TTFT[[:space:]]*[│|]' "${AISBENCH_TOOLS_DIR}/aisbench.log" 2>/dev/null | tail -1 | awk -F'[│|]' '{gsub(/[^0-9.\-]/,"",$5); print $5}')
    [ -n "${ttftmin}" ] || ttftmin=-1

    local pdelta pq ph ped l2k l2s l2c extq exth l1pct wall ptps card
    pdelta=$(delt 1)
    pq=$(delt 3)
    ph=$(delt 4)
    ped=$(delt 5)
    l2k=$(delt 9)
    l2s=$(delt 10)
    l2c=$(delt 11)
    extq=$(delt 12)
    exth=$(delt 13)
    l1pct=$(awk -v h="$ph" -v q="$pq" 'BEGIN{printf "%.2f", (q>0)?(h*100.0/q):0}')
    wall=$((t1 - t0))
    ptps=$(awk -v p="$pdelta" -v w="$wall" 'BEGIN{printf "%.2f", (w>0)?(p/w):0}')
    card=$(awk -v o="${otps:--1}" 'BEGIN{printf "%.2f", (o>0)?(o/8):-1}')

    local cpumax maxr maxw maxkv
    cpumax=$(maxcol 3 "${mfile}")
    maxr=$(maxcol 4 "${mfile}")
    maxw=$(maxcol 5 "${mfile}")
    maxkv=$(maxcol 6 "${mfile}")

    local status="FAIL"
    if [ "${rc}" -eq 0 ] && [ "${pstat}" = "OK" ]; then
        if [ "${succ:-0}" -ge $((dn * 99 / 100)) ]; then
            status="OK"
        elif [ "${succ:-0}" -gt 0 ]; then
            status="PARTIAL"
        fi
    fi

    local meta backend protocol layerwise
    meta=$(mode_meta "${mode}")
    backend=${meta%%|*}
    local rest=${meta#*|}
    protocol=${rest%%|*}
    layerwise=${rest##*|}

    echo "${t0},${mode},${backend},${protocol},${layerwise},off,${case_name},${phase},${pfx},${INPUT_LEN},${outlen},${conc},${dn},${ds},${REPEAT_RATE},${succ:--1},${ccact:--1},${tpot:--1},${tpotp90:--1},${ttft:--1},${ttftmin},${ttftp90:--1},${itl:--1},${itlp90:--1},${e2el:--1},${e2elp90:--1},${e2es:--1},${otps:--1},${card},${qps:--1},${pdelta},${ptps},${pq},${ph},${l1pct},${exth},${extq},${l2tok},${l2req},${l2k},${l2s},${l2c},${h0},${h1},${cpumax},${maxr},${maxw},${maxkv},${ped},${anomaly_cnt},${status}" >> "${CSV}"

    echo "[phase] ${tag} rc=${rc} status=${status} succ=${succ:--1}/${dn} wall=${wall}s"
    echo "[phase] TTFT avg=${ttft:--1} min=${ttftmin} p90=${ttftp90:--1} | L1=${l1pct}% | L2 tokens=${l2tok} reqs=${l2req} getkeys=${l2k} | host=${h0}->${h1}GB cpu_max=${cpumax}% anomaly=${anomaly_cnt}"
}

# cell CASE STORE_MODE OUTLEN PREFIX_NUM WDS WN MDS MCC MN [WTIME] [MTIME]
cell() {
    local case_name="$1" mode="$2" outlen="$3" pfx="$4" wds="$5" wn="$6" mds="$7" mcc="$8" mn="$9"
    local wt="${10:-3600}" mt="${11:-10800}"
    run_phase "${case_name}" "${mode}" warmup  1      "${outlen}" "${DATASET_DIR}/${wds}.jsonl" "${wn}" "${wt}" "${pfx}"
    sleep 5
    run_phase "${case_name}" "${mode}" measure "${mcc}" "${outlen}" "${DATASET_DIR}/${mds}.jsonl" "${mn}" "${mt}" "${pfx}"
    wait_idle || true
    sleep 5
}
