"""Exercise the serial benchmark parser without starting a VM."""
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from bench_summary import summarize


def fixture():
    rows = [
        "[host-init] Running /work/autorun.sh ...",
        "BENCH_CONFIG endpoint=shell_ack cache=host_preread root=ro network=none poll_ms=20 runs=3",
    ]
    for run, (boot, restore) in enumerate([(6000, 1000), (4000, 1500), (5000, 2000)], 1):
        rows += [
            f"BENCH_BOOT run={run} vcpus=1 mem_mib=128 wall_ms={boot} rss_kb=15000",
            f"BENCH_SNAPSHOT run={run} pause_ms=40 create_ms=1600",
            f"BENCH_RESTORE run={run} vcpus=1 mem_mib=128 api_load_ms=950 wall_ms={restore} rss_kb=8100",
        ]
    for run in range(1, 4):
        rows.append(f"BENCH_BOOT run={run} vcpus=4 mem_mib=256 wall_ms=7000 rss_kb=20000")
    for n in range(5):
        rows.append(f"64 bytes from 172.16.0.2: seq={n} ttl=64 time=5.000 ms")
    rows += [
        "5 packets transmitted, 5 packets received, 0% packet loss",
        "round-trip min/avg/max = 5.000/5.000/5.000 ms",
        "BENCH_BLK_WRITE_8M_MS=1000\r",
        "BENCH_BLK_READ_8M_MS=500\r",
        "round-trip min/avg/max = 3.000/5.000/9.000 ms\r",
        "BENCH_NET_TCP_4M_MS=500\r",
        "DOWNLOAD_SHA=" + "a" * 64,
        "=== BENCHMARK SUITE COMPLETE ===",
        "[host-init] /work/autorun.sh exited with code 0",
    ]
    return "\r\n".join(rows)


class BenchmarkTests(unittest.TestCase):
    def test_matched_endpoints(self):
        data = summarize(fixture())
        self.assertEqual(data["environment"], "qemu")
        self.assertEqual(len(data["pairs"]), 3)
        self.assertEqual(data["medians"]["boot"]["wall_ms"], 5000)
        self.assertEqual(data["medians"]["restore"]["api_load_ms"], 950)
        self.assertEqual(data["medians"]["smp_boot"]["wall_ms"], 7000)
        self.assertEqual(data["median_paired_speedup"], 4000 / 1500)
        self.assertEqual(data["ratio_of_medians"], 5000 / 1500)
        self.assertEqual(data["io"]["block_read"]["mib_per_s"], 16)

    def test_api_below_clock_resolution(self):
        log = fixture().replace("pause_ms=40", "pause_ms=0").replace("api_load_ms=950", "api_load_ms=0")
        self.assertEqual(summarize(log)["medians"]["restore"]["api_load_ms"], 0)

    def test_reject_bad_logs(self):
        for before, after in [
            ("cache=host_preread", "cache=cold"),
            ("runs=3", "runs=4"),
            ("BENCH_SNAPSHOT run=1", "BENCH_SNAPSHOT run=2"),
            ("BENCH_RESTORE run=1", "BENCH_RESTORE run=1 run=1"),
            ("run=3 vcpus=4", "run=3 vcpus=2"),
            ("vcpus=1 mem_mib=128", "vcpus=1 mem_mib=256"),
            ("wall_ms=6000", "wall_ms=0"),
            ("rss_kb=15000", "rss_kb=NaN"),
            ("pause_ms=40", ""),
            ("api_load_ms=950", "api_load_ms=1001"),
            ("seq=3", "seq=0"),
            ("0% packet loss", "20% packet loss"),
            ("3.000/5.000/9.000", "3.000/10.000/9.000"),
            ("BENCH_BLK_READ_8M_MS=500", "BENCH_BLK_READ_8M_MS=500\nBENCH_BLK_READ_8M_MS=500"),
            ("BENCH_NET_TCP_4M_MS=500", "BENCH_NET_TCP_4M_MS=bad"),
            ("DOWNLOAD_SHA=a", "DOWNLOAD_SHA="),
            ("=== BENCHMARK SUITE COMPLETE ===", ""),
            ("exited with code 0", "exited with code 1"),
        ]:
            with self.subTest(before=before, after=after), self.assertRaises(ValueError):
                summarize(fixture().replace(before, after, 1))

    def test_cli(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "bench.log"
            out = Path(tmp) / "bench-summary.json"
            cli = [sys.executable, Path(__file__).with_name("bench_summary.py"), log, "--output", out]
            log.write_text(fixture().split("BENCH_RESTORE")[0])
            self.assertNotEqual(subprocess.run(cli, capture_output=True).returncode, 0)
            self.assertFalse(out.exists())
            log.write_text(fixture())
            subprocess.run(cli, check=True, capture_output=True)
            self.assertEqual(json.loads(out.read_text()), summarize(fixture()))


if __name__ == "__main__":
    unittest.main()
