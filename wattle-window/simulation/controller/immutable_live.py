"""Actual immutable layer caller, independent full-output and lifetime oracle."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import time

from fixture import Fixture
from support import Pipe, digest, dump, require, sample, stop, wait

A, B, C = "HEADLESS-2", "HEADLESS-1", "HEADLESS-3"
COLORS = ((20, 50, 90), (70, 30, 130))
FIELDS = ("output", "role", "buffer", "logical_width", "logical_height", "physical_width", "physical_height", "configures", "publishes", "color")
STEPS = "srrcrrrudoehnq"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--binary", type=Path, required=True)
    ap.add_argument("--backend", choices=("native", "libwayland"))
    a = ap.parse_args()
    out = a.out.resolve()
    out.mkdir(mode=0o700)
    binary = a.binary.resolve(strict=True)
    f = child = cover = None
    receipt = {"result": "started", "artifact": digest(binary), "selection": a.backend, "stages": []}
    os.sched_setaffinity(0, {4})
    try:
        f = Fixture(out)
        receipt["compositor"] = digest(f.snow)
        receipt["config"] = f.config
        require([(m["id"], m["name"]) for m in f.call("monitor", "list")] == [(1, A), (2, B)], "frozen topology")
        f.start_input()
        f.select_output(1)
        command = ["taskset", "-c", "5", str(binary)] + ([a.backend] if a.backend else []) + ["immutable"]
        with (out / "canary.stderr").open("wb") as err:
            child = subprocess.Popen(command, env=f.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=err, bufsize=0, start_new_session=True)
        pipe = Pipe(child)

        def descriptors():
            return {p.name: os.readlink(p) for p in (Path("/proc") / str(child.pid) / "fd").iterdir()}

        def no_backing():
            maps = (Path("/proc") / str(child.pid) / "maps").read_text()
            return "memfd:wattle-immutable-buffer" not in maps and "memfd:wattle-cpu-buffer" not in maps and all("wattle-immutable-buffer" not in v for v in descriptors().values())

        def capture(name, color, changed, occluded=False):
            scale = (1.75 if changed else 1.5) if name == B else 1
            raw = subprocess.check_output(["grim", "-o", name, "-s", str(scale), "-t", "ppm", "-"], env=f.env, stderr=subprocess.PIPE, timeout=5)
            magic, dims, maximum, data = raw.split(b"\n", 3)
            w, h = map(int, dims.split())
            expected = (1792, 1120) if name == B and changed else (1536, 960) if name == B else (1280, 720)
            require(magic == b"P6" and maximum == b"255" and len(data) == w*h*3, "capture format")
            if (w, h) != expected:
                return None
            pixel = bytes(color)
            if occluded:
                # Fullscreen occluder is an independent application, not a
                # stable raster oracle. Prove the background is not exposed.
                # A matching triple straddling two pixels is not the background.
                offset = data.find(pixel)
                while offset != -1:
                    if offset % 3 == 0:
                        return None
                    offset = data.find(pixel, offset + 1)
                return {"occluded": True, "extent": [w, h]}
            if data != pixel * (w * h):
                (out / "last-mismatch.ppm").write_bytes(raw)
                return None
            return {"sha256": hashlib.sha256(raw).hexdigest(), "extent": [w, h], "color": list(color)}

        receipt["cold"] = pipe.stage("cold", child.pid)
        receipt["cold"]["descriptors"] = descriptors()
        active = {A, B}
        prior = {}
        output_stamps, role_stamps, buffer_stamps = set(), set(), set()
        color_index = 0
        changed = False
        expected_fds = None
        for i, ch in enumerate(STEPS):
            new = set()
            republish = set()
            if ch == "s":
                new = active.copy(); republish = active.copy()
            elif ch == "r":
                color_index ^= 1; republish = active.copy()
            elif ch == "c":
                f.select_output(1)
                with (out / "fullscreen.log").open("wb") as log:
                    cover = subprocess.Popen(["foot", "--fullscreen", "--app-id=wattle-immutable-occluder", "sh", "-c", "sleep 60"], env=f.env, stdout=log, stderr=log, stdin=subprocess.DEVNULL, start_new_session=True)
                wait(lambda: any(w["app_id"] == "wattle-immutable-occluder" and w["fullscreen"] for w in f.call("window", "list", "--mapped")), "actual fullscreen occluder")
                wait(lambda: capture(A, COLORS[color_index], changed, True), "actual wallpaper occlusion")
            elif ch == "u":
                require(cover is not None and cover.poll() is None, "occluder lifetime")
                stop(cover); cover = None
                wait(lambda: f.call("window", "list", "--mapped") == [], "occluder retirement")
            elif ch == "d":
                status = f.call("session", "status")
                cfg = {"schema": "snowman-display-config/v1", "display_revision": status["display_revision"], "heads": [
                    {"id": 1, "enabled": True, "custom_mode": {"width": 1280, "height": 720, "refresh_mhz": 60000}, "scale": 1, "at": {"x": 0, "y": 0}},
                    {"id": 2, "enabled": True, "custom_mode": {"width": 1792, "height": 1120, "refresh_mhz": 60000}, "scale": 1.75, "at": {"x": 1280, "y": 0}}]}
                path = f.root / "display.json"; path.write_text(json.dumps(cfg))
                require(f.call("display", "apply", path)["status"] == "applied", "real density/mode change")
                changed = True; republish = {B}
            elif ch == "o":
                require(not f.call("monitor", "disable", B)["enabled"], "actual disable")
                active.remove(B)
            elif ch == "e":
                require(f.call("monitor", "enable", B)["enabled"], "actual enable")
                active.add(B); new = {B}; republish = {B}
            elif ch == "h":
                f.replug()
                wait(lambda: {m["name"] for m in f.call("monitor", "list")} == {B}, "actual output destruction")
                active.remove(A)
            elif ch == "n":
                f.replug()
                wait(lambda: {m["name"] for m in f.call("monitor", "list")} == {B, C}, "actual new output")
                active.add(C); new = {C}; republish = {C}
            elif ch == "q":
                active.clear()
            start = time.monotonic_ns()
            pipe.send(ch.encode())
            roles = {}
            for _ in active:
                line = pipe.line()
                require(line[0] == "immutable" and len(line) == 12, str(line))
                name = line[1]; r = dict(zip(FIELDS, map(int, line[2:])))
                require(name in active and name not in roles, "exact role names")
                logical = (1024, 640) if name == B else (1280, 720)
                physical = (1792, 1120) if name == B and changed else (1536, 960) if name == B else logical
                require((r["logical_width"], r["logical_height"]) == logical and (r["physical_width"], r["physical_height"]) == physical, str(r))
                rgb = COLORS[color_index]; require(r["color"] == (rgb[0]<<16 | rgb[1]<<8 | rgb[2]) and r["configures"] > 0, "admitted color/configure")
                if name in new:
                    require(r["output"] not in output_stamps and r["role"] not in role_stamps and r["publishes"] == 1, "fresh exact occurrence")
                    output_stamps.add(r["output"]); role_stamps.add(r["role"])
                else:
                    old = prior[name]
                    require(r["output"] == old["output"] and r["role"] == old["role"], "survivor identity")
                    require(r["publishes"] == old["publishes"] + int(name in republish), "no unintended publication")
                if name in republish:
                    require(r["buffer"] not in buffer_stamps, "fresh backing occurrence")
                    buffer_stamps.add(r["buffer"])
                else:
                    require(r["buffer"] == prior[name]["buffer"], "unchanged buffer occurrence")
                roles[name] = r
            line = pipe.line()
            require(line[:3] == ["immutable-stage", str(i), ch] and len(line) == 6, str(line))
            count, cpu_ns, mapped = map(int, line[3:]); require(count == len(active) and mapped == 0, "no mutable mapping")
            alloc = pipe.stage("sample", child.pid)
            require(alloc["alloc"]["payload_bytes"] == 0 and no_backing(), "no retained backing descriptor or mapping")
            if expected_fds is None: expected_fds = descriptors()
            require(descriptors() == expected_fds, "stable connected fd table")
            captures = {}
            visible = {m["name"] for m in f.call("monitor", "list") if m["enabled"]}
            require(visible == active if ch != "q" else visible == {B, C}, "actual active outputs")
            for name in sorted(visible):
                hidden = cover is not None and name == A
                if cover is not None: require(cover.poll() is None, "fullscreen survived rotation")
                captures[name] = wait(lambda: capture(name, (0,0,0) if ch == "q" else COLORS[color_index], changed, hidden), "exact immutable output " + name, 6)
            receipt["stages"].append({"stage": i, "action": ch, "roles": roles, "captures": captures, "client_cpu_ns": cpu_ns, "controller_wall_ns": time.monotonic_ns()-start, "proc": sample(child.pid), "alloc": alloc["alloc"]})
            prior = roles
            dump(out / "receipt.json", receipt)
            print(ch, sorted(active), len(buffer_stamps), "immutable buffers", flush=True)
            if ch == "n":
                before = sample(child.pid); time.sleep(1); after = sample(child.pid)
                receipt["idle_ticks"] = after["cpu_ticks"] - before["cpu_ticks"]
                require(receipt["idle_ticks"] == 0 and after["threads"] == 1, "idle caller")
        pipe.send(b"d")
        line = pipe.line(); require(line[0] == "leases" and len(line) == 5, str(line))
        receipt["leases"] = dict(zip(("prepared", "completed", "cancelled", "blocked"), map(int, line[1:])))
        leases = receipt["leases"]; require(leases["prepared"] == leases["completed"] + leases["cancelled"], "balanced leases")
        receipt["released"] = pipe.stage("released", child.pid); receipt["released"]["descriptors"] = descriptors()
        require(receipt["released"]["descriptors"] == receipt["cold"]["descriptors"], "exact final fd retirement")
        require(receipt["released"]["alloc"]["live_bytes"] == 0 and receipt["released"]["alloc"]["allocations"] == receipt["released"]["alloc"]["frees"] and no_backing(), "exact final memory retirement")
        pipe.send(b"x"); require(child.wait(timeout=6) == 0, "client exit")
        require(f.server.poll() is None and "error in client communication" not in (out / "compositor.log").read_text(), "compositor survived")
        receipt["publications"] = len(buffer_stamps)
        receipt["exact_captures"] = sum("sha256" in c for s in receipt["stages"] for c in s["captures"].values())
        receipt["result"] = "pass"
        print("PASS", len(receipt["stages"]), "immutable stages", receipt["publications"], "publications", receipt["exact_captures"], "exact captures", flush=True)
    except BaseException as err:
        receipt["result"] = "failed"; receipt["error"] = str(err); raise
    finally:
        if cover: stop(cover)
        if child: stop(child); child.stdin.close(); child.stdout.close()
        if f: f.close(); receipt["runtime_cleaned"] = not f.root.exists()
        dump(out / "receipt.json", receipt)


if __name__ == "__main__":
    main()
