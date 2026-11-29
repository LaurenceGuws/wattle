"""Shared finite measurement and child-process control. Linux /proc only."""

import hashlib
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import subprocess
import time

FIELDS = ("live_bytes", "peak_bytes", "allocations", "frees", "payload_bytes", "external_allocations")


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def dump(path, value):
    temporary = path.with_suffix(".new")
    temporary.write_text(json.dumps(value, indent=2) + "\n")
    temporary.replace(path)


def freeze_binaries(output, originals):
    """Measure immutable executable copies, never a changing build output."""
    (output / "bin").mkdir()
    binaries, identities = {}, {}
    for name, original in originals.items():
        original = original.resolve(strict=True)
        require(original.is_file() and os.access(original, os.X_OK), f"not executable: {original}")
        frozen = output / "bin" / f"{name}-bench"
        expected = digest(original)
        shutil.copy2(original, frozen)
        require(digest(frozen) == expected, "benchmark binary changed while copying")
        binaries[name] = frozen
        identities[name] = {"sha256": expected, "bytes": frozen.stat().st_size, "source": str(original)}
    return binaries, identities


def stat(pid):
    fields = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
    indexes = {
        "minor_faults": 7, "major_faults": 9, "user_ticks": 11,
        "system_ticks": 12, "threads": 17, "vsize_bytes": 20, "rss_pages": 21,
    }
    result = {name: int(fields[index]) for name, index in indexes.items()}
    result["cpu_ticks"] = result["user_ticks"] + result["system_ticks"]
    return result


def numeric_file(path):
    values = {}
    for line in Path(path).read_text().splitlines():
        if ":" not in line:
            continue
        key, value = line.split(":", 1)
        match = re.fullmatch(r"\s*(\d+)\s*(kB)?\s*", value)
        if match:
            values[key + ("_kib" if match[2] else "")] = int(match[1])
    return values


def sample(pid):
    proc = Path("/proc") / str(pid)
    # Scheduler execution time is an independent main-task boundary sample.
    # Unlike the process CPU clock, it excludes other threads.
    try:
        main_runtime = int((proc / "schedstat").read_text().split()[0])
    except FileNotFoundError:
        main_runtime = None
    return {
        **stat(pid),
        "main_task_runtime_ns": main_runtime,
        "status": numeric_file(proc / "status"),
        "smaps": numeric_file(proc / "smaps_rollup"),
        "statm_pages": [int(x) for x in (proc / "statm").read_text().split()],
        "fd_count": len(list((proc / "fd").iterdir())),
        "io": numeric_file(proc / "io"),
    }


class Pipe:
    """One owned child protocol, bounded reads, writes and record sizes."""

    def __init__(self, process, timeout=20, line_limit=4096):
        self.process = process
        self.fd = process.stdout.fileno()
        self.input_fd = process.stdin.fileno()
        os.set_blocking(self.input_fd, False)
        self.buffer = bytearray()
        self.timeout = timeout
        self.line_limit = line_limit

    def read_more(self, deadline):
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([self.fd], [], [], remaining)[0]:
            raise TimeoutError("child receipt deadline")
        data = os.read(self.fd, 65536)
        if not data:
            raise RuntimeError(f"unexpected child EOF: {self.process.poll()}")
        self.buffer.extend(data)

    def line(self):
        deadline = time.monotonic() + self.timeout
        while b"\n" not in self.buffer:
            require(len(self.buffer) <= self.line_limit, "overlong receipt")
            self.read_more(deadline)
        end = self.buffer.index(10)
        require(end <= self.line_limit, "overlong receipt")
        line = bytes(self.buffer[:end]).decode()
        del self.buffer[:end + 1]
        return line.split()

    def exact(self, count):
        require(count >= 0, "invalid capture size")
        deadline = time.monotonic() + self.timeout
        while len(self.buffer) < count:
            self.read_more(deadline)
        result = bytes(self.buffer[:count])
        del self.buffer[:count]
        return result

    def send(self, data):
        deadline = time.monotonic() + self.timeout
        remaining = memoryview(data)
        while remaining:
            timeout = deadline - time.monotonic()
            if timeout <= 0 or not select.select([], [self.input_fd], [], timeout)[1]:
                raise TimeoutError("child input deadline")
            try:
                written = os.write(self.input_fd, remaining[:65536])
            except BlockingIOError:
                continue
            require(written > 0, "child input closed")
            remaining = remaining[written:]

    def stage(self, name, pid):
        fields = self.line()
        require(len(fields) == 7 and fields[0] == name, f"bad stage: {fields}")
        return {"alloc": dict(zip(FIELDS, map(int, fields[1:]))),
                "proc": sample(pid) if pid is not None else None}


def wait(fn, desc, seconds=10):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        result = fn()
        if result:
            return result
        time.sleep(0.01)
    raise RuntimeError(desc)


def stop(process):
    """Retire only a child launched in its own process group."""
    if process.poll() is not None:
        return
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.wait(timeout=5)


def run(binary, backend, scenario, cpu, memory, output, *,
        rounds, extent, command=b"", source=None, args=(), env=None):
    """Run a finite workload using the shared lifecycle protocol."""
    with (output / "stderr.log").open("ab") as stderr:
        process = subprocess.Popen(
            ["taskset", "-c", str(cpu), str(binary), *args],
            env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr,
            bufsize=0, start_new_session=True,
        )
        pipe = Pipe(process, timeout=60, line_limit=512)
        stages, active = {}, []

        def stage(name):
            row = pipe.stage(name, process.pid)
            stages[name] = {"allocator": row["alloc"], "memory": row["proc"]}

        try:
            stage("cold")
            pipe.send(command)
            if source is not None:
                pipe.send(source.read_bytes())
            stage("ready")
            pipe.send(b"w")
            stage("warm")
            idle = None
            if memory:
                before = stat(process.pid)
                time.sleep(1)
                after = stat(process.pid)
                idle = {key: after[key] - before[key]
                        for key in ("user_ticks", "system_ticks", "minor_faults", "major_faults")}
            pipe.send(b"r")
            if memory:
                deadline = time.monotonic() + 60
                while not select.select([pipe.fd], [], [], 0.05)[0]:
                    if time.monotonic() >= deadline:
                        raise TimeoutError("active memory sampling deadline")
                    active.append(sample(process.pid))
            line = pipe.line()
            require(len(line) == 4 and line[0] == "timing", f"bad timing: {line}")
            actual_rounds, cpu_ns, wall_ns = map(int, line[1:])
            require(actual_rounds == rounds, "workload round count changed")
            require(cpu_ns > 0 and wall_ns > 0, "invalid timing")
            stage("post")
            pipe.send(b"p")
            width, height = extent
            frame = pipe.exact(width * height * 4)
            pipe.send(b"d")
            stage("released")
            pipe.send(b"q")
            require(process.wait(timeout=10) == 0, "benchmark child failed")
            released = stages["released"]["allocator"]
            require(released["live_bytes"] == 0, "tracked allocation leak")
            require(released["allocations"] == released["frees"], "tracked allocation imbalance")
            result = {
                "backend": backend, "scenario": scenario, "memory_run": memory,
                "rounds": rounds, "cpu_ns": cpu_ns, "wall_ns": wall_ns,
                "cpu_ns_per_frame": cpu_ns / rounds, "wall_ns_per_frame": wall_ns / rounds,
                "stages": stages, "active_samples": active, "idle_delta": idle,
                "frame_sha256": hashlib.sha256(frame).hexdigest(),
            }
            if memory:
                (output / f"{backend}-{scenario}.xrgb").write_bytes(frame)
            return result
        finally:
            stop(process)
            process.stdin.close()
            process.stdout.close()


def cpu_core(cpu):
    base = Path(f"/sys/devices/system/cpu/cpu{cpu}/topology")
    try:
        return ((base / "physical_package_id").read_text().strip(),
                (base / "core_id").read_text().strip())
    except OSError:
        return None


def choose_affinity(args):
    allowed = sorted(os.sched_getaffinity(0))
    cpu = args.cpu if args.cpu is not None else allowed[-1]
    require(cpu in allowed, f"benchmark CPU {cpu} outside allowed affinity {allowed}")
    if args.controller_cpu is None:
        different = [n for n in allowed if n != cpu and cpu_core(n) != cpu_core(cpu)]
        controller = next(iter(different or [n for n in allowed if n != cpu]), cpu)
    else:
        controller = args.controller_cpu
    require(controller in allowed, f"controller CPU {controller} outside allowed affinity {allowed}")
    return allowed, cpu, controller
