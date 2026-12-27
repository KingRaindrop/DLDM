"""Check a portable archive against the same manifest as Stage-Release.ps1."""
from pathlib import Path


MANIFEST = Path(__file__).resolve().parents[1] / 'installer' / 'package-files.txt'
ARCHIVED_SHA = {
    '0.5.2': 'b519f46fe4b98c40671c6aaf74e1bab3f3301ecd3cc375e9a4cd670369963f47',
    '0.5.3': '813b060ae85e86c0d500a574b1d9f807d2a3b27e07da7ef912524aace6468eae',
}


def check_layout(names, release, digest):
    # Only the exact historical binaries use layout 1. A rebuild of the
    # same version must include the notices like any other new package.
    layout = 1 if release in ARCHIVED_SHA and ARCHIVED_SHA[release] == digest else 2
    groups = {}
    seen = set()
    for line in MANIFEST.read_text(encoding='ascii').splitlines():
        if not line or line.startswith('#'):
            continue
        first, group, name = line.split()
        if first not in ('1', '2') or group not in ('payload', 'runtime', 'portable') or name.casefold() in seen:
            raise ValueError(f'Invalid package manifest entry: {line}')
        seen.add(name.casefold())
        if int(first) <= layout:
            groups[name] = group
    if len(names) != len(groups) or set(names) != groups.keys():
        raise ValueError(f'Unexpected portable package layout {layout}')
    return layout, groups
