#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Merge Go coverage profiles of the unit tests and the end-to-end tests.

merge-cover.py MODULE OUT_PROFILE SUMMARY_MD --unit FILE... --e2e FILE...

The profiles are text profiles (go test -coverprofile, go tool covdata
textfmt). Counts of the same block are summed. SUMMARY_MD gets a table of
the statement coverage per package: unit tests, end-to-end tests, combined.
"""
import os
import sys


def norm(name, module):
    # -trimpath and go test give "module/dir/file.go"; a plain build can give
    # an absolute path, which ends with "/<last element of module>/dir/file.go".
    if name.startswith(module + '/'):
        return name
    last = '/' + module.rsplit('/', 1)[-1] + '/'
    k = name.rfind(last)
    return module + '/' + name[k + len(last):] if k >= 0 else name


def read(paths, module):
    blocks = {}
    for p in paths:
        with open(p) as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith('mode:'):
                    continue
                pos, nstmt, count = line.rsplit(' ', 2)
                fname, rng = pos.rsplit(':', 1)
                key = (norm(fname, module), rng, int(nstmt))
                blocks[key] = blocks.get(key, 0) + int(count)
    return blocks


def per_package(blocks, keys):
    out = {}
    for key in keys:
        pkg = os.path.dirname(key[0])
        tot, cov = out.get(pkg, (0, 0))
        out[pkg] = (tot + key[2], cov + (key[2] if blocks.get(key, 0) > 0 else 0))
    return out


def pct(t):
    return '%.1f%%' % (100.0 * t[1] / t[0]) if t and t[0] else 'n/a'


def main():
    module, out_profile, summary = sys.argv[1:4]
    args = sys.argv[4:]
    unit_files = args[args.index('--unit') + 1:args.index('--e2e')]
    e2e_files = args[args.index('--e2e') + 1:]
    unit = read(unit_files, module)
    e2e = read(e2e_files, module)
    keys = sorted(set(unit) | set(e2e))
    combined = {k: unit.get(k, 0) + e2e.get(k, 0) for k in keys}
    with open(out_profile, 'w') as f:
        f.write('mode: atomic\n')
        for k in keys:
            f.write('%s:%s %d %d\n' % (k[0], k[1], k[2], combined[k]))
    pu, pe, pc = (per_package(b, keys) for b in (unit, e2e, combined))
    rows = ['| package | unit tests | end-to-end | combined |', '|---|---:|---:|---:|']
    total = {'u': [0, 0], 'e': [0, 0], 'c': [0, 0]}
    for pkg in sorted(pc):
        rows.append('| %s | %s | %s | %s |' % (pkg.replace(module, '.'), pct(pu[pkg]),
                                               pct(pe[pkg]), pct(pc[pkg])))
        for k, d in (('u', pu), ('e', pe), ('c', pc)):
            total[k][0] += d[pkg][0]
            total[k][1] += d[pkg][1]
    rows.append('| **total** | **%s** | **%s** | **%s** |' % (
        pct(total['u']), pct(total['e']), pct(total['c'])))
    with open(summary, 'a') as f:
        f.write('## Statement coverage\n\n')
        f.write('Unit profiles: %d, end-to-end profiles: %d.\n\n' % (
            len(unit_files), len(e2e_files)))
        f.write('\n'.join(rows) + '\n\n')
    print('\n'.join(rows))


if __name__ == '__main__':
    main()
