# 单机 PD 混部：纯 HBM 基线 vs Mooncake vs 昇腾 MemCache 三方对照验证与压测执行手册（去 DSpark · 路径全参数化版）

> **适用硬件**：昇腾 A2 8×64G 单机 PD 混部（如 `Atlas 800I A2` / `Atlas 800T A2`）  
> **参考模型**：DeepSeek-V4-Flash W8A8（TP=8，开启 EP，**全程关闭 DSpark 投机解码**）  
> **适用对象**：接手本实验的执行 Agent。请严格按 **Phase 0 → Phase 4** 顺序执行，所有路径与环境通过中心配置注入，严禁在脚本正文中硬编码路径、容器名或主机地址。

---

## 一、绝对红线与工程纪律

1. **零硬编码原则（路径、主机、容器、端口全参数化）**：
   - 所有探测、启动、渲染、压测、采集脚本**必须**在开头执行 `source "${BENCH_ENV:-./bench_env.sh}"`，通过环境变量获取本地/远端路径、模型权重路径、容器名、压测工具路径、端口及池容量参数。
   - **禁止**在任何可执行脚本逻辑中写死特定用户目录、特定日期目录、模型权重路径、压测工具目录或主机别名。
   - 统一支持双执行模式：
     - `EXEC_MODE=local`：直接在目标宿主机本地运行；
     - `EXEC_MODE=ssh`：通过 `ssh -o BatchMode=yes "${SSH_HOST}"` / `scp -o BatchMode=yes` 远程编排（严禁读取本地 `.ssh` 目录，严禁越界操作 `${SSH_HOST}` 以外的任何主机）。
2. **日期目录与全程操作日志**：
   - 开始工作前，按 `${RUN_TAG}`（默认当天 `YYMMDD`）创建本地留档目录 `${LOCAL_WORK_DIR}` 与远端工作目录 `${WORK_DIR}`。
   - 全程维护 `${LOCAL_WORK_DIR}/操作日志.md`，如实记录 Phase 0 探测结果、关 DSpark 后重标定水位、每组配置变更、异常排查及环境清理记录。
3. **脚本落盘执行，禁止内联长脚本**：
   - 所有脚本须写入 `${LOCAL_WORK_DIR}`，确保 **LF 行尾**并通过 `bash -n` 语法校验后，在 `${WORK_DIR}` 执行并将输出重定向到 `.out` 文件。禁止通过 `ssh "..."` 内联多行循环或复杂分支。
   - 长跑压测脚本须使用 `flock` 防双开，避免覆盖正在写入的 `.out` 与 `.csv`。
4. **压测工具与口径铁律**：
   - 正式性能数据**一律**使用容器 `${BENCH_CONTAINER}` 与 `${AISBENCH_TOOLS_DIR}/aisbench_test.py`（配合 `${PARSE_SCRIPT}` 及 1Hz `/metrics` 采样口径）。**禁止**改用 `vllm benchmark_serving` 或自写客户端替代正式数据。
5. **全程关闭 DSpark 且强制重标定（禁止跨参数直接对比）**：
   - 本轮实验参考历史启动脚本 `serve_dsv4_261130_off.sh` 进行提炼，但**明确移除 `--speculative-config '{"method": "dspark", ...}'`**，实现纯粹的单机 PD 混部（关 DSpark）三方对照。
   - **严禁直接复用历史上开着 DSpark 跑出的旧基线**（例如旧日志中的 `NPU KV cache size: 727,155 tokens`、`N_large = 12` 或历史 CSV 数据）。因为关闭 DSpark 后不再占用投机模型显存与额外 KV/草稿状态，HBM 可用 KV 显存必然增大，**必须在 Phase 1 先启动关 DSpark 的 G0 基线重新读取实际水位并计算本轮 `N_HBM` 与 `N_large`**。
6. **单一变量原则（决定三方实验是否可比）**：
   - `G0 (off)`、`G1 (mooncake)`、`G2a (memcache_rdma)`、`G2b (memcache_shm)`（及可选 `G2c`）除 `--kv-transfer-config` 及对应存储配置外，其余所有引擎参数、`PYTHONHASHSEED=0`、HBM 池容量与数据集切片必须 **100% 一致**。
   - 若 Phase 0 发现某后端要求修改 `--block-size`（如必须 `128`）或关闭 Hybrid KV，则**所有组必须同步按新参数重测**。

---

## 二、官方资料入口与 Mooncake vs 昇腾 MemCache 架构对齐

### 1. 官方文档与仓库入口
- **昇腾 MemCache（分布式 KV Cache 存储引擎）**：`https://github.com/Ascend/memcache` / `https://gitcode.com/Ascend/memcache`（核心配置规范：`doc/memcache_config.md`、`mmc-meta.conf`、`mmc-local.conf`）
- **昇腾 MemFabric（异构内存池化与传输底座）**：`https://github.com/Ascend/memfabric_hybrid` / `https://gitcode.com/Ascend/memfabric_hybrid`
- **vLLM-Ascend KV Cache Pool & Layerwise 文档**：`https://docs.vllm.ai/projects/ascend/`（`AscendStoreConnector`、`vllm_ascend/distributed/kv_transfer/kv_pool/ascend_store/backend/memcache_backend.py`）

### 2. 核心机制 1:1 映射与 A2 单机避坑清单

| 维度 | 原方案：Mooncake (`G1`) | 对照组：昇腾 MemCache (`G2a / G2b / G2c`) | 对照实验控制要点 |
| :--- | :--- | :--- | :--- |
| **vLLM 接入层** | `AscendStoreConnector` (`backend: "mooncake"`) | `AscendStoreConnector` (`backend: "memcache"`) | **同一调度与 Prefix Hash 层**，确保变量收束在存储引擎 |
| **元数据服务** | `mooncake_master`（单点 RPC，默认 `--rpc_port=50088`；**禁用 `--helpfull`**） | `mmc_meta_service`（或 `python3 -c "from memcache_hybrid import MetaService; MetaService.main()"`） | 均须在引擎启动前常驻拉起，切换组别前彻底停止并清理 |
| **配置与环境变量** | `MOONCAKE_CONFIG_PATH=<work>/mooncake.json` | `MMC_META_CONFIG_PATH=<work>/mmc-meta.conf`<br>`MMC_LOCAL_CONFIG_PATH=<work>/mmc-local.conf` | 所有组均必须 `export PYTHONHASHSEED=0` |
| **DRAM 池容量口径** | `global_segment_size`（**每 worker/卡一份**，1GB 对齐） | `ock.mmc.local_service.dram.size`（**同样是每 worker/卡一份**；`device_*` 1GB 对齐，`host_*` 2MB 对齐） | TP=8 下总池 = `8 × L2_POOL_SIZE_PER_CARD`（默认 `64GB/卡 → 512GB`） |
| **HBM 池侵占控制** | 无（只使用 Host DRAM） | 支持 `ock.mmc.local_service.hbm.size` | **必须显式设为 `0`**，严禁偷占 NPU HBM |
| **L2 淘汰水位策略** | `--eviction_high_watermark_ratio=0.9`、`--eviction_ratio=0.1`（回到 80%）+ `--default_kv_lease_ttl=600000` | `ock.mmc.evict_threshold_high = 90`、`ock.mmc.evict_threshold_low = 80`（无 per-key lease TTL） | 均对齐 90%/80% 水位；MemCache 单次 `put` 体积不可超总池 `1%` |
| **A2 传输协议** | `protocol: "ascend"` | `ock.mmc.local_service.protocol`：<br>- `device_rdma`（A2 RoCE 生产标准）<br>- `host_shm`（单机共享内存，无 HCOM） | **禁踩 2 个坑**：<br>1. 切勿照抄 A3 文档的 `device_sdma`（仅 A3 HCCS 支持）；<br>2. **禁用 `host_tcp`**（非 layerwise 批量 scatter segments > 512 易触发 HCOM `MF_HCOM_SQ_SIZE=512` 队列死锁） |
| **Layerwise 特性** | `use_layerwise: false` | `G2a/G2b` 固定 `use_layerwise: false`；`G2c` 条件验证 `use_layerwise: true` | **必须与主对照解耦**；Hybrid KV 多组场景下 `use_layerwise=true` 可能抛 `NotImplementedError` |

### 3. 分层解耦实验分组（5 组定义）

| 组别 ID | `STORE_MODE` | 定位 | Connector 关键参数 | 底层协议与池配置 | 回答的核心问题 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **G0** | `off` | **纯 HBM 基线**（必做） | 无 `--kv-transfer-config` | 无 L2 | 标定关 DSpark 下的 L1 天花板（`pfx=1`）与重算地板（`pfx=N_large`） |
| **G1** | `mooncake` | **Mooncake 实验组**（必做） | `backend="mooncake"`, `load_async=true`, `use_layerwise=false` | `protocol="ascend"`, `global_segment_size=${L2_POOL_SIZE_PER_CARD}` | 关 DSpark 下 Mooncake 的 L2 加速比、高并发拐点与 Decode 干扰 |
| **G2a** | `memcache_rdma` | **MemCache 严格主对照**（必做） | `backend="memcache"`, `load_async=true`, `use_layerwise=false` | `protocol="device_rdma"`, `dram.size=${L2_POOL_SIZE_PER_CARD}`, `hbm.size=0` | 同开关、同容量、同可扩展生产路径下，MemCache vs Mooncake 纯引擎/传输差异 |
| **G2b** | `memcache_shm` | **MemCache 单机极速对照**（强烈建议） | 同 G2a | `protocol="host_shm"`, `dram.size=${L2_POOL_SIZE_PER_CARD}`, `hbm.size=0` | 单机 PD 混部跳过 RoCE 直走共享内存的极限收益；**若遇 RoCE link DOWN（`EI0009`），可作为单机保底对照** |
| **G2c** | `memcache_layerwise` | **逐层掩盖上限对照**（条件触发） | `backend="memcache"`, `use_layerwise=true`, `load_async=false` | 同 G2a 或 G2b | 仅当 Phase 0 验证兼容当前 6 组 Hybrid KV 且能正常服务时单开，量化流水线掩盖收益 |

---

## 三、中心环境配置模板 `bench_env.sh`（全路径与参数唯一真相源）

执行 Agent 开展实验前，先在本地日期目录生成 `bench_env.sh` 并同步到 `${WORK_DIR}/bench_env.sh`。**所有后续脚本仅接收参数与 `source "${BENCH_ENV:-./bench_env.sh}"`，零硬编码路径。**

```bash
#!/bin/bash
# bench_env.sh — 全路径与实验参数中心配置（按实际环境修改，禁止在业务脚本中硬编码）

# ===== 1. 运行标识与执行模式 =====
export RUN_TAG="${RUN_TAG:-$(date +%y%m%d)}"
export EXEC_MODE="${EXEC_MODE:-ssh}"                # local | ssh
export SSH_HOST="${SSH_HOST:-}"                     # EXEC_MODE=ssh 时填目标主机别名，local 时留空

# ===== 2. 本地与远端工作目录（禁止硬编码到下游脚本） =====
export LOCAL_ROOT="${LOCAL_ROOT:-$(pwd)}"
export LOCAL_WORK_DIR="${LOCAL_WORK_DIR:-${LOCAL_ROOT}/${RUN_TAG}}"
export REMOTE_ROOT="${REMOTE_ROOT:-}"               # 例：由执行环境传入工作根目录，如 <remote_base>
export WORK_DIR="${WORK_DIR:-${REMOTE_ROOT}/${RUN_TAG}}"

# ===== 3. 容器、模型与工具路径 =====
export SERVE_CONTAINER="${SERVE_CONTAINER:-dsv4-serve}"
export BENCH_CONTAINER="${BENCH_CONTAINER:-dsv4-aisbench}"
export AISBENCH_TOOLS_DIR="${AISBENCH_TOOLS_DIR:-}" # 填 aisbench_auto_tools_prefix 实际目录
export PARSE_SCRIPT="${PARSE_SCRIPT:-}"             # 填 matrix_parse.py 实际路径
export VLLM_BASE_SCRIPT="${VLLM_BASE_SCRIPT:-}"     # 可选：用户原参考启动脚本路径，供比对核验
export MODEL_PATH="${MODEL_PATH:-}"                 # 填模型权重实际路径
export WEIGHT_SHARD_GLOB="${WEIGHT_SHARD_GLOB:-quant_model_weights-*.safetensors}"
export MIN_WEIGHT_SHARDS="${MIN_WEIGHT_SHARDS:-75}" # 为 0 时跳过分片数量校验
export SERVED_MODEL_NAME="${SERVED_MODEL_NAME:-dsv4}"

# ===== 4. 引擎通用参数（全组 100% 一致，且明确关闭 DSpark） =====
export VLLM_PORT="${VLLM_PORT:-8000}"
export VLLM_API="http://127.0.0.1:${VLLM_PORT}"
export BLOCK_SIZE="${BLOCK_SIZE:-32}"
export MAX_MODEL_LEN="${MAX_MODEL_LEN:-786432}"
export MAX_NUM_SEQS="${MAX_NUM_SEQS:-128}"
export MAX_NUM_BATCHED_TOKENS="${MAX_NUM_BATCHED_TOKENS:-8192}"
export GPU_MEM_UTIL="${GPU_MEM_UTIL:-0.9}"
export KV_CACHE_MEMORY="${KV_CACHE_MEMORY:-}"       # 控容开关：留空表示全量 GPU_MEM_UTIL；如 "14GiB"
export ENABLE_DSA_CP="${ENABLE_DSA_CP:-0}"
export ASCEND_DEVICES="${ASCEND_DEVICES:-0,1,2,3,4,5,6,7}"
export HCCL_PORT_RANGE="${HCCL_PORT_RANGE:-17000-18000}"

# ===== 5. L2 内存池与服务端口（G1 与 G2 系列严格对称） =====
# 容量依据：实测单条 128K KV ≈20.2GiB，90% prefix ≈17.7GiB；12 条前缀+60条 Measure 后缀增量 ≈392GiB。
# 设每卡 64GB（8 卡总池 512GB），0.9 淘汰水位 = 460.8GB，可确保 Measure 阶段 L2 零淘汰。
# 若宿主机可用 DRAM 不足，可在所有组同步下调，并相应缩减 N_LARGE 或使用控容模式。
export L2_POOL_SIZE_PER_CARD="${L2_POOL_SIZE_PER_CARD:-64GB}"
export L2_LOCAL_BUFFER_BYTES="${L2_LOCAL_BUFFER_BYTES:-2147483648}" # 2GB

# Mooncake 参数
export MOONCAKE_MASTER_IP="${MOONCAKE_MASTER_IP:-127.0.0.1}"
export MOONCAKE_MASTER_PORT="${MOONCAKE_MASTER_PORT:-50088}"
export MOONCAKE_LEASE_TTL_MS="${MOONCAKE_LEASE_TTL_MS:-600000}"

# 昇腾 MemCache 参数
export MMC_WORLD_SIZE="${MMC_WORLD_SIZE:-8}"
export MMC_META_IP="${MMC_META_IP:-127.0.0.1}"
export MMC_META_PORT="${MMC_META_PORT:-5000}"
export MMC_CONFIG_STORE_PORT="${MMC_CONFIG_STORE_PORT:-6000}"
export MMC_HCOM_PORT="${MMC_HCOM_PORT:-7000}"
export MMC_EVICT_HIGH="${MMC_EVICT_HIGH:-90}"
export MMC_EVICT_LOW="${MMC_EVICT_LOW:-80}"

# ===== 6. 压测水位与数据集参数（Phase 1 启动 G0 标定后回填 N_LARGE） =====
export INPUT_LEN="${INPUT_LEN:-131072}"
export REPEAT_RATE="${REPEAT_RATE:-0.9}"
export N_LARGE="${N_LARGE:-}"                       # Phase 1 由 G0 实测 N_HBM 后计算 ceil(1.8 * N_HBM) 回填
export SEED="${SEED:-130}"
export SETTLE="${SETTLE:-10}"
```

---

## 四、Phase 0：只读环境探测与双门禁路由（必做）

编写 `probe_all_env.sh`（先 `source bench_env.sh`）落盘执行并将完整输出保存为 `${LOCAL_WORK_DIR}/probe_all_env.out`。**仅做只读探测，不改任何环境。**

### 探测清单（5 项核心核查）
1. **宿主机与容器资源**：
   - `free -g`、`/proc/meminfo`（核对可用 DRAM 是否足够支撑 `8 × ${L2_POOL_SIZE_PER_CARD}` + 引擎自身约 85GB RSS）。
   - `npu-smi info` 与 `npu-smi info -t board`（确认 8 卡空闲，核对机器型号是 `Atlas 800I A2` 还是 `Atlas 800T A2`）。
   - **容器 `/dev/shm` 容量核查**：在 `${SERVE_CONTAINER}` 和 `${BENCH_CONTAINER}` 内均执行 `df -h /dev/shm` 与 `docker inspect ... ShmSize`（判断 `G2b: host_shm` 能否容纳 `8 × ${L2_POOL_SIZE_PER_CARD}` + 余量）。
2. **NPU RoCE 物理链路探测（决定 `G1` 与 `G2a` 能否建链）**：
   - 遍历卡 `0..7` 执行 `hccn_tool -i $i -link -g`、`hccn_tool -i $i -optical -g` 与 `cat /etc/hccn.conf`、宿主机 `ip route`。
   - **关键经验**：若 8 卡均显示 `link status: DOWN` 且 `optical: not present`，且无 HCCN 网段路由，则 `Mooncake (ascend/ADXL)` 与 `MemCache (device_rdma)` 均会在建链阶段报 `EI0009 (The network port is down)`。
3. **软件栈版本探测（`${SERVE_CONTAINER}` 内）**：
   - **注意过滤 `vllm_ascend` 初始化日志**：执行 `python3 -c ...` 查询模块路径或版本时，**严禁直接把 stdout 当路径变量**（此前日志中曾因 `INFO [__init__.py] Available plugins...` 混入变量导致路径拼接报错），必须用 `grep -E '^RESULT:'` 或重定向 `2>/dev/null` 并显式过滤标记行！
   - 核查：
     - `pip list | grep -iE 'mooncake|memcache|memfabric|vllm|torch-npu|transfer'`
     - `command -v mooncake_master`、`command -v mmc_meta_service`、以及 `python3 -c "from memcache_hybrid import MetaService; print('RESULT:MetaService_OK')"`。
4. **Connector 源码兼容性核查（`${SERVE_CONTAINER}` 内 `vllm_ascend` 目录）**：
   - 检查 `AscendStoreConnector`、`mooncake_backend.py`、`memcache_backend.py` 是否存在；
   - 核查 `memcache_backend.py` 与 `ascend_store_connector.py`：
     1. 是否支持 `--no-disable-hybrid-kv-cache-manager`（6 组 Hybrid KV）和 `--block-size ${BLOCK_SIZE}`；
     2. `backend="memcache"` 时 `load_async=true` 是否生效、`use_layerwise=true` 在多 KV group 下是否会抛 `NotImplementedError` 或要求 `PIECEWISE` 图模式；
     3. `aggregate_io` / `aggregate_num` 行为及 `serve.log` 中 L2 命中日志关键字（如 `kvpool hit tokens:`）。
5. **参考启动脚本与压测工具检查**：
   - 若设置了 `${VLLM_BASE_SCRIPT}`，比对确认除移除 `--speculative-config` 和添加 `PYTHONHASHSEED=0` 外无遗漏参数。
   - 检查 `${AISBENCH_TOOLS_DIR}/aisbench_test.py` 在 `--dataset <显式文件>` 时是否直接运行显式数据集（跳过内部重复生成并保持 Round-Robin 顺序）。

### 🛑 Phase 0 门禁与自动路由决策表

| 探测结果情景 | 执行决策 |
| :--- | :--- |
| **情景 A**：8 卡 RoCE UP + `memcache_hybrid` 已装 + `/dev/shm` 足够 | **全量执行**：`G0 → G1 → G2a → G2b`（若源码支持再加 `G2c`） |
| **情景 B**：8 卡 RoCE UP + `memcache_hybrid` 已装 + `/dev/shm` 不足 | **执行**：`G0 → G1 → G2a`（`G2b` 标记为 `/dev/shm` 受限跳过，或评估重建容器扩大 `--shm-size`） |
| **情景 C**：8 卡 RoCE DOWN（无光模块）+ `memcache_hybrid` 已装 + `/dev/shm` 足够 | **立即暂停汇报阻塞**：注明 `G1 (Mooncake)` 与 `G2a (MemCache-RDMA)` 均因物理 RoCE `DOWN (EI0009)` 阻塞；经用户确认后，**可继续跑完 `G0` 与 `G2b (MemCache-SHM)`**，形成单机零网络依赖的 MemCache 有效实测对照 |
| **情景 D**：缺失 `memcache-hybrid` / `memfabric-hybrid`，或必须改 `block_size` / 关 Hybrid KV | **立即暂停汇报**：决定装包、换镜像，或将新参数同步应用到 `G0 / G1 / G2*` 全部组别 |

---

## 五、Phase 1：统一启动脚本、配置渲染与关 DSpark 水位标定

### 1. 统一多模式引擎启动脚本 `serve_dsv4_unified.sh`（基于参考脚本提炼，已关闭 DSpark）

该脚本严格对齐参考脚本 `serve_dsv4_261130_off.sh` 的所有环境与模型参数，**移除 `--speculative-config`（关闭 DSpark）**，并通过 `STORE_MODE` 切换 `off` / `mooncake` / `memcache_rdma` / `memcache_shm` / `memcache_layerwise`：

```bash
#!/bin/bash
# serve_dsv4_unified.sh — 单机 PD 混部三方对照统一启动脚本（全程关闭 DSpark，零硬编码）
# 用法: BENCH_ENV=/path/to/bench_env.sh STORE_MODE=off|mooncake|memcache_rdma|memcache_shm|memcache_layerwise bash serve_dsv4_unified.sh [--force]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${BENCH_ENV:-${SCRIPT_DIR}/bench_env.sh}"

STORE_MODE="${STORE_MODE:?请指定 STORE_MODE: off|mooncake|memcache_rdma|memcache_shm|memcache_layerwise}"

# ===== 一致性基础环境（全组 100% 相同） =====
export PYTHONHASHSEED=0
export OMP_NUM_THREADS="${OMP_NUM_THREADS:-10}"
export HCCL_BUFFSIZE="${HCCL_BUFFSIZE:-1024}"
export TASK_QUEUE_ENABLE=1
export HCCL_OP_EXPANSION_MODE=AIV
export ASCEND_RT_VISIBLE_DEVICES="${ASCEND_DEVICES}"
export HCCL_NPU_SOCKET_PORT_RANGE="${HCCL_PORT_RANGE}"

if [ -z "${MODEL_PATH}" ] || [ ! -d "${MODEL_PATH}" ]; then
    echo "错误: MODEL_PATH 未配置或目录不存在: ${MODEL_PATH}" >&2
    exit 1
fi

if [ "${MIN_WEIGHT_SHARDS:-0}" -gt 0 ]; then
    SHARDS=$(find "${MODEL_PATH}" -maxdepth 1 -name "${WEIGHT_SHARD_GLOB}" 2>/dev/null | wc -l)
    if [ "${SHARDS}" -lt "${MIN_WEIGHT_SHARDS}" ] && [ "${1:-}" != "--force" ]; then
        echo "警告: 仅检测到 ${SHARDS}/${MIN_WEIGHT_SHARDS} 个权重分片 (${WEIGHT_SHARD_GLOB})！" >&2
        exit 1
    fi
fi

EXTRA_ARGS=()
if [ -n "${KV_CACHE_MEMORY:-}" ]; then
    EXTRA_ARGS+=(--kv-cache-memory "${KV_CACHE_MEMORY}")
fi
if [ "${ENABLE_DSA_CP}" = "1" ]; then
    EXTRA_ARGS+=(--additional-config '{"enable_cpu_binding":true,"enable_dsa_cp":true,"ascend_compilation_config":{"enable_npugraph_ex":false}}')
fi

# ===== 存储后端差异注入（唯一允许变化的变量） =====
case "${STORE_MODE}" in
    off)
        unset MOONCAKE_CONFIG_PATH MMC_META_CONFIG_PATH MMC_LOCAL_CONFIG_PATH || true
        ;;
    mooncake)
        export MOONCAKE_CONFIG_PATH="${WORK_DIR}/mooncake.json"
        [ -s "${MOONCAKE_CONFIG_PATH}" ] || { echo "缺失 ${MOONCAKE_CONFIG_PATH}" >&2; exit 1; }
        KV_TRANSFER_CONFIG='{"kv_connector":"AscendStoreConnector","kv_role":"kv_both","kv_connector_extra_config":{"backend":"mooncake","use_layerwise":false,"load_async":true,"lookup_rpc_port":0}}'
        EXTRA_ARGS+=(--kv-transfer-config "${KV_TRANSFER_CONFIG}")
        ;;
    memcache_rdma|memcache_shm)
        export MMC_META_CONFIG_PATH="${WORK_DIR}/mmc-meta.conf"
        export MMC_LOCAL_CONFIG_PATH="${WORK_DIR}/mmc-local-${STORE_MODE}.conf"
        [ -s "${MMC_LOCAL_CONFIG_PATH}" ] || { echo "缺失 ${MMC_LOCAL_CONFIG_PATH}" >&2; exit 1; }
        KV_TRANSFER_CONFIG='{"kv_connector":"AscendStoreConnector","kv_role":"kv_both","kv_connector_extra_config":{"backend":"memcache","use_layerwise":false,"load_async":true,"lookup_rpc_port":0}}'
        EXTRA_ARGS+=(--kv-transfer-config "${KV_TRANSFER_CONFIG}")
        ;;
    memcache_layerwise)
        export MMC_META_CONFIG_PATH="${WORK_DIR}/mmc-meta.conf"
        export MMC_LOCAL_CONFIG_PATH="${WORK_DIR}/mmc-local-${MMC_LAYERWISE_PROTO:-memcache_rdma}.conf"
        [ -s "${MMC_LOCAL_CONFIG_PATH}" ] || { echo "缺失 ${MMC_LOCAL_CONFIG_PATH}" >&2; exit 1; }
        KV_TRANSFER_CONFIG='{"kv_connector":"AscendStoreConnector","kv_role":"kv_both","kv_connector_extra_config":{"backend":"memcache","use_layerwise":true,"load_async":false,"lookup_rpc_port":0}}'
        EXTRA_ARGS+=(--kv-transfer-config "${KV_TRANSFER_CONFIG}")
        ;;
    *)
        echo "不支持的 STORE_MODE=${STORE_MODE}" >&2
        exit 1
        ;;
esac

# 注意：明确不传入 --speculative-config（全程关闭 DSpark）
exec vllm serve "${MODEL_PATH}" \
    --max-model-len "${MAX_MODEL_LEN}" \
    --max-num-batched-tokens "${MAX_NUM_BATCHED_TOKENS}" \
    --served-model-name "${SERVED_MODEL_NAME}" \
    --gpu-memory-utilization "${GPU_MEM_UTIL}" \
    --max-num-seqs "${MAX_NUM_SEQS}" \
    --data-parallel-size 1 \
    --tensor-parallel-size 8 \
    --enable-expert-parallel \
    --tokenizer-mode deepseek_v4 \
    --tool-call-parser deepseek_v4 \
    --enable-auto-tool-choice \
    --reasoning-parser deepseek_v4 \
    --no-disable-hybrid-kv-cache-manager \
    --model-loader-extra-config='{"enable_multithread_load": true, "num_threads": 128}' \
    --quantization ascend \
    --port "${VLLM_PORT}" \
    --enable-prefix-caching \
    --block-size "${BLOCK_SIZE}" \
    --attention_config.indexer_kv_dtype int8 \
    --compilation-config '{"cudagraph_mode": "FULL_DECODE_ONLY"}' \
    "${EXTRA_ARGS[@]}"
```

### 2. 三方后端配置文件模板（由 `render_configs.sh` 依据 `bench_env.sh` 生成）

1. **Mooncake (`${WORK_DIR}/mooncake.json`)**：
   ```json
   {
     "metadata_server": "P2PHANDSHAKE",
     "protocol": "ascend",
     "device_name": "",
     "master_server_address": "${MOONCAKE_MASTER_IP}:${MOONCAKE_MASTER_PORT}",
     "global_segment_size": "${L2_POOL_SIZE_PER_CARD}",
     "local_buffer_size": "${L2_LOCAL_BUFFER_BYTES}",
     "tenant_id": "default"
   }
   ```
2. **MemCache 元数据 (`${WORK_DIR}/mmc-meta.conf`)**：
   ```ini
   ock.mmc.meta_service_url = tcp://${MMC_META_IP}:${MMC_META_PORT}
   ock.mmc.meta_service.config_store_url = tcp://${MMC_META_IP}:${MMC_CONFIG_STORE_PORT}
   ock.mmc.log_level = info
   ock.mmc.evict_threshold_high = ${MMC_EVICT_HIGH}
   ock.mmc.evict_threshold_low = ${MMC_EVICT_LOW}
   ock.mmc.tls.enable = false
   ock.mmc.config_store.tls.enable = false
   ```
3. **MemCache 本地服务 (`${WORK_DIR}/mmc-local-memcache_rdma.conf` 与 `mmc-local-memcache_shm.conf`)**：
   ```ini
   ock.mmc.meta_service_url = tcp://${MMC_META_IP}:${MMC_META_PORT}
   ock.mmc.local_service.config_store_url = tcp://${MMC_META_IP}:${MMC_CONFIG_STORE_PORT}
   ock.mmc.log_level = info
   ock.mmc.local_service.world_size = ${MMC_WORLD_SIZE}
   ock.mmc.local_service.protocol = device_rdma   # memcache_shm 版替换为 host_shm
   ock.mmc.local_service.hcom_url = tcp://${MMC_META_IP}:${MMC_HCOM_PORT}
   ock.mmc.local_service.dram.size = ${L2_POOL_SIZE_PER_CARD}
   ock.mmc.local_service.hbm.size = 0
   ock.mmc.client.timeout.seconds = 180
   ock.mmc.client.retry_milliseconds = 10000
   ock.mmc.tls.enable = false
   ock.mmc.config_store.tls.enable = false
   ock.mmc.local_service.hcom.tls.enable = false
   ```

### 3. Metadata 服务起停与跨组清场 SOP（铁律）

- **启动 Mooncake Master**（仅 `G1`）：
  ```bash
  # 在 ${SERVE_CONTAINER} 内启动（禁用 --helpfull 以防 heap corruption）
  mooncake_master \
    --rpc_port="${MOONCAKE_MASTER_PORT}" \
    --eviction_high_watermark_ratio=0.9 \
    --eviction_ratio=0.1 \
    --default_kv_lease_ttl="${MOONCAKE_LEASE_TTL_MS}" \
    > "${WORK_DIR}/mooncake_master.log" 2>&1 &
  ```
- **启动 MemCache MetaService**（`G2a / G2b / G2c`）：
  ```bash
  export MMC_META_CONFIG_PATH="${WORK_DIR}/mmc-meta.conf"
  if command -v mmc_meta_service >/dev/null 2>&1; then
      mmc_meta_service > "${WORK_DIR}/mmc_meta_service.log" 2>&1 &
  else
      python3 -c "from memcache_hybrid import MetaService; MetaService.main()" > "${WORK_DIR}/mmc_meta_service.log" 2>&1 &
  fi
  ```
- **跨组切换强制清场（`reload_unified.sh` 核心动作）**：
  1. 精确停止引擎进程（`VLLM::EngineCore|VLLM::Worker_TP|vllm serve`），并循环检测 `npu-smi info` 中 `/ 65536` 行的 HBM 占用（参考 `261130` 修正写法：`awk '/\/ 65536/{...}'`，切勿 `grep HBM-Usage`），确认 8 卡全部归零（或仅余基础驱动几百 MB）。
  2. 停止 `mooncake_master` 与 `mmc_meta_service` 进程，核实对应 RPC 端口已释放。
  3. **清理共享内存残留**：尤其结束 `G2b (host_shm)` 后，清理 `/dev/shm` 下残留的 `mmc*` / `memfabric*` / `ock*` 共享内存段并检查 `df -h /dev/shm`。
  4. 记录 `free -g`，确认宿主机 DRAM 恢复基线水平后再拉起下一组引擎。

### 4. 关 DSpark 水位重标定与 Smoke 验真（开压前必过）

1. **首次启动 `G0 (off)`，完成关 DSpark 水位标定**：
   等待 `/health=200` 后，从 `${WORK_DIR}/serve_off.log` 提取实际值：
   - `Available KV cache memory`（GiB/卡）
   - `NPU KV cache size` = $C_{\text{HBM}}$（tokens）
   - `kv cache group sizes` 与 `kv lcm block sizes` = $L_{\text{lcm}}$
   按以下公式计算本轮实验的真实边界：
   $$L_{\text{pfx}} = \left\lfloor \frac{\text{INPUT\_LEN} \times \text{REPEAT\_RATE}}{L_{\text{lcm}}} \right\rfloor \times L_{\text{lcm}}, \qquad N_{\text{HBM}} = \left\lfloor \frac{C_{\text{HBM}}}{L_{\text{pfx}}} \right\rfloor, \qquad N_{\text{large}} = \lceil 1.8 \times N_{\text{HBM}} \rceil$$
   - **将算出的 `N_large` 回填到 `bench_env.sh` 的 `N_LARGE`**，并核对 $N_{\text{large}}$ 条前缀加上 Measure 阶段后缀的 L2 总工作集是否明显小于 `0.85 × 8 × L2_POOL_SIZE_PER_CARD`。
   - **极端水位处理**：若关闭 DSpark 后 $N_{\text{HBM}}$ 变得极大（例如 $N_{\text{large}} > 20$，导致 L2 池或压测时间暴涨），可在 `bench_env.sh` 统一启用 `KV_CACHE_MEMORY`（如限制单卡 KV 显存至合理档位，令 $N_{\text{HBM}} \approx 6 \sim 8$），但**所有组 `G0 / G1 / G2*` 必须全部同步应用该值**。**严禁使用 `--no-enable-prefix-caching`。**
2. **全组一致性核对**：
   启动 `G1 / G2a / G2b / G2c` 时，必须逐一核对各自 `serve_<mode>.log` 中的 `NPU KV cache size` 与 `kv lcm block sizes` **与 G0 逐字一致**（证明 MemCache 的 `hbm.size=0` 未偷占 HBM），且 `ps -eo args` 中**不含 `dspark` / `speculative-config`**。
3. **双栈 Smoke 验真**：
   分别对 `G1` 与 `G2*` 发送至少 2 轮 `N_large` 短请求或控容请求，核实：`L1_HBM_hit_pct ≈ 0%` 且日志明确打印 L2 写入/加载与 `kvpool hit tokens` 命中，无 `timeout` 或回退重算。

---

## 六、Phase 2：数据集与三方对照测试用例矩阵

### 1. 数据集生成与派发铁律（消除顺序与跨轮偏移）
- 仅在 `N_LARGE` 标定完成后，调用一次 `${WORK_DIR}/gen_prefix_datasets.py` 生成两套 Master 数据集并静态切片到 `${WORK_DIR}/datasets/`（全路径由 `bench_env.sh` 控制）：
  - `pfx1` 组：`pfx1_w2.jsonl`（2 行）、`pfx1_w12.jsonl`（12 行）、`pfx1_m6.jsonl`（6 行）、`pfx1_m30.jsonl`（30 行）、`pfx1_m60.jsonl`（60 行）。
  - `pfxN` 组（$N = N_{\text{large}}$）：
    - Warmup：`pfxN_w.jsonl`（$N$ 行，严格 `P_1 → P_2 → ... → P_N`）
    - Measure：`pfxN_m2.jsonl`（至少 `max(2×N, 24)` 行）与 `pfxN_m60.jsonl`（`max(5×N, 60)` 行，满足 `cc=30` 跑至少 2 轮），**严格从第 $N+1$ 行切起，保持 `P_1 → P_2 → ... → P_N` 的 Round-Robin 交错顺序**，且每条的 90% Prefix Token 与 Warmup 对应 `P_i` 逐 token 一致，仅 10% Suffix 唯一随机。
- **所有组（G0 / G1 / G2a / G2b / G2c）100% 复用同一批静态 `.jsonl` 切片**。

### 2. 核心压测矩阵（均固定 `input_len=${INPUT_LEN}`, `repeat_rate=${REPEAT_RATE}`, `request_rate=0` 闭环）

#### Tier 1：单并发纯净阶梯（`cc=1, output_len=1`）——剥离排队，直测 L1/L2 与有效 H2D 带宽
| Case | `prefix_num` | Warmup + Measure | 跑测组别 | 对比目的 |
| :--- | :---: | :---: | :--- | :--- |
| **T1-PFX1** | `1` | `pfx1_w2` + `pfx1_m6` | G0, G1, G2a, G2b, (G2c) | G0 标定 **L1 天花板**；G1/G2* 对比 G0 检定命中 HBM 时的 async put / lookup 副作用（$\Delta\text{TTFT}$） |
| **T1-PFXN** | `N_large` | `pfxN_w` + `pfxN_m2` | G0, G1, G2a, G2b, (G2c) | G0 标定 **全重算地板**；G1 vs G2a vs G2b 直接比拼单请求 TTFT 与有效 H2D 带宽 |

> **有效 H2D 带宽计算**：$\Delta T_{\text{H2D}} \approx \text{TTFT}_{\text{T1-PFXN (L2)}} - \text{TTFT}_{\text{T1-PFX1 (G0)}}$，据此除以单条 90% 前缀物理 KV 字节数即可直算有效带宽。

#### Tier 2：并发爬坡测试（`output_len=1`, `cc = 2, 4, 8, 10, 30`）——高并发元数据/PCIe/RoCE 拐点
| Case | `prefix_num` | 并发 `cc` | 切片 | 跑测组别 | 关注重点 |
| :--- | :---: | :---: | :--- | :--- | :--- |
| **T2-HBM** | `1` | `10, 30` | `pfx1_w12` + `pfx1_m30/m60` | G0 | 关 DSpark 下纯 HBM 高并发上限 |
| **T2-PFXN** | `N_large` | `2, 4, 8, 10, 30` | `pfxN_w` + `pfxN_m2` (`cc=2..10`) / `pfxN_m60` (`cc=30`) | G0, G1, G2a, G2b, (G2c) | 观察 `cc=8/10/30` 时 Mooncake 与 MemCache 的 TTFT P90、Prompt TPS 衰减与 MetaService/RoCE/SHM 瓶颈 |

#### Tier 3：单机 PD 混部 Decode 干扰验证（`output_len=256`, `prefix_num=N_large`）
| Case | `output_len` | 并发 `cc` | 切片 | 跑测组别 | 关注指标 |
| :--- | :---: | :---: | :--- | :--- | :--- |
| **T3-PD** | `256` | `4, 8` | `pfxN_w` + `pfxN_m2` | G0, G1, G2a, G2b, (G2c) | 关 DSpark 后的纯净 Decode 性能：**TTFT avg/P90、TPOT avg/P90、ITL P90、Output/Card TPS**（验证 L2 H2D/D2H 是否拖慢在途 Decode） |

#### 可选 Tier 4：L2 容量临界淘汰与长稳对比（控容加压）
- 若主干完成后时间充裕，可在统一缩小 L2 单卡池（如 `L2_POOL_SIZE_PER_CARD=16GB`，使工作集 ≈ 1.4× 池可用上限）下运行 3 轮热点（80% 请求打在 4 条热前缀、20% 打在冷前缀），对比 Mooncake（`lease_ttl + 0.9/0.1`）与 MemCache（`90/80` 水位）的淘汰抖动与热前缀保留率。

---

## 七、Phase 3：验真指标、三方归因采集与常见排障

### 1. 修正历史采集脚本已知缺陷
- **修复 `mktemp` 停止标记 Bug**（源自 `261130` 实测教训）：1Hz 采样函数 `sample_metrics` 传入的停止文件必须为未创建的 `${mfile}.stop`，调用前先 `rm -f "${marker}"`，结束后 `touch "${marker}"`，防止采样器立即退出。
- **精确 NPU HBM 回收判断**：脚本内判断显存释放使用 `awk '/\/ 65536/{...}'`（或按卡总 HBM 动态匹配），避免标题行解析失效。

### 2. 4 项必采验真指标 + 4 项归因级扩展指标
每个测点（Warmup 与 Measure 分行）除复用原有的 `/metrics` 与 `aisbench` 字段外，统一采集：

1. **L1/L2 双层命中验真**：
   - `l1_hbm_hit_pct` = `(prefix_cache_hits_total_delta / prefix_cache_queries_total_delta) × 100%`（所有 `PFXN` 的 Measure 阶段**必须接近 0%**）。
   - `l2_hit_tokens` & `l2_hit_reqs`（从 `serve_<mode>.log` 按起止行号切片统计 `kvpool hit tokens`）。
2. **端内耗时三段拆解**（从 `/metrics` 及日志切片提取）：
   - `l2_get_sec_sum / l2_get_sec_count`（平均每次 Load 耗时）与 `l2_get_keys_delta`；
   - 从 `serve_<mode>.log` 切片提取 `Lookup / batch_is_exist`、`Load / batch_get`、`Put / batch_put` 关键字延迟及异步队列堆积日志。
3. **宿主机资源 1Hz 采样**（扩展 `sample_metrics`）：
   - 同时记录 `host_used_gb` 与宿主机总 CPU 利用率 `host_cpu_pct`（或 `mpstat` / `/proc/stat` 差分）及存储 Master 进程 RSS，定位 `cc=30` 或 `Tier 3` 抖动是否源于 Host CPU 争抢。
4. **异常与回退统计**：
   - 按切片窗口统计 `serve_<mode>.log` 及存储 Master 日志中的 `Error` / `timeout` / `EI0009` / `evict` / Partial-hit 回退次数，写入 `anomaly_count`。

### 3. 统一 CSV 表头规范（`bench_results.csv`）
在原表头基础上增加分组标识与归因列，确保四组结果直接进同一张 CSV：
```text
timestamp,store_mode,backend,protocol,use_layerwise,dspark,case_name,phase,prefix_num,input_len,output_len,concurrency,data_num,dataset,repeat_rate,success_req,cc_actual,tpot_avg_ms,tpot_p90_ms,ttft_avg_ms,ttft_min_ms,ttft_p90_ms,itl_avg_ms,itl_p90_ms,e2el_avg_ms,e2el_p90_ms,e2e_wall_s,out_tps,card_tps,qps,prompt_tok_delta,prompt_tps,prefix_q_delta,prefix_h_delta,l1_hbm_hit_pct,ext_hit_tokens_delta,ext_query_delta,l2_hit_tokens,l2_hit_reqs,l2_get_keys_delta,l2_get_sec_sum,l2_get_sec_count,host_mem_start_gb,host_mem_used_gb,host_cpu_max_pct,max_running,max_waiting,max_kv_usage,preempt_delta,anomaly_count,status
```

### 4. 异常速查表
- **MemCache 报 `EI0009` / RoCE down**：检查 `hccn_tool -link -g`；若物理口无光模块，按 Phase 0 情景 C 停测 `G1/G2a`，汇报后改用 `G2b (host_shm)` 对照 `G0`。
- **MemCache 报通信挂死 / 超时**：确认 `protocol` 未误设为 `host_tcp`，确认 `mmc-local` 的 `hbm.size=0`、`dram.size` 按对齐要求配置，并核查 `client.timeout.seconds=180`。
- **TTFT(PFXN) ≈ TTFT(PFX1)**：检查 `N_LARGE` 是否真的大于 $N_{\text{HBM}}$，或检查数据集是否按前缀连续堆叠而非 Round-Robin。
- **TTFT(L2 ON) ≈ TTFT(G0-PFXN)**：检查 `PYTHONHASHSEED=0` 是否遗漏、`serve_<mode>.log` 是否出现部分 block miss / 淘汰告警 / `L2_POOL_SIZE_PER_CARD` 溢出。

---

## 八、Phase 4：产物清单与三方汇总交付模板

### 1. 推荐执行节奏
1. **Phase 0**：跑 `probe_all_env.sh` 过双门禁（RoCE 与 `/dev/shm` + MemCache 源码兼容）。
2. **Phase 1**：跑 `G0 (off)` 启动并标定关 DSpark 后的 `NPU KV cache size` → 计算并回填 `N_LARGE` → 生成全部静态数据集 → 完成 `G1` 与 `G2*` Smoke 验真。
3. **Phase 2 主干对决**：`G0` → `G1 (mooncake)` → `G2a (memcache_rdma)`（若 RoCE 不可用则直接跑 `G0` → `G2b (memcache_shm)`）。
4. **Phase 2 扩展对照**：补跑 `G2b (memcache_shm)`；若兼容则加测 `G2c (memcache_layerwise)`；视时间补测 Tier 4。

### 2. 回传产物清单（全部归档至 `${LOCAL_WORK_DIR}`）
1. `操作日志.md`、`bench_env.sh`、`probe_all_env.out`
2. 统一脚本与配置：`serve_dsv4_unified.sh`、`render_configs.sh`、`reload_unified.sh`、`lib_bench_unified.sh`、`run_matrix_unified.sh`、`mooncake.json`、`mmc-meta.conf`、`mmc-local-*.conf`
3. 全量结果表：`bench_results.csv`
4. 完整日志与采样切片：`logs/`、`metrics/`、`serve_*.log`、`mooncake_master.log`、`mmc_meta_service.log`

### 3. 三方横评回传汇总表模板

```markdown
## 一、关 DSpark 后基线水位与一致性核对
- 引擎一致参数：block_size=____, max_model_len=____, gpu_mem_util=____, hybrid_kv=on, dspark=OFF, PYTHONHASHSEED=0
- 实测 HBM KV 水位（全组逐字一致确认）：NPU KV cache size = ____ tokens (____ GiB/卡), kv lcm block sizes = ____
- 标定边界：单条 Prefix 对齐长度 L_pfx = ____ tokens → N_HBM = ____ 条 → 实验采用 N_large = ____ 条
- L2 池配置：单卡 ____ / 8 卡总池 ____（Mooncake=____；MemCache=____，hbm.size=0）
- Phase 0 门禁结论：RoCE 状态 = ____，容器 /dev/shm = ____，G2c (layerwise) 兼容性 = ____

## 二、核心性能三方横评表（Measure 阶段）
| Case | in/out | cc | pfx | G0: HBM-OFF TTFT avg/P90 (ms) | G1: Mooncake TTFT avg/P90 (ms) | G2a: MemCache-RDMA TTFT avg/P90 (ms) | G2b: MemCache-SHM TTFT avg/P90 (ms) | G2a vs G1 差异 |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| T1-PFX1 | 128K/1 | 1 | 1 | | | | | |
| T1-PFXN | 128K/1 | 1 | N | | | | | |
| T2-HBM-cc10 | 128K/1 | 10 | 1 | | - | - | - | - |
| T2-HBM-cc30 | 128K/1 | 30 | 1 | | - | - | - | - |
| T2-PFXN-cc2 | 128K/1 | 2 | N | | | | | |
| T2-PFXN-cc4 | 128K/1 | 4 | N | | | | | |
| T2-PFXN-cc8 | 128K/1 | 8 | N | | | | | |
| T2-PFXN-cc10 | 128K/1 | 10 | N | | | | | |
| T2-PFXN-cc30 | 128K/1 | 30 | N | | | | | |

## 三、Tier 3 PD 混部 Decode 干扰与归因指标（out=256, pfx=N_large）
| 组别 | cc | TTFT avg (ms) | TPOT avg / P90 (ms) | ITL P90 (ms) | Card TPS (tok/s) | L1 Hit (%) | L2 Hit Tokens | 平均 Get 耗时 (ms) | Host CPU 峰值 (%) | 异常数 |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| G0 (off) | 4 / 8 | | | | | | 0 | - | | |
| G1 (mooncake) | 4 / 8 | | | | | | | | | |
| G2a (memcache_rdma) | 4 / 8 | | | | | | | | | |
| G2b (memcache_shm) | 4 / 8 | | | | | | | | | |
```
