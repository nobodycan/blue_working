#!/bin/bash
# run_matrix_unified.sh — 三方对照矩阵编排入口（带 flock 防双开，零硬编码）
# 用法: BENCH_ENV=/path/to/bench_env.sh bash run_matrix_unified.sh <store_mode> [smoke|rest|all]
#   store_mode: off | mooncake | memcache_rdma | memcache_shm | memcache_layerwise
#   subphase  : all（默认） | smoke（仅 Tier1） | rest（Tier2 + Tier3）
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${BENCH_ENV:-${SCRIPT_DIR}/bench_env.sh}"
if [ ! -f "${ENV_FILE}" ]; then
    echo "错误: 找不到配置文件 ${ENV_FILE}" >&2
    exit 1
fi

# shellcheck disable=SC1090
source "${SCRIPT_DIR}/lib_bench_unified.sh"

MODE="${1:?用法: $0 <off|mooncake|memcache_rdma|memcache_shm|memcache_layerwise> [smoke|rest|all]}"
SUB="${2:-all}"
export SKIP_DONE="${SKIP_DONE:-1}"

[ -n "${N_LARGE}" ] || {
    echo "错误: N_LARGE 未设置！请先运行 reload_unified.sh off 标定并填写 bench_env.sh 后执行 make_datasets_unified.sh" >&2
    exit 1
}

M2=$(( N_LARGE * 2 ))
[ "${M2}" -lt 24 ] && M2=24
M60=$(( N_LARGE * 5 ))
[ "${M60}" -lt 60 ] && M60=60

# 防双开锁
exec 9>"${WORK_DIR}/matrix.lock"
if ! flock -n 9; then
    echo "错误: 已有压测矩阵正在运行 (${WORK_DIR}/matrix.lock)" >&2
    exit 1
fi

echo "[matrix] mode=${MODE} sub=${SUB} N_LARGE=${N_LARGE} M2=${M2} M60=${M60} SKIP_DONE=${SKIP_DONE} start=$(date '+%F %T')"

preflight "${MODE}" || { echo "[matrix] preflight ${MODE} FAIL"; exit 2; }

run_tier1() {
    echo "[matrix] ===== Tier1 PFX1 (cc=1, out=1, pfx=1) ====="
    cell T1-PFX1 "${MODE}" 1 1 pfx1_w2 2 pfx1_m6 1 6

    echo "[matrix] ===== Tier1 PFXN (cc=1, out=1, pfx=${N_LARGE}) ====="
    cell T1-PFXN "${MODE}" 1 "${N_LARGE}" pfxN_w "${N_LARGE}" pfxN_m2 1 "${M2}"
}

run_tier2_hbm() {
    echo "[matrix] ===== Tier2 HBM Baseline (cc=10,30, out=1, pfx=1) ====="
    cell T2-HBM-cc10 "${MODE}" 1 1 pfx1_w12 12 pfx1_m30 10 30
    cell T2-HBM-cc30 "${MODE}" 1 1 pfx1_w12 12 pfx1_m60 30 60
}

run_tier2_pfxn() {
    echo "[matrix] ===== Tier2 PFXN Ramp (cc=2,4,8,10,30, out=1, pfx=${N_LARGE}) ====="
    cell T2-PFXN-cc2  "${MODE}" 1 "${N_LARGE}" pfxN_w "${N_LARGE}" pfxN_m2  2  "${M2}"
    cell T2-PFXN-cc4  "${MODE}" 1 "${N_LARGE}" pfxN_w "${N_LARGE}" pfxN_m2  4  "${M2}"
    cell T2-PFXN-cc8  "${MODE}" 1 "${N_LARGE}" pfxN_w "${N_LARGE}" pfxN_m2  8  "${M2}"
    cell T2-PFXN-cc10 "${MODE}" 1 "${N_LARGE}" pfxN_w "${N_LARGE}" pfxN_m2  10 "${M2}"
    cell T2-PFXN-cc30 "${MODE}" 1 "${N_LARGE}" pfxN_w "${N_LARGE}" pfxN_m60 30 "${M60}"
}

run_tier3_pd() {
    echo "[matrix] ===== Tier3 PD Mixed Decode Interference (cc=4,8, out=256, pfx=${N_LARGE}) ====="
    cell T3-PD-cc4 "${MODE}" 256 "${N_LARGE}" pfxN_w "${N_LARGE}" pfxN_m2 4 "${M2}"
    cell T3-PD-cc8 "${MODE}" 256 "${N_LARGE}" pfxN_w "${N_LARGE}" pfxN_m2 8 "${M2}"
}

case "${MODE}" in
    off)
        case "${SUB}" in
            smoke) run_tier1 ;;
            rest)  run_tier2_hbm; run_tier2_pfxn; run_tier3_pd ;;
            all)   run_tier1; run_tier2_hbm; run_tier2_pfxn; run_tier3_pd ;;
            *)     echo "未知子阶段: ${SUB}" >&2; exit 2 ;;
        esac
        ;;
    mooncake|memcache_rdma|memcache_shm|memcache_layerwise)
        case "${SUB}" in
            smoke) run_tier1 ;;
            rest)  run_tier2_pfxn; run_tier3_pd ;;
            all)   run_tier1; run_tier2_pfxn; run_tier3_pd ;;
            *)     echo "未知子阶段: ${SUB}" >&2; exit 2 ;;
        esac
        ;;
    *)
        echo "不支持的模式: ${MODE}" >&2
        exit 2
        ;;
esac

echo "[matrix] mode=${MODE} sub=${SUB} done=$(date '+%F %T')"
awk -F, 'NR>1{c[$2" "$7" "$8]++} END{for(k in c) print "[matrix][csv]", k, "rows=" c[k]}' "${CSV}" | sort
