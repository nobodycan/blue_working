# 261204 三方对照完整执行套件（纯 HBM vs Mooncake vs 昇腾 MemCache）

本目录已补齐 **Phase 0 → Phase 3** 全套零硬编码脚本，均基于 `bench_env.sh` 统一注入路径与参数，全程**关闭 DSpark**。完整方法论见：[MEMCACHE_VS_MOONCAKE_BENCHMARK_RUNBOOK.md](./MEMCACHE_VS_MOONCAKE_BENCHMARK_RUNBOOK.md)。

---

## 一、脚本清单

| 文件 | 角色 |
| :--- | :--- |
| [bench_env.sh.example](./bench_env.sh.example) | 中心配置模板（复制为 `bench_env.sh` 填写实际路径、`RELOAD_MODE` 与 `N_LARGE`） |
| [probe_all_env.sh](./probe_all_env.sh) | Phase 0 只读探测（RoCE、`/dev/shm`、MemCache/Mooncake 包与源码兼容性） |
| [render_configs.sh](./render_configs.sh) | 生成对齐的 `mooncake.json`、`mmc-meta.conf`、`mmc-local-memcache_rdma.conf`、`mmc-local-memcache_shm.conf` |
| [serve_dsv4_unified.sh](./serve_dsv4_unified.sh) | 统一多模式引擎启动脚本（无 DSpark，支持 `--dry-run`） |
| [kill_engine_unified.sh](./kill_engine_unified.sh) | 精确停引擎 + 停 MetaService + 清 `/dev/shm` 残留 + 等 HBM 归零 |
| [start_meta_service.sh](./start_meta_service.sh) | 启动并检查 `mooncake_master` 或 MemCache `mmc_meta_service` / `MetaService` |
| [reload_unified.sh](./reload_unified.sh) | 一键清场、切模式、拉引擎、等 `/health=200`、输出关 DSpark 水位与建议 `N_LARGE` |
| [gen_prefix_datasets.py](./gen_prefix_datasets.py) | 一次性生成固定 `master_pfxN` 与 `master_pfx1` 数据集（环境变量驱动） |
| [make_datasets_unified.sh](./make_datasets_unified.sh) | 根据 `N_LARGE` 自动切分 Round-Robin Warmup/Measure 静态切片 |
| [lib_bench_unified.sh](./lib_bench_unified.sh) | 压测公共采集库（修复 stop 标记 bug，采 L1/L2、1Hz Host CPU%、异常数） |
| [run_matrix_unified.sh](./run_matrix_unified.sh) | 带 `flock` 的全矩阵编排入口（`<mode> [smoke\|rest\|all]`） |

---

## 二、一条龙执行速查（在目标宿主机执行）

```bash
# 0. 复制并填写实际路径（REMOTE_ROOT、MODEL_PATH、AISBENCH_TOOLS_DIR、PARSE_SCRIPT 等）
cp bench_env.sh.example bench_env.sh
export BENCH_ENV="$(pwd)/bench_env.sh"

# 1. Phase 0 只读探测（先确认 RoCE、/dev/shm 与 memcache_hybrid）
bash probe_all_env.sh > probe_all_env.out 2>&1

# 2. 启动 G0 (off, 关 DSpark)，从输出日志中查看自动算出的 "[reload][水位标定] ... 建议 N_LARGE=XX"
bash reload_unified.sh off > reload_off.out 2>&1

# 3. 将建议的 N_LARGE 填入 bench_env.sh，然后生成全部静态切片
bash make_datasets_unified.sh

# 4. 跑 G0 纯 HBM 基线全矩阵（写入 ${WORK_DIR}/bench_results.csv）
bash run_matrix_unified.sh off all > run_off.out 2>&1

# 5. 跑 G1 (Mooncake) — 若 Phase 0 探测 RoCE 全通
bash reload_unified.sh mooncake > reload_mooncake.out 2>&1
bash run_matrix_unified.sh mooncake smoke > run_mooncake_smoke.out 2>&1
bash run_matrix_unified.sh mooncake rest  > run_mooncake_rest.out 2>&1

# 6. 跑 G2a (MemCache RDMA 主对照) — 若 Phase 0 探测 RoCE 全通
bash reload_unified.sh memcache_rdma > reload_mc_rdma.out 2>&1
bash run_matrix_unified.sh memcache_rdma smoke > run_mc_rdma_smoke.out 2>&1
bash run_matrix_unified.sh memcache_rdma rest  > run_mc_rdma_rest.out 2>&1

# 7. 跑 G2b (MemCache SHM 单机共享内存对照，需 /dev/shm 足够)
bash reload_unified.sh memcache_shm > reload_mc_shm.out 2>&1
bash run_matrix_unified.sh memcache_shm all > run_mc_shm.out 2>&1
```
