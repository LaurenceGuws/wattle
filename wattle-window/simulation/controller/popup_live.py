"""Exercise the popup's real pixels and clicks on the private compositor."""
import argparse
from pathlib import Path
import subprocess

import numpy as np

from fixture import Fixture
from support import Pipe, require, stop, wait


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--backend", choices=("native", "libwayland"))
    args = parser.parse_args()
    root = args.out.resolve()
    root.mkdir(mode=0o700)
    fixture = Fixture(root)
    child = None
    try:
        fixture.start_input()
        fixture.select_output(1)
        options = [args.backend] if args.backend else []
        with (root / "popup.stderr").open("wb") as log:
            child = subprocess.Popen(
                [str(args.binary.resolve(strict=True)), *options, "popup"],
                env=fixture.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=log, bufsize=0, start_new_session=True,
            )
        wire = Pipe(child)

        def mask(rgb):
            ppm = subprocess.check_output(
                ["grim", "-o", "HEADLESS-2", "-t", "ppm", "-"],
                env=fixture.env, timeout=4,
            )
            magic, dimensions, maximum, payload = ppm.split(b"\n", 3)
            require(magic == b"P6" and maximum == b"255", "exact RGB screencopy")
            w, h = map(int, dimensions.split())
            raster = np.frombuffer(payload, dtype=np.uint8).reshape(h, w, 3)
            return np.nonzero(np.all(raster == rgb, axis=2))

        def extent(rgb, width, height):
            y, x = mask(rgb)
            if len(x) != width * height:
                return None
            if x.max() - x.min() + 1 != width or y.max() - y.min() + 1 != height:
                return None
            return int((x.max() + x.min()) // 2), int((y.max() + y.min()) // 2)

        def inject(command, event):
            fixture.input.stdin.write(command)
            fixture.input.stdin.flush()
            fixture.wait_event(event)

        def click(x, y):
            inject(f"point {x} {y} 2304 720\n".encode(), "motion_processed")
            inject(b"hold\n", "button_processed")
            inject(b"release\n", "button_processed")

        require(wire.line() == ["popup-open"], "initial popup commit")
        first = wait(lambda: extent((149, 43, 121), 96, 48), "popup initial pixels")
        click(*first)
        require(wire.line() == ["popup-resized"], "first click and reposition")
        second = wait(lambda: extent((38, 110, 174), 120, 64), "resized popup pixels")
        click(*second)
        require(wire.line() == ["popup-retired"], "second click and popup retirement")
        wait(lambda: not len(mask((38, 110, 174))[1]), "popup pixels gone")
        wait(lambda: extent((22, 128, 67), 160, 32), "parent remains visible")
        wire.send(b"q")
        require(child.wait(timeout=5) == 0, "clean client exit")
        require(fixture.server.poll() is None, "compositor remains running")
        print("PASS popup map, two exact captures and click pairs, resize and child-only retirement")
    finally:
        if child:
            stop(child)
        fixture.close()


if __name__ == "__main__":
    main()
