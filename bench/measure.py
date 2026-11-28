#!/usr/bin/env python3
"""Opt-in Linux renderer benchmark controller. Rendering remains in Zig."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import select
import shutil
import signal
import subprocess
import tempfile
import time

from summarize import summarize

SCENARIOS = {"solid": (b"s", 800), "glyph": (b"g", 400), "image": (b"i", 80), "glyph_fractional": (b"f", 400)}
FRAME_BYTES = 720 * 520 * 4
FIELDS = ("live_bytes", "peak_bytes", "allocations", "frees", "payload_bytes", "sdl_allocations")


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def write_json(path, value):
    temporary = path.with_suffix(".new")
    temporary.write_text(json.dumps(value, indent=2) + "\n")
    temporary.replace(path)


def stat(pid):
    fields = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
    indexes = {
        "minor_faults": 7, "major_faults": 9, "user_ticks": 11,
        "system_ticks": 12, "threads": 17, "vsize_bytes": 20, "rss_pages": 21,
    }
    return {name: int(fields[index]) for name, index in indexes.items()}


def numeric_file(path, prefixes=None):
    values = {}
    for line in Path(path).read_text().splitlines():
        if ":" not in line:
            continue
        key, value = line.split(":", 1)
        if prefixes and not key.startswith(prefixes):
            continue
        match = re.fullmatch(r"\s*(\d+)\s*(kB)?\s*", value)
        if match:
            values[key + ("_kib" if match[2] else "")] = int(match[1])
    return values


def sample(pid):
    return {
        "stat": stat(pid),
        "status": numeric_file(
            f"/proc/{pid}/status",
            ("Vm", "Rss", "Threads", "Hugetlb", "voluntary_ctxt", "nonvoluntary_ctxt"),
        ),
        "smaps": numeric_file(f"/proc/{pid}/smaps_rollup"),
        "statm_pages": [int(x) for x in Path(f"/proc/{pid}/statm").read_text().split()],
    }


class Pipe:
    def __init__(self, process):
        self.process = process
        self.fd = process.stdout.fileno()
        self.buffer = bytearray()

    def read_more(self, deadline):
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([self.fd], [], [], remaining)[0]:
            raise TimeoutError("benchmark protocol deadline")
        data = os.read(self.fd, 65536)
        if not data:
            raise RuntimeError(f"unexpected benchmark EOF: {self.process.poll()}")
        self.buffer.extend(data)

    def line(self):
        deadline = time.monotonic() + 60
        while b"\n" not in self.buffer:
            self.read_more(deadline)
            require(len(self.buffer) <= 65536, "overlong protocol line")
        end = self.buffer.index(10)
        require(end <= 512, "overlong protocol line")
        line = bytes(self.buffer[:end]).decode()
        del self.buffer[:end + 1]
        return line.split()

    def exact(self, count):
        deadline = time.monotonic() + 60
        while len(self.buffer) < count:
            self.read_more(deadline)
        result = bytes(self.buffer[:count])
        del self.buffer[:count]
        return result


def run(binary, backend, scenario, cpu, memory, output):
    # One owned child, no competing benchmark process. Stderr goes to a file
    # rather than a pipe that could deadlock a failed benchmark.
    with (output / "stderr.log").open("ab") as stderr:
        process = subprocess.Popen(
            ["taskset", "-c", str(cpu), str(binary)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr, bufsize=0,
        )
        pipe = Pipe(process)
        stages, active = {}, []

        def send(data):
            process.stdin.write(data)
            process.stdin.flush()

        def stage(name):
            fields = pipe.line()
            require(len(fields) == 7 and fields[0] == name, f"bad stage: {fields}")
            stages[name] = {
                "allocator": dict(zip(FIELDS, map(int, fields[1:]))),
                "memory": sample(process.pid),
            }

        try:
            stage("cold")
            send(SCENARIOS[scenario][0])
            stage("ready")
            send(b"w")
            stage("warm")
            idle = None
            if memory:
                before = stat(process.pid)
                time.sleep(1)
                after = stat(process.pid)
                idle = {
                    key: after[key] - before[key]
                    for key in ("user_ticks", "system_ticks", "minor_faults", "major_faults")
                }
            send(b"r")
            if memory:
                deadline = time.monotonic() + 60
                while not select.select([pipe.fd], [], [], 0.05)[0]:
                    if time.monotonic() >= deadline:
                        raise TimeoutError("active memory sampling deadline")
                    active.append(sample(process.pid))
            line = pipe.line()
            require(len(line) == 4 and line[0] == "timing", f"bad timing: {line}")
            rounds, cpu_ns, wall_ns = map(int, line[1:])
            require(rounds == SCENARIOS[scenario][1], "workload round count changed")
            require(cpu_ns > 0 and wall_ns > 0, "invalid timing")
            stage("post")
            send(b"p")
            frame = pipe.exact(FRAME_BYTES)
            send(b"d")
            stage("released")
            send(b"q")
            require(process.wait(timeout=10) == 0, "benchmark child failed")
            released = stages["released"]["allocator"]
            require(released["live_bytes"] == 0, "tracked allocation leak")
            require(released["allocations"] == released["frees"], "tracked allocation imbalance")
            result = {
                "backend": backend, "scenario": scenario, "memory_run": memory,
                "rounds": rounds, "cpu_ns": cpu_ns, "wall_ns": wall_ns,
                "cpu_ns_per_frame": cpu_ns / rounds, "wall_ns_per_frame": wall_ns / rounds,
                "stages": stages, "active_samples": active, "idle_delta": idle,
                "frame_sha256": hashlib.sha256(frame).hexdigest(),
            }
            if memory:
                (output / f"{backend}-{scenario}.xrgb").write_bytes(frame)
            return result
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            process.stdin.close()
            process.stdout.close()


def cpu_core(cpu):
    base = Path(f"/sys/devices/system/cpu/cpu{cpu}/topology")
    try:
        return ((base / "physical_package_id").read_text().strip(),
                (base / "core_id").read_text().strip())
    except OSError:
        return None


def choose_affinity(args):
    allowed = sorted(os.sched_getaffinity(0))
    cpu = args.cpu if args.cpu is not None else allowed[-1]
    require(cpu in allowed, f"benchmark CPU {cpu} outside allowed affinity {allowed}")
    if args.controller_cpu is None:
        different = [n for n in allowed if n != cpu and cpu_core(n) != cpu_core(cpu)]
        controller = next(iter(different or [n for n in allowed if n != cpu]), cpu)
    else:
        controller = args.controller_cpu
    require(controller in allowed, f"controller CPU {controller} outside allowed affinity {allowed}")
    return allowed, cpu, controller


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("native", type=Path)
    parser.add_argument("sdl", type=Path)
    parser.add_argument("--sdl-archive", type=Path, required=True)
    parser.add_argument("--zig", type=Path, required=True)
    parser.add_argument("--optimize", required=True)
    parser.add_argument("--target", required=True)
    parser.add_argument("--cpu-query", required=True)
    parser.add_argument("--cpu-model", required=True)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--repeats", type=int, default=5)
    parser.add_argument("--cpu", type=int)
    parser.add_argument("--controller-cpu", type=int)
    parser.add_argument("--baseline-native", type=Path)
    parser.add_argument("--workloads", choices=("all", "core", "fractional"), default="all")
    args = parser.parse_args()
    if not 1 <= args.repeats <= 20:
        parser.error("repeats must be in 1..20")
    return args


def main():
    args = parse_args()
    require(platform.system() == "Linux", "benchmark requires Linux /proc")
    require(shutil.which("taskset") is not None, "taskset is required")
    allowed, cpu, controller = choose_affinity(args)
    scenarios = tuple(name for name in SCENARIOS if
                      args.workloads == "all" or
                      (args.workloads == "fractional") == (name == "glyph_fractional"))
    binaries = {"native": args.native.resolve(strict=True), "sdl": args.sdl.resolve(strict=True)}
    if args.baseline_native:
        binaries["baseline"] = args.baseline_native.resolve(strict=True)
    for binary in binaries.values():
        require(binary.is_file() and os.access(binary, os.X_OK), f"not executable: {binary}")

    if args.out is None:
        parent = Path("zig-out/bench")
        parent.mkdir(parents=True, exist_ok=True)
        output = Path(tempfile.mkdtemp(prefix="run-", dir=parent)).resolve()
    else:
        output = args.out.resolve()
        output.mkdir(mode=0o700, parents=True, exist_ok=False)
    print(f"Evidence: {output}", flush=True)
    os.sched_setaffinity(0, {controller})

    # Freeze the exact bytes before measurement, so subsequent builds cannot
    # silently change an A/B input. The original artifacts are never edited.
    (output / "bin").mkdir()
    identities = {}
    for name, original in binaries.items():
        frozen = output / "bin" / f"{name}-bench"
        expected = digest(original)
        shutil.copy2(original, frozen)
        require(digest(frozen) == expected, "benchmark binary changed while copying")
        binaries[name] = frozen
        identities[name] = {"sha256": expected, "bytes": frozen.stat().st_size, "source": str(original)}
    identity = {
        "schema": "wattle.bench/v1", "complete": False, "platform": platform.platform(),
        "zig_version": subprocess.check_output([str(args.zig), "version"], text=True, timeout=10).strip(),
        "zig_sha256": digest(args.zig.resolve(strict=True)),
        "codegen": "llvm", "linker": "zig", "optimization": args.optimize,
        "target_query": args.target, "cpu_query": args.cpu_query, "cpu_model": args.cpu_model,
        "sdl_archive_sha256": digest(args.sdl_archive),
        "binaries": identities, "affinity_allowed": allowed, "benchmark_cpu": cpu,
        "controller_cpu": controller, "cpu_core": cpu_core(cpu),
        "controller_core": cpu_core(controller), "clock_ticks_per_second": os.sysconf("SC_CLK_TCK"),
        "page_size_bytes": os.sysconf("SC_PAGE_SIZE"), "repeats": args.repeats,
        "workloads": {name: SCENARIOS[name][1] for name in scenarios},
        "target_extent": [720, 520], "idle_seconds": 1, "active_sample_interval_seconds": 0.05,
    }
    try:
        identity["host_cpu_pressure_before"] = Path("/proc/pressure/cpu").read_text()
    except OSError:
        identity["host_cpu_pressure_before"] = None
    write_json(output / "identity.json", identity)
    runs = []
    names = list(binaries)
    for rep in range(args.repeats):
        # Rotate order across three-way A/B; reverse for the original pair.
        order = names[rep % len(names):] + names[:rep % len(names)]
        for scenario in scenarios:
            for backend in order:
                result = run(binaries[backend], backend, scenario, cpu, False, output)
                result["rep"] = rep
                runs.append(result)
                write_json(output / "raw.json", runs)
                print(f"{rep} {scenario:5s} {backend:8s} CPU {result['cpu_ns_per_frame']/1e6:.6f} ms/frame", flush=True)
    for scenario in scenarios:
        for backend in reversed(names):
            result = run(binaries[backend], backend, scenario, cpu, True, output)
            runs.append(result)
            write_json(output / "raw.json", runs)
    summary = summarize(output, runs, names, args.repeats, scenarios)
    write_json(output / "summary.json", summary)
    if "baseline" in names:
        for scenario in scenarios:
            require(summary[scenario]["pixels_vs_baseline"]["identical"],
                    f"native pixel regression in {scenario}; evidence retained at {output}")
    identity["complete"] = True
    identity["completed_runs"] = len(runs)
    write_json(output / "identity.json", identity)
    print(f"COMPLETE {len(runs)} runs: {output}", flush=True)


def terminate(_signal, _frame):
    raise KeyboardInterrupt


if __name__ == "__main__":
    # Unwind the owned child if the build runner terminates us.
    signal.signal(signal.SIGTERM, terminate)
    main()
