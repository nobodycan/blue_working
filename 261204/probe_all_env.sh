#!/bin/bash
# probe_all_env.sh — Phase 0 只读环境与双门禁探测脚本（零硬编码，不修改任何环境）
# 用法: BENCH_ENV=/path/to/bench_env.sh bash probe_all_env.sh
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${BENCH_ENV:-${SCRIPT_DIR}/bench_env.sh}"
if [ ! -f "${ENV_FILE}" ]; then
    echo "错误: 找不到配置文件 ${ENV_FILE}（请先由 bench_env.sh.example 复制并填写 bench_env.sh）" >&2
    exit 1
fi
# shellcheck disable=SC1090
source "${ENV_FILE}"

echo "================================================================="
echo "Phase 0 只读探测启动: $(date '+%F %T')"
echo "ENV_FILE=${ENV_FILE} | EXEC_MODE=${EXEC_MODE} | RUN_TAG=${RUN_TAG}"
echo "SERVE_CONTAINER=${SERVE_CONTAINER} | BENCH_CONTAINER=${BENCH_CONTAINER}"
echo "WORK_DIR=${WORK_DIR:-<未设置>} | MODEL_PATH=${MODEL_PATH:-<未设置>}"
echo "L2_POOL_SIZE_PER_CARD=${L2_POOL_SIZE_PER_CARD} | BLOCK_SIZE=${BLOCK_SIZE}"
echo "================================================================="

run_cmd() {
    echo "---- \$ $*"
    "$@" 2>&1 || echo "[rc=$?]"
}

# 辅助：将带单位大小（如 64GB / 64G / 512M）粗略换算为 GiB 整数（用于门禁评估）
to_gib() {
    local raw="${1^^}"
    if [[ "${raw}" =~ ^([0-9]+)(GB|G)?$ ]]; then
        echo "${BASH_REMATCH[1]}"
    elif [[ "${raw}" =~ ^([0-9]+)(TB|T)$ ]]; then
        echo "$(( BASH_REMATCH[1] * 1024 ))"
    elif [[ "${raw}" =~ ^([0-9]+)(MB|M)$ ]]; then
        echo "$(( BASH_REMATCH[1] / 1024 ))"
    else
        echo "0"
    fi
}

echo ""
echo "===== [A] 宿主机资源、CPU/DRAM 与 NPU 状态 ====="
run_cmd hostname
run_cmd uptime
run_cmd free -g
run_cmd sh -c "grep -E 'MemTotal|MemAvailable|Buffers|Cached|SwapTotal' /proc/meminfo"
run_cmd sh -c "nproc; uname -r"
run_cmd df -h /
[ -n "${WORK_DIR}" ] && [ -d "${WORK_DIR}" ] && run_cmd df -h "${WORK_DIR}"
run_cmd sh -c "npu-smi info 2>&1 | head -60"
run_cmd sh -c "npu-smi info -t board -i 0 2>&1 | head -30"

echo ""
echo "===== [B] NPU RoCE 物理链路与光模块检查（0..7 卡） ====="
ROCE_UP_COUNT=0
OPTICAL_OK_COUNT=0
if command -v hccn_tool >/dev/null 2>&1; then
    for idx in 0 1 2 3 4 5 6 7; do
        LINK_OUT=$(hccn_tool -i "${idx}" -link -g 2>&1 || true)
        OPT_OUT=$(hccn_tool -i "${idx}" -optical -g 2>&1 | tr '\n' ' ' || true)
        echo "dev${idx}: link=[${LINK_OUT}] | optical=[${OPT_OUT}]"
        echo "${LINK_OUT}" | grep -qi 'UP' && ROCE_UP_COUNT=$((ROCE_UP_COUNT + 1))
        echo "${OPT_OUT}" | grep -qi 'present' && ! echo "${OPT_OUT}" | grep -qi 'not present' && OPTICAL_OK_COUNT=$((OPTICAL_OK_COUNT + 1))
    done
else
    echo "[warn] 宿主机未找到 hccn_tool"
fi
[ -f /etc/hccn.conf ] && { echo "---- /etc/hccn.conf (head)"; head -32 /etc/hccn.conf; }
run_cmd ip route

echo ""
echo "===== [C] 容器状态、/dev/shm 容量与当前服务 ====="
run_cmd docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}\t{{.Size}}'
SERVE_SHM_GIB=0
if docker ps -a --format '{{.Names}}' | grep -qx "${SERVE_CONTAINER}"; then
    echo "---- ${SERVE_CONTAINER} Mounts/Binds"
    docker inspect "${SERVE_CONTAINER}" --format '{{json .HostConfig.Binds}}' 2>&1
    SHM_BYTES=$(docker inspect "${SERVE_CONTAINER}" --format '{{json .HostConfig.ShmSize}}' 2>/dev/null || echo 0)
    SERVE_SHM_GIB=$(awk -v b="${SHM_BYTES:-0}" 'BEGIN{printf "%.1f", b/1073741824}')
    echo "SERVE_SHM_BYTES=${SHM_BYTES} (${SERVE_SHM_GIB} GiB)"
    echo "---- ${SERVE_CONTAINER} df -h /dev/shm"
    docker exec "${SERVE_CONTAINER}" df -h /dev/shm 2>&1
    echo "---- ${SERVE_CONTAINER} running vllm"
    docker exec "${SERVE_CONTAINER}" bash -c "ps -eo pid,args | grep '[v]llm serve'" 2>&1 || echo "(no active vllm serve)"
else
    echo "[warn] 容器 ${SERVE_CONTAINER} 不存在或未启动"
fi

if docker ps -a --format '{{.Names}}' | grep -qx "${BENCH_CONTAINER}"; then
    echo "---- ${BENCH_CONTAINER} df -h /dev/shm"
    docker exec "${BENCH_CONTAINER}" df -h /dev/shm 2>&1
else
    echo "[warn] 容器 ${BENCH_CONTAINER} 不存在或未启动"
fi
echo "---- ${VLLM_API}/health"
curl -s -o /dev/null -w "health=%{http_code}\n" --max-time 5 "${VLLM_API}/health" 2>&1 || true

echo ""
echo "===== [D] 容器内 Mooncake & 昇腾 MemCache 依赖栈 ====="
MEMCACHE_PKG_OK=0
MOONCAKE_PKG_OK=0
if docker ps --format '{{.Names}}' | grep -qx "${SERVE_CONTAINER}"; then
    echo "---- pip list (filtered)"
    PIP_OUT=$(docker exec "${SERVE_CONTAINER}" pip list 2>/dev/null | grep -iE 'mooncake|memcache|memfabric|vllm|torch-npu|transfer' || true)
    echo "${PIP_OUT}"
    echo "${PIP_OUT}" | grep -qi 'memcache' && MEMCACHE_PKG_OK=1
    echo "${PIP_OUT}" | grep -qi 'mooncake' && MOONCAKE_PKG_OK=1

    echo "---- binaries & python imports (过滤 vllm_ascend stdout INFO)"
    docker exec "${SERVE_CONTAINER}" bash -c '
        echo "RESULT:mooncake_master=$(command -v mooncake_master || echo MISSING)"
        echo "RESULT:mmc_meta_service=$(command -v mmc_meta_service || echo MISSING)"
        python3 - <<PY 2>/dev/null | grep "^RESULT:" || true
for mod in ["mooncake", "memfabric_hybrid", "memcache_hybrid", "vllm", "vllm_ascend"]:
    try:
        m = __import__(mod)
        ver = getattr(m, "__version__", "?")
        path = getattr(m, "__file__", "?")
        print(f"RESULT:import_{mod}=OK({ver}) {path}")
    except Exception as e:
        print(f"RESULT:import_{mod}=FAIL({e})")
try:
    from memcache_hybrid import MetaService
    print("RESULT:MetaService=OK")
except Exception as e:
    print(f"RESULT:MetaService=FAIL({e})")
PY
    ' 2>&1
fi

echo ""
echo "===== [E] AscendStoreConnector 与 MemcacheBackend 源码兼容性核查 ====="
if docker ps --format '{{.Names}}' | grep -qx "${SERVE_CONTAINER}"; then
    VLLM_ASCEND_ROOT=$(docker exec "${SERVE_CONTAINER}" python3 -c "import vllm_ascend, os; print('RESULT_ROOT=' + os.path.dirname(vllm_ascend.__file__))" 2>/dev/null | grep '^RESULT_ROOT=' | head -1 | cut -d= -f2-)
    echo "VLLM_ASCEND_ROOT=${VLLM_ASCEND_ROOT:-<探测失败>}"
    if [ -n "${VLLM_ASCEND_ROOT}" ]; then
        docker exec "${SERVE_CONTAINER}" bash -c "
            ROOT='${VLLM_ASCEND_ROOT}'
            echo '---- connector & backend files ----'
            find \"\${ROOT}\" -maxdepth 6 -type f \( -iname '*store*connector*.py' -o -iname '*memcache*.py' -o -iname '*mooncake*.py' \) 2>/dev/null | sort
            MC_FILE=\$(find \"\${ROOT}\" -maxdepth 6 -type f -iname '*memcache_backend*.py' 2>/dev/null | head -1)
            CONN_FILE=\$(find \"\${ROOT}\" -maxdepth 6 -type f -iname 'ascend_store_connector.py' 2>/dev/null | head -1)
            if [ -n \"\${CONN_FILE}\" ]; then
                echo '---- ascend_store_connector keywords ----'
                grep -nE 'backend|memcache|mooncake|use_layerwise|load_async|hybrid|kvpool hit tokens|Initializing' \"\${CONN_FILE}\" | head -60
            fi
            if [ -n \"\${MC_FILE}\" ]; then
                echo '---- memcache_backend keywords ----'
                grep -nE 'class |def |MMC_|aggregate|use_layerwise|hybrid|Initializing|batch_get|batch_put|NotImplementedError' \"\${MC_FILE}\" | head -60
            fi
        " 2>&1
    fi
fi

echo ""
echo "===== [F] 压测工具、模型与参考启动脚本核查 ====="
if [ -n "${MODEL_PATH}" ]; then
    echo "MODEL_PATH=${MODEL_PATH} exists=$( [ -d "${MODEL_PATH}" ] && echo YES || echo NO )"
    [ -d "${MODEL_PATH}" ] && echo "weight shards (${WEIGHT_SHARD_GLOB})=$(find "${MODEL_PATH}" -maxdepth 1 -name "${WEIGHT_SHARD_GLOB}" 2>/dev/null | wc -l)"
else
    echo "[warn] MODEL_PATH 未配置"
fi

if [ -n "${AISBENCH_TOOLS_DIR}" ]; then
    echo "AISBENCH_TOOLS_DIR=${AISBENCH_TOOLS_DIR} exists=$( [ -d "${AISBENCH_TOOLS_DIR}" ] && echo YES || echo NO )"
    if [ -f "${AISBENCH_TOOLS_DIR}/aisbench_test.py" ]; then
        echo "---- aisbench_test.py --dataset handling ----"
        grep -nE 'prefix_num|dataset|repeat_rate|Round|symlink' "${AISBENCH_TOOLS_DIR}/aisbench_test.py" | head -30
    fi
else
    echo "[warn] AISBENCH_TOOLS_DIR 未配置"
fi

if [ -n "${VLLM_BASE_SCRIPT}" ] && [ -f "${VLLM_BASE_SCRIPT}" ]; then
    echo "---- VLLM_BASE_SCRIPT=${VLLM_BASE_SCRIPT} 关键参数对照 ----"
    grep -nE 'block-size|max-model-len|gpu-memory-utilization|hybrid-kv|quantization|indexer_kv_dtype|compilation-config|speculative-config|PYTHONHASHSEED' "${VLLM_BASE_SCRIPT}" || true
fi

echo ""
echo "===== [G] Phase 0 双门禁自动汇总建议 ====="
CARD_GIB=$(to_gib "${L2_POOL_SIZE_PER_CARD}")
NEED_SHM_GIB=$(( CARD_GIB * MMC_WORLD_SIZE + 16 ))
echo "RoCE UP 卡数 = ${ROCE_UP_COUNT}/8 | 光模块在位 = ${OPTICAL_OK_COUNT}/8"
echo "Mooncake包 = ${MOONCAKE_PKG_OK} | MemCache包 = ${MEMCACHE_PKG_OK}"
echo "SERVE_CONTAINER /dev/shm = ${SERVE_SHM_GIB} GiB | G2b (host_shm) 建议最小需求 = ${NEED_SHM_GIB} GiB"

SHM_OK=$(awk -v a="${SERVE_SHM_GIB:-0}" -v n="${NEED_SHM_GIB}" 'BEGIN{print (a>=n)?1:0}')
if [ "${MEMCACHE_PKG_OK}" -eq 0 ]; then
    echo "[门禁结论 -> 情景 D] 缺失 memcache 相关包，请先在容器内安装 memfabric-hybrid / memcache-hybrid 后再继续。"
elif [ "${ROCE_UP_COUNT}" -eq 8 ] && [ "${SHM_OK}" -eq 1 ]; then
    echo "[门禁结论 -> 情景 A] RoCE 全通且 /dev/shm 充足：可执行全量 G0 -> G1 -> G2a -> G2b（兼容性通过可加 G2c）。"
elif [ "${ROCE_UP_COUNT}" -eq 8 ] && [ "${SHM_OK}" -eq 0 ]; then
    echo "[门禁结论 -> 情景 B] RoCE 全通但 /dev/shm 不足：可执行 G0 -> G1 -> G2a（G2b 需扩大容器 --shm-size 或同步缩池）。"
elif [ "${ROCE_UP_COUNT}" -lt 8 ] && [ "${SHM_OK}" -eq 1 ]; then
    echo "[门禁结论 -> 情景 C] RoCE 物理链路未通（G1/G2a 将触发 EI0009 阻塞），但 /dev/shm 充足：建议先暂停汇报，经确认后执行 G0 -> G2b (MemCache-SHM) 单机对照。"
else
    echo "[门禁结论 -> 阻塞] RoCE 未通且 /dev/shm 不足：请先接通 RoCE 光模块或扩大容器 --shm-size / 同步下调 L2_POOL_SIZE_PER_CARD。"
fi
echo "Phase 0 探测结束: $(date '+%F %T')"
