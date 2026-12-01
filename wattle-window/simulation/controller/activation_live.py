"""Actual private serial-free attention and authorized activation witness."""
import argparse
from pathlib import Path
import os
import subprocess
import time
from fixture import Fixture
from support import Pipe, digest, dump, require, sample, stop, wait


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--backend", required=True, choices=("native", "libwayland"))
    a = parser.parse_args()
    binary = a.binary.resolve(strict=True)
    out = a.out.resolve()
    out.mkdir(mode=0o700)
    result = {"result": "started", "artifact": digest(binary), "backend": a.backend}
    f = child = None
    try:
        f = Fixture(out, output_specs=[{"name": "HEADLESS-1", "mode": {"width": 1280, "height": 720, "refresh_mhz": 60000},
                                       "scale": {"numerator": 1, "denominator": 1}, "at": {"x": 0, "y": 0}}])
        result.update(config=f.config, compositor=digest(f.snow), actor=digest(f.actor))
        f.start_input()
        f.select_output(1)
        with (out / "canary.stderr").open("wb") as log:
            child = subprocess.Popen(["taskset", "-c", "5", str(binary), a.backend, "activation"],
                                     env=f.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log,
                                     start_new_session=True, bufsize=0)
        pipe = Pipe(child, timeout=12)

        def line():
            fields = pipe.line()
            with (out / "canary.stdout").open("a") as log:
                log.write(" ".join(fields) + "\n")
            return fields

        ready = line()
        require(ready[0] == "ready" and len(ready) == 3 and ready[1] != ready[2], "two exact toplevels")
        def window(app):
            return next((w for w in f.call("window", "list") if w["app_id"] == app and w["mapped"]), None)
        origin = wait(lambda: window("wattle-activation-origin"), "mapped origin")
        target = wait(lambda: window("wattle-activation-target"), "mapped target")
        result["windows"] = {"origin": origin, "target": target}
        def actor(command, event):
            f.input.stdin.write(command.encode() + b"\n")
            f.input.stdin.flush()
            return f.wait_event(event)
        g = origin["geometry"]
        x, y = g["x"] + g["width"] // 2, g["y"] + g["height"] // 2
        result["pointer"] = actor(f"point {x} {y} 1280 720", "motion_processed")
        result["press"] = actor("hold", "button_processed")
        result["release"] = actor("release", "button_processed")
        wait(lambda: window("wattle-activation-origin")["focused_by_seats"], "actual origin focus")
        pipe.send(b"a")
        attention = line()
        require(attention == ["attention", "submitted", "1", "0"], str(attention))
        require(line() == ["focused-attention", "suppressed"], "focused attention suppressed")
        require(window("wattle-activation-origin")["focused_by_seats"] and
                not window("wattle-activation-target")["focused_by_seats"], "external focus unchanged")
        result["attention"] = {"local": attention, "focus_unchanged": True}
        pipe.send(b"g")
        require(line() == ["armed"], "caller armed")
        result["activation_press"] = actor("hold", "button_processed")
        require(line() == ["activation", "submitted"], "local activation submission")
        require(line() == ["focus", "0", "1"], "actual keyboard focus received")
        wait(lambda: window("wattle-activation-target")["focused_by_seats"], "external target focus")
        actor("release", "button_processed")
        result["activation"] = {"target_focused": True}
        log = (out / "compositor.log").read_text()
        result["compositor_decisions"] = [l for l in log.splitlines() if "SNOWMAN_ACTIVATION_" in l]
        require("SNOWMAN_ACTIVATION_DENIED reason=NoNativeGrant" in log, "actual serial-free policy denial")
        require("SNOWMAN_ACTIVATION_GRANTED " in log, "actual authorized grant")
        before = sample(child.pid)
        time.sleep(1)
        after = sample(child.pid)
        result["idle"] = {"ticks": after["cpu_ticks"] - before["cpu_ticks"], "fds": after["fd_count"], "pss_kib": after["smaps"]["Pss_kib"]}
        require(result["idle"]["ticks"] == 0, "idle CPU")
        pipe.send(b"q")
        result["released"] = pipe.stage("released", child.pid)
        alloc = result["released"]["alloc"]
        require(alloc["live_bytes"] == 0 and alloc["allocations"] == alloc["frees"], "exact allocation retirement")
        pipe.send(b"x")
        require(child.wait(timeout=6) == 0, "canary exit")
        require(not f.call("window", "list"), "both windows retired")
        require(f.server.poll() is None and "error in client communication" not in log, "compositor healthy")
        result["result"] = "pass"
        print("PASS actual attention/activation", a.backend, result["attention"], result["activation"], flush=True)
    except BaseException as err:
        result.update(result="failed", error=str(err))
        raise
    finally:
        if child:
            stop(child)
        if f:
            f.close()
            result["runtime_cleaned"] = not f.root.exists()
        dump(out / "receipt.json", result)


if __name__ == "__main__":
    main()
