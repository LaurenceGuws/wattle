#!/usr/bin/env python3
"""Matched finite libwayland CPU and GPU Zoo presentation, isolated Snowman."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import time

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "wattle-window/simulation/controller"))
from fixture import Fixture
from support import Pipe, digest, dump, require, sample, stop, wait
from controller import freeze_binaries

LANES = ("cpu", "raster", "compute")
DOSES = (128, 1024, 4096)
WARM, MEASURED, TOTAL = 12, 120, 133
EXTENT = (1280, 720)


def capture(fixture, out, expected):
    raw = subprocess.check_output(
        ["grim", "-o", "HEADLESS-1", "-s", "1", "-t", "ppm", "-"],
        env=fixture.env, stderr=subprocess.PIPE, timeout=5,
    )
    magic, dims, maximum, data = raw.split(b"\n", 3)
    w, h = map(int, dims.split())
    require(magic == b"P6" and maximum == b"255" and (w, h) == EXTENT
            and len(data) == w*h*3, "capture format")
    rgb = np.frombuffer(data, dtype=np.uint8).reshape(h, w, 3)
    xrgb = rgb[:, :, 0].astype("<u4") << 16 | rgb[:, :, 1].astype("<u4") << 8 | rgb[:, :, 2].astype("<u4")
    (out / "last.ppm").write_bytes(raw)
    actual = hashlib.sha256(xrgb.tobytes()).hexdigest()
    return actual if actual == expected else None


def run(args, binaries, lane, dose, out):
    out.mkdir(mode=0o700)
    result = {"result": "started", "lane": lane, "dose": dose,
              "binary": digest(binaries[lane])}
    fixture = client = None
    try:
        fixture = Fixture(out, single_output=True, gpu_render_node=args.render_node,
                          server_cpu=args.server_cpu)
        result["config"] = fixture.config
        result["before"] = fixture.call("session", "status")
        options = ["--profile", str(dose)]
        if lane == "cpu":
            options = ["--live", "--hold", "--profile", "--frames", str(TOTAL),
                       "--dose", str(dose), "--seed", "7", "--width", "640", "--height", "480"]
        with (out / "client.stderr").open("wb") as err, (out / "client.stdout").open("w") as log:
            client = subprocess.Popen(["taskset", "-c", str(args.client_cpu),
                                       str(binaries[lane]), *options],
                                      env=fixture.env, stdin=subprocess.PIPE,
                                      stdout=subprocess.PIPE, stderr=err,
                                      start_new_session=True, bufsize=0)
            pipe = Pipe(client, timeout=25, line_limit=1024)

            def record(name):
                fields = pipe.line()
                log.write(" ".join(fields) + "\n")
                log.flush()
                require(fields[0] == name, f"expected {name}: {fields}")
                return json.loads(" ".join(fields[1:]))

            result["warm"] = warm = record("WARM")
            require((warm["width"], warm["height"], warm["frames"]) == (*EXTENT, WARM),
                    "warm geometry/frames")
            result["warm_client"] = sample(client.pid)
            result["warm_compositor"] = sample(fixture.server.pid)
            pipe.send(b"n")
            result["samples"] = samples = [record("SAMPLE") for _ in range(MEASURED)]
            result["measured"] = measured = record("MEASURED")
            require([s["index"] for s in samples] == list(range(MEASURED)), "sample identity")
            require((measured["width"], measured["height"], measured["frames"]) == (*EXTENT, MEASURED), "fixed extent")
            require(sum(s["draw_ns"]+s["publish_ns"]+s["callback_ns"] for s in samples) <= measured["wall_ns"],
                    "timing accounting")
            result["post_client"] = sample(client.pid)
            result["post_compositor"] = sample(fixture.server.pid)
            time.sleep(1)
            result["idle_ticks"] = sample(client.pid)["cpu_ticks"] - result["post_client"]["cpu_ticks"]
            pipe.send(b"n")
            r = record("CAPTURE" if lane == "cpu" else "WSI")
            require((r["frame"], r["callbacks"], r["width"], r["height"]) == (TOTAL, TOTAL, *EXTENT), "sentinel frame")
            oracle = subprocess.run(
                [str(binaries["cpu"]), "--frames", str(TOTAL), "--seed", "7",
                 "--dose", str(dose), "--width", str(EXTENT[0]), "--height", str(EXTENT[1])],
                env={k:v for k,v in fixture.env.items() if k not in ("WAYLAND_DISPLAY","WATTLE_SIM_RUNTIME")},
                capture_output=True, timeout=20, check=True)
            reference = json.loads(oracle.stderr)
            require(reference["sha256"] == r["sha256"], "CPU reference pixels")
            actual = wait(lambda: capture(fixture, out, r["sha256"]), "actual compositor pixels", 8)
            result["capture"] = {"client":r,"cpu":reference,"compositor_sha256":actual}
            pipe.send(b"n")
            if lane != "cpu":
                result["abandon"] = record("ABANDON")
                result["retire"] = record("PASS")
                require(result["retire"]["frames"] == TOTAL and result["retire"]["presents"] == TOTAL, "WSI retirement")
            require(client.wait(timeout=8) == 0, "client teardown")
            require(not (out/"client.stderr").stat().st_size, "unexpected client stderr")
        wait(lambda: fixture.call("window","list","--mapped") == [], "window retirement")
        require(fixture.server.poll() is None, "compositor lifetime")
        result["after"] = fixture.call("session","status")
        result["result"] = "pass"
        return result
    except BaseException as exc:
        result.update(result="failed", error=str(exc))
        raise
    finally:
        if client:
            stop(client)
            client.stdin.close()
            client.stdout.close()
        if fixture:
            fixture.close()
            result["runtime_cleaned"] = not fixture.root.exists()
        dump(out/"receipt.json",result)


def summarize(rows):
    result = {}
    for dose in sorted({r["dose"] for r in rows}):
        result[str(dose)] = {}
        for lane in LANES:
            records = [r for r in rows if r["dose"] == dose and r["lane"] == lane]
            result[str(dose)][lane] = {
                "cpu_ms_per_frame": statistics.median(r["measured"]["cpu_ns"]/MEASURED/1e6 for r in records),
                "wall_ms_per_frame": statistics.median(r["measured"]["wall_ns"]/MEASURED/1e6 for r in records),
                "post_pss_mib": statistics.median(r["post_client"]["smaps"]["Pss_kib"]/1024 for r in records),
                **{field+"_median_ms":statistics.median(
                    statistics.median(s[field] for s in r["samples"])/1e6 for r in records)
                   for field in ("draw_ns","publish_ns","callback_ns")},
            }
    return result


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for flag in ("binary-dir","fixture-root","fixture-manifest","scratch","render-node","out"):
        p.add_argument("--"+flag,type=Path,required=True)
    p.add_argument("--doses",nargs="+",type=int,default=list(DOSES))
    p.add_argument("--repeats",type=int,default=3)
    p.add_argument("--client-cpu",type=int,default=11)
    p.add_argument("--controller-cpu",type=int,default=0)
    p.add_argument("--server-cpu",type=int,default=3)
    args = p.parse_args()
    allowed = os.sched_getaffinity(0)
    cpus = {args.client_cpu,args.controller_cpu,args.server_cpu}
    require(len(cpus)==3 and cpus<=allowed,"three distinct admitted CPUs")
    require(1<=args.repeats<=20 and len(set(args.doses))==len(args.doses)
            and all(0<=n<=4096 for n in args.doses),"repeat/dose limits")
    for key,value in (("WATTLE_SIM_FIXTURE_ROOT",args.fixture_root),
                      ("WATTLE_SIM_FIXTURE_MANIFEST",args.fixture_manifest),
                      ("WATTLE_SIM_SCRATCH",args.scratch)):
        os.environ[key]=str(value.resolve(strict=True))
    os.sched_setaffinity(0,{args.controller_cpu})
    out=args.out.resolve()
    out.mkdir(mode=0o700)
    names={"cpu":"wattle-zoo-live-libwayland","raster":"wattle-zoo-wsi-raster","compute":"wattle-zoo-wsi-compute"}
    binaries,identities=freeze_binaries(out,{lane:args.binary_dir/name for lane,name in names.items()})
    identity={"schema":"wattle.zoo-live-bench/v1","complete":False,
              "binaries":identities,"fixture_manifest":args.fixture_manifest.read_text(),
              "render_node":str(args.render_node.resolve(strict=True)),
              "doses":args.doses,"repeats":args.repeats,"extent":EXTENT,"warmup":WARM,"frames":MEASURED,
              "cpus":{"client":args.client_cpu,"server":args.server_cpu,"controller":args.controller_cpu},
              "clock_ticks_per_second":os.sysconf("SC_CLK_TCK")}
    dump(out/"identity.json",identity)
    rows=[]
    for rep in range(args.repeats):
        d=rep%len(args.doses)
        for dose in args.doses[d:]+args.doses[:d]:
            shift=rep%len(LANES)
            for lane in LANES[shift:]+LANES[:shift]:
                row=run(args,binaries,lane,dose,out/f"r{rep+1}-{dose}-{lane}")
                rows.append(row)
                print(rep+1,dose,lane,"PASS",flush=True)
                dump(out/"raw.json",rows)
    for dose in args.doses:
        require(len({r["capture"]["client"]["sha256"] for r in rows if r["dose"]==dose})==1,"cross-lane pixel mismatch")
    dump(out/"summary.json",summarize(rows))
    identity["complete"]=True
    dump(out/"identity.json",identity)


if __name__ == "__main__":
    main()
