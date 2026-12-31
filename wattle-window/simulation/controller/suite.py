"""Opt-in finite suite over exact simulator binaries and an explicit private fixture."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

from support import digest, dump, require

SCENARIOS = (
    ("topology", "topology_live", ["--hash-only"]),
    ("immutable", "immutable_live", []),
    ("input", "input_live", ["--compose"]),
    ("cursor-shape", "cursor_live", ["--hash-only", "--mode", "prefer_shape"]),
    ("cursor-shm", "cursor_live", ["--hash-only", "--mode", "shm"]),
    ("ime", "ime_live", []),
    ("feedback", "feedback_live", []),
)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary-dir", type=Path, required=True)
    parser.add_argument("--fixture-root", type=Path, required=True)
    parser.add_argument("--fixture-manifest", type=Path, required=True)
    parser.add_argument("--scratch", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--profile", choices=("full", "cpu", "ime-ab", "immutable"), default="full")
    parser.add_argument("--repeats", type=int, default=1)
    a = parser.parse_args()
    require(1 <= a.repeats <= 10, "repeat count")
    out = a.out.resolve()
    out.mkdir(mode=0o700)
    binary_dir = a.binary_dir.resolve(strict=True)
    env = dict(os.environ)
    env.update(WATTLE_SIM_FIXTURE_ROOT=str(a.fixture_root.resolve(strict=True)),
               WATTLE_SIM_FIXTURE_MANIFEST=str(a.fixture_manifest.resolve(strict=True)),
               WATTLE_SIM_SCRATCH=str(a.scratch.resolve(strict=True)),
               PYTHONDONTWRITEBYTECODE="1")
    result = {"result": "started", "profile": a.profile, "repeats": a.repeats,
              "fixture_manifest_sha256": digest(a.fixture_manifest), "runs": []}
    controller = Path(__file__).resolve().parent

    def run(rep, selection, lane, name, script, options):
        suffix = "-cpu" if a.profile in ("cpu", "immutable") else ""
        binary = binary_dir / ("wattle-sim" + ("" if selection == "combined" else "-" + lane) + suffix)
        label = f"{rep}-{selection}-{lane}-{name}"
        cmd = [sys.executable, str(controller / (script + ".py")), "--binary", str(binary), "--out", str(out / label)]
        if selection == "combined" and lane != "mixed":
            cmd += ["--backend", lane]
        cmd += options
        # The existing scenario controllers own finite waits and child-group
        # retirement in finally. Do not asynchronously kill their owner.
        with (out / (label + ".log")).open("w+b") as log:
            proc = subprocess.run(cmd, env=env, stdout=log, stderr=log)
            if proc.returncode != 0:
                log.seek(max(0, log.tell() - 4096))
                lines = log.read(4096).decode(errors="replace").strip().splitlines()
                reason = lines[-1][:512] if lines else "no diagnostic"
                raise RuntimeError(f"{label}: exit {proc.returncode}: {reason} (see {label}.log)")
        receipt = json.loads((out / label / "receipt.json").read_text())
        require(receipt["result"] == "pass" and receipt["runtime_cleaned"], label)
        require(receipt["artifact"] == digest(binary), "artifact binding " + label)
        result["runs"].append({"label": label, "artifact": receipt["artifact"], "receipt": label + "/receipt.json"})
        dump(out / "suite.json", result)
        print("PASS", label, flush=True)

    try:
        for rep in range(a.repeats):
            lanes = ("native", "libwayland") if rep % 2 == 0 else ("libwayland", "native")
            selections = ("dedicated", "combined") if rep % 2 == 0 else ("combined", "dedicated")
            if a.profile == "full":
                scenarios = SCENARIOS
            elif a.profile == "cpu":
                scenarios = tuple(s for s in SCENARIOS if s[0] in ("topology", "immutable"))
            elif a.profile == "immutable":
                scenarios = tuple(s for s in SCENARIOS if s[0] == "immutable")
            else:
                scenarios = tuple(s for s in SCENARIOS if s[0] == "ime")
            for selection in selections:
                for lane in lanes:
                    for name, script, options in scenarios:
                        run(rep, selection, lane, name, script, options)
            if a.profile in ("full", "cpu"):
                run(rep, "combined", "mixed", "mixed", "mixed_live", [])
        result["result"] = "pass"
    except BaseException as err:
        result["result"] = "failed"
        result["error"] = str(err)
        raise
    finally:
        dump(out / "suite.json", result)


if __name__ == "__main__":
    main()
