#!/usr/bin/env python3
"""Generate TheRock Python indexes from the local product tree without S3."""

import argparse
from collections import defaultdict
from dataclasses import replace
from pathlib import Path
import subprocess
import sys

from packaging.utils import parse_sdist_filename, parse_wheel_filename

TOOLS = Path(__file__).resolve().parents[2] / "packaging/python"
sys.path[:0] = [str(TOOLS), str(TOOLS.parents[1])]
from _therock_utils.python_package_paths import plan_local_uploads
import aggregate_index as aggregate
import manage_structured as structured
import mirror_python_dependencies as mirror


def mirror_dependencies(repo: Path, stream: str) -> None:
    # The S3 resolver filters out LoongArch. Use native pip for binary selection.
    policies = mirror.select_dependencies(project="rocm" if stream == "dev" else "all")
    dest = repo.parent / "dependencies"
    dest.mkdir(exist_ok=True)
    if stream == "stable":
        policies["scipy"] = mirror.DependencyPolicy(project="jax", versions=("latest",))
    for name, policy in policies.items():
        interpreters = [sys.executable]
        if name in ("numpy", "pillow", "markupsafe", "ml_dtypes", "scipy"):
            abis = [312, 313, 314]
            if policy.project == "torch":
                abis.append(311)
            interpreters = [f"/opt/python/cp{abi}-cp{abi}/bin/python" for abi in abis]
        for version in policy.versions:
            requirement = name if version == "latest" else f"{name}=={version}"
            for python in interpreters:
                subprocess.run(
                    [
                        python,
                        "-m",
                        "pip",
                        "download",
                        "--only-binary=:all:",
                        "--no-deps",
                        "--dest",
                        str(dest),
                        requirement,
                    ],
                    check=True,
                )
    for wheel in dest.glob("*.whl"):
        name = parse_wheel_filename(wheel.name)[0]
        key = mirror.dependency_destination_key(name, wheel.name)
        target = repo / Path(key).relative_to("v5")
        target.parent.mkdir(parents=True, exist_ok=True)
        if not target.exists():
            target.hardlink_to(wheel)


def generate(rocm: Path, stream: str) -> None:
    manifest = aggregate.load_ownership_manifest(TOOLS / "rocm_whl_next_ownership.yaml")
    index = manifest.python_indexes[0]
    owners = {}
    paths = (f.relative_to(rocm) for f in rocm.glob("*/whl-next/*/*") if f.is_file())
    products = defaultdict(lambda: defaultdict(list))
    for path in sorted(paths):
        if not path.name.endswith((".whl", ".tar.gz", ".zip")):
            continue
        parse = parse_wheel_filename if path.suffix == ".whl" else parse_sdist_filename
        name = parse(path.name)[0]
        if path.parent.name != name:
            raise ValueError(f"Misfiled distribution: {path}")
        owner = path.parent.parent.as_posix()
        products[owner][name].append(
            structured.PackageFile(str(path), path.name, None, None, None)
        )
    for owner, distributions in products.items():
        root = rocm / owner
        packages = []
        for name, files in distributions.items():
            policy = index.packages.get(
                name, aggregate.PackageOwnership(name, owner, frozenset([stream]))
            )
            if name in owners or policy.owner_path != owner:
                raise ValueError(f"Unexpected or duplicate owner for {name}: {owner}")
            # LoongArch also ships these device wheels in stable releases.
            if stream == "stable" and name.endswith(
                ("-device-gfx900", "-device-gfx906", "-device-gfx90c")
            ):
                policy = replace(policy, streams=policy.streams | {stream})
            owners[name] = policy
            packages.append(structured.PackageDir(name, files))
        for page in structured.build_index_pages(packages, str(root), write_root=True):
            target = Path(page.key)
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(page.html, encoding="utf-8")
    if not owners:
        raise ValueError(f"No distributions found under {rocm}")
    # A run contains only the products built for this stream and GPU selection.
    scoped = replace(manifest, python_indexes=[replace(index, packages=owners)])
    outputs = aggregate.generate_outputs(
        scoped,
        rocm.parent,
        stream=stream,
        content_root=rocm.parent,
        strict_completeness=True,
    )
    outputs.aggregate_root.chmod(0o644)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("rocm", type=Path)
    parser.add_argument("--stream", choices=["dev", "stable"], default="dev")
    parser.add_argument("--mirror", action="store_true")
    parser.add_argument("--stage", nargs=2, action="append", metavar=("PRODUCT", "DIST"))
    args = parser.parse_args()
    for product, dist in args.stage or ():
        plans = plan_local_uploads(Path(dist), "local", product, "whl-next")
        if not plans:
            parser.error(f"No distributions in {dist}")
        for plan in plans:
            target = args.rocm.parent / Path(plan.dest.relative_path).relative_to("v5")
            target.parent.mkdir(parents=True, exist_ok=True)
            target.hardlink_to(plan.source)
    if args.mirror:
        mirror_dependencies(args.rocm.parent, args.stream)
    generate(args.rocm, args.stream)
