# Zig unit tests, the builds the other tests use, and the CLI on the NIfTI fixtures (no data;
# nibabel is the reference)
import os
import subprocess
import numpy as np

import common
from common import EXE as exe, need, nifti_cases, NIBABEL_DEPS


def test_zig_unit(request, note):
    r = subprocess.run([request.config.getoption('--zig'), 'build', 'test', '--summary', 'all'],
                       cwd=common.ROOT,
                       capture_output=True, text=True)
    assert r.returncode == 0, (r.stdout + r.stderr)[-3000:]
    note(next((l for l in r.stderr.splitlines() if 'tests passed' in l or 'Build Summary' in l),
              ''))


def test_zig_build(note):
    assert 'NIIO_TEST_BUILD' in os.environ, 'the session build did not run (collect-only?)'
    assert os.path.isfile(common.EXE) and os.path.isfile(os.path.join(common.ROOT, 'zig-out', 'bin',
                                                                      'niio.wasm'))
    note(f'ReleaseFast + wasm built in {os.environ["NIIO_TEST_BUILD"]} s')


def nibabel():
    need(*NIBABEL_DEPS)
    import nibabel
    return nibabel


def test_raw_equals_nibabel(nifti, tmp_path):
    nib = nibabel()
    for name, _ in nifti_cases():
        base = os.path.join(nifti, f'{name}.nii')
        for path in (base[:-4] + '_stream.nii.zst', base, base + '.gz', base + '.zst'):
            ref = np.asarray(nib.load(path).dataobj)
            raw = f'{tmp_path}/{os.path.basename(path)}.raw'
            subprocess.run([exe, 'raw', path, raw], check=True)
            got = np.fromfile(raw, dtype=ref.dtype.newbyteorder('<')).reshape(ref.shape, order='F')
            assert np.array_equal(got, ref), path


def test_info_affine_equals_nibabel(nifti):
    for name, image in nifti_cases():
        path = os.path.join(nifti, f'{name}.nii')
        info = subprocess.run([exe, 'info', path], capture_output=True, text=True).stdout
        affine = np.array([float(x) for x in info.split('affine')[1].split()]).reshape(4, 4)
        assert np.allclose(affine, image.affine, atol=1e-4), path


def test_convert_round_trip(nifti, tmp_path):
    nib = nibabel()
    for filename in sorted(os.listdir(nifti)):
        if not filename.endswith('.nii') or 'n2' in filename:
            continue  # NIfTI-2 input is fine, but pick one per case
        source = nib.load(f'{nifti}/{filename}')
        source_qform, source_qform_code = source.header.get_qform(coded=True)
        for ext in ('.nii', '.nii.gz', '.nii.zst'):
            for nifti2 in (False, True):
                out = f'{tmp_path}/{filename[:-4]}{"_v2" if nifti2 else ""}{ext}'
                subprocess.run([exe, 'convert', *(['--nifti2'] if nifti2 else []),
                                f'{nifti}/{filename}', out],
                               check=True)
                converted = nib.load(out)
                qform, qform_code = converted.header.get_qform(coded=True)
                assert np.array_equal(np.asanyarray(converted.dataobj), np.asanyarray(source.dataobj)), out
                assert converted.shape == source.shape, out
                assert np.allclose(converted.affine, source.affine, atol=1e-4), out
                assert np.allclose(converted.header.get_zooms(), source.header.get_zooms()), out
                assert isinstance(converted.header, nib.Nifti2Header) == nifti2, out
                assert (qform_code, converted.header['sform_code']) == (source_qform_code,
                                                                        source.header['sform_code'])
                assert qform_code == 0 or np.allclose(qform, source_qform, atol=1e-3), out
