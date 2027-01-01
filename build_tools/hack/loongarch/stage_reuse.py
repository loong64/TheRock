"""Select and copy completed stages from the runner's local artifact store."""

import json
import os
from pathlib import Path
import re
import subprocess
import sys

from families import resolve_families
from versions import resolve_version

TOOLS = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(TOOLS), str(TOOLS / "github_actions")]
from stage_reuse_decision import StageReuseMode
from stage_impact import analyze_stage_impact
from artifact_manager import (
    WorkflowOutputRoot,
    amdgpu_family_map,
    calculate_hash,
    expand_families,
    find_available_artifacts,
    get_topology,
)

TOPOLOGY = get_topology()
STAGES = set(TOPOLOGY.build_stages) - {"wsl-rocdxg"}
INDEX = "completed-stages.json"


def run_dir(root, run_id):
    if not re.fullmatch(r"[0-9]+-[0-9]+", run_id):
        sys.exit(f"Expected RUN_ID-ATTEMPT, got {run_id!r}")
    return root / WorkflowOutputRoot.for_local(run_id, "linux").prefix


def save(directory, data):
    tmp = directory / (INDEX + ".tmp")
    tmp.write_text(json.dumps(data, indent=2) + "\n")
    tmp.replace(directory / INDEX)


def inventory(directory, stage, families, *, generic=True):
    targets = expand_families(families, amdgpu_family_map(), strict=False)
    groups = ["generic"] if generic else []
    files = find_available_artifacts(
        TOPOLOGY.get_produced_artifacts(stage), [*groups, *families, *targets],
        {p.name for p in directory.glob("*.tar.zst")},
    )
    return {
        name: (directory / (name + ".sha256sum")).read_text().split()[0]
        for name in files
    }


def valid(directory, expected, stage, families, verify_hashes, *, generic=True):
    if not expected:
        return False
    try:
        if inventory(directory, stage, families, generic=generic) != expected:
            return False
        if verify_hashes and any(
            calculate_hash(directory / name, "sha256").hexdigest() != digest
            for name, digest in expected.items()
        ):
            print(f"[STAGE-REUSE] Invalid checksum for {stage} {families} in {directory}")
            return False
        return True
    except (OSError, IndexError) as exc:
        print(f"[STAGE-REUSE] Cannot verify {stage} in {directory}: {exc}")
        return False


def available(directory, data, stages, *, verify_hashes=False):
    for stage in stages:
        if valid(directory, data["stages"].get(stage), stage, data["families"], verify_hashes):
            yield stage


def available_math(directory, data, verify_hashes):
    # Each family push can replace the shared generic archives.
    records = data.get("math_families", {})
    if not valid(directory, records.get("generic"), "math-libs", [], verify_hashes):
        return []
    return [
        family for family in data["families"]
        if valid(directory, records.get(family), "math-libs", [family], verify_hashes, generic=False)
    ]


def copy_stages(source, stages, families):
    subprocess.run([
        sys.executable, str(TOOLS / "artifact_manager.py"), "copy",
        "--source-run-id", source, "--stage", ",".join(sorted(stages)),
        "--amdgpu-families", ";".join(families), "--expand-family-to-targets",
    ], check=True)


def candidates(previous, current):
    if previous == current:
        return STAGES
    if not re.fullmatch(r"[0-9a-f]{40}", previous):
        return set()
    diff = subprocess.run(
        ["git", "diff", "--no-renames", "--ignore-submodules=none", "--name-only",
         "-z", previous, current], stdout=subprocess.PIPE,
    )
    if diff.returncode:
        return set()
    paths = os.fsdecode(diff.stdout).split("\0")[:-1]
    if not paths:
        return STAGES
    impact = analyze_stage_impact(paths, platform="linux", topology=TOPOLOGY)
    if impact.full_rebuild_required or impact.unmatched_inputs:
        return set()
    return STAGES.intersection(impact.copy_stages)


def prepare(root, dest, data):
    requested = {s.strip() for s in os.getenv("PREBUILT_STAGES", "").split(",") if s.strip()}
    baseline = os.getenv("BASELINE_RUN_ID", "").strip()
    mode = StageReuseMode.from_environ()
    if requested == {"all"}:
        requested = STAGES
    if requested - STAGES:
        sys.exit(f"Unknown Linux stages: {sorted(requested - STAGES)}")
    if requested and not baseline:
        sys.exit("prebuilt_stages requires baseline_run_id")
    if dest.exists():
        sys.exit(f"Run directory already exists: {dest}")
    if baseline:
        indexes = [run_dir(root, baseline) / INDEX]
    else:
        indexes = sorted(root.glob("*-linux/" + INDEX), key=lambda p: p.stat().st_mtime_ns,
                         reverse=True)

    selected = set()
    math = []
    for index in indexes:
        if not index.is_file():
            sys.exit(f"No completed stages recorded in {index.parent}")
        try:
            old = json.loads(index.read_text())
        except (OSError, json.JSONDecodeError) as exc:
            if baseline:
                sys.exit(f"Cannot read {index}: {exc}")
            print(f"[STAGE-REUSE] Skipping unreadable index {index}: {exc}")
            continue
        if old["version"] != data["version"] or old["families"] != data["families"]:
            if baseline:
                sys.exit("Baseline package version or GPU families do not match")
            continue
        source = index.parent.name.removesuffix("-linux")
        eligible = requested or candidates(old["sha"], data["sha"])
        # Automatic retries must not keep selecting the same damaged baseline.
        ready = set(available(
            index.parent, old, eligible,
            verify_hashes=not requested and mode == StageReuseMode.REUSE_STAGE,
        ))
        partial = []
        if "math-libs" in eligible - ready:
            partial = available_math(index.parent, old, mode == StageReuseMode.REUSE_STAGE)
        missing = requested - ready
        if partial:
            missing.discard("math-libs")
        if missing:
            sys.exit(f"Missing or incomplete baseline stages: {sorted(missing)}")
        if not ready and not partial and not baseline:
            continue
        print(f"[STAGE-REUSE] {source}: {sorted(ready)} ({'manual' if requested else mode.value})")
        if partial:
            print(f"[STAGE-REUSE] math-libs families: {partial} ({'manual' if requested else mode.value})")
        if requested or mode == StageReuseMode.REUSE_STAGE:
            selected = ready
            math = partial
        break

    dest.mkdir(parents=True)
    if selected:
        copy_stages(source, selected, data["families"])
        for stage in selected:
            files = old["stages"][stage]
            for name, digest in files.items():
                if calculate_hash(dest / name, "sha256").hexdigest() != digest:
                    sys.exit(f"Corrupt copied artifact: {name}")
            data["stages"][stage] = files
    if "math-libs" in selected and "math_families" in old:
        data["math_families"] = old["math_families"]
    if math:
        copy_stages(source, ["math-libs"], math)
        data["math_families"] = {k: old["math_families"][k] for k in ["generic", *math]}
        if available_math(dest, data, True) != math:
            sys.exit("Incomplete or corrupt copied math-libs artifacts")
    save(dest, data)
    with open(os.environ["GITHUB_ENV"], "a") as env:
        print("THEROCK_PREBUILT_MATH_FAMILIES=" + ",".join(math), file=env)
        print("THEROCK_PREBUILT_STAGES=" + ",".join(sorted(selected)), file=env)
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        print("all=" + str(selected == STAGES).lower(), file=output)
        print("version=" + data["version"], file=output)


if __name__ == "__main__":
    root = Path(os.environ["THEROCK_LOCAL_STAGING_DIR"])
    dest = run_dir(root, os.environ["THEROCK_RUN_ID"])
    if sys.argv[1:] in (["prepare"], ["verify"]):
        inputs = {
            "sha": os.environ["GITHUB_SHA"],
            "families": sorted(resolve_families(os.environ["THEROCK_GPU_FAMILY"])),
            "version": resolve_version(),
        }
        if sys.argv[1] == "prepare":
            prepare(root, dest, {**inputs, "stages": {}})
            sys.exit(0)
        data = json.loads((dest / INDEX).read_text())
        if any(data[key] != value for key, value in inputs.items()):
            sys.exit(f"Build inputs do not match {dest}")
        missing = STAGES - set(available(dest, data, STAGES, verify_hashes=True))
        if missing:
            sys.exit(f"Missing or incomplete stages before packaging: {sorted(missing)}")
    elif len(sys.argv) == 3 and sys.argv[1] == "record-math":
        family = sys.argv[2]
        data = json.loads((dest / INDEX).read_text())
        if family not in data["families"]:
            sys.exit(f"Unexpected math-libs family: {family}")
        records = data.setdefault("math_families", {})
        records["generic"] = inventory(dest, "math-libs", [])
        records[family] = inventory(dest, "math-libs", [family], generic=False)
        if not records["generic"] or not records[family]:
            sys.exit(f"Missing math-libs archives for {family}")
        save(dest, data)
    elif len(sys.argv) == 3 and sys.argv[1] == "record" and sys.argv[2] in STAGES:
        stage = sys.argv[2]
        data = json.loads((dest / INDEX).read_text())
        if stage == "math-libs" and available_math(dest, data, False) != data["families"]:
            sys.exit("Incomplete math-libs family records")
        files = inventory(dest, stage, data["families"])
        if not files:
            sys.exit(f"No archives published for {stage}")
        data["stages"][stage] = files
        save(dest, data)
    else:
        sys.exit("Usage: stage_reuse.py prepare | record STAGE | record-math FAMILY | verify")
