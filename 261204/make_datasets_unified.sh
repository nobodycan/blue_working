#!/bin/bash
# make_datasets_unified.sh — 在压测容器内生成 Master 数据集并按 N_LARGE 切分 Round-Robin 静态切片
# 用法: BENCH_ENV=/path/to/bench_env.sh bash make_datasets_unified.sh [--regen]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${BENCH_ENV:-${SCRIPT_DIR}/bench_env.sh}"
if [ ! -f "${ENV_FILE}" ]; then
    echo "错误: 找不到配置文件 ${ENV_FILE}" >&2
    exit 1
fi
# shellcheck disable=SC1090
source "${ENV_FILE}"

REGEN=0
[ "${1:-}" = "--regen" ] && REGEN=1

[ -n "${WORK_DIR}" ] || { echo "错误: WORK_DIR 未设置" >&2; exit 1; }
[ -n "${AISBENCH_TOOLS_DIR}" ] || { echo "错误: AISBENCH_TOOLS_DIR 未设置" >&2; exit 1; }
[ -n "${MODEL_PATH}" ] || { echo "错误: MODEL_PATH 未设置" >&2; exit 1; }
[ -n "${N_LARGE}" ] || {
    echo "错误: N_LARGE 未设置！请先运行 reload_unified.sh off 标定关 DSpark 后的 N_HBM 与 N_LARGE 并回填 bench_env.sh" >&2
    exit 1
}

TOTAL_N=$(( N_LARGE * 6 ))
[ "${TOTAL_N}" -lt 72 ] && TOTAL_N=72
TOTAL_1=72

MASTER_DIR="${WORK_DIR}/datasets/master"
OUT_DIR="${WORK_DIR}/datasets"
mkdir -p "${MASTER_DIR}" "${OUT_DIR}"

SN="${MASTER_DIR}/master_pfx${N_LARGE}_n${TOTAL_N}.jsonl"
S1="${MASTER_DIR}/master_pfx1_n${TOTAL_1}.jsonl"

if [ "${REGEN}" -eq 1 ] || [ ! -s "${SN}" ] || [ ! -s "${S1}" ]; then
    echo "[dataset] 在 ${BENCH_CONTAINER} 内生成 Master 数据集 (N_LARGE=${N_LARGE}, TOTAL_N=${TOTAL_N})..."
    docker exec \
        -e AISBENCH_TOOLS_DIR="${AISBENCH_TOOLS_DIR}" \
        -e MODEL_PATH="${MODEL_PATH}" \
        -e DATASET_MASTER_DIR="${MASTER_DIR}" \
        -e INPUT_LEN="${INPUT_LEN}" \
        -e REPEAT_RATE="${REPEAT_RATE}" \
        -e N_LARGE="${N_LARGE}" \
        -e SEED="${SEED}" \
        -e TOTAL_N_PFXN="${TOTAL_N}" \
        -e TOTAL_N_PFX1="${TOTAL_1}" \
        "${BENCH_CONTAINER}" python3 "${SCRIPT_DIR}/gen_prefix_datasets.py"
else
    echo "[dataset] 复用已有 Master 数据集: ${SN} & ${S1}"
fi

for f in "${SN}" "${S1}"; do
    [ -s "${f}" ] || { echo "[dataset] ERROR: 缺失 ${f}" >&2; exit 2; }
done

mk_slice() { # name src from to expected
    local name="$1" src="$2" from="$3" to="$4" exp="$5"
    sed -n "${from},${to}p" "${src}" > "${OUT_DIR}/${name}.jsonl"
    local n
    n=$(wc -l < "${OUT_DIR}/${name}.jsonl")
    echo "[slice] ${name}.jsonl lines=${n} (expect ${exp}, range=${from}..${to})"
    if [ "${n}" -ne "${exp}" ]; then
        echo "[slice] ERROR: ${name} 行数校验失败" >&2
        exit 2
    fi
}

M2=$(( N_LARGE * 2 ))
[ "${M2}" -lt 24 ] && M2=24
M60=$(( N_LARGE * 5 ))
[ "${M60}" -lt 60 ] && M60=60

# pfxN: 第 1 轮 (1..N_LARGE) 为 Warmup；第 2 轮起 (N_LARGE+1..) 为 Measure（严格 Round-Robin）
mk_slice pfxN_w   "${SN}" 1 "${N_LARGE}" "${N_LARGE}"
mk_slice pfxN_m2  "${SN}" $(( N_LARGE + 1 )) $(( N_LARGE + M2 )) "${M2}"
mk_slice pfxN_m60 "${SN}" $(( N_LARGE + 1 )) $(( N_LARGE + M60 )) "${M60}"

# pfx1: 固定单前缀对比切片
mk_slice pfx1_w2  "${S1}" 1 2 2
mk_slice pfx1_w12 "${S1}" 1 12 12
mk_slice pfx1_m6  "${S1}" 3 8 6
mk_slice pfx1_m30 "${S1}" 13 42 30
mk_slice pfx1_m60 "${S1}" 13 72 60

echo "[dataset] 全部切片就绪: ${OUT_DIR}"
