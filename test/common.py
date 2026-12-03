# conftest.py sets DATA (the --data DIR or None) and WORK (where fixtures go)
import os
import re
import sys
import json
import fcntl
import pytest
import shutil
import hashlib
import tomllib
import subprocess
import numpy as np
import importlib.util

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..')
EXE = os.path.join(ROOT, 'zig-out', 'bin', 'niio')  # the CLI built by `zig build`
BASELINES = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'data', 'baselines.toml')
DATA = WORK = None
# --data: a set or more per vendor, the rest needs --full
QUICK_SETS = ('dcm_qa', 'dcm_qa_ge', 'dcm_qa_philips', 'dcm_qa_uih', 'dcm_qa_canon',
              'dcm_qa_toshiba')
# nibabel reads .nii.zst through backports.zstd
NIBABEL_DEPS = ('nibabel',) + (('backports.zstd',) if sys.version_info < (3, 14) else ())
FIXTURE_DEPS = NIBABEL_DEPS + ('zstd', 'gzip')  # fixtures made with the zstd / gzip programs
REF_DEPS = NIBABEL_DEPS + ('dcm2niix',)       # comparisons against dcm2niix output


class Checker:
    def __init__(self):  # check = Checker(); check(cond, 'what'); check.verdict('label')
        self.n = 0; self.failed = []

    def __call__(self, cond, what):
        self.n += 1
        if not cond:
            self.failed.append(what)
            print('FAIL', what)
        return bool(cond)

    def verdict(self, label, extra=''):
        line = f'{label}: {self.n - len(self.failed)}/{self.n} ok{extra}'
        assert not self.failed, f'{line}; failed: {", ".join(map(str, self.failed[:10]))}'
        return line


def missing(needs):
    def have(mod):  # importable Python modules or programs on PATH
        try:
            return importlib.util.find_spec(mod) is not None
        except ImportError:
            return False  # parent package missing (backports.zstd without backports)
    return [x for x in needs if not (shutil.which(x) or have(x))]


def need(*needs):
    if miss := missing(needs):
        pytest.skip('needs ' + ', '.join(miss))


def dataset(name, *sub):
    p = os.path.join(DATA, 'dcm', name, *sub)
    if not os.path.isdir(p):
        pytest.skip(f'{os.path.join(name, *sub)} not fetched (fetch_data.py --only {name})')
    return p


def once(path, make):
    path = str(path)  # once per test run, also across xdist workers; a failure fails all
    os.makedirs(os.path.dirname(path), exist_ok=True)
    run, stamp = os.environ['NIIO_TEST_RUN'], path + '.run'
    with open(path + '.lock', 'w') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        got = open(stamp).read() if os.path.isfile(stamp) else ''
        if got == run:
            return path
        if got == run + ' failed':
            raise RuntimeError(f'making {path} failed (see the first test that needed it)')
        try:
            make(path)
        except BaseException:
            open(stamp, 'w').write(run + ' failed')
            raise
        open(stamp, 'w').write(run)
    return path


def baseline(section, key):
    with open(BASELINES, 'rb') as f:
        b = tomllib.load(f).get(section, {})
    if key not in b:
        pytest.skip(f'no [{section}] {key} in test/data/baselines.toml')
    return b[key]


def baseline_keys(section):
    with open(BASELINES, 'rb') as f:
        return list(tomllib.load(f).get(section, {}))


def updating():
    return os.environ.get('UPDATE_BASELINE') == '1'  # store measurements instead of checking


def store_baseline(section, key, value):
    def fmt(value):  # appends new keys, keeps comments and alignment
        if isinstance(value, dict):
            return '{' + ', '.join(f'{k} = {json.dumps(x)}' for k, x in value.items()) + '}'
        return json.dumps(value)
    with open(os.path.join(WORK, 'baselines.lock'), 'w') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        lines = open(BASELINES).read().splitlines()
        start = lines.index(f'[{section}]') + 1
        end = next((i for i in range(start, len(lines)) if lines[i].startswith('[')), len(lines))
        while end > start and not lines[end - 1].strip():
            end -= 1
        i = next((i for i in range(start, end) if re.match(rf'{re.escape(key)}\s*=', lines[i])),
                 None)
        if i is None:
            lines.insert(end, f'{key} = {fmt(value)}')
        else:
            lines[i] = lines[i][:lines[i].index('=') + 2] + fmt(value)
        open(BASELINES + '.new', 'w').write('\n'.join(lines) + '\n')
        # readers in other workers see the old or the new file
        os.replace(BASELINES + '.new', BASELINES)


def import_niio():
    sys.path.insert(0, os.path.join(ROOT, 'bindings', 'python'))
    import niio
    return niio


def series_num(f, default=None):
    m = re.match(r'(\d+)_', os.path.basename(f))
    if m:
        return int(m.group(1))
    if default is None:
        raise ValueError(f'no series number in {f}')
    return default


def by_series(d, ext):
    out = {}
    for f in sorted(os.listdir(d)):
        if f.endswith(ext):
            out.setdefault(series_num(f), []).append(f)
    return out


def reference_dir(work):
    return f'{work}/ref' if os.path.isdir(f'{work}/ref') else dcm2niix_cache_dir(work)


def load_canonical(p, tolerant=False):
    import nibabel as nib  # RGB24: trailing axis; tolerant: keep too oblique layouts
    im = nib.load(p)
    try:
        im = nib.as_closest_canonical(im)
    except Exception:
        if not tolerant:
            raise
    a = np.asanyarray(im.dataobj)
    if a.dtype.names:
        a = np.stack([a[n] for n in a.dtype.names], -1)
    return a, im.affine


def dcm2niix_cache_dir(work):
    return os.path.join(os.path.dirname(os.path.abspath(work)), 'dcm2niix_ref',
                        os.path.basename(os.path.abspath(work)).removesuffix('_sidecar'))


def dcm2niix(root, out_dir):
    # reuses out_dir if made by the same dcm2niix from the same input (count, size, mtime); locked,
    # so parallel checks on one set convert it once
    os.makedirs(os.path.dirname(out_dir), exist_ok=True)
    with open(out_dir + '.lock', 'w') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        ver = subprocess.run(['dcm2niix', '-v'], capture_output=True, text=True).stdout
        n = size = 0
        newest = 0.0
        for d, _, fs in os.walk(root):
            for f in fs:
                st = os.stat(os.path.join(d, f))
                n += 1
                size += st.st_size
                newest = max(newest, st.st_mtime)
        key = hashlib.sha1(repr((ver, os.path.abspath(root), n, size, newest)).encode()).hexdigest()
        stamp = os.path.join(out_dir, '.key')
        if os.path.isfile(stamp) and open(stamp).read() == key:
            return
        shutil.rmtree(out_dir, ignore_errors=True)
        os.makedirs(out_dir)
        subprocess.run(['dcm2niix', '-z', 'n', '-b', 'y', '-ba', 'n', '-f', '%s_%d', '-o', out_dir,
                        root], capture_output=True)
        open(stamp, 'w').write(key)


def nifti_cases():
    import nibabel as nib  # seeded: tests can rebuild the images behind the files
    rng = np.random.default_rng(0)

    def smooth(shape):  # brain-ish: smooth blob + noise
        g = np.meshgrid(*[np.linspace(-1, 1, s) for s in shape], indexing='ij')
        r = sum(x**2 for x in g)
        return np.clip(1 - r, 0, None)

    S = (40, 48, 30)
    cases = {'i16': (smooth(S) * 1000 + rng.normal(0, 20, S)).clip(0).astype(np.int16),
             'f32': (smooth(S) * 100 + rng.normal(0, 1, S)).astype(np.float32),
             'u8': (smooth(S) * 255).astype(np.uint8),
             'f64_4d': rng.normal(size=(8, 9, 7, 5)),
             'u16': (smooth(S) * 4000).astype(np.uint16)}

    def affine_cases(a):
        aff = np.diag([1.5, 1.5, 2.0, 1])
        aff[:3, 3] = [-30, -40, -20]
        yield 'sform', nib.Nifti1Image(a, aff)
        q = nib.Nifti1Image(a, aff)
        q.set_sform(None, 0)
        q.set_qform(aff, 1)
        yield 'qform', q
        rot = nib.Nifti1Image(a, nib.affines.from_matvec(
            np.array([[0, 0, -1], [1.5, 0, 0], [0, 2, 0]]), [5, 6, 7]))
        yield 'rot', rot
        yield 'n2', nib.Nifti2Image(a, aff)
        be = nib.Nifti1Image(a, aff, header=nib.Nifti1Header(endianness='>'))
        be.set_data_dtype(a.dtype.newbyteorder('>'))
        yield 'bigendian', be

    for name, a in cases.items():
        for tag, img in affine_cases(a):
            if name == 'i16' or tag in ('sform', 'bigendian'):
                yield f'{name}_{tag}', img


def make_nifti_fixtures(out):
    import nibabel as nib  # _stream.nii.zst is nibabel's: no content size
    shutil.rmtree(out, ignore_errors=True)
    os.makedirs(out)
    for name, img in nifti_cases():
        base = os.path.join(out, f'{name}.nii')
        nib.save(img, base)
        subprocess.run(['gzip', '-kf', base], check=True)
        subprocess.run(['zstd', '-q', '-f', '-3', base, '-o', base + '.zst'], check=True)
        nib.save(img, base[:-4] + '_stream.nii.zst')
