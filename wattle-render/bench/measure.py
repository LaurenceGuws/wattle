#!/usr/bin/env python3
"""Opt-in Linux renderer benchmark controller. Rendering remains in Zig."""

import argparse
import os
from pathlib import Path
import platform
import shutil
import signal
import subprocess
import sys
import tempfile
import time

# A standalone source archive includes the exact utility directory.
package_root = Path(__file__).resolve().parents[1]
utils_root = package_root / "utils"
if not utils_root.is_dir():
    utils_root = package_root.parent / "utils"
sys.path.insert(0, str(utils_root))
from controller import choose_affinity, cpu_core, digest, dump, freeze_binaries, require, run as measure_run
from summarize import summarize

SCENARIOS = {
    "solid": (b"s", 800), "glyph": (b"g", 400),
    "image": (b"i", 80), "glyph_fractional": (b"f", 400),
    "wallpaper_down": (b"d", 40), "wallpaper_up": (b"u", 20),
    "ui_1x": (b"t", 200), "ui_1_25x": (b"v", 200),
    "opaque_720": (b"n", 100), "upload_720": (b"u", 100),
    "opaque_4k": (b"N", 30), "upload_4k": (b"U", 30),
    "linear_720": (b"l", 100), "linear_upload_720": (b"b", 100),
    "linear_4k": (b"L", 30), "linear_upload_4k": (b"B", 30),
    "rgba_720": (b"a", 100), "rgba_upload_720": (b"v", 100),
    "rgba_4k": (b"A", 30), "rgba_upload_4k": (b"V", 30),
    "mask_720": (b"m", 100), "mask_4k": (b"M", 30),
    "mixed_720": (b"t", 100), "mixed_4k": (b"T", 30),
    "mapped_720": (b"q", 100), "mapped_4k": (b"Q", 30),
    "ordered_720": (b"o", 100), "ordered_4k": (b"O", 30),
}
WALLPAPERS = {
    "wallpaper_down": {
        "fixture": "lake-mountain.jpg",
        "sha256": "851d845b2be14f006dae46799dd28be86c923f885292a5feb950c3f66b8bb1d8",
        "source_extent": [3840, 2560], "target_extent": [1920, 1080],
        "crop": [0, 200, 3840, 2160],
    },
    "wallpaper_up": {
        "fixture": "suttle-sunset.png",
        "sha256": "2f84f63c2ae04ec723d9b41943fe2f15aa93eab3d70bb080b3c2fc7fc9d61540",
        "source_extent": [1920, 1280], "target_extent": [3840, 2160],
        "crop": [0, 100, 1920, 1080],
    },
}


OPAQUE_EXTENTS = {
    "opaque_720": [720, 520], "upload_720": [720, 520],
    "opaque_4k": [3840, 2160], "upload_4k": [3840, 2160],
}

LINEAR_EXTENTS = {
    "linear_720": [720, 520], "linear_upload_720": [720, 520],
    "linear_4k": [3840, 2160], "linear_upload_4k": [3840, 2160],
}

COMPOSITE_EXTENTS = {
    "rgba_720": [720, 520], "rgba_upload_720": [720, 520],
    "rgba_4k": [3840, 2160], "rgba_upload_4k": [3840, 2160],
    "mask_720": [720, 520], "mask_4k": [3840, 2160],
    "mixed_720": [720, 520], "mixed_4k": [3840, 2160],
    "mapped_720": [720, 520], "mapped_4k": [3840, 2160],
    "ordered_720": [720, 520], "ordered_4k": [3840, 2160],
}

UI_EXTENTS = {"ui_1x": [720, 520], "ui_1_25x": [900, 650]}


def target_extent(scenario):
    return WALLPAPERS.get(scenario, {}).get("target_extent", UI_EXTENTS.get(scenario, OPAQUE_EXTENTS.get(scenario, LINEAR_EXTENTS.get(scenario, COMPOSITE_EXTENTS.get(scenario, [720, 520])))))


def prepare_wallpapers(output, scenarios):
    # Preparation is outside both benchmark processes and timed intervals.
    # Both receive the same native-endian opaque words, not separate decodes.
    selected = [name for name in scenarios if name in WALLPAPERS]
    if not selected:
        return {}
    require(shutil.which("magick") is not None, "wallpaper preparation requires ImageMagick")
    version = subprocess.check_output(["magick", "-version"], text=True, timeout=10).splitlines()[0]
    folder = output / "inputs"
    folder.mkdir()
    fixtures = Path(__file__).resolve().parent / "fixtures"
    result = {}
    for name in selected:
        entry = WALLPAPERS[name].copy()
        fixture = fixtures / entry["fixture"]
        require(digest(fixture) == entry["sha256"], f"fixture hash changed: {fixture}")
        width, height = entry["source_extent"]
        command = ["magick", str(fixture), "-alpha", "off", "-colorspace", "sRGB", "-depth", "8", "RGB:-"]
        start = time.monotonic_ns()
        rgb = subprocess.check_output(command, timeout=60)
        require(len(rgb) == width * height * 3, f"unexpected decoded extent: {name}")
        words = bytearray(width * height * 4)
        if sys.byteorder == "little":
            words[0::4], words[1::4], words[2::4] = rgb[2::3], rgb[1::3], rgb[0::3]
        else:
            words[1::4], words[2::4], words[3::4] = rgb[0::3], rgb[1::3], rgb[2::3]
        path = folder / f"{name}.xrgb"
        path.write_bytes(words)
        entry.update({"decoded_sha256": digest(path), "decoded_bytes": len(words),
                      "byteorder": sys.byteorder, "decoder": version,
                      "preparation_wall_ns": time.monotonic_ns() - start,
                      "command": command, "input": str(path.relative_to(output))})
        result[name] = entry
    return result


def run(binary, backend, scenario, cpu, memory, output):
    command, rounds = SCENARIOS[scenario]
    source = output / "inputs" / f"{scenario}.xrgb" if scenario in WALLPAPERS else None
    return measure_run(binary, backend, scenario, cpu, memory, output,
                       rounds=rounds, extent=target_extent(scenario),
                       command=command, source=source)


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("native", type=Path)
    parser.add_argument("--reference", type=Path, help="Frozen executable using the same workload protocol; report pixel differences")
    parser.add_argument("--require-reference-match", action="store_true", help="Require exact native/reference capture equality")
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
    parser.add_argument("--workloads", choices=("all", "synthetic", "core", "fractional", "wallpaper", "ui", "opaque", "linear", "composite", "rgba", "mask", "mixed", "mapped", "ordered", "sampled"), default="synthetic")
    args = parser.parse_args()
    if not 1 <= args.repeats <= 20:
        parser.error("repeats must be in 1..20")
    if args.require_reference_match and args.reference is None:
        parser.error("--require-reference-match requires --reference")
    return args


def main():
    args = parse_args()
    require(platform.system() == "Linux", "benchmark requires Linux /proc")
    require(shutil.which("taskset") is not None, "taskset is required")
    allowed, cpu, controller = choose_affinity(args)
    scenarios = {
        "all": tuple(name for name in SCENARIOS if name not in UI_EXTENTS and name not in OPAQUE_EXTENTS and name not in LINEAR_EXTENTS and name not in COMPOSITE_EXTENTS),
        "synthetic": tuple(name for name in SCENARIOS if name not in WALLPAPERS and name not in UI_EXTENTS and name not in OPAQUE_EXTENTS and name not in LINEAR_EXTENTS and name not in COMPOSITE_EXTENTS),
        "core": ("solid", "glyph", "image"),
        "fractional": ("glyph_fractional",),
        "wallpaper": tuple(WALLPAPERS),
        "ui": tuple(UI_EXTENTS),
        "opaque": tuple(OPAQUE_EXTENTS),
        "linear": tuple(LINEAR_EXTENTS),
        "composite": tuple(COMPOSITE_EXTENTS),
        "rgba": tuple(name for name in COMPOSITE_EXTENTS if name.startswith("rgba_")),
        "mask": tuple(name for name in COMPOSITE_EXTENTS if name.startswith("mask_")),
        "mixed": tuple(name for name in COMPOSITE_EXTENTS if name.startswith("mixed_")),
        "mapped": tuple(name for name in COMPOSITE_EXTENTS if name.startswith("mapped_")),
        "ordered": tuple(name for name in COMPOSITE_EXTENTS if name.startswith("ordered_")),
        "sampled": tuple(OPAQUE_EXTENTS) + tuple(LINEAR_EXTENTS) + tuple(COMPOSITE_EXTENTS),
    }[args.workloads]
    binaries = {"native": args.native.resolve(strict=True)}
    if args.reference:
        binaries["reference"] = args.reference.resolve(strict=True)
    if args.baseline_native:
        binaries["baseline"] = args.baseline_native.resolve(strict=True)
    if args.out is None:
        parent = Path("zig-out/bench/render")
        parent.mkdir(parents=True, exist_ok=True)
        output = Path(tempfile.mkdtemp(prefix="run-", dir=parent)).resolve()
    else:
        output = args.out.resolve()
        output.mkdir(mode=0o700, parents=True, exist_ok=False)
    print(f"Evidence: {output}", flush=True)
    os.sched_setaffinity(0, {controller})

    binaries, identities = freeze_binaries(output, binaries)
    identity = {
        "schema": "wattle.bench/v4", "complete": False, "platform": platform.platform(),
        "zig_version": subprocess.check_output([str(args.zig), "version"], text=True, timeout=10).strip(),
        "zig_sha256": digest(args.zig.resolve(strict=True)),
        "codegen": "llvm", "linker": "zig", "optimization": args.optimize,
        "target_query": args.target, "cpu_query": args.cpu_query, "cpu_model": args.cpu_model,
        "binaries": identities, "affinity_allowed": allowed, "benchmark_cpu": cpu,
        "controller_cpu": controller, "cpu_core": cpu_core(cpu),
        "controller_core": cpu_core(controller), "clock_ticks_per_second": os.sysconf("SC_CLK_TCK"),
        "page_size_bytes": os.sysconf("SC_PAGE_SIZE"), "repeats": args.repeats,
        "require_reference_match": args.require_reference_match,
        "workloads": {name: SCENARIOS[name][1] for name in scenarios},
        "target_extents": {name: target_extent(name) for name in scenarios},
        "wallpaper_inputs": prepare_wallpapers(output, scenarios),
        "idle_seconds": 1, "active_sample_interval_seconds": 0.05,
    }
    try:
        identity["host_cpu_pressure_before"] = Path("/proc/pressure/cpu").read_text()
    except OSError:
        identity["host_cpu_pressure_before"] = None
    dump(output / "identity.json", identity)
    runs = []
    names = list(binaries)
    for rep in range(args.repeats):
        # Rotate the explicitly supplied executable order.
        order = names[rep % len(names):] + names[:rep % len(names)]
        for scenario in scenarios:
            for backend in order:
                result = run(binaries[backend], backend, scenario, cpu, False, output)
                result["rep"] = rep
                runs.append(result)
                dump(output / "raw.json", runs)
                print(f"{rep} {scenario:5s} {backend:8s} CPU {result['cpu_ns_per_frame']/1e6:.6f} ms/frame", flush=True)
    for scenario in scenarios:
        for backend in reversed(names):
            result = run(binaries[backend], backend, scenario, cpu, True, output)
            runs.append(result)
            dump(output / "raw.json", runs)
    summary = summarize(output, runs, names, args.repeats, identity["target_extents"])
    dump(output / "summary.json", summary)
    if "baseline" in names:
        for scenario in scenarios:
            require(summary[scenario]["pixels_vs_baseline"]["identical"],
                    f"native pixel regression in {scenario}; evidence retained at {output}")
    if args.require_reference_match:
        for scenario in scenarios:
            require(summary[scenario]["pixels"]["identical"],
                    f"reference pixel mismatch in {scenario}; evidence retained at {output}")
    identity["complete"] = True
    identity["completed_runs"] = len(runs)
    dump(output / "identity.json", identity)
    print(f"COMPLETE {len(runs)} runs: {output}", flush=True)


def terminate(_signal, _frame):
    raise KeyboardInterrupt


if __name__ == "__main__":
    # Unwind the owned child if the build runner terminates us.
    signal.signal(signal.SIGTERM, terminate)
    main()
