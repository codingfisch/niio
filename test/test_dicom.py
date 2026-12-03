# DICOM vs dcm2niix, pydicom and libjpeg (--data); expected counts: test/data/baselines.toml
# (UPDATE_BASELINE=1 stores)
import io
import os
import re
import glob
import json
import pytest
import shutil
import hashlib
import tempfile
import subprocess
import collections
import numpy as np

import common
from common import (EXE as exe, Checker, baseline, baseline_keys, by_series, dataset, dcm2niix,
                    dcm2niix_cache_dir,
                    load_canonical, need, reference_dir, series_num, store_baseline, updating, NIBABEL_DEPS, REF_DEPS)


def sets(section, quick=common.QUICK_SETS):
    # `quick` ones run with --data, others --full
    return [pytest.param(ds, marks=pytest.mark.data if ds in quick else pytest.mark.full)
            for ds in baseline_keys(section)]


def prepare(ds, work, exts, ref=None):
    # `ref`: directory of the set with ready-made dcm2niix output, else the cached dcm2niix run
    root = dataset(ds)
    our_dir = f'{work}/ours'
    shutil.rmtree(our_dir, ignore_errors=True)
    os.makedirs(our_dir)
    if ref:
        ref_dir = f'{work}/ref'
        shutil.rmtree(ref_dir, ignore_errors=True)
        os.makedirs(ref_dir)
        for f in os.listdir(f'{root}/{ref}'):
            if f.endswith(exts):
                shutil.copy(f'{root}/{ref}/{f}', ref_dir)
    else:
        ref_dir = dcm2niix_cache_dir(work)
        dcm2niix(root, ref_dir)
    return root, our_dir, ref_dir


def converted(ds):
    need(*REF_DEPS)  # shared by test_vs_dcm2niix and test_bvec
    ref = baseline('dicom', ds).get('ref')
    def make(work):
        root, our_dir, _ = prepare(ds, work, ('.nii', '.bval', '.bvec'), ref)
        r = subprocess.run([exe, 'dicom', root, our_dir, 'nii'], capture_output=True, text=True)
        open(f'{work}/niio.log', 'w').write(r.stderr)
    dataset(ds)
    return common.once(os.path.join(common.WORK, ds), make)


def check_counts(section, ds, got, verdict, line):
    if updating():
        store_baseline(section, ds, got if isinstance(got, int) else baseline(section, ds) | got)
    else:
        assert verdict, line


@pytest.mark.parametrize('ds', sets('dicom'))
def test_vs_dcm2niix(ds, note):
    want = baseline('dicom', ds)
    work = converted(ds)
    our_dir, ref_dir = f'{work}/ours', reference_dir(work)
    import nibabel as nib
    ours = by_series(our_dir, '.nii')

    def adc_matches(f, a):
        # dcm2niix appends the trace/ADC volume
        parts = [np.asanyarray(nib.as_closest_canonical(nib.load(f'{our_dir}/{g}')).dataobj)
                 for g in ours.get(series_num(f), [])]
        parts = sorted(parts, key=lambda x: -x.ndim)
        try:
            b = np.concatenate([p if p.ndim == 4 else p[..., None] for p in parts], axis=3)
        except Exception:
            return False
        if b.ndim == 4 and b.shape[3] == 1 and a.ndim == 3:
            b = b[..., 0]
        return b.shape == a.shape and np.allclose(a.astype(float), b.astype(float), rtol=1e-4,
                                                  atol=1e-3)

    order = ['match', 'affine', 'data', 'shape', 'missing']
    stats = {'match': 0, 'data': 0, 'affine': 0, 'shape': 0, 'missing': 0}
    bad = []
    for f in sorted(os.listdir(ref_dir)):
        if not f.endswith('.nii'):
            continue
        a, aff_a = load_canonical(f'{ref_dir}/{f}')
        best, nt_best = 'missing', ''
        if f.endswith('_ADC.nii'):
            ok = adc_matches(f, a)
            stats['match' if ok else 'data'] += 1
            if not ok:
                bad.append((f, 'data', 'ADC concat'))
            continue
        for g in ours.get(series_num(f), []):
            b, aff_b = load_canonical(f'{our_dir}/{g}')
            if a.shape != b.shape:
                res, nt = 'shape', f'{a.shape} vs {b.shape}'
            else:
                same = np.allclose(a.astype(np.float64), b.astype(np.float64), atol=1e-3, rtol=1e-4)
                if not same:
                    corr = np.corrcoef(a.ravel().astype(float), b.ravel().astype(float))[0, 1] if a.size > 1 else None
                    res, nt = 'data', '' if corr is None else f'corr={corr:.3f}'
                elif not np.allclose(aff_a, aff_b, atol=2e-3):
                    res, nt = 'affine', f'max diff {np.abs(aff_a-aff_b).max():.4f}'
                else:
                    res, nt = 'match', ''
            best, nt_best = min([(best, nt_best), (res, nt)], key=lambda t: order.index(t[0]))
        stats[best] += 1
        if best != 'match':
            bad.append((f, best, nt_best))
    for f, b, n in bad[:40]:
        print(f'  {b:8} {f}  {n}')
    print(stats)
    other = sum(stats.values()) - stats['match']
    line = f"{stats['match']} match, {other} differ (expected >= {want['match']} / <= {want['other']})"
    check_counts('dicom', ds, {'match': stats['match'], 'other': other},
                 stats['match'] >= want['match'] and other <= want['other'], f'{line}; {bad[:5]}')
    note(line)


@pytest.mark.parametrize('ds', sets('bvec'))  # in world coordinates
def test_bvec(ds, note):
    want = baseline('bvec', ds)
    work = converted(ds)
    our_dir, ref_dir = f'{work}/ours', reference_dir(work)
    import nibabel as nib

    def world(nii, base):
        A = nib.load(nii).affine[:3, :3]
        bvec = np.loadtxt(base + '.bvec').reshape(3, -1).T
        bval = np.loadtxt(base + '.bval').reshape(-1)
        R = A / np.linalg.norm(A, axis=0)
        v = bvec.copy()
        if np.linalg.det(A) > 0:
            v[:, 0] *= -1       # FSL convention
        return v @ R.T, bval

    stats = {'ok': 0, 'signflip': 0, 'bad': 0, 'bval': 0, 'nobvec_ours': 0}
    rows = []
    ours = by_series(our_dir, '.nii')
    for f in sorted(os.listdir(ref_dir)):
        if not f.endswith('.bvec'):
            continue
        base = f[:-5]
        rb = f'{ref_dir}/{base}'
        if base.endswith('_ADC'):
            continue
        a = nib.as_closest_canonical(nib.load(rb + '.nii'))
        ad = np.asanyarray(a.dataobj)
        partner = None
        for g in ours.get(series_num(f), []):
            b = nib.as_closest_canonical(nib.load(f'{our_dir}/{g}'))
            if b.shape == a.shape and np.allclose(np.asanyarray(b.dataobj).astype(float),
                                                  ad.astype(float), rtol=1e-4,
                                                  atol=1e-3):
                partner = g[:-4]
        if partner is None:
            rows.append((base, 'no matching nii'))
            continue
        ob = f'{our_dir}/{partner}'
        if not os.path.exists(ob + '.bvec'):
            stats['nobvec_ours'] += 1
            rows.append((base, 'we wrote no bvec'))
            continue
        wr, br = world(rb + '.nii', rb)
        wo, bo = world(ob + '.nii', ob)
        if br.shape != bo.shape or not np.allclose(br, bo, rtol=0.02, atol=1):
            stats['bval'] += 1
            rows.append((base, f'bval differ ref {br[:5]} ours {bo[:5]}'))
            continue
        nz = br > 0
        d = np.abs(wr[nz] - wo[nz]).max() if nz.any() else 0
        if d < 2e-3:
            stats['ok'] += 1
        elif np.abs(wr[nz] + wo[nz]).max() < 2e-3:
            stats['signflip'] += 1
            rows.append((base, 'all vectors sign-flipped'))
        else:
            stats['bad'] += 1
            i = np.argmax(np.abs(wr - wo).max(1) * nz)
            rows.append((base, f'max diff {d:.3f}; vol {i}: ref {np.round(wr[i],3)} ours {np.round(wo[i],3)}'))
    print(stats)
    for r in rows[:30]:
        print('  ', *r)
    line = f"{stats['ok']} ok (expected >= {want})"
    wrong = stats['bad'] + stats['signflip'] + stats['bval'] + stats['nobvec_ours']
    check_counts('bvec', ds, stats['ok'], stats['ok'] >= want and wrong == 0,
                 f'{line}; {stats}; {rows[:5]}')
    note(line)


# sidecar field -> relative tolerance
NUMERIC = {'EchoTime': 1e-4, 'RepetitionTime': 1e-4, 'InversionTime': 1e-4, 'FlipAngle': 1e-4,
           'MagneticFieldStrength': 1e-3,
           'ImagingFrequency': 1e-6, 'SliceThickness': 1e-4, 'SpacingBetweenSlices': 1e-4, 'EffectiveEchoSpacing': 1e-3,
           'TotalReadoutTime': 1e-3, 'PixelBandwidth': 1e-4, 'BandwidthPerPixelPhaseEncode': 1e-4, 'DwellTime': 1e-3,
           'PercentPhaseFOV': 1e-4, 'PercentSampling': 1e-4, 'MultibandAccelerationFactor': 0, 'PhaseEncodingSteps': 0,
           'EchoNumber': 0, 'SeriesNumber': 0}
TEXT = ['Modality', 'Manufacturer', 'ManufacturersModelName', 'SoftwareVersions',
        'SeriesDescription', 'ProtocolName',
        'ScanningSequence', 'SequenceVariant', 'ScanOptions', 'SequenceName', 'ImageType', 'ReceiveCoilName']


def secs(t):
    h, m, s = t.split(':')
    return int(h) * 3600 + int(m) * 60 + float(s)


def world_dir(js, affine):
    # 'A' for signed ('j-'), 'AP' for an axis
    d = js.get('PhaseEncodingDirection') or js.get('PhaseEncodingAxis')
    if d is None:
        return None
    v = affine[:3, 'ijk'.index(d[0])] * (-1 if d.endswith('-') else 1)
    k = int(np.argmax(np.abs(v)))
    return ('RL', 'AP', 'SI')[k][int(v[k] < 0)] if 'PhaseEncodingDirection' in js else ('RL', 'AP', 'SI')[k]


def slices_in_world_order(js, affine):
    t = np.asarray(js['SliceTiming'], float)
    v = affine[:3, 2]
    return t[::-1] if v[np.argmax(np.abs(v))] < 0 else t


def sidecar_diff(ref, ours, aff_r, aff_o):
    bad = []  # 'field': differs, '~field': missing, '+PhaseEncoding'
    for k, tol in NUMERIC.items():
        if k in ref and k not in ours:
            bad.append('~' + k)
        elif k in ref and abs(ref[k] - ours[k]) > tol * abs(ref[k]) + 1e-12:
            bad.append(k)
    for k in TEXT:
        if k in ref and k not in ours:
            bad.append('~' + k)
        elif k in ref and ours[k] != ref[k]:
            bad.append(k)
    if 'AcquisitionTime' in ref and 'AcquisitionTime' not in ours:
        bad.append('~AcquisitionTime')
    elif 'AcquisitionTime' in ref and abs(secs(ref['AcquisitionTime']) - secs(ours['AcquisitionTime'])) > 2e-3:
        bad.append('AcquisitionTime')
    if 'PhaseEncodingDirection' in ref and 'PhaseEncodingDirection' not in ours:
        bad.append('~PhaseEncodingDirection')
    elif 'PhaseEncodingDirection' in ref and world_dir(ref, aff_r) != world_dir(ours, aff_o):
        bad.append('PhaseEncodingDirection')
    if 'PhaseEncodingAxis' in ref:
        # ours knows the polarity too: only the axis is comparable
        if 'PhaseEncodingDirection' in ours:
            ours = {**ours, 'PhaseEncodingAxis': ours['PhaseEncodingDirection'][0]}
            del ours['PhaseEncodingDirection']
        if world_dir(ref, aff_r) != world_dir(ours, aff_o):
            bad.append('PhaseEncodingAxis')
    pe = {'PhaseEncodingDirection', 'PhaseEncodingAxis'}
    if not (pe & ref.keys()) and pe & ours.keys():
        bad.append('+PhaseEncoding')  # e.g. 3D MP-RAGE: dcm2niix leaves the direction out
    if 'SliceTiming' in ref:
        if 'SliceTiming' not in ours:
            bad.append('~SliceTiming')
        elif len(ours['SliceTiming']) != len(ref['SliceTiming']):
            bad.append('SliceTiming')
        # Siemens CSA times jitter by 2.5 ms between volumes
        elif not np.allclose(slices_in_world_order(ref, aff_r), slices_in_world_order(ours, aff_o),
                             atol=3e-3):
            bad.append('SliceTiming')
    return bad


@pytest.mark.parametrize('ds', sets('sidecar', quick=()))
def test_sidecar(ds, note):
    need(*REF_DEPS)
    import nibabel as nib
    want = baseline('sidecar', ds)
    root, our_dir, ref_dir = prepare(ds, os.path.join(common.WORK, ds + '_sidecar'),
                                     ('.nii', '.json'))
    subprocess.run([exe, 'dicom', root, our_dir, 'nii'], capture_output=True)
    ours = {k: [g[:-5] for g in v] for k, v in by_series(our_dir, '.json').items()}
    # wrong: a different value (bug), else only lacking (gap)
    stats = {'series': 0, 'ok': 0, 'wrong': 0, 'nomatch': 0}
    fields = {}
    examples = []
    for f in sorted(os.listdir(ref_dir)):
        if not f.endswith('.json') or f.endswith('_ADC.json'):
            continue
        base = f[:-5]
        ref = json.load(open(f'{ref_dir}/{f}'))
        nr = nib.load(f'{ref_dir}/{base}.nii')
        best = None
        for g in ours.get(series_num(f), []):
            no = nib.load(f'{our_dir}/{g}.nii')
            if sorted(no.shape) != sorted(nr.shape):
                continue
            bad = sidecar_diff(ref, json.load(open(f'{our_dir}/{g}.json')), nr.affine, no.affine)
            if best is None or len(bad) < len(best[0]):
                best = (bad, g)
        stats['series'] += 1
        if best is None:
            stats['nomatch'] += 1
            examples.append((base, ['no matching series']))
        elif not best[0]:
            stats['ok'] += 1
        else:
            stats['wrong'] += any(not k.startswith('~') for k in best[0])
            for k in best[0]:
                fields[k] = fields.get(k, 0) + 1
            examples.append((base, best[0]))
    print({**stats, 'fields': fields})
    for b, bad in examples[:30]:
        print(f'  {b}: {", ".join(bad)}')
    line = (f"{stats['ok']}/{stats['series']} identical, {stats['wrong']} with a different value (expected >= "
            f"{want['ok']} / <= {want['wrong']})")
    check_counts('sidecar', ds, {'ok': stats['ok'], 'wrong': stats['wrong']},
                 stats['ok'] >= want['ok'] and stats['wrong'] <= want['wrong'], f'{line}; {examples[:5]}')
    note(line)


@pytest.mark.full
def test_cli_options(note):
    root, work = dataset('dcm_qa'), os.path.join(common.WORK, 'cli_options')
    shutil.rmtree(work, ignore_errors=True)
    check = Checker()

    def run(name, *args, ext='nii'):
        out = f'{work}/{name}'
        r = subprocess.run([exe, 'dicom', *args, root, out, ext], capture_output=True, text=True)
        return r, sorted(os.listdir(out)) if os.path.isdir(out) else []

    first_dicom = next(os.path.join(dp, n) for dp, _, ns in os.walk(root) for n in sorted(ns)
                       if n.lower().endswith(('.dcm', '.ima')))
    os.makedirs(f'{work}/nest/a/b')  # depth: a file two levels down
    shutil.copy(first_dicom, f'{work}/nest/a/b/x.dcm')
    for d, found in ((1, False), (2, True)):
        subprocess.run([exe, 'dicom', '-b', 'n', '-d', str(d), f'{work}/nest',
                        f'{work}/nest_out{d}'],
                       capture_output=True, text=True)
        got = len(os.listdir(f'{work}/nest_out{d}')) if os.path.isdir(f'{work}/nest_out{d}') else 0
        check((got > 0) == found, f'-d {d} on a file two levels down: {got} outputs')
    # aux_file cuts at 23 chars
    r, f = run('comment', '-c', 'hello niio test comment that is long', '-n', '11')
    nii = [x for x in f if x.endswith('.nii')]
    check(nii and open(f'{work}/comment/{nii[0]}', 'rb').read(352)[228:252].rstrip(b'\0') == b'hello niio test comment',
          '-c comment in aux_file (cut at 23 chars)')
    r, f = run('all', '-i')
    check(len(f) > 0, '-i runs')
    r, f = run('level', '-9', '-n', '11', ext='nii.gz')
    check(any(x.endswith('.nii.gz') for x in f), '-9 accepted')
    r, f = run('nojson', '-b', 'n', '-n', '11')
    check(f and not any(x.endswith('.json') for x in f), f'-b n writes no sidecar: {f}')
    r = subprocess.run([exe, 'dicom', '-s', 'y', first_dicom, f'{work}/single'],
                       capture_output=True, text=True)
    check(r.returncode == 0 and len(os.listdir(f'{work}/single')) >= 1,
          f'-s y converts one file: {r.stderr[-200:]}')
    r, f = run('tmpl', '-n', '10', '-f', 'sub_%s_%m', ext='nii.gz')
    check(len(f) == 4 and all(x.startswith('sub_10_Si') for x in f), f'-f / -n: {f}')
    check(sum(x.endswith('.json') for x in f) == 2 and sum(x.endswith('.nii.gz') for x in f) == 2,
          'json + nii.gz per series')
    check(any(x.startswith('sub_10_Si') and x.endswith('a.nii.gz') for x in f),
          f'-f name clash gets a suffix: {f}')
    js = [x for x in f if x.endswith('.json')]
    d = json.load(open(f'{work}/tmpl/{js[0]}'))
    check(d.get('Manufacturer') == 'Siemens' and 'PatientName' not in d and 'ConversionSoftware' in d,
          'sidecar content, no patient fields')
    r, f = run('codes', '-n', '11', '-f', '%v_%t_%r', '-b', 'n')
    check(len(f) >= 1 and all(re.fullmatch(r'Siemens_\d{14}_\d+\.nii', x) for x in f),
          f'-f %v %t (date+time) %r: {f}')
    r = subprocess.run([exe, 'dicom', '-f', '%n', root, f'{work}/bad'], capture_output=True,
                       text=True)
    check(r.returncode != 0 and 'UnknownCode' in r.stderr, '-f %n (patient name) is rejected')
    r = subprocess.run([exe, 'dicom', '--bogus', root, f'{work}/bad'], capture_output=True,
                       text=True)
    check(r.returncode != 0, 'unknown option rejected')
    note(check.verdict('dicom cli options'))


@pytest.mark.data
def test_parser_vs_pydicom(note):
    need('pydicom')
    import pydicom
    root = dataset('dcm_qa_ge')
    files = [os.path.join(d, f) for d, _, fs in os.walk(root) if '/.git' not in d for f in fs]
    bad = collections.Counter()
    n = 0
    errs = collections.Counter()
    ex = {}
    def floats(x):
        return [float(v) for v in x]
    def check_field(name, a, b):
        if not np.allclose(np.asarray(a, float), np.asarray(b, float), atol=1e-4):
            bad[name] += 1
            ex.setdefault(name, (path, a, b))
    for i in range(0, len(files), 200):
        chunk = files[i:i + 200]
        out = subprocess.run([exe, 'dicom-info'] + chunk, capture_output=True, text=True).stdout
        for line in out.splitlines():
            try:
                j = json.loads(line.replace(': ', ':'))
            except Exception:
                errs['json'] += 1
                ex.setdefault('json', line[:200])
                continue
            if 'error' in j:
                errs[j['error']] += 1
                ex.setdefault(j['error'], j['path'])
                continue
            try:
                ds = pydicom.dcmread(j['path'], stop_before_pixels=True)
            except Exception:
                continue
            n += 1
            path = j['path']
            check_field('rows', j['rows'], ds.Rows)
            check_field('cols', j['cols'], ds.Columns)
            check_field('series', int(j['snum']), int(getattr(ds, 'SeriesNumber', 0) or 0))
            check_field('inst', j['inst'], int(getattr(ds, 'InstanceNumber', 0) or 0))
            if hasattr(ds, 'ImagePositionPatient'):
                check_field('ipp', j['ipp'], floats(ds.ImagePositionPatient))
            if hasattr(ds, 'ImageOrientationPatient'):
                check_field('iop', j['iop'], floats(ds.ImageOrientationPatient))
            if hasattr(ds, 'PixelSpacing'):
                check_field('ps', j['ps'], floats(ds.PixelSpacing))
            check_field('bits', j['bits'], ds.BitsAllocated)
            check_field('repr', j['repr'], ds.PixelRepresentation)
            check_field('slope', j['slope'], float(getattr(ds, 'RescaleSlope', 1) or 1))
            check_field('icpt', j['icpt'], float(getattr(ds, 'RescaleIntercept', 0) or 0))
            check_field('uid', 1 if j['series'] == str(ds.SeriesInstanceUID) else 0, 1)
            check_field('frames', j['frames'], int(getattr(ds, 'NumberOfFrames', 1) or 1))
    for k, v in ex.items():
        print('  e.g.', k, v)
    line = f'{n} files compared, {sum(bad.values())} field mismatches, {sum(errs.values())} parse errors'
    # parse errors are expected for non-DICOM files in the tree
    assert not bad, f'{line}: {dict(bad)}; e.g. {ex}'
    note(line)


def convert_sha1(path):
    with tempfile.TemporaryDirectory() as out:
        r = subprocess.run([exe, 'dicom', path, out, 'nii'], capture_output=True, text=True)
        def sha1(f):
            return hashlib.sha1(open(f'{out}/{f}', 'rb').read()).hexdigest()
        res = {f.rsplit('_', 1)[0]: sha1(f) for f in os.listdir(out) if f.endswith('.nii')}
    return res, [l for l in r.stderr.splitlines() if l.startswith('skipped')]


def identical(paths):
    refres, _ = convert_sha1(paths[0][0])
    lines = [f'{paths[0][1]}: {len(refres)} series']
    assert refres, lines[0]  # an empty reference would make everything "identical"
    bad = 0
    for p, name in paths[1:]:
        res, skipped = convert_sha1(p)
        same = sum(res.get(k) == v for k, v in refres.items())
        lines.append(f'{name}: {same}/{len(refres)} series byte-identical to the reference'
                     + (f'  ({len(skipped)} skipped: {skipped[0].split(": ")[-1]})' if skipped else ''))
        bad += len(refres) - same
    assert bad == 0, '; '.join(lines)
    return lines


@pytest.mark.data
def test_codecs_vs_uncompressed(note):
    need('pydicom')
    base = dataset('dcm_qa_enh_compressed', 'In', 'raw')[:-len('/raw')]
    note(identical([(f'{base}/{d}', d) for d in ('raw', 'rle', 'jpeg', 'j2k', 'jpegls')])[-1])


@pytest.mark.full
def test_deflated(tmp_path, note):
    need('pydicom')
    import pydicom
    from pydicom.uid import DeflatedExplicitVRLittleEndian
    src, dst = dataset('dcm_qa_ge', 'In', '01_Ax_DWI_TENSOR_R2'), str(tmp_path / 'deflated')
    os.makedirs(dst)
    for f in sorted(glob.glob(f'{src}/*')):
        ds = pydicom.dcmread(f)
        ds.file_meta.TransferSyntaxUID = DeflatedExplicitVRLittleEndian
        ds.save_as(f'{dst}/{os.path.basename(f)}', enforce_file_format=True)
    note(identical([(src, src), (dst, 'deflated')])[-1])


@pytest.mark.full
def test_tilt(note):
    need(*NIBABEL_DEPS)
    import nibabel as nib
    root, work = dataset('dcm_qa_ct', 'In'), os.path.join(common.WORK, 'tilt')
    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(work)
    r = subprocess.run([exe, 'dicom', root, work, 'nii', '-t', 'y'], capture_output=True, text=True)
    print(r.stderr.strip().splitlines()[-1])

    def trilinear(vol, ijk):
        f = np.floor(ijk).astype(int)
        w = ijk - f
        out = np.zeros(len(ijk))
        ok = np.all((ijk >= 0) & (ijk <= np.array(vol.shape) - 1), axis=1)
        for dx in (0, 1):
            for dy in (0, 1):
                for dz in (0, 1):
                    ww = (w[:, 0] if dx else 1 - w[:, 0]) * (w[:, 1] if dy else 1 - w[:, 1]) \
                        * (w[:, 2] if dz else 1 - w[:, 2])
                    idx = np.clip(f + np.array([dx, dy, dz]), 0, np.array(vol.shape) - 1)
                    out += ww * vol[idx[:, 0], idx[:, 1], idx[:, 2]]
        return out, ok

    n_ok = bad = 0
    for t in sorted(glob.glob(work + '/*_Tilt.nii')):
        plain = nib.load(t[:-len('_Tilt.nii')] + '.nii')
        tilt = nib.load(t)
        T = np.asanyarray(tilt.dataobj).astype(float)
        O = np.asanyarray(plain.dataobj).astype(float)
        normal = np.cross(tilt.affine[:3, 0], tilt.affine[:3, 1])
        shear = np.abs(normal / np.linalg.norm(normal) - tilt.affine[:3, 2] / np.linalg.norm(tilt.affine[:3, 2])).max()
        rng = np.random.default_rng(1)
        ijk = rng.uniform(0, 1, (60000, 3)) * (np.array(T.shape) - 1)
        tv, _ = trilinear(T, ijk)
        oi = (np.linalg.inv(plain.affine) @ (tilt.affine @ np.c_[ijk, np.ones(len(ijk))].T)).T[:,
                                                                                               :3]
        ov, ok = trilinear(O, oi)
        # inside the original, away from the end slices
        m = ok & (oi[:, 2] > 1) & (oi[:, 2] < O.shape[2] - 2)
        err = np.abs(tv[m] - ov[m]).mean()
        # interpolation noise ~3, wrong origin: hundreds
        good = m.sum() > 1000 and err < 12 and shear < 1e-6
        print(f'{os.path.basename(t)}: shear {shear:.1e}, mean error {err:.2f}, {m.sum()} points',
              'ok' if good else 'BAD')
        n_ok += good
        bad += not good
    line = f'tilt: {n_ok}/{n_ok + bad} corrected volumes consistent with the original'
    assert not bad and n_ok > 0, line
    note(line)


@pytest.mark.data
def test_rgb(note):
    need(*NIBABEL_DEPS, 'PIL', 'pydicom')
    import nibabel as nib, pydicom
    from pydicom.encaps import generate_frames
    from PIL import Image
    root, work = dataset('dcm_qa_rgb'), os.path.join(common.WORK, 'rgb')
    dataset('dcm_qa_rgb', 'In')
    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(work)
    r = subprocess.run([exe, 'dicom', root + '/In', work, 'nii'], capture_output=True, text=True)
    print(r.stderr.strip().splitlines()[-1])

    def arr(p, canonical=True):
        im = nib.load(p)
        a = np.asanyarray((nib.as_closest_canonical(im) if canonical else im).dataobj)
        if a.dtype.names:
            a = np.stack([a[n] for n in a.dtype.names], -1)  # RGB24 -> trailing axis of 3
        return a.astype(int)

    bad = []
    n_ok = 0
    for f in sorted(glob.glob(root + '/Ref/*.nii')):
        n = int(re.search(r'_(\d+)\.nii$', f).group(1))
        case = os.path.basename(f)[:-len(str(n)) - 5]
        o = glob.glob(f'{work}/{n}_*.nii')
        if not o:
            bad.append(f'missing {case}')
            continue
        b = arr(o[0])
        if case == 'jpeg_baseline_ybr422':
            ds = pydicom.dcmread(f'{root}/In/{case}/{case}.dcm')
            a = np.asarray(Image.open(io.BytesIO(next(generate_frames(ds.PixelData)))).convert('RGB')).astype(int)
            b = arr(o[0], canonical=False)[:, :, 0, :].transpose(1, 0, 2)
            tol = 1
        else:
            a = arr(f)
            tol = 1 if case == 'j2k_ict' else 0
        if a.shape != b.shape or np.abs(a - b).max() > tol:
            bad.append(f'{case} {a.shape} {b.shape}')
        else:
            n_ok += 1
    line = f'rgb: {n_ok}/{n_ok + len(bad)} cases match'
    assert not bad, f'{line}: {bad}'
    note(line)
