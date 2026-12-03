import gc
import os
import csv
import sys
import json
import time
import shutil
import argparse
import platform
import statistics
import subprocess
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BENCH = ROOT / 'scripts' / 'bench' / 'openneuro'
sys.path.insert(0, str(ROOT / 'bindings' / 'python'))
TASKS = ('stored', 'f32', 'canon_f32')
VARIANTS = {'orig': None, 'nii': '.nii', 'gz': '.nii.gz', 'zst': '.nii.zst'}
FIELDS = ['dataset', 'variant', 'task', 'file_mb', 'niio_ms', 'niio_1t_ms', 'nibabel_ms',
          'max_rel_diff']


def picks():
    return list(csv.DictReader(open(BENCH / 'pick.csv')))


def local(datadir, r):
    return Path(datadir, 'openneuro', r['dataset'], r['file'])


def download(datadir):
    for i, r in enumerate(picks(), 1):
        p = local(datadir, r)
        if p.exists() and p.stat().st_size == int(r['bytes']):
            continue
        p.parent.mkdir(parents=True, exist_ok=True)
        print(f'[{i}] {r["dataset"]} {r["file"]} {int(r["bytes"]) / 1e6:.0f} MB', file=sys.stderr)
        try:
            with urllib.request.urlopen(r['url'], timeout=120) as resp, open(p.with_suffix('.part'), 'wb') as f:
                shutil.copyfileobj(resp, f, 1 << 20)
        # a dataset version taken down: skip it, `run` skips missing files too
        except urllib.error.HTTPError as e:
            print(f'    skipped: HTTP {e.code}', file=sys.stderr)
            continue
        p.with_suffix('.part').rename(p)


def best(f, n):
    t = []
    for i in range(n):
        gc.collect()
        s = time.perf_counter()
        r = f()
        t.append(time.perf_counter() - s)
        del r
        if t[-1] > 4 and i >= 1:  # slow (nibabel on the big 4D files): two runs are enough
            break
    return round(min(t) * 1e3, 2)


def run(datadir, runs):
    import numpy as np, nibabel as nib, niio
    f32 = np.float32

    def load(lib, task, p):
        if lib == 'niio':
            return niio.load(p, canonical=task == 'canon_f32', dtype=None if task == 'stored' else f32).array
        if task == 'stored':
            return np.asanyarray(nib.load(p).dataobj)
        img = nib.load(p, mmap=False)
        return (nib.as_closest_canonical(img) if task == 'canon_f32' else img).get_fdata(dtype=f32)

    tmp = Path(datadir, 'openneuro', '_tmp')
    with open(BENCH / 'results.csv', 'w', newline='') as out:
        w = csv.DictWriter(out, FIELDS)
        w.writeheader()
        for i, r in enumerate(picks(), 1):
            src = local(datadir, r)
            if not src.exists():
                print(f'[{i}] {r["dataset"]} missing (not downloadable), skipped', file=sys.stderr)
                continue
            print(f'[{i}] {r["dataset"]} {r["suffix"]} {r["dtype"]} {r["shape"]}', file=sys.stderr,
                  flush=True)
            tmp.mkdir(parents=True, exist_ok=True)
            v, paths = niio.load(str(src)), {'orig': str(src)}
            for var, ext in VARIANTS.items():
                # published as .nii: orig is the .nii
                if ext and not (var == 'nii' and src.name.endswith('.nii')):
                    paths[var] = str(tmp / f'x{ext}')
                    niio.save(paths[var], v.array, affine=v.affine, scl_slope=v.scl_slope,
                              scl_inter=v.scl_inter)
            del v
            for var, p in paths.items():
                for task in TASKS:
                    row = dict(dataset=r['dataset'], variant=var, task=task,
                               file_mb=round(os.path.getsize(p) / 1e6, 2),
                               niio_ms=best(lambda: load('niio', task, p), runs))
                    if task == 'f32':
                        niio.set_threads(1)
                        row['niio_1t_ms'] = best(lambda: load('niio', task, p), runs)
                        niio.set_threads(0)
                    if var != 'zst':
                        row['nibabel_ms'] = best(lambda: load('nibabel', task, p), runs)
                    if var == 'orig' and task != 'stored':
                        a, b = load('niio', task, p), load('nibabel', task, p)
                        # another RAS+ plan
                        row['max_rel_diff'] = (f'shape {a.shape} vs {b.shape}' if a.shape != b.shape else
                                               f'{float(np.abs(a - b).max()) / (float(np.abs(b).max()) or 1):.1e}')
                        del a, b
                    w.writerow(row)
                    out.flush()
                    print(f'   {var:5}{task:10} niio {row["niio_ms"]:9.1f}  nibabel '
                          f'{row.get("nibabel_ms", float("nan")):9.1f}',
                          file=sys.stderr, flush=True)
            shutil.rmtree(tmp)
    write_env()
    report()


def write_env():
    import numpy as np, nibabel as nib
    def sh(c):
        return subprocess.run(c, shell=True, capture_output=True, text=True).stdout.strip()
    cpu = sh('sysctl -n machdep.cpu.brand_string') or platform.processor()
    mem = int(sh('sysctl -n hw.memsize') or 0) / 2 ** 30
    env = {'machine': f'{cpu}, {os.cpu_count()} cores, {mem:.0f} GB RAM, {platform.system()} {platform.release()}',
           'niio': f'git {sh(f"git -C {ROOT} rev-parse --short HEAD")}, zig {sh("zig version")}, ReleaseFast, '
                      f'{os.cpu_count()} threads',
           'python': f'Python {platform.python_version()}, numpy {np.__version__}, nibabel {nib.__version__} (no '
                     'indexed_gzip)',
           'date': time.strftime('%Y-%m-%d')}
    json.dump(env, open(BENCH / 'env.json', 'w'), indent=1)


def report():
    meta = {r['dataset']: r for r in picks()}
    R = []
    for r in csv.DictReader(open(BENCH / 'results.csv')):
        for k in FIELDS[3:7]:
            r[k] = float(r[k]) if r[k] else None
        R.append({**meta[r['dataset']], **r})
    env = json.load(open(BENCH / 'env.json'))
    def get(var, task):
        return [r for r in R if r['variant'] == var and r['task'] == task]
    def total(rs, k):
        return sum(r[k] for r in rs) / 1e3
    files = get('orig', 'f32')
    L = ['# Real-data benchmark: OpenNeuro', '',
         f'{len(files)} images from {len(files)} OpenNeuro datasets ([pick.csv](pick.csv); picked from '
         'the headers of 364 random OpenNeuro images to cover modality, dtype, scaling and axis layout). '
         'Produced by [scripts/bench/bench_openneuro.py](../bench_openneuro.py) '
         '([README](../README.md#bench_openneuropy) defines the tasks); raw numbers '
         'in [results.csv](results.csv). Times are best of 3 (2 for runs over 4 s) with a warm page cache, each a '
         'fresh load from the path.', '',
         f'- Machine: {env["machine"]}', f'- niio: {env["niio"]}', f'- {env["python"]}',
         f'- Date: {env["date"]}', '',
         '## Summary', '', 'Speed-up = nibabel time / niio time; median over the files (min-max in brackets). '
         '"Whole set" = summed time over all files. `orig` is each file as published (mostly a single gzip stream '
         'written by another tool), '
         'the others are re-encoded by niio.', '',
         '| file as | task | median speed-up | whole set nibabel | whole set niio | niio 1 thread |',
         '|---|---|---|---|---|---|']
    for var in VARIANTS:
        for task in TASKS:
            rs = get(var, task)
            one = f'{total(rs, "niio_1t_ms"):.2f} s' if task == 'f32' else ''
            if var == 'zst':
                sp, theirs = 'nibabel: no .zst', '-'
            else:
                s = sorted(r['nibabel_ms'] / r['niio_ms'] for r in rs)
                both_mmap = (var, task) == ('nii', 'stored')
                sp = 'both mmap' if both_mmap else f'{statistics.median(s):.1f}x ({s[0]:.1f}-{s[-1]:.1f})'
                theirs = f'{total(rs, "nibabel_ms"):.2f} s'
            L.append(f'| {var} | {task} | {sp} | {theirs} | {total(rs, "niio_ms"):.2f} s | {one} |')
    L += ['', 'For `nii` / `stored` both libraries return a memory map (milliseconds or less for either).', '',
          '## By modality (files as published)', '',
          '| modality | files | MB on disk | f32: nibabel | niio | speed-up | canon_f32: nibabel | niio | '
          'speed-up |',
          '|---|---|---|---|---|---|---|---|---|']
    def modality(r):
        return r['suffix'] if r['suffix'] in ('bold', 'dwi', 'pet') else 'anat'
    for m in ('anat', 'bold', 'dwi', 'pet'):
        cells = []
        for task in ('f32', 'canon_f32'):
            rs = [r for r in get('orig', task) if modality(r) == m]
            a, b = total(rs, 'nibabel_ms'), total(rs, 'niio_ms')
            cells.append(f'{a:.2f} s | {b:.2f} s | {a / b:.1f}x')
        L.append(f'| {m} | {len(rs)} | {sum(r["file_mb"] for r in rs):.0f} | {" | ".join(cells)} |')
    size = {(r['dataset'], r['variant']): r['file_mb'] for r in R}
    gz = [d for d, var in size if var == 'nii']  # published compressed: re-encoded as .nii too
    def mb(var):
        return sum(size[d, var] for d in gz)
    L += ['', f'Size of the {len(gz)} published .nii.gz files: {mb("orig"):.0f} MB; re-encoded by niio as '
          f'multi-member .nii.gz (level 6): {mb("gz"):.0f} MB, as .nii.zst (level 3): {mb("zst"):.0f} MB '
          f'(uncompressed: {mb("nii"):.0f} MB).', '',
          '## Per file', '', 'ms; f32 task (canon_f32 in the last two columns). `max diff` = max |niio - nibabel| / '
                             'max |nibabel| for the '
          'canonical float32 arrays of the published file.', '',
          '| dataset | type | dtype | shape | layout | scaled | MB | orig: nibabel | niio | 1 thread | gz: nibabel '
          '| niio | zst: niio | canon: nibabel | niio | max diff |',
          '|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|']
    by = {(r['dataset'], r['variant'], r['task']): r for r in R}
    def ms(x):
        return '' if x is None else f'{x:.0f}' if x >= 10 else f'{x:.1f}'
    for r in files:
        d = r['dataset']
        g, z, c = by[d, 'gz', 'f32'], by[d, 'zst', 'f32'], by[d, 'orig', 'canon_f32']
        L.append(f'| {d} | {r["suffix"]} | {r["dtype"]} | {r["shape"]} | {r["orient"]} | '
                 f'{"yes" if r["scaled"] == "1" else ""} | '
                 f'{r["file_mb"]:.0f} | {ms(r["nibabel_ms"])} | {ms(r["niio_ms"])} | {ms(r["niio_1t_ms"])} | '
                 f'{ms(g["nibabel_ms"])} | '
                 f'{ms(g["niio_ms"])} | {ms(z["niio_ms"])} | {ms(c["nibabel_ms"])} | {ms(c["niio_ms"])} | '
                 f'{c["max_rel_diff"]} |')
    (BENCH / 'RESULTS.md').write_text('\n'.join(L) + '\n')
    print('\n'.join(L[:36]))


if __name__ == '__main__':
    ap = argparse.ArgumentParser(description='niio vs nibabel on OpenNeuro scans (see scripts/bench/README.md)')
    ap.add_argument('cmd', choices=['download', 'run', 'report'])
    ap.add_argument('datadir', nargs='?')
    ap.add_argument('--runs', type=int, default=3)
    a = ap.parse_args()
    {'download': lambda: download(a.datadir), 'run': lambda: run(a.datadir, a.runs), 'report': report}[a.cmd]()
