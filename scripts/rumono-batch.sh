#!/usr/bin/env bash

set -u -o pipefail

usage() {
  cat <<'USAGE'
Batch-run RuMono for crates under a directory.

Usage:
  scripts/rumono-batch.sh [options]

Options:
  --stage <all|synth|fuzz>  Stage to run. Default: all
                            synth = rumono gen + rumono build
                            fuzz  = rumono fuzz
  --crates-dir <dir>        Crates root directory. Default: <repo>/crates
  --rumono-bin <path>       RuMono executable. Default: `rumono` in PATH, fallback <repo>/rumono/rumono
  --num-input <n>           Value for `rumono build --num-input`. Default: 500
  --loop-count <n>          Value for `rumono fuzz --loop-count`
  --timeout <sec>           Value for `rumono fuzz --timeout`
  --synth-timeout <sec>     Timeout for each synthesis phase command (gen/build) per crate. 0 disables timeout. Default: 0
  --synth-jobs <n>          Parallel workers for synthesis stage. Default: 1
  --cpu-list <list>         Optional CPU affinity list passed to `taskset -c`, e.g. `0-31`
  --log-root <dir>          Output directory for logs/results. Default: <repo>/logs/rumono_batch_<utc>
  --no-gen                  Skip `rumono gen`
  --no-build                Skip `rumono build`
  --no-fuzz                 Skip `rumono fuzz`
  --no-collect              Skip result collection step
  --fail-fast               Stop early on first crate failure (only supported for sequential runs)
  -h, --help                Show this help
USAGE
}

is_non_negative_int() {
  [[ "$1" =~ ^[0-9]+$ ]]
}

is_positive_int() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( "$1" > 0 ))
}

find_home_compat_source_path() {
  local path=""
  if [[ -d "${HOME}/.cargo/registry/src" ]]; then
    path="$(find "${HOME}/.cargo/registry/src" -maxdepth 3 -type d -name 'home-0.5.11' | head -n 1)"
  fi
  printf "%s\n" "$path"
}

find_afl_compat_source_path() {
  local path=""
  if [[ -d "${HOME}/.cargo/registry/src" ]]; then
    path="$(find "${HOME}/.cargo/registry/src" -maxdepth 3 -type d -name 'afl-0.15.15' | head -n 1)"
  fi
  printf "%s\n" "$path"
}

find_deranged_compat_source_path() {
  local path=""
  if [[ -d "${HOME}/.cargo/registry/src" ]]; then
    path="$(find "${HOME}/.cargo/registry/src" -maxdepth 3 -type d -name 'deranged-0.5.2' | head -n 1)"
  fi
  printf "%s\n" "$path"
}

ensure_dependency_pin_config() {
  local crate_dir="$1"
  local afl_compat_path="$2"
  local home_compat_path="$3"
  local deranged_compat_path="$4"
  local fuzz_target_dir="${crate_dir}/fuzz_target"
  local cargo_cfg_dir="${fuzz_target_dir}/.cargo"
  local cargo_cfg="${cargo_cfg_dir}/config.toml"

  if [[ -z "$afl_compat_path" ]] || [[ ! -d "$afl_compat_path" ]]; then
    return 1
  fi
  if [[ -z "$home_compat_path" ]] || [[ ! -d "$home_compat_path" ]]; then
    return 1
  fi
  if [[ ! -d "$fuzz_target_dir" ]]; then
    return 1
  fi

  mkdir -p "$cargo_cfg_dir"
  cat > "$cargo_cfg" <<EOF
# Added by scripts/rumono-batch.sh to pin compatible dependencies for old Cargo.
[patch.crates-io]
afl = { path = "${afl_compat_path}" }
home = { path = "${home_compat_path}" }
EOF
  if [[ -n "$deranged_compat_path" ]] && [[ -d "$deranged_compat_path" ]]; then
    printf 'deranged = { path = "%s" }\n' "$deranged_compat_path" >> "$cargo_cfg"
  fi
  return 0
}

write_phase_marker() {
  local crate_log_dir="$1"
  local phase="$2"
  local marker="$3"
  local reason="$4"
  printf "%s\n" "$marker" > "${crate_log_dir}/${phase}.exit"
  printf "0\n" > "${crate_log_dir}/${phase}.duration_sec"
  printf "0\n" > "${crate_log_dir}/${phase}.user_cpu_sec"
  printf "0\n" > "${crate_log_dir}/${phase}.sys_cpu_sec"
  printf "0\n" > "${crate_log_dir}/${phase}.cpu_time_sec"
  printf "%s\n" "$reason" > "${crate_log_dir}/${phase}.log"
}

run_phase() {
  local crate_dir="$1"
  local crate_log_dir="$2"
  local phase="$3"
  shift 3

  local start_epoch
  local end_epoch
  local rc
  local time_output_file
  local user_cpu_sec
  local sys_cpu_sec
  local cpu_time_sec
  local runner_pid
  local sampler_pid
  local -a phase_cmd
  start_epoch="$(date +%s)"
  time_output_file="${crate_log_dir}/${phase}.time"
  user_cpu_sec="0"
  sys_cpu_sec="0"
  cpu_time_sec="0"
  phase_cmd=("$@")

  if [[ -n "$CPU_LIST" ]]; then
    phase_cmd=(taskset -c "$CPU_LIST" "${phase_cmd[@]}")
  fi

  (
    cd "$crate_dir" || exit 125
    rm -f "$time_output_file"
    if [[ -n "${CPU_TIME_HELPER:-}" ]] && [[ -f "${CPU_TIME_HELPER}" ]]; then
      setsid "${phase_cmd[@]}" > "${crate_log_dir}/${phase}.log" 2>&1 &
      runner_pid=$!
      python3 "${CPU_TIME_HELPER}" \
        --root-pid "$runner_pid" \
        --output "$time_output_file" \
        --poll-interval 0.5 &
      sampler_pid=$!
      wait "$runner_pid"
      rc=$?
      wait "$sampler_pid" || true
      exit "$rc"
    fi

    TIMEFORMAT='%U %S'
    { time (
        "${phase_cmd[@]}" > "${crate_log_dir}/${phase}.log" 2>&1
      ); } 2> "$time_output_file"
  )
  rc=$?

  end_epoch="$(date +%s)"
  printf "%s\n" "$rc" > "${crate_log_dir}/${phase}.exit"
  printf "%s\n" "$((end_epoch - start_epoch))" > "${crate_log_dir}/${phase}.duration_sec"
  if [[ -f "$time_output_file" ]]; then
    read -r user_cpu_sec sys_cpu_sec < "$time_output_file" || true
    cpu_time_sec="$(awk -v user_cpu_sec="${user_cpu_sec:-0}" -v sys_cpu_sec="${sys_cpu_sec:-0}" 'BEGIN { printf "%.6f\n", user_cpu_sec + sys_cpu_sec }')"
  fi
  printf "%s\n" "${user_cpu_sec:-0}" > "${crate_log_dir}/${phase}.user_cpu_sec"
  printf "%s\n" "${sys_cpu_sec:-0}" > "${crate_log_dir}/${phase}.sys_cpu_sec"
  printf "%s\n" "${cpu_time_sec:-0}" > "${crate_log_dir}/${phase}.cpu_time_sec"
  return "$rc"
}

resolve_gen_crate_name() {
  local cargo_toml="$1"
  python3 - "$cargo_toml" <<'PY'
import sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8", errors="replace").read()

def minimal_parse(src: str) -> str:
    current = None
    package_name = ""
    lib_name = ""
    for raw in src.splitlines():
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        if line.startswith("[") and line.endswith("]"):
            current = line.strip("[]").strip()
            continue
        if "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip().strip('"').strip("'")
        if current == "package" and key == "name" and not package_name:
            package_name = value
        if current == "lib" and key == "name" and not lib_name:
            lib_name = value
    return lib_name or package_name

crate_name = ""
try:
    import tomllib
except ModuleNotFoundError:
    tomllib = None

if tomllib is not None:
    try:
        data = tomllib.loads(text)
        package_name = (data.get("package") or {}).get("name", "")
        lib_name = (data.get("lib") or {}).get("name", "")
        crate_name = lib_name or package_name
    except Exception:
        crate_name = minimal_parse(text)
else:
    crate_name = minimal_parse(text)

crate_name = crate_name.replace("-", "_")
print(crate_name)
PY
}

ensure_local_workspace_table() {
  local cargo_toml="$1"
  if grep -Eq '^[[:space:]]*\[workspace\][[:space:]]*$' "$cargo_toml"; then
    return 0
  fi
  {
    printf "\n"
    printf "# Added by scripts/rumono-batch.sh to keep this crate out of parent workspace.\n"
    printf "[workspace]\n"
  } >> "$cargo_toml"
}

count_build_targets() {
  local crate_dir="$1"
  local test_files_dir="${crate_dir}/fuzz_target/test_files"
  local build_root_dir="${crate_dir}/fuzz_target/build"
  local generated=0
  local built=0
  local src
  local stem
  local artifact
  local artifact_name
  declare -A built_candidates=()

  if [[ ! -d "$test_files_dir" ]]; then
    printf "0 0\n"
    return 0
  fi

  if [[ -d "$build_root_dir" ]]; then
    while IFS= read -r -d '' artifact; do
      artifact_name="$(basename -- "$artifact")"
      artifact_name="${artifact_name%.exe}"
      built_candidates["$artifact_name"]=1
      built_candidates["${artifact_name%%-*}"]=1
    done < <(
      find "$build_root_dir" -type f -perm /111 \
        \( -path "*/target/debug/*" -o -path "*/target/debug/deps/*" \) \
        -print0
    )
  fi

  while IFS= read -r -d '' src; do
    generated=$((generated + 1))
    stem="$(basename -- "${src%.rs}")"
    if [[ -n "${built_candidates[$stem]:-}" ]]; then
      built=$((built + 1))
    fi
  done < <(find "$test_files_dir" -maxdepth 1 -type f -name '*.rs' -print0)

  printf "%s %s\n" "$generated" "$built"
}

active_jobs_count() {
  jobs -rp | wc -l | tr -d ' '
}

synthesis_has_failed_for_crate() {
  local crate_log_dir="$1"
  local phase
  local status

  for phase in gen build; do
    if [[ ! -f "${crate_log_dir}/${phase}.exit" ]]; then
      continue
    fi
    status="$(cat "${crate_log_dir}/${phase}.exit")"
    if [[ "$status" =~ ^[0-9]+$ ]] && (( status != 0 )); then
      return 0
    fi
  done
  return 1
}

run_synthesis_for_crate() {
  local crate_dir="$1"
  local index="$2"
  local total="$3"

  local crate_name
  local crate_log_dir
  local gen_crate_name
  local crate_failed=0
  local rc
  local generated_targets=0
  local built_targets=0

  crate_name="$(basename -- "$crate_dir")"
  crate_log_dir="${LOG_ROOT}/${crate_name}"
  mkdir -p "$crate_log_dir"
  printf "%s\n" "$crate_dir" > "${crate_log_dir}/crate_path.txt"

  echo "[synth ${index}/${total}] ${crate_name}"

  ensure_local_workspace_table "${crate_dir}/Cargo.toml"

  if (( RUN_GEN == 1 )); then
    gen_crate_name="$(resolve_gen_crate_name "${crate_dir}/Cargo.toml")"
    if [[ -z "$gen_crate_name" ]]; then
      write_phase_marker "$crate_log_dir" "gen" "2" "gen crate-name resolver failed"
      echo "  gen: fail (crate-name resolver)"
      crate_failed=1
    else
      if (( SYNTH_TIMEOUT > 0 )); then
        run_phase "$crate_dir" "$crate_log_dir" "gen" timeout --foreground --signal=TERM --kill-after=30 "${SYNTH_TIMEOUT}" "$RUMONO_BIN" gen --crate "$gen_crate_name"
      else
        run_phase "$crate_dir" "$crate_log_dir" "gen" "$RUMONO_BIN" gen --crate "$gen_crate_name"
      fi
      rc=$?
      if (( rc == 0 )); then
        echo "  gen: ok"
      elif (( rc == 124 )); then
        echo "  gen: timeout (${SYNTH_TIMEOUT}s)"
        crate_failed=1
      else
        echo "  gen: fail (exit ${rc})"
        crate_failed=1
      fi
    fi
  fi

  if (( RUN_BUILD == 1 )); then
    if (( crate_failed == 1 )); then
      write_phase_marker "$crate_log_dir" "build" "SKIPPED" "build skipped due to synthesis failure"
      echo "  build: skipped"
    else
      if (( RUN_GEN == 0 )); then
        read -r generated_targets built_targets < <(count_build_targets "$crate_dir")
        if (( generated_targets == 0 )); then
          write_phase_marker "$crate_log_dir" "build" "SKIPPED" "build skipped because no synthesized targets were found (use rumono gen first)"
          echo "  build: skipped (no synthesized targets)"
          return "$crate_failed"
        fi
      fi
      if ensure_dependency_pin_config "$crate_dir" "$AFL_COMPAT_PATH" "$HOME_COMPAT_PATH" "$DERANGED_COMPAT_PATH"; then
        if [[ -n "$DERANGED_COMPAT_PATH" ]]; then
          echo "  build: pinned dependencies (afl=0.15.15, home=0.5.11, deranged=0.5.2)"
        else
          echo "  build: pinned dependencies (afl=0.15.15, home=0.5.11)"
        fi
      fi
      if (( SYNTH_TIMEOUT > 0 )); then
        run_phase "$crate_dir" "$crate_log_dir" "build" timeout --foreground --signal=TERM --kill-after=30 "${SYNTH_TIMEOUT}" "$RUMONO_BIN" build --num-input "$NUM_INPUT"
      else
        run_phase "$crate_dir" "$crate_log_dir" "build" "$RUMONO_BIN" build --num-input "$NUM_INPUT"
      fi
      rc=$?
      if (( rc == 0 )); then
        read -r generated_targets built_targets < <(count_build_targets "$crate_dir")
        printf "%s\n" "$generated_targets" > "${crate_log_dir}/build.generated_targets"
        printf "%s\n" "$built_targets" > "${crate_log_dir}/build.built_targets"
        if (( generated_targets > 0 && built_targets < generated_targets )); then
          rc=90
          printf "%s\n" "$rc" > "${crate_log_dir}/build.exit"
          {
            printf "\n"
            printf "[rumono-batch] build artifact mismatch: generated_targets=%s built_targets=%s\n" "$generated_targets" "$built_targets"
            printf "[rumono-batch] treating build phase as failed because expected binaries are missing.\n"
          } >> "${crate_log_dir}/build.log"
          echo "  build: fail (artifact mismatch ${built_targets}/${generated_targets})"
          crate_failed=1
        else
          echo "  build: ok (${built_targets}/${generated_targets} targets)"
        fi
      elif (( rc == 124 )); then
        echo "  build: timeout (${SYNTH_TIMEOUT}s)"
        crate_failed=1
      else
        echo "  build: fail (exit ${rc})"
        crate_failed=1
      fi
    fi
  fi

  return "$crate_failed"
}

run_fuzz_for_crate() {
  local crate_dir="$1"
  local index="$2"
  local total="$3"

  local crate_name
  local crate_log_dir
  local -a fuzz_cmd
  local rc

  crate_name="$(basename -- "$crate_dir")"
  crate_log_dir="${LOG_ROOT}/${crate_name}"
  mkdir -p "$crate_log_dir"
  printf "%s\n" "$crate_dir" > "${crate_log_dir}/crate_path.txt"

  echo "[fuzz ${index}/${total}] ${crate_name}"

  ensure_local_workspace_table "${crate_dir}/Cargo.toml"

  if synthesis_has_failed_for_crate "$crate_log_dir"; then
    write_phase_marker "$crate_log_dir" "fuzz" "SKIPPED" "fuzz skipped due to prior synthesis failure"
    echo "  fuzz: skipped (prior synthesis failed)"
    return 1
  fi

  fuzz_cmd=("$RUMONO_BIN" fuzz)
  if [[ -n "$LOOP_COUNT" ]]; then
    fuzz_cmd+=("--loop-count" "$LOOP_COUNT")
  fi
  if [[ -n "$TIMEOUT" ]]; then
    fuzz_cmd+=("--timeout" "$TIMEOUT")
  fi

  run_phase "$crate_dir" "$crate_log_dir" "fuzz" env AFL_EXIT_WHEN_DONE=1 AFL_NO_AFFINITY=1 "${fuzz_cmd[@]}"
  rc=$?
  if (( rc == 0 )); then
    echo "  fuzz: ok"
  else
    echo "  fuzz: fail (exit ${rc})"
  fi

  return "$rc"
}

run_synthesis_stage() {
  local idx=0
  local -a pids=()
  local pid
  local any_failed=0

  if (( RUN_GEN == 0 && RUN_BUILD == 0 )); then
    return 0
  fi

  echo "Running synthesis stage with ${SYNTH_JOBS} job(s)."

  if (( SYNTH_JOBS == 1 )); then
    for crate_dir in "${FILTERED_CRATES[@]}"; do
      idx=$((idx + 1))
      if ! run_synthesis_for_crate "$crate_dir" "$idx" "$total_crates"; then
        any_failed=1
        if (( FAIL_FAST == 1 )); then
          echo "Stopping early due to --fail-fast."
          break
        fi
      fi
    done
    return "$any_failed"
  fi

  for crate_dir in "${FILTERED_CRATES[@]}"; do
    idx=$((idx + 1))
    while (( $(active_jobs_count) >= SYNTH_JOBS )); do
      sleep 0.2
    done
    run_synthesis_for_crate "$crate_dir" "$idx" "$total_crates" &
    pids+=("$!")
  done

  for pid in "${pids[@]}"; do
    if ! wait "$pid"; then
      any_failed=1
    fi
  done

  return "$any_failed"
}

run_fuzz_stage() {
  local idx=0
  local any_failed=0

  if (( RUN_FUZZ == 0 )); then
    return 0
  fi

  echo "Running fuzz stage."

  for crate_dir in "${FILTERED_CRATES[@]}"; do
    idx=$((idx + 1))
    if ! run_fuzz_for_crate "$crate_dir" "$idx" "$total_crates"; then
      any_failed=1
      if (( FAIL_FAST == 1 )); then
        echo "Stopping early due to --fail-fast."
        break
      fi
    fi
  done

  return "$any_failed"
}

compute_failure_counters() {
  local crate_dir
  local crate_name
  local crate_log_dir
  local crate_failed
  local phase
  local status

  crate_failures=0
  phase_failures=0

  for crate_dir in "${FILTERED_CRATES[@]}"; do
    crate_name="$(basename -- "$crate_dir")"
    crate_log_dir="${LOG_ROOT}/${crate_name}"
    crate_failed=0

    for phase in gen build fuzz; do
      case "$phase" in
        gen)
          (( RUN_GEN == 1 )) || continue
          ;;
        build)
          (( RUN_BUILD == 1 )) || continue
          ;;
        fuzz)
          (( RUN_FUZZ == 1 )) || continue
          ;;
      esac

      if [[ ! -f "${crate_log_dir}/${phase}.exit" ]]; then
        continue
      fi

      status="$(cat "${crate_log_dir}/${phase}.exit")"
      if [[ "$status" =~ ^[0-9]+$ ]] && (( status != 0 )); then
        phase_failures=$((phase_failures + 1))
        crate_failed=1
      fi
    done

    if (( crate_failed == 1 )); then
      crate_failures=$((crate_failures + 1))
    fi
  done
}

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
CPU_TIME_HELPER="${SCRIPT_DIR}/measure-process-group-cpu.py"

CRATES_DIR="${REPO_ROOT}/crates"
RUMONO_BIN=""
NUM_INPUT="500"
LOOP_COUNT=""
TIMEOUT=""
SYNTH_TIMEOUT="0"
SYNTH_JOBS="1"
CPU_LIST=""
STAGE="all"
RUN_GEN=1
RUN_BUILD=1
RUN_FUZZ=1
RUN_COLLECT=1
FAIL_FAST=0
LOG_ROOT=""
HOME_COMPAT_PATH=""
AFL_COMPAT_PATH=""
DERANGED_COMPAT_PATH=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --stage)
      STAGE="$2"
      shift 2
      ;;
    --crates-dir)
      CRATES_DIR="$2"
      shift 2
      ;;
    --rumono-bin)
      RUMONO_BIN="$2"
      shift 2
      ;;
    --num-input)
      NUM_INPUT="$2"
      shift 2
      ;;
    --loop-count)
      LOOP_COUNT="$2"
      shift 2
      ;;
    --timeout)
      TIMEOUT="$2"
      shift 2
      ;;
    --synth-timeout)
      SYNTH_TIMEOUT="$2"
      shift 2
      ;;
    --synth-jobs)
      SYNTH_JOBS="$2"
      shift 2
      ;;
    --cpu-list)
      CPU_LIST="$2"
      shift 2
      ;;
    --log-root)
      LOG_ROOT="$2"
      shift 2
      ;;
    --no-gen)
      RUN_GEN=0
      shift
      ;;
    --no-build)
      RUN_BUILD=0
      shift
      ;;
    --no-fuzz)
      RUN_FUZZ=0
      shift
      ;;
    --no-collect)
      RUN_COLLECT=0
      shift
      ;;
    --fail-fast)
      FAIL_FAST=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage
      exit 1
      ;;
  esac
done

case "$STAGE" in
  all)
    ;;
  synth)
    RUN_FUZZ=0
    ;;
  fuzz)
    RUN_GEN=0
    RUN_BUILD=0
    RUN_FUZZ=1
    ;;
  *)
    echo "--stage must be one of: all, synth, fuzz" >&2
    exit 1
    ;;
esac

if ! is_non_negative_int "$NUM_INPUT"; then
  echo "--num-input must be a non-negative integer: ${NUM_INPUT}" >&2
  exit 1
fi
if [[ -n "$LOOP_COUNT" ]] && ! is_non_negative_int "$LOOP_COUNT"; then
  echo "--loop-count must be a non-negative integer: ${LOOP_COUNT}" >&2
  exit 1
fi
if [[ -n "$TIMEOUT" ]] && ! is_non_negative_int "$TIMEOUT"; then
  echo "--timeout must be a non-negative integer: ${TIMEOUT}" >&2
  exit 1
fi
if ! is_non_negative_int "$SYNTH_TIMEOUT"; then
  echo "--synth-timeout must be a non-negative integer: ${SYNTH_TIMEOUT}" >&2
  exit 1
fi
if ! is_positive_int "$SYNTH_JOBS"; then
  echo "--synth-jobs must be a positive integer: ${SYNTH_JOBS}" >&2
  exit 1
fi
if [[ -n "$CPU_LIST" ]] && ! command -v taskset >/dev/null 2>&1; then
  echo "--cpu-list requires 'taskset', but it was not found." >&2
  exit 1
fi

if [[ ! -d "$CRATES_DIR" ]]; then
  echo "Crates directory does not exist: ${CRATES_DIR}" >&2
  exit 1
fi
CRATES_DIR="$(cd -- "$CRATES_DIR" && pwd)"

if [[ -z "$RUMONO_BIN" ]]; then
  if command -v rumono >/dev/null 2>&1; then
    RUMONO_BIN="$(command -v rumono)"
  else
    RUMONO_BIN="${REPO_ROOT}/rumono/rumono"
  fi
fi
if [[ ! -x "$RUMONO_BIN" ]]; then
  echo "RuMono executable is not runnable: ${RUMONO_BIN}" >&2
  exit 1
fi

AFL_COMPAT_PATH="$(find_afl_compat_source_path)"
HOME_COMPAT_PATH="$(find_home_compat_source_path)"
DERANGED_COMPAT_PATH="$(find_deranged_compat_source_path)"
if [[ -z "$AFL_COMPAT_PATH" ]]; then
  echo "Warning: compatible afl v0.15.15 source was not found under ~/.cargo/registry/src." >&2
  echo "Warning: build may still fail with edition2024 incompatibility." >&2
fi
if [[ -z "$HOME_COMPAT_PATH" ]]; then
  echo "Warning: compatible home v0.5.11 source was not found under ~/.cargo/registry/src." >&2
  echo "Warning: build may still fail with edition2024 incompatibility." >&2
fi

if (( SYNTH_TIMEOUT > 0 )) && (( RUN_GEN == 1 || RUN_BUILD == 1 )); then
  if ! command -v timeout >/dev/null 2>&1; then
    echo "--synth-timeout requires 'timeout' command, but it was not found." >&2
    exit 1
  fi
fi

if (( SYNTH_JOBS > 1 )) && (( FAIL_FAST == 1 )) && (( RUN_GEN == 1 || RUN_BUILD == 1 )); then
  echo "--fail-fast is not supported with --synth-jobs > 1." >&2
  exit 1
fi

if [[ -z "$LOG_ROOT" ]]; then
  utc_stamp="$(date -u +'%Y%m%dT%H%M%SZ')"
  LOG_ROOT="${REPO_ROOT}/logs/rumono_batch_${utc_stamp}"
fi
mkdir -p "$LOG_ROOT"
LOG_ROOT="$(cd -- "$LOG_ROOT" && pwd)"

COLLECTOR="${SCRIPT_DIR}/collect-rumono-results.py"
if (( RUN_COLLECT == 1 )) && [[ ! -x "$COLLECTOR" ]]; then
  echo "Collector script is not runnable: ${COLLECTOR}" >&2
  exit 1
fi

mapfile -t CRATE_DIRS < <(find "$CRATES_DIR" -mindepth 1 -maxdepth 1 -type d | sort)
FILTERED_CRATES=()
for crate_dir in "${CRATE_DIRS[@]}"; do
  if [[ -f "${crate_dir}/Cargo.toml" ]]; then
    FILTERED_CRATES+=("$crate_dir")
  fi
done

if [[ "${#FILTERED_CRATES[@]}" -eq 0 ]]; then
  echo "No crates with Cargo.toml found under: ${CRATES_DIR}" >&2
  exit 1
fi

total_crates="${#FILTERED_CRATES[@]}"

cat > "${LOG_ROOT}/run_config.txt" <<RUNCFG_EOF
timestamp_utc=$(date -u +'%Y-%m-%dT%H:%M:%SZ')
repo_root=${REPO_ROOT}
crates_dir=${CRATES_DIR}
rumono_bin=${RUMONO_BIN}
stage=${STAGE}
num_input=${NUM_INPUT}
loop_count=${LOOP_COUNT}
timeout=${TIMEOUT}
synth_timeout=${SYNTH_TIMEOUT}
synth_jobs=${SYNTH_JOBS}
cpu_list=${CPU_LIST}
run_gen=${RUN_GEN}
run_build=${RUN_BUILD}
run_fuzz=${RUN_FUZZ}
run_collect=${RUN_COLLECT}
fail_fast=${FAIL_FAST}
fuzz_env_AFL_EXIT_WHEN_DONE=1
fuzz_env_AFL_NO_AFFINITY=1
afl_compat_path=${AFL_COMPAT_PATH}
home_compat_path=${HOME_COMPAT_PATH}
deranged_compat_path=${DERANGED_COMPAT_PATH}
RUNCFG_EOF

echo "Running RuMono pipeline for ${total_crates} crates."
echo "Stage: ${STAGE}"
echo "Logs will be written to: ${LOG_ROOT}"

synth_stage_rc=0
fuzz_stage_rc=0
collector_rc=0

if ! run_synthesis_stage; then
  synth_stage_rc=1
fi

if ! run_fuzz_stage; then
  fuzz_stage_rc=1
fi

if (( RUN_COLLECT == 1 )); then
  summary_txt="${LOG_ROOT}/summary.txt"
  summary_csv="${LOG_ROOT}/summary.csv"
  summary_json="${LOG_ROOT}/summary.json"
  python3 "$COLLECTOR" \
    --crates-dir "$CRATES_DIR" \
    --run-log-dir "$LOG_ROOT" \
    --output-csv "$summary_csv" \
    --output-json "$summary_json" > "$summary_txt"
  collector_rc=$?
  cat "$summary_txt"
  if (( collector_rc != 0 )); then
    echo "Collector failed with exit code ${collector_rc}." >&2
  fi
fi

compute_failure_counters

echo "Pipeline logs: ${LOG_ROOT}"
echo "Crates with failures: ${crate_failures}"
echo "Failed phases: ${phase_failures}"

if (( synth_stage_rc != 0 || fuzz_stage_rc != 0 || collector_rc != 0 || crate_failures > 0 || phase_failures > 0 )); then
  exit 1
fi
exit 0
