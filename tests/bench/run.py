#!/usr/bin/env python3
"""Compare Common Lisp applications on Linux."""

import argparse
from contextlib import suppress
import csv
import os
from pathlib import Path
import platform
import select
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time

from prepare import HERE, WORK, prepare, workspace


BENCHMARKS = HERE / "benchmarks"
LISPS = {
    "miser": (["miser", "-i", "-e", "(miser-ext:disable-debugger)"], "-l"),
    "sbcl": (["sbcl", "--noinform", "--no-sysinit", "--no-userinit", "--disable-debugger"], "--load"),
    "ccl": ([shutil.which("ccl") or "lx86cl64", "--no-init", "--batch", "--quiet"], "--load"),
    "clisp": (["clisp", "-ansi", "-q", "-q", "-norc", "-on-error", "exit"], "-i"),
    "ecl": (["ecl", "-norc"], "-load"),
}
SUITE = ("idle", "log", "compression", "imago", "fft", "reals", "sudoku",
         "mallet", "maxima", "compile-coalton", "load-coalton")


class Unsupported(Exception):
    """The host lacks a feature required by this application."""


def build_miser(directory):
    """Build exactly the revision reported, independent of local edits and old binaries."""
    # A Windows-managed worktree has an absolute Windows gitdir, even in WSL.
    root = HERE.parents[1]
    gitfile = root / ".git"
    git = "git"
    if gitfile.is_file() and os.environ.get("WSL_DISTRO_NAME"):
        location = gitfile.read_text()
        if ":/" in location or ":\\" in location:
            git = "git.exe"
    revision = subprocess.check_output([git, "rev-parse", "--verify", "HEAD"], cwd=root,
                                       text=True).strip()
    print(f"Building Miser {revision[:7]} from committed sources", flush=True)
    archive = subprocess.check_output([git, "archive", revision, "Makefile", "src", "tools"],
                                      cwd=root)
    subprocess.run(["tar", "-xf", "-"], cwd=directory, input=archive, check=True)
    subprocess.run(["make", "-s", "release", f"MISER_VERSION={revision}"],
                   cwd=directory, check=True)
    binary = directory / "build" / "miser"
    if subprocess.check_output([binary, "--version"], text=True).strip() != f"miser {revision}":
        raise RuntimeError("Miser build does not match the requested revision")
    return revision


def platform_name():
    machine = platform.machine().replace("x86_64", "x86-64")
    suffix = " (WSL2)" if "wsl2" in platform.release().lower() else ""
    return f"{platform.system()} {machine}{suffix}"


def kib(pid, file, field):
    path = Path("/proc") / str(pid) / file
    for line in path.read_text().splitlines():
        if line.startswith(field):
            return int(line.split()[1])
    raise RuntimeError(f"No {field} in {path}")


class PhaseTimeout(Exception):
    def __init__(self, phase):
        self.phase = phase


def receive(child, output, marker, deadline, phase):
    pending = b""
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([child.stdout], [], [], remaining)[0]:
            raise PhaseTimeout(phase)
        chunk = os.read(child.stdout.fileno(), 65536)
        received = time.monotonic()
        if not chunk:
            raise RuntimeError(f"Lisp exited during {phase}")
        output.write(chunk)
        *lines, pending = (pending + chunk).split(b"\n")
        for line in lines:
            if line.startswith(marker):
                return received, line[len(marker):].decode().strip()


def invoke(command, root, env, log, timeout, *, setup=False, idle=False):
    collect = (BENCHMARKS / "idle/run.lisp").read_bytes() + b"\n"
    with log.open("ab") as output:
        start = time.monotonic()
        with subprocess.Popen(command, cwd=root, env=env, start_new_session=True,
                              stdin=subprocess.PIPE, stdout=output if setup else subprocess.PIPE,
                              stderr=subprocess.STDOUT) as child:
            try:
                if setup:
                    child.stdin.close()
                    try:
                        code = child.wait(timeout=timeout)
                    except subprocess.TimeoutExpired as error:
                        raise PhaseTimeout("setup") from error
                    if code == 77:
                        raise Unsupported
                    if code:
                        raise RuntimeError("Preparation failed")
                    return
                # The child waits at each boundary. Never queue GC before the
                # parent has timed the first response or the end of the workload.
                if idle:
                    child.stdin.write(b'(progn (terpri) (write-line "BENCH-READY") (finish-output) (values))\n')
                    child.stdin.flush()
                end, _ = receive(child, output, b"BENCH-READY", start + timeout,
                                 "execution" if idle else "setup")
                if not idle:
                    start = time.monotonic()
                    child.stdin.write(b"GO\n")
                    child.stdin.flush()
                    end, _ = receive(child, output, b"BENCH-DONE", start + timeout, "execution")
                elapsed = end - start
                if elapsed <= 0:
                    raise RuntimeError("Nonpositive elapsed time")
                before = kib(child.pid, "smaps_rollup", "Rss:")
                child.stdin.write(collect)
                child.stdin.flush()
                _, version = receive(child, output, b"BENCH-IDLE ", time.monotonic() + timeout, "idle")
                time.sleep(1)
                rss = kib(child.pid, "smaps_rollup", "Rss:")
                hwm = kib(child.pid, "status", "VmHWM:")
                # Linux batches RSS accounting. Either exact sample can exceed VmHWM.
                peak = max(before, hwm, rss)
                tail, _ = child.communicate(timeout=10)
                output.write(tail)
                output.write(f"\nBENCH-RSS before_gc={before} idle={rss} hwm={hwm} KiB\n".encode())
                if child.returncode:
                    raise RuntimeError("Lisp failed on exit")
                return version.partition(" (built on ")[0], elapsed, peak, rss
            finally:
                if child.poll() is None:
                    # ECL may still be running an external C compiler.
                    with suppress(ProcessLookupError):
                        os.killpg(child.pid, signal.SIGKILL)


def cache_stamps(cache):
    return {p: p.stat().st_mtime_ns for p in cache.rglob("*") if p.is_file()}


def benchmark(implementation, name, runs, timeout, caches, log):
    root = workspace(implementation)
    root.mkdir(exist_ok=True)
    deps = prepare(name, implementation)
    driver = BENCHMARKS / name / "run.lisp"
    idle = name == "idle"
    cold = name == "compile-coalton"
    cached = name == "load-coalton"
    cache = caches / name
    command, load = LISPS[implementation]
    if implementation == "miser":
        command = [caches / "build/miser", *command[1:]]
    env = os.environ.copy()
    if not idle:
        command = [*command, load, HERE / "measure.lisp"]
        seed = cached and not cache.exists()
        cache.mkdir(exist_ok=True)
        env.update(BENCH_NAME=name, BENCH_DRIVER=str(driver), BENCH_CACHE=f"{cache}/",
                   BENCH_DEPS=" ".join(deps), BENCH_TOOLS=f"{caches}/",
                   BENCH_MODE="seed" if seed else "prepare")
        print("  Preparing compiled files", flush=True)
        invoke(command, root, env, log, timeout, setup=True)
    if cached:
        before = cache_stamps(cache)
        if not before:
            raise RuntimeError("Coalton's compiled-file cache is empty")
    samples = []
    for i in range(runs):
        print(f"  Run {i + 1}/{runs}", flush=True)
        if cold:
            cache = caches / f"{name}-{i}"
            cache.mkdir()
        env.update(BENCH_CACHE=f"{cache}/", BENCH_MODE="run")
        version, *sample = invoke(command, root, env, log, timeout, idle=idle)
        if cold and not cache_stamps(cache):
            raise RuntimeError("Cold build produced no files in its private cache")
        if cached and before != cache_stamps(cache):
            raise RuntimeError("Cached load recompiled files")
        samples.append(sample)
        seconds, peak, rss = sample
        print(f"    {seconds:.4f} s, peak {peak / 1024:.2f} MiB, idle {rss / 1024:.2f} MiB", flush=True)
    # A successful cold build can seed the cached load, never another cold run.
    if cold and not (caches / "load-coalton").exists():
        cache.rename(caches / "load-coalton")
    medians = [statistics.median(column) for column in zip(*samples)]
    return [version, runs, *medians]


def result(impl, name, args, caches):
    print(f"{impl} / {name}:", flush=True)
    executable = LISPS[impl][0][0]
    log = WORK / f"{impl}-{name}.log"
    if impl != "miser" and not shutil.which(executable):
        print(f"  Not executable: {executable}", flush=True)
        return "unavailable", None
    try:
        log.write_bytes(b"")
        return "ok", benchmark(impl, name, args.runs, args.timeout, caches, log)
    except Unsupported:
        print(f"  Unsupported; see {log}", flush=True)
        return "unsupported", None
    except PhaseTimeout as error:
        print(f"  {error.phase} timed out after {args.timeout} s; see {log}", flush=True)
        return f"{error.phase}-timeout", None
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"  FAILED: {error}; see {log}", flush=True)
        return "failed", None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lisp", action="append", choices=[*LISPS, "all"],
                        help="repeat to compare implementations (default: miser)")
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--timeout", type=int, default=300, help="seconds per phase")
    parser.add_argument("names", nargs="*", metavar="NAME", help=", ".join(SUITE))
    args = parser.parse_args()
    if args.runs < 1 or args.timeout < 1:
        parser.error("--runs and --timeout must be positive")
    for name in args.names:
        if name not in SUITE or args.names.count(name) > 1:
            parser.error(f"Unknown or repeated benchmark: {name}")
    if not Path("/proc/self/smaps_rollup").exists():
        parser.error("Linux with /proc/PID/smaps_rollup is required.")
    selected = args.lisp or ["miser"]
    implementations = LISPS if "all" in selected else dict.fromkeys(selected)
    system = platform_name()
    os.environ.pop("MISER_PRELOAD", None)
    WORK.mkdir(parents=True, exist_ok=True)
    failed = False
    results = WORK / "results.tsv"
    with results.open("w") as output:
        table = csv.writer(output, delimiter="\t", lineterminator="\n")
        table.writerow(["implementation", "benchmark", "status", "version", "runs",
                        "seconds", "peak_kib", "idle_kib", "timeout_seconds",
                        "miser_commit", "platform"])
        for impl in implementations:
            cold_status = None
            with tempfile.TemporaryDirectory(prefix="miser-bench-") as directory:
                caches = Path(directory)
                try:
                    revision = build_miser(caches) if impl == "miser" else ""
                except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
                    parser.error(f"Cannot build the selected Miser revision: {error}")
                for name in args.names or SUITE:
                    if name == "load-coalton" and cold_status not in (None, "ok", "unsupported", "unavailable"):
                        print(f"{impl} / {name}: blocked by compile-coalton", flush=True)
                        status, values = "blocked", None
                    else:
                        status, values = result(impl, name, args, caches)
                    if name == "compile-coalton":
                        cold_status = status
                    failed |= status != "ok"
                    table.writerow([impl, name, status, *(values or [""] * 5), args.timeout,
                                    revision, system])
                    output.flush()
    print(f"\nMedians: {results}")
    print(results.read_text(), end="")
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
