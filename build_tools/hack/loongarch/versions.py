#!/usr/bin/env python3
"""Use the same version computation as the manual development release CI."""
import contextlib
import io
import json
import os
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / 'build_tools'))
from compute_rocm_package_version import compute_version


def compute_dev_version(package_type='wheel', **kwargs):
    # The upstream helper logs to stdout; keep CLI output machine-readable.
    with contextlib.redirect_stdout(io.StringIO()):
        return compute_version(package_type=package_type, release_type='dev', **kwargs)


def artifact_version(artifacts):
    versions = set()
    for path in artifacts.rglob('therock_manifest.json'):
        try:
            manifest = json.loads(path.read_text())
            version = manifest.get('rocm_package_version')
            if isinstance(version, str) and version and version != 'git':
                versions.add(version)
        except (OSError, json.JSONDecodeError):
            continue
    if len(versions) > 1:
        raise ValueError(f'Conflicting artifact versions in {artifacts}: {sorted(versions)}')
    return next(iter(versions), None)


def resolve_version(package_type='wheel', artifacts=None, override=None):
    override = override or os.environ.get('THEROCK_PACKAGE_VERSION')
    if override:
        return override
    built = artifact_version(artifacts) if artifacts else None
    if not built:
        return compute_dev_version(package_type)
    if package_type == 'wheel':
        return built
    # The official release workflow uses different dev suffixes for DEB and
    # RPM. Preserve the base version and commit of the actual built artifacts.
    match = re.fullmatch(r'(\d+\.\d+\.\d+)\.dev0\+([0-9a-fA-F]+)', built)
    if match:
        return compute_dev_version(package_type, override_base_version=match.group(1),
                                   override_git_sha=match.group(2))
    # Historical or explicit versions may already be native package versions.
    return built


if __name__ == '__main__':
    if len(sys.argv) == 1:
        print(resolve_version())
    elif len(sys.argv) == 3 and sys.argv[1] in ('wheel', 'deb', 'rpm'):
        print(resolve_version(sys.argv[1], Path(sys.argv[2])))
    else:
        sys.exit('Usage: versions.py [wheel|deb|rpm ARTIFACTS_DIR]')
