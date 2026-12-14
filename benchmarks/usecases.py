"""Use-case benchmarks: FastPath against pathlib.Path for the workloads fastpath targets.

pytest
    The path work of collecting a test suite: build paths from a walk, pick test
    files by name, compute node ids relative to the rootdir, find the conftest.py
    files above each test file, dedupe and sort, derive cache file names.

backup
    Assessing two snapshots of a large tree: ingest every file of both, key them
    relative to their snapshot root, diff the snapshots, count files per directory,
    histogram suffixes, render a sorted report of what changed. Memory is reported
    as bytes retained per path after the input strings are dropped.

Trees are generated deterministically, so runs are comparable across machines;
--root uses a real directory instead (for backup, snapshot B is derived from it).
No filesystem calls are timed. Each implementation runs in its own process with
the garbage collector enabled.

    python benchmarks/usecases.py [--scenario pytest|backup|all] [--files N] [--root DIR]
"""

from __future__ import annotations

import argparse
from collections import Counter
from collections.abc import Callable
import gc
import json
import os
import random
import subprocess
import sys
import time
import tracemalloc
from typing import Any


IMPLEMENTATIONS = ("pathlib", "fastpath", "fastpath-nocache")
LABELS = {
    "pathlib": "pathlib.Path",
    "fastpath": "FastPath",
    "fastpath-nocache": "FastPath, cache_strings=False",
}

Walk = list[tuple[str, list[str]]]


def path_factory(impl: str) -> Callable[[str], Any]:
    """A fresh constructor per run, so FastPath never starts from a warm allocator."""
    if impl == "pathlib":
        from pathlib import Path

        return Path
    from fastpath import FastPath
    from fastpath import PathAllocator

    allocator = PathAllocator(cache_strings=impl != "fastpath-nocache")
    return lambda s: FastPath(s, allocator=allocator)


# ----------------------------------------------------------------------------
# Tree generation
# ----------------------------------------------------------------------------


def generate_tree(
    rng: random.Random,
    root: str,
    n_files: int,
    dir_names: list[str],
    file_names: list[str],
    extensions: list[str],
    fanout: float,
    files_per_dir: float,
    max_depth: int,
) -> Walk:
    """A depth-first walk, (dirpath, filenames), of about n_files files.

    Names mix a shared vocabulary (repeated across directories, as in real trees)
    with unique names.
    """
    walk: Walk = []
    counter = 0
    stack = [(root, 0)]
    while stack and counter < n_files:
        dirpath, depth = stack.pop()
        files: list[str] = []
        for _ in range(max(0, int(rng.expovariate(1 / files_per_dir)))):
            counter += 1
            if rng.random() < 0.3:
                files.append(rng.choice(file_names))
            else:
                files.append(f"{rng.choice(dir_names)}_{counter}{rng.choice(extensions)}")
        walk.append((dirpath, sorted(set(files))))
        if depth < max_depth:
            subdirs = {
                rng.choice(dir_names) if rng.random() < 0.5 else f"d{counter}_{i}"
                for i in range(max(1 if depth < 2 else 0, int(rng.expovariate(1 / fanout))))
            }
            stack.extend((f"{dirpath}/{name}", depth + 1) for name in sorted(subdirs, reverse=True))
        if not stack and counter < n_files:
            stack.append((f"{root}/more{counter}", 1))
    return walk


def real_tree(root: str) -> Walk:
    return [(dirpath, sorted(files)) for dirpath, _, files in os.walk(root)]


def pytest_tree(files: int, root_dir: str | None) -> tuple[str, Walk]:
    if root_dir:
        return root_dir, real_tree(root_dir)
    rng = random.Random(1)
    root = "/home/dev/project"
    walk = generate_tree(
        rng,
        root,
        files,
        dir_names=[
            "src",
            "tests",
            "unit",
            "integration",
            "fixtures",
            "plugins",
            "utils",
            "core",
            "api",
        ],
        file_names=["__init__.py", "conftest.py", "README.md", "pyproject.toml", "data.json"],
        extensions=[".py", ".py", ".py", ".txt", ".json", ".cfg"],
        fanout=3,
        files_per_dir=8,
        max_depth=6,
    )
    # Give test modules pytest's default naming, as a real suite has.
    named: Walk = []
    for dirpath, names in walk:
        named.append(
            (
                dirpath,
                [
                    f"test_{n}"
                    if n.endswith(".py")
                    and "/tests" in dirpath
                    and not n.startswith(("__", "conftest"))
                    else n
                    for n in names
                ],
            )
        )
    return root, named


def backup_trees(files: int, root_dir: str | None) -> tuple[str, Walk, str, Walk]:
    """Snapshot A, and snapshot B with 2% of files removed and 2% added."""
    rng = random.Random(2)
    if root_dir:
        base = real_tree(root_dir)
        prefix_len = len(root_dir.rstrip("/"))
        base = [("/home" + d[prefix_len:], f) for d, f in base]
    else:
        base = generate_tree(
            rng,
            "/home",
            files,
            dir_names=[
                "user",
                "docs",
                "photos",
                "2024",
                "2025",
                "src",
                ".cache",
                "music",
                "projects",
                "node_modules",
                ".git",
                "objects",
            ],
            file_names=[
                "README.md",
                "index.html",
                "package.json",
                "config",
                "Makefile",
                ".gitignore",
                "thumbs.db",
            ],
            extensions=[".jpg", ".txt", ".py", ".js", ".json", ".pdf", ".mp3", ""],
            fanout=3.5,
            files_per_dir=12,
            max_depth=9,
        )
    root_a, root_b = "/backups/2026-12-01", "/backups/2026-12-08"
    walk_a = [(root_a + d, names) for d, names in base]
    walk_b: Walk = []
    for d, names in base:
        kept = [n for n in names if rng.random() >= 0.02]
        kept += [f"new_{i}_{n}" for i, n in enumerate(names) if rng.random() < 0.02]
        walk_b.append((root_b + d, sorted(kept)))
    return root_a, walk_a, root_b, walk_b


# ----------------------------------------------------------------------------
# Scenarios: each returns {step: seconds} and leaves counts for sanity checks
# ----------------------------------------------------------------------------


class Timer:
    def __init__(self) -> None:
        self.steps: dict[str, float] = {}

    def __call__(self, name: str, fn: Callable[[], Any]) -> Any:
        t0 = time.perf_counter()
        result = fn()
        self.steps[name] = time.perf_counter() - t0
        return result


def run_pytest(
    make: Callable[[str], Any], root: str, walk: Walk
) -> tuple[dict[str, float], dict[str, int]]:
    timer = Timer()
    rootpath = make(root)
    paths = timer(
        "collect: build paths from walk",
        lambda: [make(f"{d}/{n}") for d, names in walk for n in names],
    )
    tests = timer(
        "select test_*.py by name/suffix",
        lambda: [p for p in paths if p.suffix == ".py" and p.name.startswith("test_")],
    )
    timer(
        "node ids: str(relative_to(rootdir))", lambda: [str(p.relative_to(rootpath)) for p in tests]
    )
    conftest_dirs = {p.parent for p in paths if p.name == "conftest.py"}

    def conftests_for_each() -> list[list[Any]]:
        found = []
        for p in tests:
            mine = []
            for parent in p.parents:
                if parent in conftest_dirs:
                    mine.append(parent)
                if parent == rootpath:
                    break
            found.append(mine)
        return found

    timer("conftest lookup via parents + set", conftests_for_each)
    timer(
        "is_relative_to(rootdir) filter", lambda: [p for p in paths if p.is_relative_to(rootpath)]
    )
    timer("dedupe and sort", lambda: sorted(set(paths)))
    timer("cache names: with_suffix + str", lambda: [str(p.with_suffix(".pyc")) for p in tests])
    return timer.steps, {
        "paths": len(paths),
        "tests": len(tests),
        "conftest dirs": len(conftest_dirs),
    }


def run_backup(
    make: Callable[[str], Any], root_a: str, walk_a: Walk, root_b: str, walk_b: Walk
) -> tuple[dict[str, float], dict[str, int]]:
    timer = Timer()
    strings_a = [f"{d}/{n}" for d, names in walk_a for n in names]
    strings_b = [f"{d}/{n}" for d, names in walk_b for n in names]
    snap_a = timer("ingest snapshot A", lambda: [make(s) for s in strings_a])
    snap_b = timer("ingest snapshot B", lambda: [make(s) for s in strings_b])
    base_a, base_b = make(root_a), make(root_b)
    keys_a = timer(
        "key A: relative_to(snapshot root)", lambda: [p.relative_to(base_a) for p in snap_a]
    )
    keys_b = timer(
        "key B: relative_to(snapshot root)", lambda: [p.relative_to(base_b) for p in snap_b]
    )
    set_a, set_b = timer("diff: build sets", lambda: (set(keys_a), set(keys_b)))
    added, removed = timer("diff: set differences", lambda: (set_b - set_a, set_a - set_b))
    timer("files per directory: Counter(parent)", lambda: Counter(k.parent for k in keys_b))
    timer("suffix histogram: Counter(suffix)", lambda: Counter(k.suffix for k in keys_b))
    timer("report: sorted str of changes", lambda: sorted(str(k) for k in added | removed))
    return timer.steps, {
        "paths": len(snap_a) + len(snap_b),
        "added": len(added),
        "removed": len(removed),
    }


def backup_memory(
    make: Callable[[str], Any], root_a: str, walk_a: Walk, root_b: str, walk_b: Walk
) -> tuple[float, float]:
    """Bytes per path retained by both snapshots once the input strings are gone.

    Second value: the same with the relative keys kept alongside.
    """
    gc.collect()
    tracemalloc.start()
    snapshots = []
    n = 0
    for walk in (walk_a, walk_b):
        strings = [f"{d}/{name}" for d, names in walk for name in names]
        n += len(strings)
        snapshots.append([make(s) for s in strings])
        del strings
    gc.collect()
    snapshot_bytes = tracemalloc.get_traced_memory()[0]
    keys = [
        [p.relative_to(base) for p in snapshot]
        for snapshot, base in zip(snapshots, (make(root_a), make(root_b)))
    ]
    gc.collect()
    with_keys = tracemalloc.get_traced_memory()[0]
    tracemalloc.stop()
    del keys
    return snapshot_bytes / n, with_keys / n


# ----------------------------------------------------------------------------
# Driver
# ----------------------------------------------------------------------------


def child(args: argparse.Namespace) -> None:
    make = path_factory(args.impl)
    if args.scenario == "pytest":
        root, walk = pytest_tree(args.files, args.root)
        best: dict[str, float] = {}
        counts: dict[str, int] = {}
        for _ in range(args.repeat):
            steps, counts = run_pytest(path_factory(args.impl), root, walk)
            best = {k: min(v, best.get(k, v)) for k, v in steps.items()}
        print(json.dumps({"steps": best, "counts": counts}))
    elif args.mode == "memory":
        retained, with_keys = backup_memory(make, *backup_trees(args.files, args.root))
        print(json.dumps({"retained": retained, "with_keys": with_keys}))
    else:
        steps, counts = run_backup(make, *backup_trees(args.files, args.root))
        print(json.dumps({"steps": steps, "counts": counts}))


def run_child(
    scenario: str, impl: str, args: argparse.Namespace, mode: str = "time"
) -> dict[str, Any]:
    cmd = [
        sys.executable,
        __file__,
        "--child",
        "--scenario",
        scenario,
        "--impl",
        impl,
        "--mode",
        mode,
    ]
    cmd += ["--repeat", str(args.repeat)]
    if args.files:
        cmd += ["--files", str(args.files)]
    if args.root:
        cmd += ["--root", args.root]
    out = subprocess.run(cmd, check=True, capture_output=True, text=True).stdout
    return json.loads(out)  # type: ignore[no-any-return]


def report(scenario: str, args: argparse.Namespace) -> None:
    results = {impl: run_child(scenario, impl, args) for impl in IMPLEMENTATIONS}
    counts = results["pathlib"]["counts"]
    for impl in IMPLEMENTATIONS[1:]:
        if results[impl]["counts"] != counts:
            raise SystemExit(
                f"{scenario}: {impl} disagrees with pathlib: {results[impl]['counts']} != {counts}"
            )
    print(f"\n## {scenario}: " + ", ".join(f"{v:,} {k}" for k, v in counts.items()))
    print()
    header = "| step | " + " | ".join(LABELS[i] for i in IMPLEMENTATIONS) + " |"
    print(header)
    print("|" + "---|" * (len(IMPLEMENTATIONS) + 1))
    steps = list(results["pathlib"]["steps"])
    totals = dict.fromkeys(IMPLEMENTATIONS, 0.0)
    for step in [*steps, "total"]:
        cells = []
        for impl in IMPLEMENTATIONS:
            if step == "total":
                value = totals[impl]
            else:
                value = results[impl]["steps"][step]
                totals[impl] += value
            base = totals["pathlib"] if step == "total" else results["pathlib"]["steps"][step]
            ratio = "" if impl == "pathlib" else f" ({value / base:.2f}x)"
            cells.append(f"{value * 1e3:,.1f} ms{ratio}")
        label = f"**{step}**" if step == "total" else step
        print(f"| {label} | " + " | ".join(cells) + " |")
    if scenario == "backup":
        mem = {impl: run_child(scenario, impl, args, mode="memory") for impl in IMPLEMENTATIONS}
        print()
        print(
            "| retained memory, bytes per path | "
            + " | ".join(LABELS[i] for i in IMPLEMENTATIONS)
            + " |"
        )
        print("|" + "---|" * (len(IMPLEMENTATIONS) + 1))
        for key, label in (
            ("retained", "both snapshots"),
            ("with_keys", "snapshots + relative keys"),
        ):
            print(
                f"| {label} | " + " | ".join(f"{mem[i][key]:.0f}" for i in IMPLEMENTATIONS) + " |"
            )


def main() -> None:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--scenario", choices=["pytest", "backup", "all"], default="all")
    parser.add_argument(
        "--files",
        type=int,
        default=0,
        help="files per tree (pytest: 20000, backup: 250000 per snapshot)",
    )
    parser.add_argument("--root", help="use this real directory instead of a generated tree")
    parser.add_argument("--repeat", type=int, default=3, help="pytest scenario: best of N runs")
    parser.add_argument("--child", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--impl", choices=IMPLEMENTATIONS, help=argparse.SUPPRESS)
    parser.add_argument("--mode", default="time", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.child:
        args.files = args.files or (20_000 if args.scenario == "pytest" else 250_000)
        child(args)
        return
    print(
        f"Python {sys.version.split()[0]}; times are wall clock with GC enabled; ratios are against pathlib.Path"
    )
    for scenario in ("pytest", "backup") if args.scenario == "all" else (args.scenario,):
        report(scenario, args)


if __name__ == "__main__":
    main()
