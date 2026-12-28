#!/usr/bin/env bash
# Run inside the LoongArch manylinux build environment from the repository root.
set -euo pipefail
root=$(git rev-parse --show-toplevel)
cd "$root"
output_dir=$(realpath -m "${THEROCK_OUTPUT_DIR:-$root/output}")
stages=(compiler-runtime emulation runtime-tests math-libs comm-libs storage-libs debug-tools dctools-core profiler-apps cv-libs media-libs)

usage() {
  local IFS='|'
  echo "Usage: $0 {list-families|${stages[*]}|stage-artifacts [all|STAGE]|package-tarball|package-whl|package-deb|package-rpm} [options...]" >&2
  exit 2
}

archive_previous() {
  local path=$1 stamp archived index=1
  [[ -e "$path" ]] || return 0
  stamp=$(date +%Y%m%d-%H%M%S)
  archived="$path.$stamp"
  while [[ -e "$archived" ]]; do
    archived="$path.$stamp.$index"
    ((index += 1))
  done
  mv -- "$path" "$archived"
}

[[ $# -ge 1 ]] || usage
stage=$1
shift
case "$stage" in
  stage-artifacts|package-tarball|package-whl|package-deb|package-rpm) ;;
  list-families) [[ $# == 0 ]] || usage ;;
  *) [[ $# == 0 && -n "$stage" && "$stage" != *" "* && " ${stages[*]} " == *" $stage "* ]] || usage ;;
esac

# Manual developer release defaults to gfx94x; all uses the release matrix.
# An explicit override accepts matrix keys or CMake family names, separated by
# commas or semicolons. Unlisted valid CMake names such as gfx1010 are allowed.
selection=$(python3 build_tools/hack/loongarch/families.py "${THEROCK_GPU_FAMILY:-gfx94x}")
mapfile -t selected_families <<< "$selection"
if [[ "$stage" == list-families ]]; then printf '%s\n' "${selected_families[@]}"; exit 0; fi
rocm_version=$(python3 -c 'import json, sys; print(json.load(sys.stdin)["rocm-version"])' < version.json)
[[ "$rocm_version" =~ ^[0-9]+[.][0-9]+[.][0-9]+$ ]] || { echo "Invalid rocm-version: $rocm_version" >&2; exit 1; }
build_root="$root/build-loong64-release-$rocm_version"
dist_families=$(IFS=';'; printf '%s' "${selected_families[*]}")
run_id=${THEROCK_RUN_ID:-${GITHUB_RUN_ID:-local}}
if [[ "$stage" == package-* ]]; then
  type=${stage#package-}
  [[ -n "${THEROCK_LOCAL_STAGING_DIR:-}" && -d "$THEROCK_LOCAL_STAGING_DIR" ]] || { echo 'Set THEROCK_LOCAL_STAGING_DIR to an existing local directory.' >&2; exit 2; }
  case "$type" in
    deb) tools=(dpkg-buildpackage dpkg-deb dh) ;;
    rpm) tools=(rpm rpmbuild) ;;
    whl) tools=(patchelf) ;;
    tarball) tools=(tar gzip) ;;
  esac
  for tool in flock "${tools[@]}"; do
    command -v "$tool" >/dev/null || { echo "Missing $type packaging tool: $tool" >&2; exit 2; }
  done
  mkdir -p "$output_dir/package-logs"
  exec 9>"$output_dir/package-logs/.$stage.lock"
  flock -n 9 || { echo "A $type packaging task is already running." >&2; exit 1; }
  log="$output_dir/package-logs/$stage.log"
  archive_previous "$log"
  (
    if [[ "$type" == tarball ]]; then
      destination="$output_dir/tarballs-official"
      package_version=$(python3 build_tools/hack/loongarch/versions.py wheel "$build_root/compiler-runtime/artifacts")
      # The upstream download cache trusts existing files, including partial ones.
      archive_previous "$destination"
      exec python3 build_tools/build_tarballs.py --run-id "$run_id" \
        --dist-amdgpu-families "$dist_families" --platform linux \
        --package-version "$package_version" --output-dir "$destination" "$@"
    fi
    artifact_dir="$output_dir/native-$type"
    destination="$output_dir/$type-official"
    if [[ "$type" == rpm ]]; then rpm --initdb; fi
    # The private fetch tree is disposable, including after an interrupted fetch.
    rm -rf -- "$artifact_dir/artifacts" "$artifact_dir/.download_cache"
    python3 build_tools/artifact_manager.py fetch --run-id "$run_id" \
      --stage all --amdgpu-families "$dist_families" --expand-family-to-targets \
      --platform linux --output-dir "$artifact_dir"
    [[ -d "$artifact_dir/artifacts" && -n "$(ls -A "$artifact_dir/artifacts")" ]] || { echo 'No artifacts were fetched.' >&2; exit 1; }
    if [[ "$type" == whl ]]; then
      package_version=$(python3 build_tools/hack/loongarch/versions.py wheel "$artifact_dir/artifacts")
      archive_previous "$destination"
      python3 build_tools/build_python_packages.py --artifact-dir "$artifact_dir/artifacts" \
        --dest-dir "$destination" --version "$package_version" --linux-amdgpu-families "$dist_families" "$@"
      # Mirror the official publication layout locally, without the S3 prefix.
      PYTHONPATH="$root/build_tools${PYTHONPATH:+:$PYTHONPATH}" python3 - "$destination" <<'PY'
import sys
from pathlib import Path
from _therock_utils.python_package_paths import plan_local_uploads

root = Path(sys.argv[1])
if (root / "dist").is_dir():
    for plan in plan_local_uploads(root / "dist", "local", "core", "whl-next"):
        target = root / Path(plan.dest.relative_path).relative_to("v5")
        target.parent.mkdir(parents=True, exist_ok=True)
        target.hardlink_to(plan.source)
PY
      exit 0
    fi
    native_version=$(python3 build_tools/hack/loongarch/versions.py "$type" "$artifact_dir/artifacts")
    archive_previous "$destination"
    mkdir -p "$destination"
    python3 build_tools/packaging/linux/build_package.py --artifacts-dir "$artifact_dir/artifacts" \
      --dest-dir "$destination" --pkg-type "$type" --rocm-version "$native_version" --version-suffix "${THEROCK_PACKAGE_SUFFIX:-1}" "$@"
    python3 - "$destination/built_packages.txt" <<'PY'
import re
import sys
from pathlib import Path
path = Path(sys.argv[1])
if not path.is_file():
    sys.exit(f'Missing package summary: {path}')
summary = path.read_text()
match = re.search(r'^# Failed to build:\s*(\d+)\s*$', summary, re.MULTILINE)
built = re.search(r'^# Successfully built:\s*(\d+)\s*$', summary, re.MULTILINE)
if not match or int(match.group(1)) or not built or not int(built.group(1)):
    sys.exit(f'Package build failed; inspect {path}')
PY
  ) 2>&1 | tee "$log"
  exit 0
fi
if [[ "$stage" == stage-artifacts ]]; then
  requested=${1:-all}
  if [[ $# -gt 0 ]]; then shift; fi
  if [[ "$requested" != all ]]; then
    [[ "$requested" != *" "* && " ${stages[*]} " == *" $requested "* ]] || usage
    stages=("$requested")
  fi
  [[ -n "${THEROCK_LOCAL_STAGING_DIR:-}" ]] || { echo 'Set THEROCK_LOCAL_STAGING_DIR to a local directory.' >&2; exit 2; }
  export THEROCK_LOCAL_STAGING_DIR
  THEROCK_LOCAL_STAGING_DIR=$(realpath -m "$THEROCK_LOCAL_STAGING_DIR")
  mkdir -p "$THEROCK_LOCAL_STAGING_DIR"
  declare -a push_stages=() build_dirs=()
  for item in "${stages[@]}"; do
    if [[ "$item" == math-libs ]]; then
      for family in "${selected_families[@]}"; do
        push_stages+=("$item")
        build_dirs+=("$build_root/math-libs-$family")
      done
    else
      push_stages+=("$item")
      build_dirs+=("$build_root/$item")
    fi
  done
  for build_dir in "${build_dirs[@]}"; do
    [[ -d "$build_dir/artifacts" ]] || { echo "Missing $build_dir/artifacts" >&2; exit 1; }
  done
  for i in "${!push_stages[@]}"; do
    echo "Staging ${push_stages[$i]} from ${build_dirs[$i]}"
    python3 build_tools/artifact_manager.py push --stage "${push_stages[$i]}" --build-dir "${build_dirs[$i]}" "$@"
  done
  exit 0
fi
all_bootstrap_families=$(IFS=','; printf '%s' "${selected_families[*]}")
if [[ ",${THEROCK_PREBUILT_STAGES:-}," == *",$stage,"* ]]; then
  echo "[STAGE-REUSE] Using copied artifacts for $stage"
  exit 0
fi

package_version=$(python3 build_tools/hack/loongarch/versions.py)

mkdir -p "$build_root"

run_one() (
  set -euo pipefail
  local build_dir=$1 shard_family=$2 bootstrap_families=$3
  local log="${build_dir}.log"
  archive_previous "$log"
  {
    printf 'Stage: %s\nShard: %s\nDistribution families: %s\n' "$stage" "${shard_family:-generic}" "$dist_families"
    if [[ "${THEROCK_STAGE_CI:-}" == 1 ]]; then
      # An interrupted fetch can leave a truncated archive in this private cache.
      rm -rf -- "$build_dir/.download_cache" || return 1
      python3 build_tools/artifact_manager.py fetch --stage "$stage" --bootstrap \
        --amdgpu-families "${shard_family:-$dist_families}" --output-dir "$build_dir" || return
    elif [[ "$stage" != compiler-runtime ]]; then
      local dependencies=(compiler-runtime) dependency artifacts
      if [[ "$stage" == comm-libs ]]; then
        dependencies+=(emulation)
      fi
      for dependency in "${dependencies[@]}"; do
        artifacts="$build_root/$dependency/artifacts"
        python3 build_tools/buildctl.py bootstrap --build-dir "$build_dir" \
          --artifact-dir "$artifacts" --stage "$stage" --target-families "$bootstrap_families" || return
      done
    fi
    python3 - "$stage" "$build_dir" "$shard_family" "$dist_families" "$package_version" <<'PY' || return
import shlex
import subprocess
import sys
stage, build_dir, families, dist_families, version = sys.argv[1:]
args = subprocess.check_output([
    sys.executable, 'build_tools/configure_stage.py', '--stage', stage,
    '--amdgpu-families', families, '--dist-amdgpu-families', dist_families,
    '--manylinux', '--print'], text=True)
subprocess.run([
    'cmake', '-B', build_dir, '-S', '.', '-GNinja',
    f'-DTHEROCK_PACKAGE_VERSION={version}',
    '-DCMAKE_C_COMPILER_LAUNCHER=ccache',
    '-DCMAKE_CXX_COMPILER_LAUNCHER=ccache', *shlex.split(args)], check=True)
PY
    cmake --build "$build_dir" --target "stage-$stage" therock-artifacts -- -k 0 || return 1
    if [[ "${THEROCK_STAGE_CI:-}" == 1 ]]; then
      python3 build_tools/artifact_manager.py push --stage "$stage" --build-dir "$build_dir"
    fi
  } 2>&1 | tee "$log"
)

if [[ "$stage" == math-libs ]]; then
  failed=()
  for family in "${selected_families[@]}"; do
    if [[ "${THEROCK_STAGE_CI:-}" == 1 && ",${THEROCK_PREBUILT_MATH_FAMILIES:-}," == *",$family,"* ]]; then
      echo "[STAGE-REUSE] Using copied math-libs artifacts for $family"
      continue
    fi
    # Calling run_one in an if condition disables errexit inside the subshell.
    set +e
    run_one "$build_root/math-libs-$family" "$family" "$family"
    result=$?
    set -e
    if (( result != 0 )); then
      failed+=("$family")
    elif [[ "${THEROCK_STAGE_CI:-}" == 1 ]]; then
      python3 build_tools/hack/loongarch/stage_reuse.py record-math "$family"
    fi
  done
  if (( ${#failed[@]} )); then
    printf 'Failed math-libs families: %s\n' "${failed[*]}" >&2
    exit 1
  fi
else
  run_one "$build_root/$stage" '' "$all_bootstrap_families"
fi

if [[ "${THEROCK_STAGE_CI:-}" == 1 ]]; then
  python3 build_tools/hack/loongarch/stage_reuse.py record "$stage"
fi
