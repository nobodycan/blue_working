#!/bin/bash
# kill_engine_unified.sh — 精确停止引擎与存储元数据服务、清理 /dev/shm 残留并等待 HBM 归零
# 用法: BENCH_ENV=/path/to/bench_env.sh bash kill_engine_unified.sh
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${BENCH_ENV:-${SCRIPT_DIR}/bench_env.sh}"
if [ ! -f "${ENV_FILE}" ]; then
    echo "错误: 找不到配置文件 ${ENV_FILE}" >&2
    exit 1
fi
# shellcheck disable=SC1090
source "${ENV_FILE}"

echo "[kill] $(date '+%F %T') container=${SERVE_CONTAINER}"

# 1. 容器内精确终止 vLLM 与元数据服务进程
if docker ps --format '{{.Names}}' | grep -qx "${SERVE_CONTAINER}"; then
    docker exec "${SERVE_CONTAINER}" bash -c "
        pkill -TERM -f 'vllm serve' 2>/dev/null || true
        pkill -TERM -f 'VLLM::EngineCore' 2>/dev/null || true
        pkill -TERM -f 'VLLM::Worker_TP' 2>/dev/null || true
        pkill -TERM -f 'mooncake_master' 2>/dev/null || true
        pkill -TERM -f 'mmc_meta_service' 2>/dev/null || true
        pkill -TERM -f 'memcache_hybrid.*MetaService' 2>/dev/null || true
        sleep 3
        pkill -9 -f 'vllm serve' 2>/dev/null || true
        pkill -9 -f 'VLLM::EngineCore' 2>/dev/null || true
        pkill -9 -f 'VLLM::Worker_TP' 2>/dev/null || true
        pkill -9 -f 'mooncake_master' 2>/dev/null || true
        pkill -9 -f 'mmc_meta_service' 2>/dev/null || true
        pkill -9 -f 'memcache_hybrid.*MetaService' 2>/dev/null || true
    " 2>/dev/null || true
fi

# 2. 宿主机兜底终止 NPU 占用进程（防止僵尸 Worker 残留）
if command -v npu-smi >/dev/null 2>&1; then
    PIDS=$(npu-smi info -t proc-mem -i 0 2>/dev/null | grep -oE 'Process id:[0-9]+' | grep -oE '[0-9]+' | sort -u || true)
    if [ -n "${PIDS}" ]; then
        echo "[kill] host npu pids: ${PIDS}"
        for p in ${PIDS}; do
            kill -9 "${p}" 2>/dev/null && echo "[kill] killed pid=${p}" || true
        done
    fi
fi
pkill -9 -f 'VLLM::EngineCore' 2>/dev/null || true
pkill -9 -f 'VLLM::Worker_TP' 2>/dev/null || true
pkill -9 -f 'mooncake_master' 2>/dev/null || true
pkill -9 -f 'mmc_meta_service' 2>/dev/null || true

# 3. 清理 /dev/shm 中的 MemCache/MemFabric 共享内存残留（尤其 host_shm 切组后必清）
if docker ps --format '{{.Names}}' | grep -qx "${SERVE_CONTAINER}"; then
    docker exec "${SERVE_CONTAINER}" bash -c "rm -rf /dev/shm/mmc* /dev/shm/memfabric* /dev/shm/ock* 2>/dev/null || true" 2>/dev/null || true
fi
rm -rf /dev/shm/mmc* /dev/shm/memfabric* /dev/shm/ock* 2>/dev/null || true

# 4. 等待 NPU HBM 回收（兼容 65536 / 32768 等卡容，匹配字段以 / 结尾的 HBM-Usage 列）
if command -v npu-smi >/dev/null 2>&1; then
    for i in $(seq 1 60); do
        MAX_HBM=$(npu-smi info 2>/dev/null | awk '
            {
                for (j = 1; j < NF; j++) {
                    if ($j ~ /\/$/ && $(j+1) ~ /^[0-9]+$/ && ($(j+1)+0) >= 16384) {
                        v = $j; sub(/\/$/, "", v);
                        if ((v + 0) > m) m = v + 0;
                    }
                }
            }
            END { printf "%d", m + 0 }
        ')
        echo "[kill] hbm_max=${MAX_HBM}MB (check ${i}/60)"
        if [ "${MAX_HBM}" -lt 2000 ]; then
            echo "[kill] HBM released"
            break
        fi
        sleep 5
    done
    npu-smi info 2>/dev/null | head -22 || true
fi

free -g || true
echo "[kill] done $(date '+%F %T')"
