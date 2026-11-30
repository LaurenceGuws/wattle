"""Summarize fresh-process timing and Linux memory samples without hiding variance."""

import statistics as stats


def medians(samples):
    keys = set.intersection(*(set(sample) for sample in samples))
    return {key: stats.median(sample[key] for sample in samples) for key in sorted(keys)}


def pixel_difference(output, scenario, first, second, pixels):
    a = (output / f"{first}-{scenario}.xrgb").read_bytes()
    b = (output / f"{second}-{scenario}.xrgb").read_bytes()
    if len(a) != pixels * 4 or len(a) != len(b):
        raise RuntimeError("unexpected capture extent")
    if a == b:
        return {"identical": True, "rgb_different": 0, "pixels": pixels,
                "max_channel_difference": 0, "mean_channel_difference": 0.0,
                "unused_byte_only_difference": 0}
    count = maximum = total = unused_only = 0
    # XRGB8888 words are native-endian.
    for av, bv in zip(memoryview(a).cast("I"), memoryview(b).cast("I")):
        if av == bv:
            continue
        red = abs(((av >> 16) & 255) - ((bv >> 16) & 255))
        green = abs(((av >> 8) & 255) - ((bv >> 8) & 255))
        blue = abs((av & 255) - (bv & 255))
        delta = red + green + blue
        if delta:
            count += 1
            maximum = max(maximum, red, green, blue)
            total += delta
        else:
            unused_only += 1
    return {
        "identical": a == b, "rgb_different": count, "pixels": pixels,
        "max_channel_difference": maximum, "mean_channel_difference": total / (pixels * 3),
        "unused_byte_only_difference": unused_only,
    }


def distribution(samples):
    return {"median": stats.median(samples), "min": min(samples), "max": max(samples)}


def summarize(output, runs, names, repeats, target_extents):
    if len(runs) != len(target_extents) * len(names) * (repeats + 1):
        raise RuntimeError("incomplete benchmark run")
    result = {}
    for scenario, (width, height) in target_extents.items():
        data = result[scenario] = {}
        for backend in names:
            timing = [r for r in runs if r["backend"] == backend and r["scenario"] == scenario and not r["memory_run"]]
            memory = [r for r in runs if r["backend"] == backend and r["scenario"] == scenario and r["memory_run"]]
            if len(timing) != repeats or len(memory) != 1:
                raise RuntimeError("missing timing or memory trials")
            memory = memory[0]
            if len({r["frame_sha256"] for r in timing + [memory]}) != 1:
                raise RuntimeError(f"unstable pixels: {backend}/{scenario}")
            phases = {}
            for stage in ("cold", "ready", "warm", "post", "released"):
                samples = [r["stages"][stage] for r in timing]
                smaps = [r["memory"]["smaps"] for r in samples]
                phases[stage] = {
                    "smaps_kib_medians": medians(smaps),
                    "status_medians": medians([r["memory"]["status"] for r in samples]),
                    "uss_kib_median": stats.median(r["Private_Clean_kib"] + r["Private_Dirty_kib"] for r in smaps),
                    "shared_kib_median": stats.median(r["Shared_Clean_kib"] + r["Shared_Dirty_kib"] for r in smaps),
                    "allocator_medians": medians([r["allocator"] for r in samples]),
                }
            peak = [max(s["memory"]["status"]["VmHWM_kib"] for s in r["stages"].values()) for r in timing]
            memory_peak = max(
                [s["memory"]["status"]["VmHWM_kib"] for s in memory["stages"].values()]
                + [s["status"]["VmHWM_kib"] for s in memory["active_samples"]]
            )
            data[backend] = {
                "cpu_us": distribution([r["cpu_ns_per_frame"] / 1000 for r in timing]),
                "wall_us": distribution([r["wall_ns_per_frame"] / 1000 for r in timing]),
                "phases": phases,
                "observed_rss_hwm_kib_median": stats.median(peak),
                "memory_run_observed_rss_hwm_kib": memory_peak,
                "active_sample_count": len(memory["active_samples"]),
                "active_pss_kib_max": max((s["smaps"]["Pss_kib"] for s in memory["active_samples"]), default=None),
                "idle_delta": memory["idle_delta"], "frame_sha256": memory["frame_sha256"],
            }
            # Warm/post samples bracket the measured loop plus receipt I/O.
            # Do not equate this main-thread observation with process CPU time.
            scheduler_us = []
            for row in timing:
                before = row["stages"]["warm"]["memory"].get("main_task_runtime_ns")
                after = row["stages"]["post"]["memory"].get("main_task_runtime_ns")
                if before is not None and after is not None and after >= before:
                    scheduler_us.append((after - before) / row["rounds"] / 1000)
            if len(scheduler_us) == len(timing):
                data[backend]["main_task_boundary_us"] = distribution(scheduler_us)
            print(f"{scenario:5s} {backend:8s}: {data[backend]['cpu_us']['median']:.3f} us CPU/frame, "
                  f"{phases['post']['smaps_kib_medians']['Pss_kib']} KiB PSS post, "
                  f"{phases['released']['smaps_kib_medians']['Pss_kib']} KiB PSS released", flush=True)
        if "reference" in names:
            data["pixels"] = pixel_difference(output, scenario, "native", "reference", width * height)
        if "baseline" in names:
            data["pixels_vs_baseline"] = pixel_difference(output, scenario, "native", "baseline", width * height)
        for lane in ("sdl-vulkan", "sdl-software"):
            if lane in names:
                data["pixels_vs_" + lane] = pixel_difference(output, scenario, "native", lane, width * height)
    return result
