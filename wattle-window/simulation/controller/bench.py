"""Finite paired transport measurements on exact private compositor artifacts."""
import argparse
import json
import os
from pathlib import Path
import random
import statistics
import subprocess
import time

from fixture import Fixture
from run import Pipe, digest, dump, require, sample, stop

WORK = {
    "single": (2000, 1, 2000, 0, 0, 0),
    "batch": (400, 64, 25600, 0, 0, 0),
    "region": (400, 64, 400, 25600, 0, 0),
    "fd_duplicate": (300, 24, 300, 0, 7200, 0),
    "fd_move": (300, 24, 300, 0, 7200, 7200),
}


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--binary-dir", required=True, type=Path)
    p.add_argument("--fixture-root", required=True, type=Path)
    p.add_argument("--fixture-manifest", required=True, type=Path)
    p.add_argument("--scratch", required=True, type=Path)
    p.add_argument("--out", required=True, type=Path)
    p.add_argument("--repeats", type=int, default=7)
    p.add_argument("--scenarios", nargs="+", choices=tuple(WORK), default=list(WORK))
    p.add_argument("--instrument", choices=("perf", "strace"))
    p.add_argument("--idle", action="store_true", help="sample 1s post-work idle separately per run")
    a = p.parse_args()
    require(1 <= a.repeats <= 20 and len(set(a.scenarios)) == len(a.scenarios), "workload selection")
    require(not a.instrument or not a.idle, "instrumentation and idle sampling are separate")
    out = a.out.resolve()
    out.mkdir(mode=0o700)
    os.environ.update(WATTLE_SIM_FIXTURE_ROOT=str(a.fixture_root.resolve(strict=True)),
                      WATTLE_SIM_FIXTURE_MANIFEST=str(a.fixture_manifest.resolve(strict=True)),
                      WATTLE_SIM_SCRATCH=str(a.scratch.resolve(strict=True)))
    os.sched_setaffinity(0, {4})
    binaries = {lane: (a.binary_dir / ("wattle-window-bench-" + lane)).resolve(strict=True)
                for lane in ("native", "libwayland")}
    identity = {"schema": "wattle.window-transport-bench/v1", "result": "started", "repeats": a.repeats,
                "instrument": a.instrument, "idle_sample": a.idle, "workloads": {k: WORK[k] for k in a.scenarios},
                "fixture_manifest_sha256": digest(a.fixture_manifest), "affinity": {"controller": 4, "client": 5, "compositor": 3},
                "binaries": {lane: {"path": str(path), "sha256": digest(path), "bytes": path.stat().st_size} for lane, path in binaries.items()}}
    dump(out / "identity.json", identity)
    f = None
    rows = []
    discovery = None
    rng = random.Random(20261129)

    def execute(lane, work, rep):
        nonlocal discovery
        label = f"{rep}-{work}-{lane}"
        binary = binaries[lane]
        cmd = ["taskset", "-c", "5", str(binary), work]
        if a.instrument == "perf":
            cmd = ["perf", "stat", "--no-big-num", "-x,", "-e", "instructions:u,cycles:u,task-clock,context-switches,page-faults", "-o", str(out / (label + ".perf")), "--"] + cmd
        elif a.instrument == "strace":
            cmd = ["strace", "-c", "-f", "-e", "trace=sendmsg,recvmsg,poll,ppoll,read,write,fcntl,close,mmap,munmap,brk,mremap,dup,dup2,dup3,futex", "-o", str(out / (label + ".strace")), "--"] + cmd
        row = {"lane": lane, "work": work, "rep": rep, "artifact": digest(binary), "instrument": a.instrument}
        with (out / (label + ".stderr")).open("wb") as err:
            child = subprocess.Popen(cmd, env=f.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=err, bufsize=0, start_new_session=True)
            try:
                pipe = Pipe(child)
                # Instrumented wrapper pid is not the client. Do not sample it.
                pid = None if a.instrument else child.pid
                def descriptors():
                    return {n.name: os.readlink(n) for n in (Path("/proc") / str(pid) / "fd").iterdir()}
                row["cold"] = pipe.stage("cold", pid)
                if pid: row["cold"]["descriptors"] = descriptors()
                pipe.send(b"s")
                line = pipe.line()
                require(line[0] == "discovery" and len(line) == 5, str(line))
                globals_, formats, cpu, wall = map(int, line[1:])
                require(globals_ > 0 and formats > 0, "actual discovery")
                if discovery is None: discovery = (globals_, formats)
                require(discovery == (globals_, formats), "discovery mismatch")
                row["discovery"] = dict(globals=globals_, formats=formats, cpu_ns=cpu, wall_ns=wall)
                row["ready"] = pipe.stage("ready", pid)
                if pid: row["ready"]["descriptors"] = descriptors()
                pipe.send(b"w")
                row["warm"] = pipe.stage("warm", pid)
                pipe.send(b"r")
                line = pipe.line()
                require(line[0] == "timing" and len(line) == 9, str(line))
                rounds, units, cpu, wall, callbacks, regions, pools, moves = map(int, line[1:])
                require((rounds, units, callbacks, regions, pools, moves) == WORK[work], "actual completed workload")
                require(cpu > 0 and wall > 0, "clock")
                row["timing"] = dict(rounds=rounds, units=units, cpu_ns=cpu, wall_ns=wall,
                                     callbacks=callbacks, regions=regions, pools=pools, moves=moves,
                                     cpu_ns_per_unit=cpu / (rounds * units), wall_ns_per_unit=wall / (rounds * units))
                line = pipe.line()
                require(line[0] == "leases" and len(line) == 5, str(line))
                prepared, completed, cancelled, blocked = map(int, line[1:])
                require(prepared == completed + cancelled and (prepared > 0) == (lane == "libwayland"), "lease accounting")
                row["leases"] = dict(prepared=prepared, completed=completed, cancelled=cancelled, blocked=blocked)
                row["post"] = pipe.stage("post", pid)
                if pid:
                    row["post"]["descriptors"] = descriptors()
                    require(row["post"]["descriptors"] == row["ready"]["descriptors"], "no retained queued FD copies")
                    require(row["post"]["proc"]["threads"] == 1, "single caller thread")
                if a.idle:
                    before = sample(pid)
                    time.sleep(1)
                    after = sample(pid)
                    row["idle"] = {k: after[k] - before[k] for k in ("cpu_ticks", "user_ticks", "system_ticks")}
                    require(row["idle"]["cpu_ticks"] == 0, "idle CPU")
                pipe.send(b"d")
                row["released"] = pipe.stage("released", pid)
                require(row["released"]["alloc"]["live_bytes"] == 0 and row["released"]["alloc"]["allocations"] == row["released"]["alloc"]["frees"], "tracked retirement")
                if pid:
                    row["released"]["descriptors"] = descriptors()
                    require(row["cold"]["descriptors"] == row["released"]["descriptors"], "exact FD retirement")
                pipe.send(b"q")
                require(child.wait(timeout=6) == 0, "client exit")
                require(f.server.poll() is None, "private compositor survival")
                require("error in client communication" not in (out / "compositor.log").read_text(), "server protocol error")
            finally:
                stop(child)
                child.stdin.close()
                child.stdout.close()
        rows.append(row)
        dump(out / "raw.json", rows)
        print(label, f"{row['timing']['cpu_ns_per_unit']:.3f} ns/unit", flush=True)

    try:
        f = Fixture(out)
        identity["fixture"] = f.config
        # Randomized scenario order with alternating lane order per paired
        # repetition. Same fixture, no extra renderer or input work.
        for rep in range(a.repeats):
            order = list(a.scenarios)
            rng.shuffle(order)
            for i, work in enumerate(order):
                lanes = ("native", "libwayland") if (rep + i) % 2 == 0 else ("libwayland", "native")
                for lane in lanes: execute(lane, work, rep)
        summary = {}
        def stats(values): return dict(median=statistics.median(values), min=min(values), max=max(values))
        for work in a.scenarios:
            summary[work] = {}
            for lane in binaries:
                selected = [r for r in rows if r["work"] == work and r["lane"] == lane]
                require(len(selected) == a.repeats, "sample count")
                summary[work][lane] = {key: stats([r["timing"][key] for r in selected]) for key in ("cpu_ns_per_unit", "wall_ns_per_unit")}
                summary[work][lane]["discovery_cpu_ns"] = stats([r["discovery"]["cpu_ns"] for r in selected])
                if not a.instrument:
                    summary[work][lane]["memory"] = {phase: {k: stats([r[phase]["proc"]["smaps"][k] for r in selected]) for k in selected[0][phase]["proc"]["smaps"]} for phase in ("cold", "ready", "warm", "post", "released")}
            ratios = [next(r["timing"]["cpu_ns_per_unit"] for r in rows if r["work"] == work and r["rep"] == i and r["lane"] == "libwayland") /
                      next(r["timing"]["cpu_ns_per_unit"] for r in rows if r["work"] == work and r["rep"] == i and r["lane"] == "native") for i in range(a.repeats)]
            summary[work]["paired_c_over_native_cpu"] = stats(ratios)
        dump(out / "summary.json", summary)
        identity["result"] = "pass"
    except BaseException as e:
        identity["result"] = "failed"
        identity["error"] = str(e)
        raise
    finally:
        if f: f.close(); identity["runtime_cleaned"] = not f.root.exists()
        identity["runs"] = len(rows)
        dump(out / "identity.json", identity)


if __name__ == "__main__":
    main()
