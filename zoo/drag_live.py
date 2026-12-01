#!/usr/bin/env python3
"""Copy-drop qualification in an explicitly owned headless KWin seat.

Run as the application child of kwin-seat under Fleet. The independent
GTK source uses a real input gesture. No physical-session fallback,
clipboard-manager privilege, file opening from URI data or move policy.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "utils"))
from controller import digest, dump, require, sample, stop, wait


def payload(mime):
    if mime == "text/uri-list":
        return b"file:///synthetic/drag-one.txt\r\nfile:///synthetic/drag-two.png\r\n"
    if mime == "application/octet-stream":
        return bytes((i * 31 + (i >> 9)) & 255 for i in range(131072)) * 128
    raise ValueError("unsupported synthetic fixture MIME")


def private_attachment():
    runtime = Path(os.environ["XDG_RUNTIME_DIR"])
    require(runtime.is_absolute() and not runtime.is_symlink(), "absolute private runtime")
    require(runtime.stat().st_uid == os.getuid() and stat.S_IMODE(runtime.stat().st_mode) == 0o700,
            "owned runtime")
    require(os.environ.get("WAYLAND_DISPLAY") == "wayland-seat" and "WAYLAND_SOCKET" not in os.environ,
            "exact private socket")
    attachment = runtime / "attachment.json"
    require(not attachment.is_symlink() and attachment.stat().st_uid == os.getuid() and
            stat.S_IMODE(attachment.stat().st_mode) == 0o600, "owned private attachment")
    data = json.loads(attachment.read_text())
    require(data["schema"] == "kwin-seat/v1" and data["runtime_dir"] == str(runtime) and
            data["wayland_display"] == "wayland-seat" and data["presentation"] == "virtual",
            "explicit headless attachment")
    socket = runtime / "wayland-seat"
    require(not socket.is_symlink() and stat.S_ISSOCK(socket.stat().st_mode), "private Wayland socket")
    return attachment


def reference(mime):
    private_attachment()
    import gi
    gi.require_version("Gtk", "4.0")
    from gi.repository import Gdk, Gio, GLib, Gtk

    app = Gtk.Application(application_id="org.wattle.DragReference",
                          flags=Gio.ApplicationFlags.NON_UNIQUE)

    def activate(app):
        window = Gtk.ApplicationWindow(application=app, title="GTK Drag Reference")
        window.set_default_size(440, 500)
        window.set_decorated(False)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, homogeneous=True)
        window.set_child(box)

        for name, representations in (
            ("accepted", {mime: payload(mime), "text/plain": b"Other offered representation"}),
            ("refused", {"application/x-wattle-refused": b"Must never be requested"}),
        ):
            label = Gtk.Label(label=f"Drag {name} synthetic source", wrap=True)
            label.set_vexpand(True)
            box.append(label)
            providers = [Gdk.ContentProvider.new_for_bytes(key, GLib.Bytes.new(value))
                         for key, value in representations.items()]
            source = Gtk.DragSource()
            source.set_actions(Gdk.DragAction.COPY | Gdk.DragAction.MOVE)
            source.set_content(providers[0] if len(providers) == 1 else Gdk.ContentProvider.new_union(providers))
            source.connect("drag-begin", lambda _s, _d, n=name: print("SOURCE begin", n, flush=True))
            source.connect("drag-end", lambda _s, _d, delete, n=name:
                           print("SOURCE end", n, int(delete), flush=True))
            source.connect("drag-cancel", lambda _s, _d, reason, n=name:
                           (print("SOURCE cancel", n, int(reason), flush=True), False)[1])
            label.add_controller(source)
        window.present()
        print("SOURCE ready", flush=True)

    app.connect("activate", activate)
    return app.run([])


def live(a):
    attachment = private_attachment()
    out = a.out.resolve()
    out.mkdir(mode=0o700)
    binary = a.binary.resolve(strict=True)
    wmio = a.wmio.resolve(strict=True)
    receipt = {"result": "started", "artifact": digest(binary), "mime": a.mime,
               "wmio": digest(wmio), "reference": digest(Path(__file__))}
    lab = peer = None

    def control(*args):
        result = subprocess.run([str(wmio), "--attachment", str(attachment), *map(str, args)],
                                capture_output=True, timeout=20)
        reply = json.loads(result.stdout)
        with (out / "wmio.jsonl").open("a") as log:
            log.write(json.dumps({"args": list(map(str, args)), "result": reply}) + "\n")
        require(result.returncode == 0 and reply["ok"], str(reply))
        return reply["data"]

    def lines(name):
        return (out / name).read_text().splitlines()

    def await_line(name, prefix):
        return wait(lambda: next((x for x in lines(name) if x.startswith(prefix)), None), prefix)

    def window(title):
        return next((x for x in control("windows") if x["title"] == title), None)

    def capture(name, stable_id):
        control("screenshot", "--stable-id", stable_id, "--output", out / (name + ".png"))

    def trace():
        return (out / "reference.stderr").read_text(errors="replace")

    try:
        receipt["capabilities"] = control("capabilities")
        monitors = control("monitors")
        require(len(monitors) == 1, "one private output")
        area = monitors[0]["geometry"]
        require(area["width"] >= 1200 and area["height"] >= 650, "private geometry")
        env = dict(os.environ, WATTLE_SIM_RUNTIME=str(attachment.parent))
        with (out / "lab.stdout").open("wb") as stdout, (out / "lab.stderr").open("wb") as stderr:
            lab = subprocess.Popen([str(binary), "--kwin-seat", "--drop-mime", a.mime, "180"],
                                   env=env, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr, start_new_session=True)
        await_line("lab.stdout", "LAB ready")
        target = wait(lambda: window("Wattle Clipboard Lab"), "mapped Wattle target")
        with (out / "reference.stdout").open("wb") as stdout, (out / "reference.stderr").open("wb") as stderr:
            peer = subprocess.Popen([sys.executable, "-B", str(Path(__file__).resolve()), "--reference", "--mime", a.mime],
                                    env=dict(os.environ, GDK_BACKEND="wayland", GTK_A11Y="none", WAYLAND_DEBUG="1"),
                                    stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr, start_new_session=True)
        await_line("reference.stdout", "SOURCE ready")
        origin = wait(lambda: window("GTK Drag Reference"), "mapped independent source")
        x, y = area["x"], area["y"]
        half = area["width"] // 2
        height = area["height"] - 80
        control("place", "--stable-id", origin["stable_id"], "--x", x + 20, "--y", y + 40,
                "--width", half - 40, "--height", height, "--float")
        control("place", "--stable-id", target["stable_id"], "--x", x + half + 20, "--y", y + 40,
                "--width", half - 40, "--height", height, "--float")
        origin = window("GTK Drag Reference")
        target = window("Wattle Clipboard Lab")
        og, tg = origin["geometry"], target["geometry"]
        require(og["x"] + og["width"] <= tg["x"], "disjoint source and target")
        receipt["windows"] = {"origin": origin, "target": target}
        capture("source-before", origin["stable_id"])
        capture("target-before", target["stable_id"])
        tx, ty = tg["x"] + tg["width"] // 2, tg["y"] + tg["height"] // 2

        def drag(part):
            sx = og["x"] + og["width"] // 2
            sy = og["y"] + og["height"] * part // 4
            return control("drag", sx, sy, tx, ty, "--button", "left",
                           "--duration-ms", "1500", "--profile", "smooth")

        # Accepted MIME: verify an actual source-side finish, not just
        # a local queue receipt or a Gtk drag-end signal.
        receipt["accepted_gesture"] = drag(1)
        await_line("reference.stdout", "SOURCE begin accepted")
        got = await_line("lab.stdout", "LAB drop-finished ").split()
        expected = payload(a.mime)
        sha = hashlib.sha256(expected).hexdigest()
        require(int(got[2]) == len(expected) and got[3] == sha, "exact copy drop bytes")
        await_line("reference.stdout", "SOURCE end accepted 0")
        accepted_trace = trace()
        require(".start_drag(" in accepted_trace, "real core drag start")
        performed = re.search(r"wl_data_source[#@]\d+\.dnd_drop_performed\(", accepted_trace)
        sent = re.search(r'wl_data_source[#@]\d+\.send\("' + re.escape(a.mime) + r'",', accepted_trace)
        finished = re.search(r"wl_data_source[#@]\d+\.dnd_finished\(", accepted_trace)
        require(performed and sent and finished and performed.start() < sent.start() < finished.start(),
                "source performed -> exact send -> finished")
        require(not re.search(r"-> .*?(zwlr_data_control_|ext_data_control_)", accepted_trace),
                "no privileged data control")
        receipt["accepted"] = {"bytes": len(expected), "sha256": sha, "source_finished": True}
        capture("target-received", target["stable_id"])

        # Unsupported representation: real gesture, no read or finish.
        before = len(lines("lab.stdout"))
        trace_before = len(accepted_trace)
        receipt["refused_gesture"] = drag(3)
        await_line("reference.stdout", "SOURCE begin refused")
        await_line("reference.stdout", "SOURCE end refused 0")
        rejected_trace = trace()[trace_before:]
        require(re.search(r"wl_data_source[#@]\d+\.cancelled\(", rejected_trace), "source cancellation")
        require(not re.search(r"wl_data_source[#@]\d+\.(send|dnd_finished)\(", rejected_trace),
                "no transfer or success for refused MIME")
        require(not any(x.startswith(("LAB drop-read ", "LAB drop-finished ")) for x in lines("lab.stdout")[before:]),
                "no read from refused drag")
        receipt["refused"] = {"source_cancelled": True, "transfers": 0}
        settled = sample(lab.pid)
        time.sleep(1)
        idle = sample(lab.pid)
        receipt["idle"] = {"cpu_ticks": idle["cpu_ticks"] - settled["cpu_ticks"],
                           "fds": idle["fd_count"], "pss_kib": idle["smaps"]["Pss_kib"]}
        require(receipt["idle"]["cpu_ticks"] == 0, "idle CPU")
        # A terminal input gesture may retire its exact window before
        # WMIO's post-delivery focus verification can return. Preserve
        # that actual result; prove closure independently.
        closing = subprocess.run([str(wmio), "--attachment", str(attachment), "key", "--stable-id",
                                  target["stable_id"], "--key", "escape"], capture_output=True, timeout=20)
        receipt["close_command"] = {"exit": closing.returncode, "stdout": closing.stdout.decode(errors="replace"),
                                    "stderr": closing.stderr.decode(errors="replace")}
        require(lab.wait(timeout=8) == 0, "Lab orderly exit")
        wait(lambda: all(w["stable_id"] != target["stable_id"] for w in control("windows")),
             "exact Lab window retired after compositor closing transition")
        retired = await_line("lab.stdout", "LAB retired ").split()
        require(retired[2] == "0" and retired[4] == retired[5], "Lab allocations retired")
        receipt.update(result="pass", retirement=retired)
        print("PASS actual GTK copy drop and refused MIME", a.mime, flush=True)
    except BaseException as err:
        receipt.update(result="failed", error=str(err))
        raise
    finally:
        try:
            for child in (peer, lab):
                if child:
                    stop(child)
        except BaseException as err:
            receipt.update(result="failed", cleanup_error=str(err))
            raise
        finally:
            dump(out / "receipt.json", receipt)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", action="store_true")
    parser.add_argument("--mime", required=True, choices=("text/uri-list", "application/octet-stream"))
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--wmio", type=Path)
    parser.add_argument("--out", type=Path)
    a = parser.parse_args()
    if a.reference:
        return reference(a.mime)
    require(a.binary and a.wmio and a.out, "explicit controller arguments")
    live(a)
    return 0


if __name__ == "__main__":
    sys.exit(main())
