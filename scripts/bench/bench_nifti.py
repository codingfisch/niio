# python scripts/bench/bench_nifti.py <tmpdir>
# transform-only time (canonical float32 load into a preallocated array) for the axis layouts of real orientations,
# 256x256x180, ms, best of 15 on 1 thread / all threads
import os
import sys
import time
import numpy as np
sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..', '..', 'bindings', 'python'))
import niio

LAYOUTS = {'RAS (identity)': [(0, 1), (1, 1), (2, 1)],  # stored axis i,j,k -> (world axis, sign)
           'LAS (x flip)': [(0, -1), (1, 1), (2, 1)],
           'sagittal PIR-like (jq=2)': [(2, -1), (0, -1), (1, 1)],
           'coronal (jq=0, y<->z)': [(0, 1), (2, 1), (1, 1)],
           'sagittal slices (k=x, jq=1)': [(1, 1), (2, 1), (0, 1)],
           'x<->y (jq=1)': [(1, 1), (0, 1), (2, 1)],
           'x<->z (jq=2)': [(2, 1), (1, 1), (0, 1)]}


def best(f, n):
    t = []
    for _ in range(n):
        s = time.perf_counter()
        f()
        t.append(time.perf_counter() - s)
    return min(t) * 1e3


def affine(cols):
    a = np.zeros((4, 4))
    a[3, 3] = 1
    for i, (w, sign) in enumerate(cols):
        a[w, i] = sign
    return a


def main(tmp):
    os.makedirs(tmp, exist_ok=True)
    p = f'{tmp}/p.nii'
    rng = np.random.default_rng(0)
    for dt in (np.float32, np.int16):
        x = rng.integers(0, 1000, (256, 256, 180)).astype(dt)
        print(f'{np.dtype(dt).name} {x.shape}   (ms: 1 thread / all threads)')
        for name, cols in LAYOUTS.items():
            niio.save(p, x, affine=affine(cols))
            out = np.empty(niio.load(p, canonical=True, dtype=np.float32).array.shape, np.float32, order='F')
            t = []
            for threads in (1, 0):
                niio.set_threads(threads)
                t.append(best(lambda: niio.load(p, canonical=True, dtype=np.float32, out=out), 15))
            niio.set_threads(0)
            print(f'  {name:28}{t[0]:7.1f} /{t[1]:6.1f}')


if __name__ == '__main__':
    if len(sys.argv) != 2:
        sys.exit('usage: bench_nifti.py <tmpdir>')
    main(sys.argv[1])
