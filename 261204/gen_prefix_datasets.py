#!/usr/bin/env python3
# gen_prefix_datasets.py — 复用 aisbench_auto_tools_prefix/generate_dataset.py 一次性生成固定 master 数据集
# 全参数由环境变量注入（zero hardcoding），支持动态 N_LARGE。
import os
import sys


def count_lines(path: str) -> int:
    if not os.path.exists(path):
        return -1
    with open(path, "r", encoding="utf-8") as f:
        return sum(1 for _ in f)


def require_env(name: str) -> str:
    val = os.environ.get(name, "").strip()
    if not val:
        print(f"[gen] ERROR: 缺少必要环境变量 {name}", flush=True)
        sys.exit(1)
    return val


def main() -> None:
    tool_dir = require_env("AISBENCH_TOOLS_DIR")
    n_large = int(require_env("N_LARGE"))
    input_len = int(os.environ.get("INPUT_LEN", "131072"))
    repeat_rate = float(os.environ.get("REPEAT_RATE", "0.9"))
    seed_n = int(os.environ.get("SEED", "130"))
    seed_1 = int(os.environ.get("SEED_PFX1", str(seed_n + 1)))
    total_n = int(os.environ.get("TOTAL_N_PFXN", str(max(n_large * 6, 72))))
    total_1 = int(os.environ.get("TOTAL_N_PFX1", "72"))

    sys.path.insert(0, tool_dir)
    os.chdir(tool_dir)  # DataPicker 使用相对路径 ./GSM8K.jsonl ./picked_ids.txt

    import generate_dataset as gd  # noqa: E402
    import config as tool_cfg  # noqa: E402

    model_path = os.environ.get("MODEL_PATH", "").strip() or tool_cfg.MODEL_PATH
    out_dir = os.environ.get("DATASET_MASTER_DIR", "").strip() or tool_cfg.DATASET_PATH
    os.makedirs(out_dir, exist_ok=True)

    print(
        f"[gen] TOOL_DIR={tool_dir} MODEL_PATH={model_path} OUT_DIR={out_dir} "
        f"INPUT_LEN={input_len} REPEAT_RATE={repeat_rate} N_LARGE={n_large}",
        flush=True,
    )

    def run_gen(prefix_num: int, number: int, seed: int, tag: str) -> None:
        picked = os.path.join(tool_dir, "picked_ids.txt")
        print(
            f"[gen] start {tag} prefix_num={prefix_num} n={number} seed={seed} "
            f"picked_before={count_lines(picked)}",
            flush=True,
        )
        pre_path, data_path = gd.create_multi_prefix_dataset(
            model_path, input_len, number, out_dir, 1, 1, repeat_rate, seed, prefix_num
        )
        if not data_path or not os.path.exists(data_path):
            print(f"[gen] FAILED: {tag} 数据集未生成（picked_ids 可能不足）", flush=True)
            sys.exit(2)
        dst = os.path.join(out_dir, f"master_{tag}_n{number}.jsonl")
        os.replace(data_path, dst)
        print(f"[gen] wrote {dst} lines={count_lines(dst)}", flush=True)
        if pre_path and os.path.exists(pre_path):
            pdst = os.path.join(out_dir, f"master_prefix_{tag}.jsonl")
            os.replace(pre_path, pdst)
            print(f"[gen] prefix file {pdst} lines={count_lines(pdst)}", flush=True)
        print(f"[gen] done {tag} picked_after={count_lines(picked)}", flush=True)

    run_gen(n_large, total_n, seed_n, f"pfx{n_large}")
    run_gen(1, total_1, seed_1, "pfx1")


if __name__ == "__main__":
    main()
