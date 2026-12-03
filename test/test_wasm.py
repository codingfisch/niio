# wasm build and JS package vs native and nibabel (node)
import os
import json
import base64
import pytest
import tempfile
import subprocess
import numpy as np

import common
from common import need, NIBABEL_DEPS

JS_TEST = os.path.join(common.ROOT, 'bindings', 'js', 'test', 'test.mjs')
RAW_TEST = os.path.join(common.ROOT, 'test', 'wasm_raw_test.mjs')


def node(script, *args):
    need('node')
    r = subprocess.run(['node', script, *map(str, args)],
                       capture_output=True, text=True)
    out = (r.stdout + r.stderr).strip()
    assert r.returncode == 0, out[-3000:]
    return out.splitlines()[-1] if out else ''


def test_nifti(nifti, note):
    note(node(RAW_TEST, 'nifti', nifti))


def test_reorient(nifti, note):  # raw stored values: wasm does not scale
    need(*NIBABEL_DEPS)
    import nibabel as nib
    with tempfile.TemporaryDirectory() as tmp:
        out = os.path.join(tmp, 'canon.json')
        node(RAW_TEST, 'reorient', nifti, out)
        results = json.load(open(out))
    bad, n = [], 0
    for key, meta in sorted(results.items()):
        name, _, codes = key.partition('|')
        if name.endswith('.zst'):
            continue  # nibabel needs backports.zstd; the same data is covered as .nii / .nii.gz
        img = nib.load(os.path.join(nifti, name))
        n += 1
        # raw stored values (the wasm path does not scale)
        raw = np.asanyarray(img.dataobj.get_unscaled())
        ornt = nib.orientations.io_orientation(img.affine)
        if codes:
            ornt = nib.orientations.ornt_transform(ornt, nib.orientations.axcodes2ornt(codes))
        can = img.as_reoriented(ornt) if codes else nib.as_closest_canonical(img)
        ref_raw = nib.orientations.apply_orientation(raw, ornt)
        got = np.frombuffer(base64.b64decode(meta['data']),
                            dtype=raw.dtype.newbyteorder('<')).reshape(meta['shape'][:ref_raw.ndim],
                                                                       order='F')
        if not (tuple(meta['shape'][:ref_raw.ndim]) == ref_raw.shape and np.array_equal(got,
                                                                                        ref_raw)
                and np.allclose(np.array(meta['affine']).reshape(4, 4), can.affine, atol=1e-4)):
            bad.append(key)
    assert not bad, f'mismatch: {bad}'
    note(f'wasm reorient vs nibabel: {n} fixtures ok')


def test_js_package(nifti, note):
    note(node(JS_TEST, nifti, os.path.join(common.DATA, 'dcm', 'dcm_qa_philips') if common.DATA else ''))


@pytest.mark.parametrize('ds', [pytest.param('dcm_qa', marks=pytest.mark.full),
                                pytest.param('dcm_qa_philips', marks=pytest.mark.data),
                                pytest.param('dcm_qa_xa30', marks=pytest.mark.full)])
def test_dicom(ds, note):
    note(node(RAW_TEST, 'dicom', common.dataset(ds)))
