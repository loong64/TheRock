#!/usr/bin/env bash
# Run inside the LoongArch manylinux build environment from the repository root.
set -euo pipefail
root=$(git rev-parse --show-toplevel)
cd "$root"
output_dir=$(realpath -m "${THEROCK_OUTPUT_DIR:-$root/output}")
usage() { echo "Usage: $0 {list-families|compiler-runtime|runtime-tests|math-libs|comm-libs|storage-libs|debug-tools|dctools-core|profiler-apps|media-libs|stage-artifacts [all|STAGE] [push options...]|package-tarball [tarball options...]|package-deb [package options...]|package-rpm [package options...]}" >&2; }
[[ $# -ge 1 ]] || { usage; exit 2; }
stage=$1
shift
case "$stage" in list-families|compiler-runtime|runtime-tests|math-libs|comm-libs|storage-libs|debug-tools|dctools-core|profiler-apps|media-libs) [[ $# == 0 ]] || { usage; exit 2; } ;; stage-artifacts|package-tarball|package-deb|package-rpm) ;; *) usage; exit 2 ;; esac

# Manual developer release defaults to gfx94x; all uses the release matrix.
# An explicit override accepts matrix keys or CMake family names, separated by
# commas or semicolons. Unlisted valid CMake names such as gfx1010 are allowed.
selection=$(python3 build_tools/hack/loongarch/families.py "${THEROCK_GPU_FAMILY:-gfx94x}")
mapfile -t selected_families <<< "$selection"
if [[ "$stage" == list-families ]]; then printf '%s\n' "${selected_families[@]}"; exit 0; fi
case "$stage" in
  stage-artifacts|package-tarball|package-deb|package-rpm)
    if [[ ! -d "$output_dir" ]]; then
      sudo mkdir -p -m 755 "$output_dir"
      sudo chown 1000:1000 "$output_dir"
    fi
    ;;
esac
if [[ "$stage" == package-tarball ]]; then
  [[ -n "${THEROCK_LOCAL_STAGING_DIR:-}" && -d "$THEROCK_LOCAL_STAGING_DIR" ]] || { echo 'Set THEROCK_LOCAL_STAGING_DIR to an existing local staging directory.' >&2; exit 2; }
  mkdir -p "$output_dir/package-logs" "$output_dir/tarballs-official"
  log="$output_dir/package-logs/package-tarball.log"
  if [[ -e "$log" ]]; then
    stamp=$(date +%Y%m%d-%H%M%S)
    archived="$log.$stamp"
    index=1
    while [[ -e "$archived" ]]; do archived="$log.$stamp.$index"; ((index += 1)); done
    mv -- "$log" "$archived"
  fi
  (
    set -euo pipefail
    dist_families=$(IFS=';'; printf '%s' "${selected_families[*]}")
    package_version=$(PYTHONPATH=build_tools/hack/loongarch python3 -c 'from pathlib import Path; from versions import resolve_version; print(resolve_version("wheel", Path("build-loong64-release-compiler-runtime/artifacts")))')
    python3 build_tools/build_tarballs.py --run-id "${THEROCK_RUN_ID:-${GITHUB_RUN_ID:-local}}" \
      --dist-amdgpu-families "$dist_families" --platform linux \
      --package-version "$package_version" --output-dir "$output_dir/tarballs-official" "$@"
  ) 2>&1 | tee "$log"
  exit 0
fi
if [[ "$stage" == package-deb || "$stage" == package-rpm ]]; then
  type=${stage#package-}
  [[ -n "${THEROCK_LOCAL_STAGING_DIR:-}" && -d "$THEROCK_LOCAL_STAGING_DIR" ]] || { echo 'Set THEROCK_LOCAL_STAGING_DIR to an existing local staging directory.' >&2; exit 2; }
  tools=(flock rpm rpmbuild sudo)
  if [[ "$type" == deb ]]; then tools=(flock dpkg-buildpackage dpkg-deb dh); fi
  for tool in "${tools[@]}"; do
    command -v "$tool" >/dev/null || { echo "Missing $type packaging tool: $tool" >&2; exit 2; }
  done
  mkdir -p "$output_dir/package-logs"
  artifact_dir="$output_dir/native-$type"
  destination="$output_dir/$type-official"
  exec 9>"$output_dir/package-logs/.package-$type.lock"
  flock -n 9 || { echo "A $type packaging task is already running." >&2; exit 1; }
  log="$output_dir/package-logs/package-$type.log"
  if [[ -e "$log" ]]; then
    stamp=$(date +%Y%m%d-%H%M%S)
    archived="$log.$stamp"
    index=1
    while [[ -e "$archived" ]]; do archived="$log.$stamp.$index"; ((index += 1)); done
    mv -- "$log" "$archived"
  fi
  (
    set -euo pipefail
    if [[ "$type" == rpm ]]; then sudo rpm --initdb; fi
    # The private fetch tree is disposable, including after an interrupted fetch.
    rm -rf -- "$artifact_dir/artifacts" "$artifact_dir/.download_cache"
    dist_families=$(IFS=';'; printf '%s' "${selected_families[*]}")
    python3 build_tools/artifact_manager.py fetch --run-id "${THEROCK_RUN_ID:-${GITHUB_RUN_ID:-local}}" \
      --stage all --amdgpu-families "$dist_families" --expand-family-to-targets \
      --platform linux --output-dir "$artifact_dir"
    [[ -d "$artifact_dir/artifacts" && -n "$(ls -A "$artifact_dir/artifacts")" ]] || { echo 'No artifacts were fetched.' >&2; exit 1; }
    native_version=$(PYTHONPATH=build_tools/hack/loongarch python3 -c 'import sys; from pathlib import Path; from versions import resolve_version; print(resolve_version(sys.argv[1], Path(sys.argv[2])))' "$type" "$artifact_dir/artifacts")
    if [[ -e "$destination" ]]; then
      stamp=$(date +%Y%m%d-%H%M%S)
      archived="$destination.$stamp"
      index=1
      while [[ -e "$archived" ]]; do archived="$destination.$stamp.$index"; ((index += 1)); done
      mv -- "$destination" "$archived"
      echo "Previous package output preserved in $archived"
    fi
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
match = re.search(r'^# Failed to build:\s*(\d+)\s*$', path.read_text(), re.MULTILINE)
if not match or int(match.group(1)):
    sys.exit(f'Package build failed; inspect {path}')
PY
  ) 2>&1 | tee "$log"
  exit 0
fi
if [[ "$stage" == stage-artifacts ]]; then
  requested=${1:-all}
  if [[ $# -gt 0 ]]; then shift; fi
  stages=(compiler-runtime runtime-tests math-libs comm-libs storage-libs debug-tools dctools-core profiler-apps media-libs)
  if [[ "$requested" != all ]]; then
    [[ " ${stages[*]} " == *" $requested "* ]] || { usage; exit 2; }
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
        build_dirs+=("$root/build-loong64-release-math-libs-$family")
      done
    else
      push_stages+=("$item")
      build_dirs+=("$root/build-loong64-release-$item")
    fi
  done
  for build_dir in "${build_dirs[@]}"; do
    [[ -d "$build_dir/artifacts" ]] || { echo "Missing $build_dir/artifacts" >&2; exit 1; }
  done
  for i in "${!push_stages[@]}"; do
    # The official push creates and removes .upload_cache inside the build dir.
    sudo chown 1000:1000 "${build_dirs[$i]}"
    sudo mkdir -p "${build_dirs[$i]}/.upload_cache"
    sudo chown -R 1000:1000 "${build_dirs[$i]}/.upload_cache"
    echo "Staging ${push_stages[$i]} from ${build_dirs[$i]}"
    python3 build_tools/artifact_manager.py push --stage "${push_stages[$i]}" --build-dir "${build_dirs[$i]}" "$@"
  done
  exit 0
fi
dist_families=$(IFS=';'; printf '%s' "${selected_families[*]}")
all_bootstrap_families=$(IFS=','; printf '%s' "${selected_families[*]}")
package_version=$(python3 build_tools/hack/loongarch/versions.py)

# Fingerprint the local artifact inventory without reading multi-GB libraries.
stage_signature() {
  local dir=$1
  compgen -G "$dir/artifacts/*/artifact_manifest.txt" >/dev/null || return 1
  {
    printf '%s\0' "$dist_families" "$package_version" "$dir"
    cmake --version || return 1
    cc --version || return 1
    ninja --version || return 1
    if [[ "$stage" != compiler-runtime ]]; then
      # A rebuilt compiler invalidates every dependent stage.
      stat -c '%y' build-loong64-release-compiler-runtime/.stage-success || return 1
    fi
    find "$dir/artifacts" \( -type f -o -type l \) -printf '%p %s %T@ %l\0' | LC_ALL=C sort -z
  } | sha256sum
}

# Same-commit retries have no diff. For older local artifacts use the
# upstream impact analysis, including downstream dependencies.
can_reuse_stage() {
  local baseline=$1
  [[ "$baseline" == "$GITHUB_SHA" ]] && return 0
  [[ "$baseline" =~ ^[0-9a-f]{40}$ ]] || return 1
  git merge-base --is-ancestor "$baseline" "$GITHUB_SHA" || return 1
  git diff --no-renames --ignore-submodules=none --name-only -z "$baseline" "$GITHUB_SHA" |
    PYTHONPATH=build_tools:build_tools/github_actions python3 -c '
import os
import sys
from stage_impact import analyze_stage_impact

paths = os.fsdecode(sys.stdin.buffer.read()).split("\0")
impact = analyze_stage_impact([p for p in paths if p], platform="linux")
sys.exit(0 if not impact.full_rebuild_required and not impact.unmatched_inputs
         and sys.argv[1] in impact.copy_stages else 1)
' "$stage"
}

run_one() (
  set -euo pipefail
  local build_dir=$1 shard_family=$2 bootstrap_families=$3
  local log="$root/${build_dir}.log" stamp archived index
  local marker="$build_dir/.stage-success" signature baseline saved_signature
  if [[ "${THEROCK_REUSE_STAGES:-false}" == true && -f "$marker" ]] &&
      read -r baseline saved_signature < "$marker" &&
      signature=$(stage_signature "$build_dir") && [[ "$signature" == "$saved_signature" ]] &&
      can_reuse_stage "$baseline"; then
    echo "[STAGE-REUSE] Reusing $build_dir/artifacts from $baseline"
    return 0
  fi
  # Invalidate before any mutation, including forced and manual builds.
  rm -f -- "$marker" || return 1
  if [[ -e "$log" ]]; then
    stamp=$(date +%Y%m%d-%H%M%S)
    archived="$root/${build_dir}.${stamp}.log"
    index=1
    while [[ -e "$archived" ]]; do
      archived="$root/${build_dir}.${stamp}.${index}.log"
      ((index += 1))
    done
    mv -- "$log" "$archived"
  fi
  {
    printf 'Stage: %s\nShard: %s\nDistribution families: %s\n' "$stage" "${shard_family:-generic}" "$dist_families"
    if [[ "$stage" != compiler-runtime ]]; then
      [[ -d "build-loong64-release-compiler-runtime/artifacts" ]] || { echo "Missing build-loong64-release-compiler-runtime/artifacts" >&2; return 1; }
      python3 build_tools/buildctl.py bootstrap --build-dir "$build_dir" \
        --artifact-dir "build-loong64-release-compiler-runtime/artifacts" --stage "$stage" --target-families "$bootstrap_families" || return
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
    cmake --build "$build_dir" --target "stage-$stage" therock-artifacts -- -k 0
  } 2>&1 | tee "$log" || return 1
  if [[ -n "${THEROCK_REUSE_STAGES:-}" ]]; then
    signature=$(stage_signature "$build_dir") || return 1
    printf '%s %s\n' "$GITHUB_SHA" "$signature" > "$marker" || return 1
  fi
)

if [[ "$stage" == math-libs ]]; then
  failed=()
  for family in "${selected_families[@]}"; do
    if ! run_one "build-loong64-release-math-libs-$family" "$family" "$family"; then
      failed+=("$family")
    fi
  done
  if (( ${#failed[@]} )); then
    printf 'Failed math-libs families: %s\n' "${failed[*]}" >&2
    exit 1
  fi
else
  run_one "build-loong64-release-$stage" '' "$all_bootstrap_families"
fi
