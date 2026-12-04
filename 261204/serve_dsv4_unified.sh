#!/bin/bash
# serve_dsv4_unified.sh — 单机 PD 混部三方对照统一启动脚本（沿用基线参数，全程关闭 DSpark，零硬编码）
# 用法:
#   BENCH_ENV=/path/to/bench_env.sh STORE_MODE=off bash serve_dsv4_unified.sh
#   BENCH_ENV=/path/to/bench_env.sh bash serve_dsv4_unified.sh memcache_rdma --dry-run
#   STORE_MODE 取值: off | mooncake | memcache_rdma | memcache_shm | memcache_layerwise
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${BENCH_ENV:-${SCRIPT_DIR}/bench_env.sh}"
if [ ! -f "${ENV_FILE}" ]; then
    echo "错误: 找不到配置文件 ${ENV_FILE}" >&2
    exit 1
fi
# shellcheck disable=SC1090
source "${ENV_FILE}"

DRY_RUN=0
FORCE=0
POSITIONAL_MODE=""
for arg in "$@"; do
    case "${arg}" in
        --dry-run) DRY_RUN=1 ;;
        --force)   FORCE=1 ;;
        -h|--help)
            echo "用法: BENCH_ENV=<path> STORE_MODE=<mode> bash $0 [--dry-run] [--force]"
            echo "  mode: off | mooncake | memcache_rdma | memcache_shm | memcache_layerwise"
            exit 0
            ;;
        off|mooncake|memcache_rdma|memcache_shm|memcache_layerwise)
            POSITIONAL_MODE="${arg}"
            ;;
        *)
            echo "未知参数: ${arg}" >&2
            exit 1
            ;;
    esac
done

STORE_MODE="${STORE_MODE:-${POSITIONAL_MODE}}"
if [ -z "${STORE_MODE}" ]; then
    echo "错误: 请通过环境变量 STORE_MODE=... 或位置参数指定模式 (off|mooncake|memcache_rdma|memcache_shm|memcache_layerwise)" >&2
    exit 1
fi

# ===== 1. 全组 100% 一致的基础环境变量 =====
export PYTHONHASHSEED=0
export OMP_NUM_THREADS="${OMP_NUM_THREADS:-10}"
# export PYTORCH_NPU_ALLOC_CONF=expandable_segments:True   # 25.5.0 driver 下停用（与原基线一致）
export HCCL_BUFFSIZE="${HCCL_BUFFSIZE:-1024}"
export TASK_QUEUE_ENABLE=1
export HCCL_OP_EXPANSION_MODE=AIV
export ASCEND_RT_VISIBLE_DEVICES="${ASCEND_DEVICES}"
export HCCL_NPU_SOCKET_PORT_RANGE="${HCCL_PORT_RANGE}"

# ===== 2. 模型与分片校验（--dry-run 时仅检查非空） =====
if [ -z "${MODEL_PATH}" ]; then
    echo "错误: MODEL_PATH 未配置，请在 ${ENV_FILE} 中填写实际权重路径" >&2
    exit 1
fi
if [ "${DRY_RUN}" -eq 0 ]; then
    if [ ! -d "${MODEL_PATH}" ]; then
        echo "错误: 模型目录不存在: ${MODEL_PATH}" >&2
        exit 1
    fi
    if [ "${MIN_WEIGHT_SHARDS:-0}" -gt 0 ]; then
        SHARDS=$(find "${MODEL_PATH}" -maxdepth 1 -name "${WEIGHT_SHARD_GLOB}" 2>/dev/null | wc -l)
        if [ "${SHARDS}" -lt "${MIN_WEIGHT_SHARDS}" ] && [ "${FORCE}" -eq 0 ]; then
            echo "警告: 仅检测到 ${SHARDS}/${MIN_WEIGHT_SHARDS} 个权重分片 (${WEIGHT_SHARD_GLOB})！传 --force 可跳过" >&2
            exit 1
        fi
    fi
fi

EXTRA_ARGS=()
if [ -n "${KV_CACHE_MEMORY:-}" ]; then
    EXTRA_ARGS+=(--kv-cache-memory "${KV_CACHE_MEMORY}")
fi
if [ "${ENABLE_DSA_CP}" = "1" ]; then
    EXTRA_ARGS+=(--additional-config '{"enable_cpu_binding":true,"enable_dsa_cp":true,"ascend_compilation_config":{"enable_npugraph_ex":false}}')
fi

# ===== 3. 存储后端差异注入（唯一允许变化的变量） =====
require_cfg() {
    local f="$1"
    if [ "${DRY_RUN}" -eq 0 ] && [ ! -s "${f}" ]; then
        echo "错误: 缺失或为空配置文件 ${f}（请先运行 render_configs.sh）" >&2
        exit 1
    fi
}

case "${STORE_MODE}" in
    off)
        unset MOONCAKE_CONFIG_PATH MMC_META_CONFIG_PATH MMC_LOCAL_CONFIG_PATH || true
        ;;
    mooncake)
        [ -n "${WORK_DIR}" ] || { echo "错误: WORK_DIR 未设置" >&2; exit 1; }
        unset MMC_META_CONFIG_PATH MMC_LOCAL_CONFIG_PATH || true
        export MOONCAKE_CONFIG_PATH="${WORK_DIR}/mooncake.json"
        require_cfg "${MOONCAKE_CONFIG_PATH}"
        KV_TRANSFER_CONFIG='{"kv_connector":"AscendStoreConnector","kv_role":"kv_both","kv_connector_extra_config":{"backend":"mooncake","use_layerwise":false,"load_async":true,"lookup_rpc_port":0}}'
        EXTRA_ARGS+=(--kv-transfer-config "${KV_TRANSFER_CONFIG}")
        ;;
    memcache_rdma|memcache_shm)
        [ -n "${WORK_DIR}" ] || { echo "错误: WORK_DIR 未设置" >&2; exit 1; }
        unset MOONCAKE_CONFIG_PATH || true
        export MMC_META_CONFIG_PATH="${WORK_DIR}/mmc-meta.conf"
        export MMC_LOCAL_CONFIG_PATH="${WORK_DIR}/mmc-local-${STORE_MODE}.conf"
        require_cfg "${MMC_META_CONFIG_PATH}"
        require_cfg "${MMC_LOCAL_CONFIG_PATH}"
        KV_TRANSFER_CONFIG='{"kv_connector":"AscendStoreConnector","kv_role":"kv_both","kv_connector_extra_config":{"backend":"memcache","use_layerwise":false,"load_async":true,"lookup_rpc_port":0}}'
        EXTRA_ARGS+=(--kv-transfer-config "${KV_TRANSFER_CONFIG}")
        ;;
    memcache_layerwise)
        [ -n "${WORK_DIR}" ] || { echo "错误: WORK_DIR 未设置" >&2; exit 1; }
        unset MOONCAKE_CONFIG_PATH || true
        export MMC_META_CONFIG_PATH="${WORK_DIR}/mmc-meta.conf"
        export MMC_LOCAL_CONFIG_PATH="${WORK_DIR}/mmc-local-${MMC_LAYERWISE_PROTO:-memcache_rdma}.conf"
        require_cfg "${MMC_META_CONFIG_PATH}"
        require_cfg "${MMC_LOCAL_CONFIG_PATH}"
        KV_TRANSFER_CONFIG='{"kv_connector":"AscendStoreConnector","kv_role":"kv_both","kv_connector_extra_config":{"backend":"memcache","use_layerwise":true,"load_async":false,"lookup_rpc_port":0}}'
        EXTRA_ARGS+=(--kv-transfer-config "${KV_TRANSFER_CONFIG}")
        ;;
    *)
        echo "错误: 不支持的 STORE_MODE=${STORE_MODE}" >&2
        exit 1
        ;;
esac

# ===== 4. 组装最终命令（沿用基线参数，明确不传入投机解码参数以保持关闭状态） =====
CMD=(
    vllm serve "${MODEL_PATH}"
    --max-model-len "${MAX_MODEL_LEN}"
    --max-num-batched-tokens "${MAX_NUM_BATCHED_TOKENS}"
    --served-model-name "${SERVED_MODEL_NAME}"
    --gpu-memory-utilization "${GPU_MEM_UTIL}"
    --max-num-seqs "${MAX_NUM_SEQS}"
    --data-parallel-size 1
    --tensor-parallel-size 8
    --enable-expert-parallel
    --tokenizer-mode deepseek_v4
    --tool-call-parser deepseek_v4
    --enable-auto-tool-choice
    --reasoning-parser deepseek_v4
    --no-disable-hybrid-kv-cache-manager
    --model-loader-extra-config='{"enable_multithread_load": true, "num_threads": 128}'
    --quantization ascend
    --port "${VLLM_PORT}"
    --enable-prefix-caching
    --block-size "${BLOCK_SIZE}"
    --attention_config.indexer_kv_dtype int8
    --compilation-config '{"cudagraph_mode": "FULL_DECODE_ONLY"}'
    "${EXTRA_ARGS[@]}"
)

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "=== [DRY-RUN] STORE_MODE=${STORE_MODE} ==="
    echo "PYTHONHASHSEED=${PYTHONHASHSEED}"
    echo "ASCEND_RT_VISIBLE_DEVICES=${ASCEND_RT_VISIBLE_DEVICES}"
    echo "MOONCAKE_CONFIG_PATH=${MOONCAKE_CONFIG_PATH:-<unset>}"
    echo "MMC_META_CONFIG_PATH=${MMC_META_CONFIG_PATH:-<unset>}"
    echo "MMC_LOCAL_CONFIG_PATH=${MMC_LOCAL_CONFIG_PATH:-<unset>}"
    printf 'CMD:'
    printf ' %q' "${CMD[@]}"
    echo ""
    exit 0
fi

exec "${CMD[@]}"
