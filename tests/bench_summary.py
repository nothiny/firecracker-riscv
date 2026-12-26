#!/usr/bin/env python3
"""Validate the serial protocol emitted by bench-autorun.sh and summarize one run."""
import argparse
import json
import re
from pathlib import Path
from statistics import median


def fields(line, name, keys):
    """Require each expected key exactly once, independent of field order."""
    tag, *tokens = line.split()
    if tag != name:
        raise ValueError(f"expected {name}, got {line!r}")
    values = {}
    for token in tokens:
        key, _, value = token.partition("=")
        if key in values or key not in keys or not value:
            raise ValueError(f"invalid or duplicate field {token!r} in {name}")
        values[key] = value
    if values.keys() != set(keys):
        raise ValueError(f"missing fields in {name}: {sorted(set(keys) - values.keys())}")
    return values


def summarize(text):
    # Ignore unrelated kernel/serial noise. The two RTT lines are distinguished by
    # their position before and after the block measurements, not by their values.
    records = iter(
        line.strip() for line in text.splitlines()
        if line.strip().startswith((
            "BENCH_", "DOWNLOAD_SHA", "round-trip", "64 bytes from ",
            "=== BENCHMARK SUITE COMPLETE", "[host-init] /work/autorun.sh exited",
            "FAIL", "IO_BENCH_FAILED",
        )) or " packets transmitted," in line
    )

    def take():
        line = next(records, None)
        if line is None:
            raise ValueError("incomplete benchmark log")
        return line

    def match(pattern):
        line = take()
        result = re.fullmatch(pattern, line)
        if not result:
            raise ValueError(f"expected {pattern}, got {line!r}")
        return result.groups()

    config = {
        "endpoint": "shell_ack", "cache": "host_preread", "root": "ro",
        "network": "none", "poll_ms": 20, "runs": 3,
    }
    if fields(take(), "BENCH_CONFIG", config) != {k: str(v) for k, v in config.items()}:
        raise ValueError("benchmark configuration does not match the paired protocol")

    def sample(name, run, measures, resources=None):
        expected = {"run": run}
        if resources:
            expected.update(vcpus=resources[0], mem_mib=resources[1])
        raw = fields(take(), name, [*expected, *measures])
        for key, value in raw.items():
            # /proc/uptime has 10 ms granularity. Short API calls can finish
            # in one clock tick. Ratios still need positive E2E.
            if key in ("pause_ms", "api_load_ms") and value == "0":
                continue
            if not re.fullmatch(r"[1-9][0-9]*", value):
                raise ValueError(f"{name} run {run}: invalid {key}={value!r}")
        row = {k: int(v) for k, v in raw.items()}
        if any(row[k] != v for k, v in expected.items()):
            raise ValueError(f"{name}: expected {expected}, got {row}")
        return row

    runs = range(1, config["runs"] + 1)
    boot_fields = ("wall_ms", "rss_kb")
    snapshot_fields = ("pause_ms", "create_ms")
    restore_fields = (*boot_fields, "api_load_ms")
    pairs = []
    for run in runs:
        boot = sample("BENCH_BOOT", run, boot_fields, (1, 128))
        snapshot = sample("BENCH_SNAPSHOT", run, snapshot_fields)
        restore = sample("BENCH_RESTORE", run, restore_fields, (1, 128))
        if restore["api_load_ms"] > restore["wall_ms"]:
            raise ValueError(f"restore run {run}: API time exceeds end-to-end time")
        pairs.append({
            "boot": boot, "snapshot": snapshot, "restore": restore,
            "speedup": boot["wall_ms"] / restore["wall_ms"],
        })
    smp = [sample("BENCH_BOOT", run, boot_fields, (4, 256)) for run in runs]

    def latency():
        values = match(r"round-trip min/avg/max = ([0-9.]+)/([0-9.]+)/([0-9.]+) ms")
        low, avg, high = map(float, values)
        if not 0 < low <= avg <= high:
            raise ValueError(f"invalid ping summary: {values}")
        return {"min_ms": low, "avg_ms": avg, "max_ms": high}

    def transfer(metric, size):
        (elapsed,) = match(rf"BENCH_{metric}_{size}M_MS=([1-9][0-9]*)")
        return {"size_mib": size, "wall_ms": int(elapsed), "mib_per_s": size * 1000 / int(elapsed)}

    replies = {}
    for _ in range(5):
        seq, elapsed = match(r"64 bytes from 172\.16\.0\.2: seq=([0-4]) ttl=[0-9]+ time=([0-9.]+) ms")
        if seq in replies or float(elapsed) <= 0:
            raise ValueError(f"duplicate or invalid ping reply seq={seq}")
        replies[seq] = float(elapsed)
    match("5 packets transmitted, 5 packets received, 0% packet loss")
    io = {
        "host_to_guest_ping": {**latency(), "samples_ms": [replies[str(n)] for n in range(5)]},
        "block_write": transfer("BLK_WRITE", 8),
        "block_read": transfer("BLK_READ", 8),
        "guest_to_host_ping": latency(),
        "tcp_download": transfer("NET_TCP", 4),
    }
    (io["download_sha256"],) = match(r"DOWNLOAD_SHA=([a-f0-9]{64})")
    match("=== BENCHMARK SUITE COMPLETE ===")
    match(r"\[host-init\] /work/autorun\.sh exited with code 0")
    extra = next(records, None)
    if extra:
        raise ValueError(f"unexpected extra benchmark record: {extra}")

    def medians(rows, measures):
        return {k: median(row[k] for row in rows) for k in measures}

    stats = {
        "boot": medians([p["boot"] for p in pairs], boot_fields),
        "snapshot": medians([p["snapshot"] for p in pairs], snapshot_fields),
        "restore": medians([p["restore"] for p in pairs], restore_fields),
        "smp_boot": medians(smp, boot_fields),
    }
    return {
        "environment": "qemu",
        "config": config,
        "units": {"*_ms": "ms", "*_mib": "MiB", "rss_kb": "KiB", "mib_per_s": "MiB/s"},
        "pairs": pairs, "smp_boot": smp, "medians": stats,
        "speedup_definition": "1 vCPU, 128 MiB: boot.wall_ms / restore.wall_ms to shell acknowledgement",
        "median_paired_speedup": median(p["speedup"] for p in pairs),
        "ratio_of_medians": stats["boot"]["wall_ms"] / stats["restore"]["wall_ms"],
        "io": io,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    try:
        summary = summarize(args.log.read_text(encoding="utf-8"))
        report = json.dumps(summary, indent=2, allow_nan=False)
        if args.output:
            args.output.write_text(report + "\n", encoding="utf-8")
            print(f"Benchmark summary: {args.output}")
        else:
            print(report)
    except (OSError, ValueError, OverflowError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
