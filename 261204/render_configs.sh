#!/bin/bash
# render_configs.sh — 根据 bench_env.sh 渲染 Mooncake 与昇腾 MemCache 对齐配置文件
# 用法: BENCH_ENV=/path/to/bench_env.sh bash render_configs.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${BENCH_ENV:-${SCRIPT_DIR}/bench_env.sh}"
if [ ! -f "${ENV_FILE}" ]; then
    echo "错误: 找不到配置文件 ${ENV_FILE}" >&2
    exit 1
fi
# shellcheck disable=SC1090
source "${ENV_FILE}"

OUT_DIR="${1:-${WORK_DIR:-}}"
if [ -z "${OUT_DIR}" ]; then
    echo "错误: WORK_DIR 未设置，请在 bench_env.sh 中配置 REMOTE_ROOT/WORK_DIR 或传参指定输出目录" >&2
    exit 1
fi
mkdir -p "${OUT_DIR}"

# 1. Mooncake 配置（G1）
cat > "${OUT_DIR}/mooncake.json" <<EOF
{
  "metadata_server": "P2PHANDSHAKE",
  "protocol": "ascend",
  "device_name": "",
  "master_server_address": "${MOONCAKE_MASTER_IP}:${MOONCAKE_MASTER_PORT}",
  "global_segment_size": "${L2_POOL_SIZE_PER_CARD}",
  "local_buffer_size": "${L2_LOCAL_BUFFER_BYTES}",
  "tenant_id": "default"
}
EOF

# 2. MemCache MetaService 配置（G2a / G2b / G2c 共用）
cat > "${OUT_DIR}/mmc-meta.conf" <<EOF
ock.mmc.meta_service_url = tcp://${MMC_META_IP}:${MMC_META_PORT}
ock.mmc.meta_service.config_store_url = tcp://${MMC_META_IP}:${MMC_CONFIG_STORE_PORT}
ock.mmc.log_level = info

# 与 Mooncake (0.9 / 0.1) 对齐的高低水位淘汰线
ock.mmc.evict_threshold_high = ${MMC_EVICT_HIGH}
ock.mmc.evict_threshold_low = ${MMC_EVICT_LOW}

# 关闭 TLS，确保无额外加密开销差异
ock.mmc.tls.enable = false
ock.mmc.config_store.tls.enable = false
EOF

# 3. MemCache LocalService — device_rdma 版（G2a 主对照，A2 RoCE 标准路径）
cat > "${OUT_DIR}/mmc-local-memcache_rdma.conf" <<EOF
ock.mmc.meta_service_url = tcp://${MMC_META_IP}:${MMC_META_PORT}
ock.mmc.local_service.config_store_url = tcp://${MMC_META_IP}:${MMC_CONFIG_STORE_PORT}
ock.mmc.log_level = info

ock.mmc.local_service.world_size = ${MMC_WORLD_SIZE}
ock.mmc.local_service.protocol = device_rdma
ock.mmc.local_service.hcom_url = tcp://${MMC_META_IP}:${MMC_HCOM_PORT}

# 单卡 DRAM 池与 Mooncake global_segment_size 对齐；hbm.size 强制为 0
ock.mmc.local_service.dram.size = ${L2_POOL_SIZE_PER_CARD}
ock.mmc.local_service.hbm.size = 0

ock.mmc.client.timeout.seconds = ${MMC_CLIENT_TIMEOUT_SEC}
ock.mmc.client.retry_milliseconds = ${MMC_CLIENT_RETRY_MS}

ock.mmc.tls.enable = false
ock.mmc.config_store.tls.enable = false
ock.mmc.local_service.hcom.tls.enable = false
EOF

# 4. MemCache LocalService — host_shm 版（G2b 单机共享内存，无 HCOM 依赖）
cat > "${OUT_DIR}/mmc-local-memcache_shm.conf" <<EOF
ock.mmc.meta_service_url = tcp://${MMC_META_IP}:${MMC_META_PORT}
ock.mmc.local_service.config_store_url = tcp://${MMC_META_IP}:${MMC_CONFIG_STORE_PORT}
ock.mmc.log_level = info

ock.mmc.local_service.world_size = ${MMC_WORLD_SIZE}
ock.mmc.local_service.protocol = host_shm

# host_shm 要求 DRAM > 0 且 HBM = 0，2MB 对齐，不依赖 HCOM
ock.mmc.local_service.dram.size = ${L2_POOL_SIZE_PER_CARD}
ock.mmc.local_service.hbm.size = 0

ock.mmc.client.timeout.seconds = ${MMC_CLIENT_TIMEOUT_SEC}
ock.mmc.client.retry_milliseconds = ${MMC_CLIENT_RETRY_MS}

ock.mmc.tls.enable = false
ock.mmc.config_store.tls.enable = false
ock.mmc.local_service.hcom.tls.enable = false
EOF

if command -v python3 >/dev/null 2>&1; then
    python3 -m json.tool "${OUT_DIR}/mooncake.json" >/dev/null
fi

echo "[render] 配置文件已生成到: ${OUT_DIR}"
echo "  - ${OUT_DIR}/mooncake.json (global_segment_size=${L2_POOL_SIZE_PER_CARD}, master=${MOONCAKE_MASTER_IP}:${MOONCAKE_MASTER_PORT})"
echo "  - ${OUT_DIR}/mmc-meta.conf (evict=${MMC_EVICT_HIGH}/${MMC_EVICT_LOW}, tls=false)"
echo "  - ${OUT_DIR}/mmc-local-memcache_rdma.conf (protocol=device_rdma, dram=${L2_POOL_SIZE_PER_CARD}, hbm=0)"
echo "  - ${OUT_DIR}/mmc-local-memcache_shm.conf  (protocol=host_shm, dram=${L2_POOL_SIZE_PER_CARD}, hbm=0)"
