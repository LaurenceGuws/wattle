#!/usr/bin/env python3
"""Independent live raster capture using the existing private fixture."""
import argparse
import hashlib
import json
import select
import subprocess
import sys
import time
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "wattle-window/simulation/controller"))
from fixture import Fixture
from support import digest, dump, require, sample, stop, wait


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--output", choices=("HEADLESS-2", "HEADLESS-1"), default="HEADLESS-2")
    args = parser.parse_args()
    binary = args.binary.resolve(strict=True)
    out = args.out.resolve()
    out.mkdir(mode=0o700)
    result = {"result": "started", "binary": digest(binary)}
    fixture = None
    child = None
    try:
        fixture = Fixture(out)
        result.update(compositor=digest(fixture.snow), config=fixture.config)
        monitors = fixture.call("monitor", "list")
        monitor = next(m for m in monitors if m["name"] == args.output)
        fixture.start_input()
        fixture.select_output(monitor["id"])
        options = ["--frames", "12", "--dose", "128", "--seed", "7"]
        child = subprocess.Popen(
            [str(binary), "--live", "--hold", *options],
            env=fixture.env, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE, start_new_session=True,
        )
        require(select.select([child.stderr], [], [], 15)[0], "live receipt timeout")
        line = child.stderr.readline()
        (out / "canary.stderr").write_bytes(line)
        live = result["live"] = json.loads(line)
        require(live["frames"] == live["callbacks"] == 12, "frame completion")
        extent = (live["width"], live["height"])
        process = subprocess.run(
            [str(binary), *options, "--width", str(extent[0]), "--height", str(extent[1])],
            capture_output=True, timeout=15, check=True,
        )
        headless = result["headless"] = json.loads(process.stderr)
        require(headless["sha256"] == live["sha256"], "headless/live raster mismatch")
        windows = result["windows"] = fixture.call("window", "list")
        require(
            len(windows) == 1 and windows[0]["app_id"] == "wattle-zoo"
            and windows[0]["mapped"] and windows[0]["output_id"] == monitor["id"],
            "actual mapped zoo role",
        )

        def capture():
            scale = 1 if args.output == "HEADLESS-2" else 1.5
            raw = subprocess.check_output(
                ["grim", "-o", args.output, "-s", str(scale), "-t", "ppm", "-"],
                env=fixture.env, stderr=subprocess.PIPE, timeout=5,
            )
            magic, dims, maximum, data = raw.split(b"\n", 3)
            width, height = map(int, dims.split())
            require(magic == b"P6" and maximum == b"255" and len(data) == width * height * 3, "capture format")
            if (width, height) != extent:
                return False
            rgb = np.frombuffer(data, dtype=np.uint8).reshape(height, width, 3)
            xrgb = np.zeros((height, width), dtype="=u4")
            xrgb[:] = rgb[:, :, 0].astype(np.uint32) << 16 | rgb[:, :, 1].astype(np.uint32) << 8 | rgb[:, :, 2]
            actual = hashlib.sha256(xrgb.tobytes()).hexdigest()
            if actual != live["sha256"]:
                (out / "last-mismatch.ppm").write_bytes(raw)
                return False
            (out / "actual.ppm").write_bytes(raw)
            result["capture"] = {"output": args.output, "width": width, "height": height, "xrgb_sha256": actual}
            return True

        wait(capture, "exact compositor capture", 5)
        before = sample(child.pid)
        time.sleep(1)
        result["idle_cpu_ticks"] = sample(child.pid)["cpu_ticks"] - before["cpu_ticks"]
        require(result["idle_cpu_ticks"] == 0, "held scene idle CPU")
        child.stdin.write(b"q")
        child.stdin.flush()
        require(child.wait(timeout=5) == 0, "zoo exit")
        with (out / "canary.stderr").open("ab") as log:
            log.write(child.stderr.read())
        wait(lambda: fixture.call("window", "list", "--mapped") == [], "zoo role retirement", 5)
        require(fixture.server.poll() is None, "compositor lifetime")
        result["result"] = "pass"
    except BaseException as error:
        result.update(result="failed", error=str(error))
        raise
    finally:
        if child:
            stop(child)
            child.stdin.close()
            child.stderr.close()
        if fixture:
            fixture.close()
            result["runtime_cleaned"] = not fixture.root.exists()
        dump(out / "receipt.json", result)
    print("PASS", args.output, extent, "12 frames, exact pixels, idle and retirement", flush=True)


if __name__ == "__main__":
    main()
