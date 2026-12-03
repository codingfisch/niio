import os
import csv
import sys
import json
import time
import platform
import statistics
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / 'scripts' / 'bench' / 'gzip'
sys.path.insert(0, str(ROOT / 'bindings' / 'python'))
READERS = ('niio', 'nibabel', 'nibabel+indexed_gzip', 'pigz', 'rapidgzip')
FIELDS = ['dataset', 'file_mb', 'raw_mb', 'cache'] + [f'{reader}_ms' for reader in READERS]


def threads():
    return min(os.cpu_count(), 16)  # niio's default cap, given to the other parallel readers too


def evict(path):
    fd = os.open(path, os.O_RDONLY)
    os.fdatasync(fd)
    os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
    os.close(fd)


def readers():
    import numpy as np
    import nibabel as nib
    import rapidgzip
    import nibabel._compression as compression

    import niio

    def with_nibabel(path, indexed):
        compression.HAVE_INDEXED_GZIP = indexed
        # stored dtype: asanyarray(dataobj) would also apply scl_slope
        return nib.load(path).dataobj.get_unscaled()

    def with_pigz(path):
        data = subprocess.run(['pigz', '-dc', '-p', str(threads()), path], capture_output=True, check=True).stdout
        return np.frombuffer(data, np.uint8)

    def with_rapidgzip(path):
        with open(path, 'rb') as file:
            file.seek(-4, os.SEEK_END)
            # ISIZE: output size mod 4 GiB (files here are smaller)
            size = int.from_bytes(file.read(4), 'little')
        buffer = np.empty(size, np.uint8)
        with rapidgzip.open(path, parallelization=threads()) as file:
            return buffer[:file.readinto(memoryview(buffer))]  # read() is several times slower

    return {'niio': lambda path: niio.load(path).array,
            'nibabel': lambda path: with_nibabel(path, False),
            'nibabel+indexed_gzip': lambda path: with_nibabel(path, True),
            'pigz': with_pigz,
            'rapidgzip': with_rapidgzip}


def best(load, path, runs, cold):
    times = []
    for _ in range(runs):
        if cold:
            evict(path)
        start = time.perf_counter()
        result = load(path)
        times.append(time.perf_counter() - start)
        del result
        if times[-1] > 4:  # nibabel on the big 4D files: one run is enough
            break
    return round(min(times) * 1e3, 2)


def run(datadir, runs):
    picks = list(csv.DictReader(open(ROOT / 'scripts' / 'bench' / 'openneuro' / 'pick.csv')))
    loaders = readers()
    OUT.mkdir(exist_ok=True)
    with open(OUT / 'results.csv', 'w', newline='') as out:
        writer = csv.DictWriter(out, FIELDS)
        writer.writeheader()
        for index, pick in enumerate(picks, 1):
            path = Path(datadir, 'openneuro', pick['dataset'], pick['file'])
            if not path.name.endswith('.nii.gz') or not path.exists():
                continue
            print(f'[{index}] {pick["dataset"]} {pick["shape"]}', file=sys.stderr, flush=True)
            for cache in ('warm', 'cold'):
                row = dict(dataset=pick['dataset'], file_mb=round(path.stat().st_size / 1e6, 2),
                           raw_mb=pick['raw_mb'], cache=cache)
                for reader in READERS:
                    loaders[reader](str(path))  # warm-up: imports, page cache
                    row[f'{reader}_ms'] = best(loaders[reader], str(path), runs, cache == 'cold')
                writer.writerow(row)
                out.flush()
                print('   ' + cache + ''.join(f'  {r} {row[f"{r}_ms"]:.0f}' for r in READERS),
                      file=sys.stderr)
    write_env()
    report()


def write_env():
    import numpy as np
    import nibabel as nib
    import rapidgzip
    import indexed_gzip

    def shell(command):
        return subprocess.run(command, shell=True, capture_output=True, text=True).stdout.strip()

    cpu = shell("LC_ALL=C lscpu | sed -n 's/^Model name: *//p'") or platform.processor()
    dirty = ' + uncommitted changes' if shell(f'git -C {ROOT} status --porcelain --untracked-files=no') else ''
    mem = os.sysconf('SC_PAGE_SIZE') * os.sysconf('SC_PHYS_PAGES') / 2 ** 30
    env = {'machine': f'{cpu}, {os.cpu_count()} logical cores, {mem:.0f} GB RAM, {platform.system()} '
                      f'{platform.release()}, NVMe',
           'niio': f'git {shell(f"git -C {ROOT} rev-parse --short HEAD")}{dirty}, zig {shell("zig version")}, '
                      f'ReleaseFast, {threads()} threads',
           'others': f'Python {platform.python_version()}, numpy {np.__version__}, nibabel {nib.__version__}, '
                     f'indexed_gzip {indexed_gzip.__version__}, rapidgzip {rapidgzip.__version__}, '
                     f'{shell("pigz --version 2>&1")}; parallel readers get {threads()} threads',
           'date': time.strftime('%Y-%m-%d')}
    json.dump(env, open(OUT / 'env.json', 'w'), indent=1)


def report():
    rows = list(csv.DictReader(open(OUT / 'results.csv')))
    env = json.load(open(OUT / 'env.json'))
    lines = ['# Gzip baselines: OpenNeuro .nii.gz as published', '',
             'Produced by [scripts/bench/bench_gzip.py](../bench_gzip.py) ([README](../README.md#bench_gzippy) defines '
             'the readers); raw numbers in '
             '[results.csv](results.csv). Every reader returns the stored-dtype array; best of 3 per file.', '',
             f'- Machine: {env["machine"]}', f'- niio: {env["niio"]}', f'- {env["others"]}',
             f'- Date: {env["date"]}', '',
             '## Summary', '', 'Whole set = summed time over the files; speed-up = reader time / niio time, median '
             'over the files.', '',
             '| cache | reader | whole set | median speed-up of niio |', '|---|---|---:|---:|']
    for cache in ('warm', 'cold'):
        subset = [row for row in rows if row['cache'] == cache]
        for reader in READERS:
            total = sum(float(row[f'{reader}_ms']) for row in subset) / 1e3
            ratios = [float(row[f'{reader}_ms']) / float(row['niio_ms']) for row in subset]
            ratio = '-' if reader == 'niio' else f'{statistics.median(ratios):.1f}x'
            lines.append(f'| {cache} | {reader} | {total:.2f} s | {ratio} |')
    count = len(rows) // 2
    warm = [row for row in rows if row['cache'] == 'warm']
    size = sum(float(row['file_mb']) for row in warm)
    beaten = [row for row in warm if float(row['rapidgzip_ms']) < float(row['niio_ms'])]
    sizes = ', '.join(f'{float(row["file_mb"]):.0f}' for row in sorted(beaten, key=lambda row: float(row['file_mb'])))
    lines += ['', f'{count} files, {size:.0f} MB compressed. pigz and rapidgzip only decompress (no NIfTI parsing).',
              f'rapidgzip is faster than niio on {len(beaten)} of {count} files (warm; {sizes} MB).',
              '', '## Per file (warm cache, ms)', '',
              '| dataset | MB | ' + ' | '.join(READERS) + ' |', '|---|---:|' + '---:|' * len(READERS)]
    for row in rows:
        if row['cache'] == 'warm':
            times = ' | '.join(f'{float(row[f"{reader}_ms"]):.0f}' for reader in READERS)
            lines.append(f'| {row["dataset"]} | {float(row["file_mb"]):.0f} | {times} |')
    (OUT / 'RESULTS.md').write_text('\n'.join(lines) + '\n')
    print('\n'.join(lines[:22]))


if __name__ == '__main__':
    import argparse
    description = 'Gzip baselines on the OpenNeuro .nii.gz files (see scripts/bench/README.md)'
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument('command', choices=['run', 'report'])
    parser.add_argument('datadir', nargs='?')
    parser.add_argument('--runs', type=int, default=3)
    args = parser.parse_args()
    if args.command == 'run':
        run(args.datadir, args.runs)
    else:
        report()
