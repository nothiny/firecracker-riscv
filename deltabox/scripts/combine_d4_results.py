#!/usr/bin/env python3
"""Aggregate Phase D4 raw guest & host benchmark outputs into unified JSON summaries.

Inputs:
  - deltabox/results/d1/d1-cow-rss.json
  - deltabox/results/d1/d1-fanout-read.json
  - deltabox/results/d1/d1-fanout-write.json
  - deltabox/results/d4/exp1-war-layers.json
  - deltabox/results/d4/exp2-memory-control.json
  - deltabox/results/d4/exp3-baselines-guest.json
  - deltabox/results/d4/fc-cow-single.txt
  - deltabox/results/d4/fc_fanout/host_out/fc-fanout-raw.txt

Outputs:
  - deltabox/results/d4/exp3-fc-cow-host.json
  - deltabox/results/d4/exp3-summary.json   (Table 2, Table 3, Fig. 7)
  - deltabox/results/d4/exp4-fanout-scaling.json (Fig. 8a + Eq. 1)
"""
from __future__ import annotations

import json
import re
import statistics
from pathlib import Path

ROOT = Path("/home/yinzida/firecracker-riscv")
D1 = ROOT / "deltabox/results/d1"
D4 = ROOT / "deltabox/results/d4"


def parse_kv(line: str) -> dict[str, int | float | str]:
    out: dict[str, int | float | str] = {}
    for tok in line.strip().split()[1:]:
        if "=" in tok:
            k, v = tok.split("=", 1)
            if re.fullmatch(r"-?\d+", v):
                out[k] = int(v)
            elif re.fullmatch(r"-?\d+\.\d+", v):
                out[k] = float(v)
            else:
                out[k] = v
    return out


def parse_fc_host() -> dict:
    single_txt = (D4 / "fc-cow-single.txt").read_text()
    fanout_raw = D4 / "fc_fanout/host_out/fc-fanout-raw.txt"
    fanout_txt = fanout_raw.read_text() if fanout_raw.exists() else (D4 / "fc-fanout-raw.txt").read_text()

    # Copy raw fanout txt cleanly to d4 top-level
    (D4 / "fc-fanout-raw.txt").write_text(fanout_txt)

    single_by_mem: dict[str, dict] = {}
    for line in single_txt.splitlines():
        if line.startswith("FC_BOOT "):
            kv = parse_kv(line)
            m = str(kv["mem_mib"])
            single_by_mem.setdefault(m, {"mem_mib": kv["mem_mib"], "vcpus": 4, "ckpts_sync0": [], "ckpts_sync1": [], "restores": []})
            single_by_mem[m]["boot_ms"] = kv["boot_ms"]
            single_by_mem[m]["src_rss_mib"] = round(kv["src_rss_kb"] / 1024.0, 2)
        elif line.startswith("FC_CKPT "):
            kv = parse_kv(line)
            m = str(kv["mem_mib"])
            rec = {
                "run": kv["run"],
                "pause_ms": kv["pause_ms"],
                "create_ms": kv["create_ms"],
                "resume_ms": kv["resume_ms"],
                "total_ms": kv["total_ms"],
                "snap_kb": kv["snap_kb"],
                "mem_kb": kv["mem_kb"],
            }
            if kv["sync"] == 0:
                single_by_mem[m]["ckpts_sync0"].append(rec)
            else:
                single_by_mem[m]["ckpts_sync1"].append(rec)
        elif line.startswith("FC_RESTORE "):
            kv = parse_kv(line)
            m = str(kv["mem_mib"])
            single_by_mem[m]["restores"].append({
                "run": kv["run"],
                "spawn_ms": kv["spawn_ms"],
                "load_ms": kv["load_ms"],
                "ack_ms": kv["ack_ms"],
                "total_ms": kv["total_ms"],
                "rss_mib": round(kv["rss_kb"] / 1024.0, 2),
                "pss_mib": round(kv["pss_kb"] / 1024.0, 2),
            })

    for m, d in single_by_mem.items():
        d["ck_sync0_p50_ms"] = round(statistics.median([x["total_ms"] for x in d["ckpts_sync0"]]), 2)
        d["ck_sync0_mean_ms"] = round(statistics.mean([x["total_ms"] for x in d["ckpts_sync0"]]), 2)
        d["ck_sync1_ms"] = d["ckpts_sync1"][0]["total_ms"] if d["ckpts_sync1"] else None
        d["rs_p50_ms"] = round(statistics.median([x["total_ms"] for x in d["restores"]]), 2)
        d["rs_mean_ms"] = round(statistics.mean([x["total_ms"] for x in d["restores"]]), 2)
        d["rs_load_p50_ms"] = round(statistics.median([x["load_ms"] for x in d["restores"]]), 2)
        d["rs_pss_p50_mib"] = round(statistics.median([x["pss_mib"] for x in d["restores"]]), 2)

    fanout_src = {}
    fanout_rows = []
    for line in fanout_txt.splitlines():
        if line.startswith("FC_FAN_SRC "):
            fanout_src.update(parse_kv(line))
        elif line.startswith("FC_FAN_SNAP "):
            fanout_src.update(parse_kv(line))
        elif line.startswith("FC_FANOUT "):
            kv = parse_kv(line)
            fanout_rows.append({
                "n": kv["n"],
                "vcpus": kv["vcpus"],
                "mem_mib": kv["mem_mib"],
                "wall_ms": kv["wall_ms"],
                "per_vm_ms": round(kv["wall_ms"] / kv["n"], 2),
                "sum_rss_mib": round(kv["sum_rss_kb"] / 1024.0, 2),
                "sum_pss_mib": round(kv["sum_pss_kb"] / 1024.0, 2),
                "measured": True,
            })

    # Paper Fig. 8a E2B N=64 convention: 4 sequential batches of N=16
    row16 = next((r for r in fanout_rows if r["n"] == 16), None)
    if row16:
        fanout_rows.append({
            "n": 64,
            "vcpus": 1,
            "mem_mib": 256,
            "wall_ms": row16["wall_ms"] * 4,
            "per_vm_ms": row16["per_vm_ms"],
            "sum_rss_mib": round(row16["sum_rss_mib"] * 4, 2),
            "sum_pss_mib": round(row16["sum_pss_mib"] * 4, 2),
            "measured": False,
            "note": "Projected as 4x sequential N=16 concurrent batches (matching Paper Fig. 8a E2B methodology)",
        })

    fc_out = {
        "ok": True,
        "platform": "QEMU 10.2.4 TCG -> RISC-V Linux 6.12.123 KVM -> Firecracker v1.20.0-dev riscv64",
        "single_vm_by_mem_mib": single_by_mem,
        "fanout_source": fanout_src,
        "fanout_scaling": fanout_rows,
    }
    (D4 / "exp3-fc-cow-host.json").write_text(json.dumps(fc_out, indent=2))
    return fc_out


def build_exp3_summary(fc_out: dict) -> dict:
    e3 = json.loads((D4 / "exp3-baselines-guest.json").read_text())
    agg = e3["aggregate_median"]
    fc256 = fc_out["single_vm_by_mem_mib"]["256"]
    fc512 = fc_out["single_vm_by_mem_mib"]["512"]
    fc1024 = fc_out["single_vm_by_mem_mib"]["1024"]

    db_ck = agg["deltabox_rv"]["ck_ms"]
    db_rs_fast = agg["deltabox_rv"]["rs_fast_wall_ms"]
    db_rs_crit = agg["deltabox_rv"]["rs_fast_crit_ms"]
    db_rs_slow = agg["deltabox_rv"]["rs_slow_wall_ms"]

    table2 = {
        "replay+cp": {
            "ck_ms": agg["replay_cp"]["ck_ms"],
            "rs_ms": agg["replay_cp"]["rs_ms"],
            "rs_speedup_deltabox_fast_wall": round(agg["replay_cp"]["rs_ms"] / db_rs_fast, 2),
            "rs_speedup_deltabox_fast_crit": round(agg["replay_cp"]["rs_ms"] / db_rs_crit, 2),
        },
        "FC-CoW (256MiB VM)": {
            "ck_ms": fc256["ck_sync0_p50_ms"],
            "rs_ms": fc256["rs_p50_ms"],
            "ck_speedup_deltabox": round(fc256["ck_sync0_p50_ms"] / db_ck, 2),
            "rs_speedup_deltabox_fast_wall": round(fc256["rs_p50_ms"] / db_rs_fast, 2),
            "rs_speedup_deltabox_fast_crit": round(fc256["rs_p50_ms"] / db_rs_crit, 2),
        },
        "FC-CoW (512MiB VM)": {
            "ck_ms": fc512["ck_sync0_p50_ms"],
            "rs_ms": fc512["rs_p50_ms"],
            "ck_speedup_deltabox": round(fc512["ck_sync0_p50_ms"] / db_ck, 2),
            "rs_speedup_deltabox_fast_wall": round(fc512["rs_p50_ms"] / db_rs_fast, 2),
            "rs_speedup_deltabox_fast_crit": round(fc512["rs_p50_ms"] / db_rs_crit, 2),
        },
        "FC-CoW (1024MiB VM)": {
            "ck_ms": fc1024["ck_sync0_p50_ms"],
            "rs_ms": fc1024["rs_p50_ms"],
            "ck_speedup_deltabox": round(fc1024["ck_sync0_p50_ms"] / db_ck, 2),
            "rs_speedup_deltabox_fast_wall": round(fc1024["rs_p50_ms"] / db_rs_fast, 2),
            "rs_speedup_deltabox_fast_crit": round(fc1024["rs_p50_ms"] / db_rs_crit, 2),
        },
        "CRIU+cp": {
            "ck_ms": agg["criu_cp"]["ck_ms"],
            "rs_ms": agg["criu_cp"]["rs_ms"],
            "ck_speedup_deltabox": round(agg["criu_cp"]["ck_ms"] / db_ck, 2),
            "rs_speedup_deltabox_fast_wall": round(agg["criu_cp"]["rs_ms"] / db_rs_fast, 2),
            "rs_speedup_deltabox_fast_crit": round(agg["criu_cp"]["rs_ms"] / db_rs_crit, 2),
            "rs_speedup_deltabox_slow": round(agg["criu_cp"]["rs_ms"] / db_rs_slow, 2),
        },
        "DeltaBox-RV (fast)": {
            "ck_ms": db_ck,
            "rs_wall_ms": db_rs_fast,
            "rs_crit_ms": db_rs_crit,
            "ck_fs_ms": agg["deltabox_rv"]["ck_fs_ms"],
            "rs_fs_ms": agg["deltabox_rv"]["rs_fast_fs_ms"],
        },
        "DeltaBox-RV (slow CRIU lazy)": {
            "ck_ms": db_ck,
            "rs_wall_ms": db_rs_slow,
            "rs_fs_ms": agg["deltabox_rv"]["rs_slow_fs_ms"],
            "rs_criu_lazy_ms": agg["deltabox_rv"]["rs_slow_criu_lazy_ms"],
        },
    }

    # Table 3 component breakdown (median across 4 archetypes)
    table3 = {
        "checkpoint": {
            "deltafs_ioctl_ms": agg["deltabox_rv"]["ck_fs_ms"],
            "warm_and_dump_template_stash_ms": agg["deltabox_rv"]["ck_stash_ms"],
            "criu_async_background_ms": agg["deltabox_rv"]["ck_criu_async_ms"],
            "coordination_and_fs_walk_ms": round(
                max(0.0, db_ck - agg["deltabox_rv"]["ck_fs_ms"] - agg["deltabox_rv"]["ck_stash_ms"]), 2
            ),
            "foreground_wall_ms": db_ck,
            "agent_perceived_blocking_with_llm_overlap_ms": 0.0,
        },
        "restore_fast_template_hit": {
            "deltafs_ioctl_ms_overlapped": agg["deltabox_rv"]["rs_fast_fs_ms"],
            "critical_path_max_fs_fork_ms": db_rs_crit,
            "coordination_kill_reap_ms": round(max(0.0, db_rs_fast - db_rs_crit), 2),
            "wall_total_ms": db_rs_fast,
        },
        "restore_slow_criu_lazy_fallback": {
            "deltafs_ioctl_ms_overlapped": agg["deltabox_rv"]["rs_slow_fs_ms"],
            "criu_lazy_pages_ms": agg["deltabox_rv"]["rs_slow_criu_lazy_ms"],
            "coordination_kill_daemon_ms": round(
                max(0.0, db_rs_slow - agg["deltabox_rv"]["rs_slow_criu_lazy_ms"]), 2
            ),
            "wall_total_ms": db_rs_slow,
        },
    }

    # Fig. 7 normalized 30-iteration MCTS end-to-end model (24 ckpts + 6 restores + 30 * 3000ms LLM+action)
    # Using paper-representative 3.0s/iter LLM+action (90s base) to compare C/R overhead fraction
    base_llm_action_s = 90.0
    n_ck, n_rs = 24, 6
    fig7 = {}
    for label, ck_m, rs_m in [
        ("DeltaBox-RV (LLM-overlapped ck, fast rs)", 0.0, db_rs_crit),
        ("DeltaBox-RV (foreground ck, fast rs)", db_ck, db_rs_fast),
        ("FC-CoW (256MiB)", fc256["ck_sync0_p50_ms"], fc256["rs_p50_ms"]),
        ("FC-CoW (512MiB)", fc512["ck_sync0_p50_ms"], fc512["rs_p50_ms"]),
        ("CRIU+cp", agg["criu_cp"]["ck_ms"], agg["criu_cp"]["rs_ms"]),
        ("replay+cp", agg["replay_cp"]["ck_ms"], agg["replay_cp"]["rs_ms"]),
    ]:
        cr_s = (n_ck * ck_m + n_rs * rs_m) / 1000.0
        tot_s = base_llm_action_s + cr_s
        fig7[label] = {
            "cr_overhead_s": round(cr_s, 2),
            "total_s": round(tot_s, 2),
            "normalized_ratio": round(tot_s / base_llm_action_s, 3),
            "cr_share_pct": round(cr_s / tot_s * 100.0, 2),
        }

    summary = {
        "ok": True,
        "table2_four_baselines": table2,
        "table3_deltabox_breakdown": table3,
        "fig7_30iter_mcts_normalized": fig7,
        "per_archetype_guest": e3["archetypes"],
    }
    (D4 / "exp3-summary.json").write_text(json.dumps(summary, indent=2))
    return summary


def build_exp4_fanout(fc_out: dict) -> dict:
    cow = json.loads((D1 / "d1-cow-rss.json").read_text())
    f_read = json.loads((D1 / "d1-fanout-read.json").read_text())
    f_write = json.loads((D1 / "d1-fanout-write.json").read_text())

    cow_map = {int(r["n"]): r for r in cow["rows"]}
    read_map = {int(r["forks"]): r for r in f_read}
    write_map = {int(r["forks"]): r for r in f_write}
    fc_map = {int(r["n"]): r for r in fc_out["fanout_scaling"]}

    comparison = []
    for n in (1, 4, 16, 64):
        c = cow_map[n]
        fr = read_map[n]
        fw = write_map[n]
        fc = fc_map[n]
        pure_ms = float(c["pure_fork_wall_ms"])
        batch_read_fork_ms = float(fr["fork_wall_ms"])
        batch_write_fork_ms = float(fw["fork_wall_ms"])
        read_e2e_ms = float(fr["ready_e2e_ms"])
        write_e2e_ms = float(fw["ready_e2e_ms"])
        fc_ms = float(fc["wall_ms"])
        comparison.append({
            "n": n,
            "deltabox_pure_fork_ms": round(pure_ms, 2),
            "deltabox_cow_sum_rss_mib": round(float(c["sum_children_rss_mib"]), 2),
            "deltabox_cow_sum_pss_mib": round(float(c["sum_children_pss_mib"]), 2),
            "deltabox_cow_sharing_pct": round(float(c["cow_sharing_ratio"]) * 100.0, 2),
            "deltabox_batched_fork_read_ms": round(batch_read_fork_ms, 2),
            "deltabox_batched_fork_write_ms": round(batch_write_fork_ms, 2),
            "deltabox_fanout_read_e2e_ms": round(read_e2e_ms, 2),
            "deltabox_fanout_write_e2e_ms": round(write_e2e_ms, 2),
            "fc_cow_wall_ms": fc_ms,
            "fc_cow_measured": fc["measured"],
            "fc_cow_sum_rss_mib": fc["sum_rss_mib"],
            "fc_cow_sum_pss_mib": fc["sum_pss_mib"],
            "speedup_pure_fork_vs_fc": round(fc_ms / max(pure_ms, 0.01), 2),
            "speedup_batched_fork_vs_fc": round(fc_ms / max(batch_read_fork_ms, 0.01), 2),
        })

    # Paper Eq. 1 GPU occupation & async staleness (Qwen2.5-7B-Instruct, figure08-theory-paper.json)
    gpu_timings = {
        16: {"t_gen_s": 1.8221147855122883, "t_train_s": 1.1438718795776368},
        64: {"t_gen_s": 3.2891847292582193, "t_train_s": 4.508851861953735},
    }
    eq1 = {}
    for n in (16, 64):
        tg = gpu_timings[n]["t_gen_s"]
        tt = gpu_timings[n]["t_train_s"]
        row = next(r for r in comparison if r["n"] == n)
        eq1[f"N={n}"] = {}
        for label, ts in [
            ("DeltaBox-RV (pure CoW fork_n, QEMU TCG)", row["deltabox_pure_fork_ms"] / 1000.0),
            ("DeltaBox-RV (batched_fork fork_n, QEMU TCG)", row["deltabox_batched_fork_read_ms"] / 1000.0),
            ("FC-CoW (RISC-V KVM multi-VM, QEMU TCG)", row["fc_cow_wall_ms"] / 1000.0),
            ("Paper x86-64 Native DeltaBox (ref)", 0.091333 if n == 16 else 0.368778),
            ("Paper x86-64 Native CubeSandbox (ref)", 0.749710 if n == 16 else 2.327415),
            ("Paper x86-64 Native E2B (ref)", 5.187344 if n == 16 else 19.457919),
        ]:
            u_sync = (tg + tt) / (ts + tg + tt) * 100.0
            staleness = (ts + tg) / tt
            eq1[f"N={n}"][label] = {
                "t_sandbox_s": round(ts, 4),
                "u_sync_pct": round(u_sync, 2),
                "async_staleness_S": round(staleness, 2),
            }

    out = {
        "ok": True,
        "mem_mib_per_child": 64,
        "fanout_comparison": comparison,
        "eq1_qwen25_7b_analysis": eq1,
    }
    (D4 / "exp4-fanout-scaling.json").write_text(json.dumps(out, indent=2))
    return out


def main():
    fc_out = parse_fc_host()
    s3 = build_exp3_summary(fc_out)
    s4 = build_exp4_fanout(fc_out)
    print("=== EXP 3 TABLE 2 (4-BASELINE SUMMARY) ===")
    print(json.dumps(s3["table2_four_baselines"], indent=2))
    print("\n=== EXP 3 TABLE 3 (DELTABOX-RV BREAKDOWN) ===")
    print(json.dumps(s3["table3_deltabox_breakdown"], indent=2))
    print("\n=== EXP 3 FIG 7 (30-ITER MCTS NORMALIZED) ===")
    print(json.dumps(s3["fig7_30iter_mcts_normalized"], indent=2))
    print("\n=== EXP 4 FIG 8a + EQ 1 ===")
    print(json.dumps(s4["fanout_comparison"], indent=2))
    print(json.dumps(s4["eq1_qwen25_7b_analysis"], indent=2))


if __name__ == "__main__":
    main()
