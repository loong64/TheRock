#!/usr/bin/env python3
"""Resolve release GPU families consistently for local build and packaging."""
import contextlib
import io
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / 'build_tools/github_actions'))
with contextlib.redirect_stdout(io.StringIO()):
    from amdgpu_family_matrix import get_all_families_for_trigger_types


def resolve_families(raw):
    with contextlib.redirect_stdout(io.StringIO()):
        matrix = get_all_families_for_trigger_types(['presubmit', 'postsubmit', 'nightly'])
    linux = {key: value['linux']['family'] for key, value in matrix.items()
             if 'linux' in value and 'release' in value['linux']['build_variants']}
    raw = raw.strip()
    if raw.lower() == 'all':
        selected = list(linux.values())
    else:
        requested = [x.strip() for x in re.split(r'[,;]', raw)]
        if any(not x or not re.fullmatch(r'[A-Za-z0-9_-]+', x) for x in requested):
            raise ValueError('Invalid THEROCK_GPU_FAMILY selection')
        selected = [linux.get(x.lower(), x) for x in requested]
    selected = list(dict.fromkeys(selected))
    if not selected:
        raise ValueError('No Linux release GPU families selected')
    return selected


if __name__ == '__main__':
    print('\n'.join(resolve_families(sys.argv[1])))
