#!/bin/bash
# start_meta_service.sh — 启动 Mooncake Master 或昇腾 MemCache MetaService
# 用法: BENCH_ENV=/path/to/bench_env.sh bash start_meta_service.sh mooncake|memcache_rdma|memcache_shm|memcache_layerwise
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${BENCH_ENV:-${SCRIPT_DIR}/bench_env.sh}"
if [ ! -f "${ENV_FILE}" ]; then
    echo "错误: 找不到配置文件 ${ENV_FILE}" >&2
    exit 1
fi
# shellcheck disable=SC1090
source "${ENV_FILE}"

MODE="${1:-${STORE_MODE:-}}"
if [ -z "${MODE}" ] || [ "${MODE}" = "off" ]; then
    echo "[meta] mode=${MODE:-empty} 无需启动外部元数据服务"
    exit 0
fi
[ -n "${WORK_DIR}" ] || { echo "错误: WORK_DIR 未设置" >&2; exit 1; }
mkdir -p "${WORK_DIR}"

wait_port() {
    local host="$1" port="$2" tries="$3"
    for i in $(seq 1 "${tries}"); do
        if timeout 1 bash -c "echo > /dev/tcp/${host}/${port}" 2>/dev/null; then
            echo "[meta] port ${host}:${port} listening after ${i}s"
            return 0
        fi
        sleep 1
    done
    return 1
}

case "${MODE}" in
    mooncake)
        LOG="${WORK_DIR}/mooncake_master.log"
        : > "${LOG}"
        echo "[meta] starting mooncake_master on ${MOONCAKE_MASTER_IP}:${MOONCAKE_MASTER_PORT} -> ${LOG}"
        docker exec -d "${SERVE_CONTAINER}" bash -c \
            "nohup mooncake_master --rpc_port=${MOONCAKE_MASTER_PORT} --eviction_high_watermark_ratio=0.9 --eviction_ratio=0.1 --default_kv_lease_ttl=${MOONCAKE_LEASE_TTL_MS} > ${LOG} 2>&1"

        UP=0
        for i in $(seq 1 30); do
            if docker exec "${SERVE_CONTAINER}" pgrep -f "mooncake_master --rpc_port=${MOONCAKE_MASTER_PORT}" >/dev/null 2>&1; then
                echo "[meta] mooncake_master process up after ${i}s"
                UP=1
                break
            fi
            sleep 1
        done
        [ "${UP}" -eq 1 ] || { echo "[meta] ERROR: mooncake_master 进程启动失败" >&2; tail -30 "${LOG}" || true; exit 2; }
        wait_port "${MOONCAKE_MASTER_IP}" "${MOONCAKE_MASTER_PORT}" 20 || {
            echo "[meta] ERROR: mooncake_master 端口 ${MOONCAKE_MASTER_PORT} 未就绪" >&2
            tail -30 "${LOG}" || true
            exit 2
        }
        ;;

    memcache_rdma|memcache_shm|memcache_layerwise)
        META_CFG="${WORK_DIR}/mmc-meta.conf"
        [ -s "${META_CFG}" ] || { echo "错误: 缺失 ${META_CFG}（请先执行 render_configs.sh）" >&2; exit 1; }
        LOG="${WORK_DIR}/mmc_meta_service.log"
        : > "${LOG}"
        echo "[meta] starting MemCache MetaService (${MODE}) on ${MMC_META_IP}:${MMC_META_PORT} -> ${LOG}"
        docker exec -d "${SERVE_CONTAINER}" bash -c "
            export MMC_META_CONFIG_PATH='${META_CFG}'
            if command -v mmc_meta_service >/dev/null 2>&1; then
                nohup mmc_meta_service > '${LOG}' 2>&1
            else
                nohup python3 -c 'from memcache_hybrid import MetaService; MetaService.main()' > '${LOG}' 2>&1
            fi
        "

        UP=0
        for i in $(seq 1 30); do
            if docker exec "${SERVE_CONTAINER}" pgrep -f 'mmc_meta_service|MetaService\.main' >/dev/null 2>&1; then
                echo "[meta] MetaService process up after ${i}s"
                UP=1
                break
            fi
            sleep 1
        done
        [ "${UP}" -eq 1 ] || { echo "[meta] ERROR: MemCache MetaService 进程启动失败" >&2; tail -40 "${LOG}" || true; exit 2; }
        wait_port "${MMC_META_IP}" "${MMC_META_PORT}" 25 || {
            echo "[meta] ERROR: MemCache MetaService 端口 ${MMC_META_PORT} 未就绪" >&2
            tail -40 "${LOG}" || true
            exit 2
        }
        wait_port "${MMC_META_IP}" "${MMC_CONFIG_STORE_PORT}" 15 || {
            echo "[meta] WARN: config_store_url 端口 ${MMC_CONFIG_STORE_PORT} 未检测到外部监听（部分版本内置于同进程，请核查日志）"
        }
        ;;

    *)
        echo "错误: 不支持的 MODE=${MODE}" >&2
        exit 1
        ;;
esac

echo "[meta] OK $(date '+%F %T')"
