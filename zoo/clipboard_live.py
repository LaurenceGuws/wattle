#!/usr/bin/env python3
"""Finite real ordinary or primary selection exchange on the existing frozen private fixture.

Only synthetic data is published. No physical session, clipboard-manager
privilege, or fabricated input serial. Independent wl-clipboard traces and
byte/hash oracles verify acceptance beyond local queue success.
"""
import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "wattle-window/simulation/controller"))
from fixture import Fixture
from support import Pipe, digest, dump, require, sample, stop, wait


def sha(data):
    return hashlib.sha256(data).hexdigest()


def fixture_payloads():
    # Independently specified reference bytes. The large pattern's low
    # byte repeats after 131072 bytes (512 * 256).
    large = bytes((i * 31 + (i >> 9)) & 255 for i in range(131072)) * 128
    images = ROOT / "zoo/fixtures/clipboard"
    return {
        "text/plain;charset=utf-8": b"Wattle",
        "UTF8_STRING": b"Wattle",
        "text/html": b"<b>Wattle</b><i> styled</i>",
        "text/rtf": b"{\\rtf1\\ansi\\b Wattle\\b0}",
        "image/png": (images / "sample.png").read_bytes(),
        "image/jpeg": (images / "sample.jpg").read_bytes(),
        "image/svg+xml": b'<svg xmlns="http://www.w3.org/2000/svg" width="2" height="2"><rect width="2" height="2" fill="red"/></svg>',
        "text/uri-list": b"file:///synthetic/clipboard-test.png\r\n",
        "application/octet-stream": large,
        "application/x-wattle-test": bytes((0, 255, 1, 128, 0)),
        "application/x-wattle-empty": b"",
    }


class LabReceipts:
    def __init__(self, process, path):
        self.pipe = Pipe(process, timeout=12)
        self.path = path
        self.focused = False
        self.expected = 0
        self.names = []
        self.settled = 0
        self.settled_focused = False
        self.settled_count = 0

    def next(self):
        line = self.pipe.line()
        with self.path.open("a") as log:
            log.write(" ".join(line) + "\n")
        require(line[:1] == ["LAB"] and len(line) >= 2, "invalid lab receipt")
        kind = line[1]
        require(kind not in ("read-error", "send-error"), "lab transfer failure " + str(line))
        if kind == "inventory":
            self.focused = bool(int(line[2]))
            self.expected = int(line[3])
            require(0 <= self.expected <= 256, "inventory bound")
            self.names = []
        elif kind == "mime":
            require(int(line[2]) == len(self.names) < self.expected, "inventory ordering")
            require(re.fullmatch(r"[0-9a-f]{64}", line[3]), "MIME hash")
            self.names.append(line[3])
        elif kind == "settled":
            self.settled = int(line[2])
            self.settled_focused = bool(int(line[3]))
            self.settled_count = int(line[4])
        return line

    def until(self, predicate, desc):
        # Every transfer has a finite deadline and a bounded event count.
        for _ in range(8192):
            line = self.next()
            if predicate(line):
                return line
        raise RuntimeError("receipt limit: " + desc)

    def expect(self, kind):
        return self.until(lambda line: line[1] == kind, kind)

    def inventory(self, names, after):
        expected = {sha(name.encode()) for name in names}
        self.until(lambda line: line[1] == "settled" and self.settled > after and
                   self.focused and self.settled_focused and self.settled_count == self.expected and
                   len(self.names) == self.expected and set(self.names) == expected,
                   "exact focused inventory and completed redraw")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("binary", "fixture-root", "fixture-manifest", "scratch", "out"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--primary", action="store_true", help="Exercise only the primary-selection channel")
    a = parser.parse_args()
    channel_flag = ["--primary"] if a.primary else []
    app_id = "wattle-primary-lab" if a.primary else "wattle-clipboard-lab"
    binary = a.binary.resolve(strict=True)
    out = a.out.resolve()
    out.mkdir(mode=0o700)
    os.environ.update(WATTLE_SIM_FIXTURE_ROOT=str(a.fixture_root.resolve(strict=True)),
                      WATTLE_SIM_FIXTURE_MANIFEST=str(a.fixture_manifest.resolve(strict=True)),
                      WATTLE_SIM_SCRATCH=str(a.scratch.resolve(strict=True)))
    receipt = {"result": "started", "artifact": digest(binary), "channel": "primary" if a.primary else "clipboard", "outbound": [], "inbound": []}
    f = child = source = ordinary_source = None
    values = fixture_payloads()
    width, height = 1024, 720
    try:
        f = Fixture(out, output_specs=[{
            "name": "HEADLESS-1", "mode": {"width": width, "height": height, "refresh_mhz": 60000},
            "scale": {"numerator": 1, "denominator": 1}, "at": {"x": 0, "y": 0}
        }])
        receipt.update(config=f.config, fixture_manifest=a.fixture_manifest.read_text(),
                       compositor=digest(f.snow), actor=digest(f.actor))
        paths = {name: Path(shutil.which(name, path=f.env["PATH"])).resolve(strict=True)
                 for name in ("wl-copy", "wl-paste", "grim")}
        receipt["references"] = {name: {"path": str(path), "sha256": digest(path)}
                                 for name, path in paths.items()}
        f.start_input()
        f.select_output(1)
        with (out / "lab.stderr").open("wb") as log:
            child = subprocess.Popen(["taskset", "-c", "5", str(binary), "120"], env=f.env,
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log,
                                     start_new_session=True, bufsize=0)
        records = LabReceipts(child, out / "lab.stdout")
        records.expect("ready")

        def window():
            windows = f.call("window", "list", "--mapped")
            if len(windows) != 1 or windows[0]["app_id"] != app_id:
                return None
            w = windows[0]
            return w if w["geometry"] == {"x": 0, "y": 0, "width": width, "height": height} and w["focused_by_seats"] else None

        receipt["window"] = wait(window, "sole focused lab geometry")
        require(records.focused and not records.names, "fresh empty clipboard")
        cold = sample(child.pid)

        def actor(command, event):
            f.input.stdin.write(command.encode() + b"\n")
            f.input.stdin.flush()
            return f.wait_event(event)

        def click(x, y):
            actor(f"point {x} {y} {width} {height}", "motion_processed")
            actor("hold", "button_processed")
            actor("release", "button_processed")

        def capture(name):
            with (out / (name + ".png")).open("wb") as log:
                subprocess.run([str(paths["grim"]), "-o", "HEADLESS-1", "-s", "1", "-t", "png", "-"],
                               env=f.env, stdout=log, stderr=subprocess.PIPE, check=True, timeout=5)

        def ordinary(trace):
            # Do not mistake a privileged data-control transfer for core
            # client interoperability. Registry advertisements are fine.
            require(not re.search(r"-> .*?(zwlr_data_control_|ext_data_control_)", trace),
                    "data-control request not admitted")
            require(("zwp_primary_selection_device_manager_v1" in trace and ".get_device(" in trace) if a.primary else "get_data_device(" in trace,
                    "missing selected ordinary device")

        def publish(large):
            previous = records.settled
            click(155, 199 if large else 146)
            row = records.expect("publish")
            require(int(row[2]) == int(large), "wrong publication button")
            records.inventory(values, previous)
            capture("bundle-large" if large else "bundle")

        if a.primary:
            sentinel = b"Independent ordinary clipboard sentinel"
            previous = records.settled
            with tempfile.TemporaryFile(dir=f.root) as data, (out / "ordinary-copy.log").open("wb") as log:
                data.write(sentinel)
                data.seek(0)
                ordinary_source = subprocess.Popen([str(paths["wl-copy"]), "--foreground", "--type",
                                                    "text/plain", "--seat", "seat0"], env={**f.env, "WAYLAND_DEBUG": "1"},
                                                   stdin=data, stdout=subprocess.DEVNULL, stderr=log, start_new_session=True)
            records.inventory((), previous)
            wait(window, "primary lab focus restored after ordinary publication")

        # Real pointer gesture publishes the bundle. The independent
        # client chooses every representation, including both aliases.
        publish(True)
        for index, (mime, expected) in enumerate(values.items()):
            p = subprocess.run([str(paths["wl-paste"]), *channel_flag, "--no-newline", "--type", mime, "--seat", "seat0"],
                               env={**f.env, "WAYLAND_DEBUG": "1"}, capture_output=True, timeout=12)
            log = out / f"paste-{index:02d}.log"
            log.write_bytes(p.stderr)
            require(p.returncode == 0 and p.stdout == expected, "exact outbound " + mime)
            trace = p.stderr.decode(errors="replace")
            ordinary(trace)
            require(f'.receive("{mime}",' in trace, "exact requested outbound MIME " + mime)
            receipt["outbound"].append({"mime": mime, "bytes": len(expected), "sha256": sha(p.stdout)})
            print("PASS outbound", mime, len(expected), flush=True)
        # Every independent reader has retired; wait for a settled
        # return to the real core focus and the original offer inventory.
        previous = records.settled
        records.inventory(values, previous)
        wait(window, "lab geometry restored after external paste")
        # Selecting no row is not permission to read a default format.
        click(155, 320)
        refusal = records.expect("refused")
        require(refusal[2] == "MimeNotSelected", "explicit MIME required")
        # Read a PNG from our own currently advertised source via the
        # actual compositor and both clipboard paths in the same reactor.
        def read_selected(mime, expected, *, image_preview=False):
            target = sha(mime.encode())
            require(target in records.names, "expected MIME absent")
            idx = records.names.index(target)
            require(idx < 11, "fixture MIME first page")
            click(460, 138 + idx * 30)
            chosen = records.expect("selected")
            require(int(chosen[2]) == idx, "selected exact row")
            previous = records.settled
            click(155, 320)
            got = records.expect("received")
            require(got[2] == target and int(got[3]) == len(expected) and got[4] == sha(expected),
                    "exact inbound " + mime)
            require(bool(int(got[6])) == image_preview, "preview admission " + mime)
            records.until(lambda line: line[1] == "settled" and records.settled > previous, "completed result redraw")
            return {"mime": mime, "bytes": int(got[3]), "sha256": got[4],
                    "wall_ns": int(got[5]), "raster_preview": bool(int(got[6]))}

        receipt["self_receive"] = read_selected("image/png", values["image/png"], image_preview=True)
        capture("self-png")
        # A separate wl-copy process replaces the selection. Its real
        # protocol trace proves source admission and the exact send MIME.
        # Input is a finite fixture-owned file, not a blocking host stdin
        # write; the file is unlinked with the private fixture.
        inbound = [
            ("text/html", values["text/html"]),
            ("text/rtf", values["text/rtf"]),
            ("image/png", values["image/png"]),
            ("image/jpeg", values["image/jpeg"]),
            ("application/x-wattle-test", values["application/x-wattle-test"]),
            ("application/x-wattle-empty", b""),
            ("application/octet-stream", values["application/octet-stream"]),
        ]
        for index, (mime, expected) in enumerate(inbound):
            previous = records.settled
            log_path = out / f"copy-{index:02d}.log"
            old = source
            with tempfile.TemporaryFile(dir=f.root) as data, log_path.open("wb") as log:
                data.write(expected)
                data.seek(0)
                source = subprocess.Popen([str(paths["wl-copy"]), *channel_flag, "--foreground", "--type", mime, "--seat", "seat0"],
                                          env={**f.env, "WAYLAND_DEBUG": "1"}, stdin=data,
                                          stdout=subprocess.DEVNULL, stderr=log, start_new_session=True)
            # wl-copy may advertise additional textual aliases. They
            # remain explicit in the inventory; select the exact target.
            target = sha(mime.encode())
            records.until(lambda line: line[1] == "settled" and records.settled > previous and
                          records.focused and records.settled_focused and
                          len(records.names) == records.expected and target in records.names,
                          "external source settled " + mime)
            wait(window, "lab geometry restored after external copy")
            if old:
                stop(old)
            result = read_selected(mime, expected, image_preview=mime in ("image/png", "image/jpeg"))
            trace = log_path.read_text(errors="replace")
            ordinary(trace)
            require("set_selection(" in trace and f'.send("{mime}",' in trace,
                    "exact independent source and send " + mime)
            receipt["inbound"].append(result)
            if mime in ("image/png", "image/jpeg"):
                capture("external-" + mime.split("/")[1])
            print("PASS inbound", mime, len(expected), flush=True)
        # Clear uses a separate real gesture. No read is pending.
        previous = records.settled
        click(155, 251)
        records.expect("clear")
        records.inventory((), previous)
        if a.primary:
            previous = records.settled
            ordinary_paste = subprocess.run([str(paths["wl-paste"]), "--no-newline", "--type", "text/plain", "--seat", "seat0"],
                                            env={**f.env, "WAYLAND_DEBUG": "1"}, capture_output=True, timeout=12)
            (out / "ordinary-paste.log").write_bytes(ordinary_paste.stderr)
            require(ordinary_paste.returncode == 0 and ordinary_paste.stdout == sentinel, "ordinary clipboard unchanged by primary matrix")
            trace = ordinary_paste.stderr.decode(errors="replace")
            require("get_data_device(" in trace and '.receive("text/plain",' in trace and
                    not re.search(r"-> .*?(zwlr_data_control_|ext_data_control_)", trace), "ordinary sentinel used core protocol")
            receipt["ordinary_unchanged"] = {"bytes": len(sentinel), "sha256": sha(sentinel)}
            records.inventory((), previous)
            wait(window, "primary lab focus restored after ordinary sentinel read")
        warm = sample(child.pid)
        time.sleep(1)
        idle = sample(child.pid)
        receipt["idle"] = {k: idle[k] - warm[k] for k in ("cpu_ticks", "user_ticks", "system_ticks")}
        receipt["samples"] = {"initial": cold, "settled": warm, "idle": idle}
        require(receipt["idle"]["cpu_ticks"] == 0, "idle CPU")
        require(idle["fd_count"] <= cold["fd_count"] + 1, "settled FD census")
        capture("final")
        click(155, 477)
        closing = records.expect("closing")
        require(int(closing[3]) == 0, "unexpected refused send")
        retired = records.expect("retired")
        require(int(retired[2]) == 0 and retired[4] == retired[5], "allocator retirement")
        require(child.wait(timeout=6) == 0, "lab exit")
        require(not f.call("window", "list", "--mapped"), "lab surface retired")
        require(f.server.poll() is None and "error in client communication" not in (out / "compositor.log").read_text(), "compositor health")
        receipt.update(result="pass", retirement=retired, closing=closing)
        print("PASS Clipboard Lab real " + receipt["channel"] + " exchange", flush=True)
    except BaseException as err:
        receipt.update(result="failed", error=str(err))
        raise
    finally:
        if source:
            stop(source)
        if ordinary_source:
            stop(ordinary_source)
        if child:
            stop(child)
        if f:
            f.close()
            receipt["runtime_cleaned"] = not f.root.exists()
        dump(out / "receipt.json", receipt)


if __name__ == "__main__":
    main()
