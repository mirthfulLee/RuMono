#!/usr/bin/env python3

import argparse
import csv
import json
import os
from datetime import datetime, timezone
from pathlib import Path
from typing import Dict, List, Optional


PHASES = ("gen", "build", "fuzz")


def list_crate_dirs(crates_dir: Path) -> List[Path]:
    crates: List[Path] = []
    for item in sorted(crates_dir.iterdir()):
        if item.is_dir() and (item / "Cargo.toml").is_file():
            crates.append(item)
    return crates


def read_text(path: Path) -> Optional[str]:
    if not path.is_file():
        return None
    return path.read_text(encoding="utf-8", errors="replace").strip()


def read_phase_status(run_log_dir: Optional[Path], crate_name: str, phase: str) -> str:
    if run_log_dir is None:
        return "NA"
    value = read_text(run_log_dir / crate_name / f"{phase}.exit")
    if value is None or value == "":
        return "NA"
    return value


def read_phase_duration(run_log_dir: Optional[Path], crate_name: str, phase: str) -> str:
    if run_log_dir is None:
        return "NA"
    value = read_text(run_log_dir / crate_name / f"{phase}.duration_sec")
    if value is None or value == "":
        return "NA"
    return value


def read_phase_cpu_time(run_log_dir: Optional[Path], crate_name: str, phase: str) -> str:
    if run_log_dir is None:
        return "NA"
    value = read_text(run_log_dir / crate_name / f"{phase}.cpu_time_sec")
    if value is None or value == "":
        return "NA"
    return value


def is_failed_phase(status: str) -> bool:
    if status in {"NA", "DISABLED", "SKIPPED"}:
        return False
    try:
        return int(status) != 0
    except ValueError:
        return False


def is_success_phase(status: str) -> bool:
    try:
        return int(status) == 0
    except ValueError:
        return False


def parse_float(value: object) -> float:
    try:
        return float(str(value))
    except (TypeError, ValueError):
        return 0.0


def parse_statistics_file(statistics_file: Path) -> Dict[str, object]:
    parsed: Dict[str, object] = {
        "reported_minutes": None,
        "reported_crashes": None,
        "reported_crash_targets": None,
        "reported_details": "",
    }
    if not statistics_file.is_file():
        return parsed

    lines = [line.strip("\n") for line in statistics_file.read_text(encoding="utf-8", errors="replace").splitlines()]
    data_lines = [line for line in lines if line.strip() and not line.startswith("time\t")]
    if not data_lines:
        return parsed

    last = data_lines[-1]
    parts = last.split("\t")
    if len(parts) < 4:
        return parsed

    try:
        parsed["reported_minutes"] = int(parts[0])
    except ValueError:
        parsed["reported_minutes"] = None
    try:
        parsed["reported_crashes"] = int(parts[1])
    except ValueError:
        parsed["reported_crashes"] = None
    try:
        parsed["reported_crash_targets"] = int(parts[2])
    except ValueError:
        parsed["reported_crash_targets"] = None

    parsed["reported_details"] = parts[3].strip()
    return parsed


def collect_built_target_candidates(build_root: Path) -> set[str]:
    built: set[str] = set()
    if not build_root.is_dir():
        return built

    patterns = ("**/target/debug/*", "**/target/debug/deps/*")
    for pattern in patterns:
        for path in build_root.glob(pattern):
            if not path.is_file() or not os.access(path, os.X_OK):
                continue
            name = path.name
            if name.endswith(".exe"):
                name = name[: -len(".exe")]
            built.add(name)
            if "-" in name:
                built.add(name.split("-", 1)[0])
    return built


def collect_for_crate(crate_dir: Path, run_log_dir: Optional[Path]) -> Dict[str, object]:
    crate_name = crate_dir.name
    fuzz_target_dir = crate_dir / "fuzz_target"
    test_files_dir = fuzz_target_dir / "test_files"
    build_root_dir = fuzz_target_dir / "build"
    out_dir = fuzz_target_dir / "out"
    statistics_file = fuzz_target_dir / "statistics"

    targets = sorted(
        file.stem for file in test_files_dir.glob("*.rs") if file.is_file()
    )

    built_targets = 0
    fuzzed_targets = 0
    crash_targets = 0
    crash_files = 0
    crash_breakdown: Dict[str, int] = {}

    built_target_candidates = collect_built_target_candidates(build_root_dir)

    for target in targets:
        if target in built_target_candidates:
            built_targets += 1

        target_out_dir = out_dir / target
        if target_out_dir.is_dir():
            fuzzed_targets += 1

        crash_dir = target_out_dir / "default" / "crashes"
        if crash_dir.is_dir():
            crashes = [
                entry
                for entry in crash_dir.iterdir()
                if entry.is_file() and entry.name != "README.txt"
            ]
            crash_count = len(crashes)
            if crash_count > 0:
                crash_targets += 1
                crash_files += crash_count
                crash_breakdown[target] = crash_count

    stats = parse_statistics_file(statistics_file)

    row: Dict[str, object] = {
        "crate": crate_name,
        "crate_dir": str(crate_dir),
        "generated_targets": len(targets),
        "built_targets": built_targets,
        "fuzzed_targets": fuzzed_targets,
        "crash_targets": crash_targets,
        "crash_files": crash_files,
        "reported_minutes": stats["reported_minutes"],
        "reported_crashes": stats["reported_crashes"],
        "reported_crash_targets": stats["reported_crash_targets"],
        "reported_details": stats["reported_details"],
        "crash_breakdown": ";".join(
            f"{name}:{count}" for name, count in sorted(crash_breakdown.items())
        ),
    }

    for phase in PHASES:
        row[f"{phase}_status"] = read_phase_status(run_log_dir, crate_name, phase)
        row[f"{phase}_duration_sec"] = read_phase_duration(run_log_dir, crate_name, phase)
        row[f"{phase}_cpu_time_sec"] = read_phase_cpu_time(run_log_dir, crate_name, phase)

    build_artifact_mismatch = int(len(targets) > 0 and built_targets < len(targets))
    status_artifact_mismatch = int(
        build_artifact_mismatch == 1 and is_success_phase(str(row["build_status"]))
    )
    row["build_artifact_mismatch"] = build_artifact_mismatch
    row["status_artifact_mismatch"] = status_artifact_mismatch

    return row


def compute_summary(rows: List[Dict[str, object]]) -> Dict[str, object]:
    crates_with_crashes = sum(1 for row in rows if int(row["crash_files"]) > 0)
    crates_with_build_artifact_mismatch = sum(
        1 for row in rows if int(row["build_artifact_mismatch"]) > 0
    )
    crates_with_status_artifact_mismatch = sum(
        1 for row in rows if int(row["status_artifact_mismatch"]) > 0
    )
    crates_with_failures = 0
    for row in rows:
        failed = any(is_failed_phase(str(row[f"{phase}_status"])) for phase in PHASES)
        if failed:
            crates_with_failures += 1

    return {
        "crates_total": len(rows),
        "generated_targets_total": sum(int(row["generated_targets"]) for row in rows),
        "built_targets_total": sum(int(row["built_targets"]) for row in rows),
        "fuzzed_targets_total": sum(int(row["fuzzed_targets"]) for row in rows),
        "gen_cpu_time_sec_total": round(sum(parse_float(row["gen_cpu_time_sec"]) for row in rows), 6),
        "build_cpu_time_sec_total": round(sum(parse_float(row["build_cpu_time_sec"]) for row in rows), 6),
        "fuzz_cpu_time_sec_total": round(sum(parse_float(row["fuzz_cpu_time_sec"]) for row in rows), 6),
        "crash_targets_total": sum(int(row["crash_targets"]) for row in rows),
        "crash_files_total": sum(int(row["crash_files"]) for row in rows),
        "crates_with_crashes": crates_with_crashes,
        "crates_with_phase_failures": crates_with_failures,
        "crates_with_build_artifact_mismatch": crates_with_build_artifact_mismatch,
        "crates_with_status_artifact_mismatch": crates_with_status_artifact_mismatch,
    }


def write_csv(path: Path, rows: List[Dict[str, object]]) -> None:
    fieldnames = [
        "crate",
        "generated_targets",
        "built_targets",
        "fuzzed_targets",
        "crash_targets",
        "crash_files",
        "reported_minutes",
        "reported_crashes",
        "reported_crash_targets",
        "reported_details",
        "crash_breakdown",
        "build_artifact_mismatch",
        "status_artifact_mismatch",
        "gen_status",
        "build_status",
        "fuzz_status",
        "gen_duration_sec",
        "build_duration_sec",
        "fuzz_duration_sec",
        "gen_cpu_time_sec",
        "build_cpu_time_sec",
        "fuzz_cpu_time_sec",
        "crate_dir",
    ]
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=fieldnames)
        writer.writeheader()
        for row in rows:
            writer.writerow(row)


def write_json(path: Path, payload: Dict[str, object]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8") as handle:
        json.dump(payload, handle, indent=2, sort_keys=True)
        handle.write("\n")


def print_summary(rows: List[Dict[str, object]], summary: Dict[str, object]) -> None:
    print("RuMono batch summary")
    print(f"crates_total: {summary['crates_total']}")
    print(f"generated_targets_total: {summary['generated_targets_total']}")
    print(f"built_targets_total: {summary['built_targets_total']}")
    print(f"fuzzed_targets_total: {summary['fuzzed_targets_total']}")
    print(f"gen_cpu_time_sec_total: {summary['gen_cpu_time_sec_total']}")
    print(f"build_cpu_time_sec_total: {summary['build_cpu_time_sec_total']}")
    print(f"fuzz_cpu_time_sec_total: {summary['fuzz_cpu_time_sec_total']}")
    print(f"crash_targets_total: {summary['crash_targets_total']}")
    print(f"crash_files_total: {summary['crash_files_total']}")
    print(f"crates_with_crashes: {summary['crates_with_crashes']}")
    print(f"crates_with_phase_failures: {summary['crates_with_phase_failures']}")
    print(
        f"crates_with_build_artifact_mismatch: {summary['crates_with_build_artifact_mismatch']}"
    )
    print(
        f"crates_with_status_artifact_mismatch: {summary['crates_with_status_artifact_mismatch']}"
    )
    print("")
    print("Per crate:")
    for row in rows:
        print(
            f"{row['crate']}: targets={row['generated_targets']} "
            f"built={row['built_targets']} fuzzed={row['fuzzed_targets']} "
            f"cpu(gen/build/fuzz)={row['gen_cpu_time_sec']}/{row['build_cpu_time_sec']}/{row['fuzz_cpu_time_sec']} "
            f"crashes={row['crash_files']} ({row['crash_targets']} targets) "
            f"status(gen/build/fuzz)={row['gen_status']}/{row['build_status']}/{row['fuzz_status']} "
            f"mismatch(build/status)={row['build_artifact_mismatch']}/{row['status_artifact_mismatch']}"
        )


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Collect per-crate RuMono synthesis/fuzzing results."
    )
    parser.add_argument(
        "--crates-dir",
        default="crates",
        help="Directory containing crate subdirectories (default: crates).",
    )
    parser.add_argument(
        "--run-log-dir",
        default=None,
        help="Optional log root produced by scripts/rumono-batch.sh for phase statuses.",
    )
    parser.add_argument(
        "--output-csv",
        default=None,
        help="Optional output CSV path.",
    )
    parser.add_argument(
        "--output-json",
        default=None,
        help="Optional output JSON path.",
    )
    args = parser.parse_args()

    crates_dir = Path(args.crates_dir).resolve()
    if not crates_dir.is_dir():
        print(f"crates directory does not exist: {crates_dir}")
        return 1

    run_log_dir: Optional[Path] = None
    if args.run_log_dir:
        run_log_dir = Path(args.run_log_dir).resolve()

    crate_dirs = list_crate_dirs(crates_dir)
    if not crate_dirs:
        print(f"no crates found in {crates_dir}")
        return 1

    rows = [collect_for_crate(crate_dir, run_log_dir) for crate_dir in crate_dirs]
    summary = compute_summary(rows)
    payload = {
        "generated_at_utc": datetime.now(timezone.utc).isoformat(),
        "crates_dir": str(crates_dir),
        "run_log_dir": str(run_log_dir) if run_log_dir else None,
        "summary": summary,
        "crates": rows,
    }

    if args.output_csv:
        write_csv(Path(args.output_csv).resolve(), rows)
    if args.output_json:
        write_json(Path(args.output_json).resolve(), payload)

    print_summary(rows, summary)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
