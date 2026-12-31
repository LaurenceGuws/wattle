"""Check a real layer popup against current Snowman or the frozen reference."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import socket
import struct
import subprocess
import tempfile

from fixture import Fixture
from support import Pipe, dump, require, stop, wait


@contextmanager
def frozen(root):
    fixture = Fixture(root)
    try:
        fixture.start_input()
        fixture.select_output(1)

        def inject(command, event):
            fixture.input.stdin.write(command)
            fixture.input.stdin.flush()
            fixture.wait_event(event)

        def click(x, y):
            inject(f"point {x} {y} 2304 720\n".encode(), "motion_processed")
            inject(b"hold\n", "button_processed")
            inject(b"release\n", "button_processed")

        yield fixture.env, fixture.server, click, ["grim", "-o", "HEADLESS-2", "-t", "ppm", "-"]
    finally:
        fixture.close()


@contextmanager
def current(args, root):
    stage = args.snowman_stage.resolve(strict=True)
    runner = stage / "bin/snowman-test-runner"
    tests = stage / "tests/snowman-tests"
    cli = stage / "tests/snowman"
    actor = args.actor.resolve(strict=True)
    node = args.render_node.resolve(strict=True)
    require(node.is_char_device() and re.fullmatch(r"/dev/dri/renderD[0-9]+", str(node)), "render node required")
    identities = {}
    for path in (args.binary, runner, tests, cli, actor):
        with path.open("rb") as f:
            identities[str(path.resolve())] = hashlib.file_digest(f, "sha256").hexdigest()
    dump(root / "inputs.json", dict(backend=args.backend, node=str(node), sha256=identities))

    # Only the test process is PID 1. Its sole writable communication directory
    # is new and owner-private. Neither client inherits a desktop endpoint.
    with tempfile.TemporaryDirectory(prefix="popup-", dir=f"/run/user/{os.getuid()}") as directory:
        runtime = Path(directory)
        endpoint = runtime / "snowman-command-wayland-0.sock"
        env = dict(PATH="/usr/bin:/bin", LANG="C.UTF-8")
        command = [
            runner, "select", "--require-pass", "tests.wire.input.toolkit.test.headless layer input on seat0",
            "--", "bwrap", "--unshare-all", "--as-pid-1", "--die-with-parent",
            "--ro-bind", "/usr", "/usr", "--symlink", "usr/lib", "/lib",
            "--symlink", "usr/lib", "/lib64", "--symlink", "usr/bin", "/bin",
            "--ro-bind", "/etc", "/etc", "--ro-bind", "/sys", "/sys",
            "--dev", "/dev", "--dev-bind", node, node, "--proc", "/proc",
            "--dir", "/lab/home", "--bind", runtime, "/lab/r",
            "--ro-bind", tests, "/lab/test", "--chdir", "/lab",
            "--setenv", "HOME", "/lab/home", "--setenv", "WAYLAND_DISPLAY", "wayland-0",
            "--setenv", "XDG_RUNTIME_DIR", "/lab/r", "--setenv", "SNOWMAN_TEST_LAYER_RENDER_NODE", node,
            "/lab/test",
        ]
        with (root / "server.log").open("wb") as log:
            server = subprocess.Popen(command, env=env, stdin=subprocess.DEVNULL, stdout=log,
                                      stderr=log, start_new_session=True)
        host = pointer = None
        try:
            wait(lambda: endpoint.is_socket() or server.poll() is not None, "private host startup")
            require(server.poll() is None, "host exited; see server.log")
            with socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET) as peer:
                peer.connect(str(endpoint))
                pid, uid, _ = struct.unpack("3i", peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
                require(uid == os.getuid() and os.getpgid(pid) == server.pid, "wrong test host")
                host = os.pidfd_open(pid)
            env.update(HOME=directory, XDG_RUNTIME_DIR=directory, WAYLAND_DISPLAY="wayland-0",
                       WATTLE_SIM_RUNTIME=directory)
            with (root / "input.stderr").open("wb") as log:
                pointer = subprocess.Popen([actor, "desktop", "popup-input", "000000", "background"],
                                           env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                           stderr=log, bufsize=0, start_new_session=True)
            wire = Pipe(pointer, timeout=4)

            def inject(command, event):
                if command:
                    wire.send((command + "\n").encode())
                for _ in range(64):
                    if json.loads(" ".join(wire.line()))["event"] == event:
                        return
                raise RuntimeError("missing input receipt: " + event)

            def click(x, y):
                inject(f"point {x} {y} 2304 720", "motion_processed")
                inject("button left down", "button_processed")
                inject("button left up", "button_processed")

            inject(None, "frame_done")
            inject("input", "input_ready")
            yield env, server, click, [cli, "--socket", endpoint, "capture", "monitor", "HEADLESS-2",
                                       "--format", "ppm", "--stdout"]
            wire.send(b"exit\n")
            require(pointer.wait(timeout=5) == 0, "input actor exit")
        finally:
            try:
                if pointer:
                    stop(pointer)
                if host is not None and server.poll() is None:
                    signal.pidfd_send_signal(host, signal.SIGTERM)
                    require(server.wait(timeout=10) == 0, "test host exit; see server.log")
            finally:
                if host is not None:
                    os.close(host)
                stop(server)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--backend", choices=("native", "libwayland"))
    parser.add_argument("--snowman-stage", type=Path)
    parser.add_argument("--actor", type=Path)
    parser.add_argument("--render-node", type=Path)
    args = parser.parse_args()
    options = (args.snowman_stage, args.actor, args.render_node)
    if any(options) and not all(options):
        parser.error("supply --snowman-stage, --actor and --render-node together")
    root = args.out.resolve()
    root.mkdir(mode=0o700)
    fixture = current(args, root) if args.snowman_stage else frozen(root)
    with fixture as (env, server, click, capture):
        command = [args.binary.resolve(strict=True), *([args.backend] if args.backend else []), "popup"]
        with (root / "popup.stderr").open("wb") as log:
            child = subprocess.Popen(command, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=log, bufsize=0, start_new_session=True)
        try:
            wire = Pipe(child)

            def extent(rgb, width, height):
                ppm = subprocess.check_output(capture, env=env, timeout=4)
                header = b"P6\n1280 720\n255\n"
                require(ppm.startswith(header) and len(ppm) == len(header) + 1280 * 720 * 3, "HEADLESS-2 RGB")
                pixels = ppm[len(header):]
                # Count only complete RGB triplets, not matches across pixel boundaries.
                count = 0
                for match in re.finditer(re.escape(bytes(rgb)), pixels):
                    if match.start() % 3:
                        continue
                    if count >= width * height:
                        return None
                    row, col = divmod(match.start() // 3, 1280)
                    if count == 0:
                        x, y = col, row
                    if col != x + count % width or row != y + count // width:
                        return None
                    count += 1
                if count != width * height:
                    return None
                if not count:
                    return True
                return x + (width - 1) // 2, y + (height - 1) // 2

            require(wire.line() == ["popup-open"], "initial popup commit")
            first = wait(lambda: extent((149, 43, 121), 96, 48), "popup initial pixels")
            click(*first)
            require(wire.line() == ["popup-resized"], "first click and reposition")
            second = wait(lambda: extent((38, 110, 174), 120, 64), "resized popup pixels")
            click(*second)
            require(wire.line() == ["popup-retired"], "second click and popup retirement")
            wait(lambda: extent((38, 110, 174), 0, 0), "popup pixels gone")
            wait(lambda: extent((22, 128, 67), 160, 32), "parent remains visible")
            wire.send(b"q")
            require(child.wait(timeout=5) == 0, "clean client exit")
            require(server.poll() is None, "compositor remains running")
        finally:
            stop(child)
    dump(root / "popup.json", dict(backend=args.backend, initial_click=first, resized_click=second,
                                   popup_retired=True, parent_visible=True, client_exit=0))
    print("PASS popup map, two exact captures and click pairs, resize and child-only retirement")


if __name__ == "__main__":
    main()
