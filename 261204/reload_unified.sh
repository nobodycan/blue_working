#!/bin/bash
# reload_unified.sh — 清场、切换存储模式、拉起关 DSpark 引擎并自动计算水位
# 用法: BENCH_ENV=/path/to/bench_env.sh bash reload_unified.sh off|mooncake|memcache_rdma|memcache_shm|memcache_layerwise [--force]
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${BENCH_ENV:-${SCRIPT_DIR}/bench_env.sh}"
if [ ! -f "${ENV_FILE}" ]; then
    echo "错误: 找不到配置文件 ${ENV_FILE}" >&2
    exit 1
fi
# shellcheck disable=SC1090
source "${ENV_FILE}"

MODE="${1:?用法: $0 off|mooncake|memcache_rdma|memcache_shm|memcache_layerwise [--force]}"
FORCE_FLAG=""
if [ "${2:-}" = "--force" ]; then
    FORCE_FLAG="--force"
fi

case "${MODE}" in
    off|mooncake|memcache_rdma|memcache_shm|memcache_layerwise) ;;
    *) echo "错误: 不支持的模式 ${MODE}" >&2; exit 1 ;;
esac

[ -n "${WORK_DIR}" ] || { echo "错误: WORK_DIR 未设置" >&2; exit 1; }
mkdir -p "${WORK_DIR}"
LOG="${WORK_DIR}/serve_${MODE}.log"

echo "[reload] mode=${MODE} reload_mode=${RELOAD_MODE} start=$(date '+%F %T')"

# 1. 停止旧引擎并清理环境
if [ "${RELOAD_MODE}" = "recreate_container" ]; then
    echo "[reload] 1) recreate_container: 删除旧容器并等待 HBM 回收"
    docker rm -f "${SERVE_CONTAINER}" 2>/dev/null || true
    bash "${SCRIPT_DIR}/kill_engine_unified.sh"
    [ -n "${CONTAINER_START_SCRIPT}" ] && [ -f "${CONTAINER_START_SCRIPT}" ] || {
        echo "错误: RELOAD_MODE=recreate_container 但 CONTAINER_START_SCRIPT 无效: ${CONTAINER_START_SCRIPT:-<unset>}" >&2
        exit 2
    }
    echo "[reload] 1b) 执行容器重建脚本 ${CONTAINER_START_SCRIPT}"
    bash "${CONTAINER_START_SCRIPT}"
else
    echo "[reload] 1) in_container: 停止引擎与 Meta 服务并回收 HBM"
    bash "${SCRIPT_DIR}/kill_engine_unified.sh"
fi

# 2. 非 off 模式：渲染配置并拉起 MetaService / mooncake_master
if [ "${MODE}" != "off" ]; then
    echo "[reload] 2) 渲染配置文件并启动元数据服务"
    BENCH_ENV="${ENV_FILE}" bash "${SCRIPT_DIR}/render_configs.sh" "${WORK_DIR}" || exit 2
    BENCH_ENV="${ENV_FILE}" bash "${SCRIPT_DIR}/start_meta_service.sh" "${MODE}" || exit 2
fi

# 3. 启动引擎（容器内运行 serve_dsv4_unified.sh）
echo "[reload] 3) 拉起引擎 (DSpark=OFF) -> ${LOG}"
: > "${LOG}"
docker exec -d "${SERVE_CONTAINER}" bash -c \
    "nohup env BENCH_ENV='${ENV_FILE}' STORE_MODE='${MODE}' bash '${SCRIPT_DIR}/serve_dsv4_unified.sh' ${FORCE_FLAG} > '${LOG}' 2>&1"

# 4. 等待 /health=200（最长 50 分钟）
OK=0
for i in $(seq 1 200); do
    CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${VLLM_API}/health" 2>/dev/null || echo 000)
    if [ "${CODE}" = "200" ]; then
        echo "[reload] health=200 after $((i * 15))s"
        OK=1
        break
    fi
    if [ $((i % 4)) -eq 0 ]; then
        echo "[reload][$(date '+%T')] health=${CODE} tail: $(tail -1 "${LOG}" 2>/dev/null | cut -c1-160)"
    fi
    if ! docker exec "${SERVE_CONTAINER}" pgrep -f 'vllm serve' >/dev/null 2>&1 && [ "${i}" -gt 2 ]; then
        echo "[reload] ERROR: vllm serve 进程已提前退出，日志尾部：" >&2
        tail -50 "${LOG}" >&2 || true
        exit 3
    fi
    sleep 15
done

if [ "${OK}" -ne 1 ]; then
    echo "[reload] FAILED: health 未就绪" >&2
    tail -60 "${LOG}" >&2 || true
    exit 2
fi

# 5. 日志水位提取与 N_LARGE 自动测算
echo "[reload] 5) 启动日志 KV 水位摘要"
grep -nE 'NPU KV cache size|kv lcm block sizes|kv cache group sizes|Available KV cache memory|Starting vLLM API server|AscendStore|Mooncake|Memcache|memcache|store' "${LOG}" 2>/dev/null | tail -35 || true

KV_TOK=$(grep -oE 'NPU KV cache size: [0-9,]+' "${LOG}" 2>/dev/null | tail -1 | tr -dc '0-9')
LCM_SZ=$(grep -oE 'kv lcm block sizes [0-9]+' "${LOG}" 2>/dev/null | tail -1 | awk '{print $NF}')
if [ -n "${KV_TOK}" ] && [ -n "${LCM_SZ}" ] && [ "${LCM_SZ}" -gt 0 ]; then
    awk -v c="${KV_TOK}" -v l="${LCM_SZ}" -v inlen="${INPUT_LEN}" -v rr="${REPEAT_RATE}" '
        BEGIN {
            lpfx = int((inlen * rr) / l) * l;
            nhbm = (lpfx > 0) ? int(c / lpfx) : 0;
            x = 1.8 * nhbm;
            nlarge = (x == int(x)) ? int(x) : int(x) + 1;
            printf "[reload][水位标定] C_HBM=%d tokens | LCM=%d | L_pfx=%d | N_HBM=%d | 建议 N_LARGE=%d\n", c, l, lpfx, nhbm, nlarge;
        }
    '
fi

# 6. 模式与去 DSpark 自检
echo "[reload] 6) 参数与模式自检"
PS_ARGS=$(docker exec "${SERVE_CONTAINER}" bash -c "ps -eo args | grep '[v]llm serve'" 2>/dev/null || true)
HAS_DSPARK=$(printf '%s\n' "${PS_ARGS}" | grep -cE 'speculative-config|dspark' || true)
HAS_CONN=$(printf '%s\n' "${PS_ARGS}" | grep -c 'AscendStoreConnector' || true)
echo "[reload] dspark_flags=${HAS_DSPARK} | AscendStoreConnector=${HAS_CONN}"

if [ "${HAS_DSPARK:-0}" -ne 0 ]; then
    echo "[reload] ERROR: 检测到 DSpark/speculative-config 参数，违反去 DSpark 约定！" >&2
    exit 3
fi

MET=$(curl -s --max-time 5 "${VLLM_API}/metrics" 2>/dev/null || true)
L1_LINES=$(printf '%s\n' "${MET}" | grep -c '^vllm:prefix_cache_queries_total' || true)
L2_LINES=$(printf '%s\n' "${MET}" | grep -c '^vllm:ascend_store_' || true)
echo "[reload] /metrics prefix_cache_queries=${L1_LINES} | ascend_store=${L2_LINES}"

if [ "${MODE}" = "off" ]; then
    [ "${HAS_CONN:-0}" -eq 0 ] || { echo "[reload] ERROR: off 模式不应出现 AscendStoreConnector" >&2; exit 3; }
else
    [ "${HAS_CONN:-0}" -ge 1 ] || { echo "[reload] ERROR: ${MODE} 模式缺少 AscendStoreConnector" >&2; exit 3; }
    EXPECTED_BACKEND="memcache"
    [ "${MODE}" = "mooncake" ] && EXPECTED_BACKEND="mooncake"
    printf '%s\n' "${PS_ARGS}" | grep -q "\"backend\":\"${EXPECTED_BACKEND}\"" || {
        echo "[reload] ERROR: 进程参数中未匹配到 backend=${EXPECTED_BACKEND}" >&2
        exit 3
    }
fi

free -g || true
echo "[reload] done $(date '+%F %T')"
