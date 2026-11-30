#!/usr/bin/env python3
"""Measure seeded Wattle Zoo dose curves with the shared lifecycle controller."""

import argparse
import os
from pathlib import Path
import platform
import signal
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "utils"))
from controller import choose_affinity, digest, dump, freeze_binaries, require, run
from summarize import summarize


def sdl_library(binary):
    """Freeze the identity of the actual dynamically linked SDL reference."""
    result = subprocess.run(["ldd", str(binary)], check=True, capture_output=True, text=True, timeout=10)
    matches = []
    for line in result.stdout.splitlines():
        fields = line.strip().split()
        if len(fields) >= 3 and fields[0].startswith("libSDL3.so") and fields[1] == "=>":
            matches.append(Path(fields[2]).resolve(strict=True))
    require(len(matches) == 1, "SDL reference must resolve exactly one SDL3 shared library")
    path = matches[0]
    return {"path": str(path), "sha256": digest(path)}



def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--baseline", type=Path, help="Frozen Wattle executable; require exact final pixels")
    parser.add_argument("--sdl-vulkan", type=Path, help="SDL3 native Vulkan GPU reference; report pixel differences")
    parser.add_argument("--sdl-software", type=Path, help="SDL3 native software reference; report pixel differences")
    parser.add_argument("--reference", type=Path, help="Matched second renderer; require exact final capture equality")
    resize = parser.add_mutually_exclusive_group()
    resize.add_argument("--resize", action="store_true", help="Alternate half/full target extent each frame")
    resize.add_argument("--resize-letterbox", action="store_true", help="Alternate reduced/full letterbox at constant density")
    parser.add_argument("--native-async", action="store_true", help="Use explicit async submission in the candidate GPU executable")
    parser.add_argument("--baseline-async", action="store_true", help="Use explicit async submission in the frozen baseline GPU executable")
    parser.add_argument("--reference-async", action="store_true", help="Use explicit async submission in the reference GPU executable")
    parser.add_argument("--out", type=Path)
    parser.add_argument("--doses", nargs="+", type=int, default=[0, 16, 64, 256, 1024, 4096])
    parser.add_argument("--frames", type=int, default=60)
    parser.add_argument("--width", type=int, default=720)
    parser.add_argument("--height", type=int, default=520)
    parser.add_argument("--seed", type=int, default=7)
    parser.add_argument("--repeats", type=int, default=3)
    parser.add_argument("--cpu", type=int)
    parser.add_argument("--controller-cpu", type=int)
    args = parser.parse_args()
    require(not args.baseline_async or args.baseline is not None, "--baseline-async requires --baseline")
    require(not args.reference_async or args.reference is not None, "--reference-async requires --reference")
    require(platform.system() == "Linux", "benchmark requires Linux /proc")
    require(1 <= args.frames <= 3600 and 1 <= args.repeats <= 20, "frame/repeat limit")
    require(96 <= args.width <= 4096 and 96 <= args.height <= 4096, "extent limit")
    require(not (args.resize or args.resize_letterbox) or (args.frames % 2 == 0 and args.width >= 192 and args.height >= 192), "resize requires even frames and both sides >=192")
    require(not (args.sdl_vulkan or args.sdl_software) or not (args.resize or args.resize_letterbox), "SDL references currently admit fixed extents only")
    require(0 <= args.seed <= 0xffffffff, "seed limit")
    require(len(args.doses) == len(set(args.doses)) and all(0 <= n <= 4096 for n in args.doses), "dose selection")
    allowed, cpu, controller = choose_affinity(args)
    os.sched_setaffinity(0, {controller})
    if args.out is None:
        parent = Path("zig-out/bench/zoo")
        parent.mkdir(parents=True, exist_ok=True)
        output = Path(tempfile.mkdtemp(prefix="run-", dir=parent)).resolve()
    else:
        output = args.out.resolve()
        output.mkdir(mode=0o700, parents=True, exist_ok=False)
    print(f"Evidence: {output}", flush=True)
    binaries = {"native": args.binary}
    if args.baseline:
        binaries["baseline"] = args.baseline
    if args.reference:
        binaries["reference"] = args.reference
    if args.sdl_vulkan:
        binaries["sdl-vulkan"] = args.sdl_vulkan
    if args.sdl_software:
        binaries["sdl-software"] = args.sdl_software
    binaries, identities = freeze_binaries(output, binaries)
    libraries = {name: sdl_library(binary) for name, binary in binaries.items() if name.startswith("sdl-")}
    # Every competitor is headless. SDL explicitly selects its offscreen
    # driver internally; do not let any lane borrow a desktop connection.
    env = os.environ.copy()
    for key in ("DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET"):
        env.pop(key, None)
    extent = (args.width, args.height)
    workloads = {f"dose-{dose}": extent for dose in args.doses}
    identity = {
        "schema": "wattle.zoo-bench/v1", "complete": False, "binaries": identities,
        "sdl_libraries": libraries,
        "sdl_pixel_policy": "native SDL filter/blend; report RGB differences, do not relax Wattle exact gates",
        "seed": args.seed, "frames": args.frames, "extent": extent, "doses": args.doses,
        "repeats": args.repeats, "affinity_allowed": allowed, "benchmark_cpu": cpu,
        "controller_cpu": controller, "platform": platform.platform(),
        "mode": "headless", "resize": "density" if args.resize else "letterbox" if args.resize_letterbox else "none", "native_async": args.native_async, "baseline_async": args.baseline_async, "reference_async": args.reference_async, "warmup_frames": 10, "idle_seconds": 1,
        "clock_ticks_per_second": os.sysconf("SC_CLK_TCK"), "active_sample_interval_seconds": 0.05,
    }
    rows = []
    dump(output / "identity.json", identity)

    def execute(name, dose, memory, rep):
        workload = f"dose-{dose}"
        cli = ["--measure", "--frames", str(args.frames), "--dose", str(dose),
               "--width", str(args.width), "--height", str(args.height), "--seed", str(args.seed)]
        if args.resize:
            cli.append("--resize")
        if args.resize_letterbox:
            cli.append("--resize-letterbox")
        if (name == "native" and args.native_async) or (name == "baseline" and args.baseline_async) or (name == "reference" and args.reference_async):
            cli.append("--async")
        stderr = output / "stderr.log"
        start = stderr.stat().st_size if stderr.exists() else 0
        row = run(binaries[name], name, workload, cpu, memory, output,
                  rounds=args.frames, extent=extent, args=cli, env=env)
        row["stderr_range"] = [start, stderr.stat().st_size]
        if name.startswith("sdl-"):
            with stderr.open("rb") as log:
                log.seek(start)
                receipt = log.read(row["stderr_range"][1] - start).decode()
            require("SDL reference version=" in receipt, "missing SDL version receipt")
            require("renderer=" + ("gpu" if name == "sdl-vulkan" else "software") in receipt, "SDL renderer identity mismatch")
            if name == "sdl-vulkan":
                require("SDL reference driver=vulkan device=" in receipt, "SDL Vulkan device identity missing")
        row["rep"] = rep
        row["dose"] = dose
        rows.append(row)
        dump(output / "raw.json", rows)

    try:
        names = list(binaries)
        for rep in range(args.repeats):
            if len(names) > 3:
                shift = rep % len(names)
                lanes = names[shift:] + names[:shift]
            else:
                lanes = names if rep % 2 == 0 else list(reversed(names))
            doses = args.doses if rep % 2 == 0 else list(reversed(args.doses))
            for dose in doses:
                for name in lanes:
                    execute(name, dose, False, rep)
        for dose in args.doses:
            for name in reversed(names):
                execute(name, dose, True, None)
        result = summarize(output, rows, names, args.repeats, workloads)
        if "reference" in binaries:
            require(all(result[name]["pixels"]["identical"] for name in workloads), "reference raster changed")
        if "baseline" in binaries:
            require(all(result[name]["pixels_vs_baseline"]["identical"] for name in workloads), "baseline raster changed")
        for name, expected in libraries.items():
            require(sdl_library(binaries[name]) == expected, "SDL library identity changed")
        dump(output / "summary.json", result)
        identity["complete"] = True
    except BaseException as error:
        identity["error"] = str(error)
        raise
    finally:
        identity["completed_runs"] = len(rows)
        dump(output / "identity.json", identity)


def terminate(_signal, _frame):
    raise KeyboardInterrupt


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, terminate)
    main()
