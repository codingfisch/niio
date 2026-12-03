# The Python binding: on the NIfTI fixtures (no data; nibabel is the reference), then on DICOM
# (--data: load_dicom == the CLI output, fused loads == the numpy path)
import gc
import os
import gzip
import shutil
import pytest
import tempfile
import subprocess
import ctypes as C
import numpy as np

from common import EXE as exe, Checker, dataset, import_niio, need, FIXTURE_DEPS, NIBABEL_DEPS
NIFTI_EXTS = ('.nii', '.nii.gz', '.nii.zst')
ROTATION = np.array([[0, -2., 0, 5], [3., 0, 0, 6], [0, 0, -4., 7], [0, 0, 0, 1]])


@pytest.fixture(scope='module')
def nib():
    need(*FIXTURE_DEPS)
    import nibabel
    return nibabel


@pytest.fixture(scope='module')
def niio():
    return import_niio()


@pytest.fixture
def threads(niio):
    yield niio.set_threads
    niio.set_threads(0)


def fixtures(nifti, exts=NIFTI_EXTS):
    return [os.path.join(nifti, filename) for filename in sorted(os.listdir(nifti)) if filename.endswith(exts)]


def rotation_affine(perm, signs, shift=(3., -4., 5.)):
    affine = np.eye(4)
    affine[:3, :3] = 0
    for axis in range(3):
        affine[axis, perm[axis]] = signs[axis] * (axis + 1.5)
    affine[:3, 3] = shift
    return affine


def test_struct_mirrors_match_library_field_by_field(niio):
    layout = niio._lib.niio_abi_layout().decode()
    assert layout == niio._abi_layout()
    assert 'sform_code@' in layout and 'uneven_spacing@' in layout and 'Skipped ' in layout


def test_load_equals_nibabel(nifti, nib, niio):
    for path in fixtures(nifti):
        ref = nib.load(path)
        ref_array = np.asanyarray(ref.dataobj)
        vol = niio.load(path)
        assert np.array_equal(vol.array, ref_array), path
        assert vol.array.dtype == ref_array.dtype.newbyteorder('='), path
        assert np.allclose(vol.affine, ref.affine, atol=1e-4), path
        assert np.allclose(vol.spacing, ref.header.get_zooms()), path


def test_nii_is_read_only_mmap(nifti, niio):
    vol = niio.load(f'{nifti}/i16_sform.nii')
    assert not vol.array.flags.writeable
    with pytest.raises(ValueError):
        vol.array[0, 0, 0] = 1


def test_compressed_is_writable(nifti, niio):
    vol = niio.load(f'{nifti}/i16_sform.nii.zst')
    vol.array[0, 0, 0] = 7
    assert vol.array[0, 0, 0] == 7
    assert vol.array.flags.f_contiguous


def test_array_outlives_volume(nifti, nib, niio):
    array = niio.load(f'{nifti}/f32_sform.nii.gz').array
    gc.collect()
    assert np.array_equal(array, np.asanyarray(nib.load(f'{nifti}/f32_sform.nii.gz').dataobj))
    for _ in range(200):
        niio.load(f'{nifti}/i16_sform.nii.zst')
    gc.collect()


def test_save_round_trip(tmp_path, nib, niio):
    rng = np.random.default_rng(1)
    arrays = {'i16': rng.integers(-100, 100, (9, 8, 7)).astype(np.int16),
              'f32': rng.normal(size=(6, 5, 4)).astype(np.float32),
              'u8_4d': rng.integers(0, 255, (5, 4, 3, 2)).astype(np.uint8),
              'f64': rng.normal(size=(4, 4, 4))}
    affine = np.diag([2., 3., 4., 1.])
    affine[:3, 3] = [1, 2, 3]
    for name, array in arrays.items():
        for ext in NIFTI_EXTS:
            path = f'{tmp_path}/{name}{ext}'
            niio.save(path, array, affine=affine, spacing=(2, 3, 4), level=None)
            ref = nib.load(path)
            assert np.array_equal(np.asanyarray(ref.dataobj), array), path
            assert np.allclose(ref.affine, affine) and ref.shape == array.shape, path
            assert np.array_equal(niio.load(path).array, array), path


def test_save_big_endian_and_non_contiguous(tmp_path, niio):
    big_endian = np.arange(60, dtype='>i4').reshape(3, 4, 5)
    niio.save(f'{tmp_path}/be.nii.zst', big_endian)
    assert np.array_equal(niio.load(f'{tmp_path}/be.nii.zst').array, big_endian)
    strided = np.arange(60, dtype=np.int16).reshape(3, 4, 5)[:, ::2]
    niio.save(f'{tmp_path}/strided.nii', strided)
    assert np.array_equal(niio.load(f'{tmp_path}/strided.nii').array, strided)


def test_errors(tmp_path, niio):
    with pytest.raises(OSError):
        niio.load(f'{tmp_path}/missing.nii')
    open(f'{tmp_path}/garbage.nii', 'wb').write(b'not a nifti' * 100)
    with pytest.raises(OSError):
        niio.load(f'{tmp_path}/garbage.nii')
    with pytest.raises(OSError):
        niio.save(f'{tmp_path}/x.txt', np.zeros((3, 4, 5), np.int16))


def test_canonical_equals_nibabel(nifti, tmp_path, nib, niio):
    for path in fixtures(nifti, '.nii.gz'):
        ref = nib.as_closest_canonical(nib.load(path))
        canonical = niio.load(path).canonical()
        assert np.array_equal(canonical.array, np.asanyarray(ref.dataobj)), path
        assert np.allclose(canonical.affine, ref.affine, atol=1e-4), path
        assert np.allclose(canonical.spacing, ref.header.get_zooms()), path
    array = np.random.default_rng(1).normal(size=(4, 5, 6)).astype(np.float32)
    niio.save(f'{tmp_path}/rot.nii', array, affine=ROTATION)
    canonical = niio.load(f'{tmp_path}/rot.nii').canonical()
    ref = nib.as_closest_canonical(nib.Nifti1Image(array, ROTATION))
    assert np.array_equal(canonical.array, np.asanyarray(ref.dataobj))
    assert np.allclose(canonical.affine, ref.affine)


def test_nibabel_round_trip(nifti, niio):
    for path in fixtures(nifti, '.nii.gz'):
        vol = niio.load(path)
        image = vol.to_nibabel()
        back = niio.from_nibabel(image)
        assert np.array_equal(back.array, np.asanyarray(image.dataobj)), path
        assert np.allclose(back.affine, vol.affine), path


def test_fused_load_equals_numpy_path(nifti, niio, threads):
    for path in fixtures(nifti, '.nii.gz'):
        ref = niio.load(path)
        cases = (({'canonical': True}, ref.canonical().array),
                 ({'dtype': np.float32}, ref.scaled()),
                 ({'canonical': True, 'dtype': np.float32}, ref.canonical().scaled()),
                 ({'dtype': np.float32, 'scale': False}, ref.array.astype(np.float32)))
        for kwargs, want in cases:
            for n_threads in (1, 0):
                threads(n_threads)
                got = niio.load(path, **kwargs)
                assert got.array.dtype == want.dtype and got.array.shape == want.shape, (path,
                                                                                         kwargs)
                assert np.array_equal(got.array, want, equal_nan=True), (path, kwargs, n_threads)
                if 'canonical' in kwargs:
                    assert np.allclose(got.affine, ref.canonical().affine), (path, kwargs)


def test_fused_load_into_out(nifti, niio):
    path = f'{nifti}/i16_rot.nii.gz'
    out = np.empty(niio.load(path, canonical=True, dtype=np.float32).shape, np.float32,
                   order='F')
    assert niio.load(path, canonical=True, dtype=np.float32, out=out).array is out
    with pytest.raises(ValueError):
        niio.load(path, canonical=True, dtype=np.float32, out=np.empty(out.shape, np.float64))


def test_fused_load_4d_scaled(tmp_path, niio, threads):
    # marshalling only: kernels are tested in Zig
    array = np.random.default_rng(1).integers(-1000, 1000, (30, 40, 50, 3)).astype(np.int16)
    niio.save(f'{tmp_path}/4d.nii', array, affine=ROTATION, scl_slope=0.25, scl_inter=-3)
    want = niio.load(f'{tmp_path}/4d.nii').canonical().scaled()
    for n_threads in (1, 4):
        threads(n_threads)
        got = niio.load(f'{tmp_path}/4d.nii', canonical=True, dtype=np.float32)
        assert np.array_equal(got.array, want) and got.array.shape == want.shape, n_threads


def test_fused_load_rgb(tmp_path, niio):
    rgb = np.zeros((6, 5, 4), dtype=niio._DTYPES[10])
    rgb['R'] = np.random.default_rng(1).integers(0, 255, rgb.shape)
    niio.save(f'{tmp_path}/rgb.nii', rgb, affine=ROTATION)
    fused = niio.load(f'{tmp_path}/rgb.nii', canonical=True).array
    assert np.array_equal(fused, niio.load(f'{tmp_path}/rgb.nii').canonical().array)


def test_cal_min_max(tmp_path, nib, niio):
    array = np.random.default_rng(1).integers(-1000, 1000, (30, 40, 50)).astype(np.int16)
    niio.save(f'{tmp_path}/cal.nii.gz', array, cal_min=-5, cal_max=250)
    vol = niio.load(f'{tmp_path}/cal.nii.gz', canonical=True)
    header = nib.load(f'{tmp_path}/cal.nii.gz').header
    assert (vol.cal_min, vol.cal_max) == (-5, 250)
    assert (header['cal_min'], header['cal_max']) == (-5, 250)
    assert niio.from_nibabel(vol.to_nibabel()).cal_min == -5
    assert vol.to_nibabel().header['cal_max'] == 250


@pytest.mark.parametrize('ext', ['nii.gz', 'nii.zst'])
def test_multi_member_output(tmp_path, nib, niio, threads, ext):
    vol = np.cumsum(np.random.default_rng(1).integers(-3, 4, (60, 70, 80)), axis=0).astype(np.int16)
    one, many = f'{tmp_path}/one.{ext}', f'{tmp_path}/many.{ext}'
    niio.save(one, vol, chunk_bytes=0)
    niio.save(many, vol, chunk_bytes=64 * 1024)
    # 64 KiB pieces; ~1 MiB pieces cost 0.1-7%
    assert os.path.getsize(many) < 1.3 * os.path.getsize(one)
    for n_threads in (1, 0):
        threads(n_threads)
        assert np.array_equal(niio.load(many).array, vol), n_threads
    assert np.array_equal(np.asanyarray(nib.load(many).dataobj), vol)
    if ext == 'nii.gz':
        assert subprocess.run(['gzip', '-t', many]).returncode == 0
        assert gzip.open(many).read() == gzip.open(one).read()
    elif shutil.which('zstd'):
        assert subprocess.run(['zstd', '-t', '-q', many]).returncode == 0
        decompressed = [subprocess.run(['zstd', '-dc', path], capture_output=True).stdout for path in (many, one)]
        assert decompressed[0] == decompressed[1]


def test_corrupt_member_raises(tmp_path, niio):
    vol = np.cumsum(np.random.default_rng(1).integers(-3, 4, (60, 70, 80)), axis=0).astype(np.int16)
    niio.save(f'{tmp_path}/many.nii.gz', vol, chunk_bytes=64 * 1024)
    damaged = bytearray(open(f'{tmp_path}/many.nii.gz', 'rb').read())
    damaged[len(damaged) // 2] ^= 0xFF
    open(f'{tmp_path}/damaged.nii.gz', 'wb').write(damaged)
    with pytest.raises(OSError):
        niio.load(f'{tmp_path}/damaged.nii.gz')


def test_to_canonical_equals_nibabel(nib, niio):
    rng = np.random.default_rng(1)  # all 48 orientations: Zig tests
    for dtype in (np.uint8, np.int16, np.float64, niio._DTYPES[10]):
        for perm, signs in (((1, 0, 2), (1, -1, 1)), ((2, 0, 1), (-1, -1, 1))):
            affine = rotation_affine(perm, signs)
            if np.issubdtype(np.dtype(dtype), np.number):
                array = rng.integers(0, 100, (5, 4, 3, 2)).astype(dtype)
            else:
                array = np.zeros((5, 4, 3, 2), dtype=dtype)
                array['G'] = rng.integers(0, 255, array.shape)
            canonical, canonical_affine = niio.to_canonical(array, affine)
            # as_closest_canonical refuses int64 images
            ornt = nib.orientations.io_orientation(affine)
            assert np.array_equal(canonical, nib.orientations.apply_orientation(array, ornt)), (dtype, perm)
            assert np.allclose(canonical_affine, affine @ nib.orientations.inv_ornt_aff(ornt, array.shape[:3]))
            assert canonical.flags.f_contiguous
            assert np.array_equal(niio.from_canonical(canonical, affine), array), (dtype, perm)


def test_from_canonical_inverts_load(nifti, niio):
    vol = niio.load(f'{nifti}/i16_rot.nii')
    assert np.array_equal(niio.from_canonical(vol.canonical().array, vol.affine), vol.array)
    fused = niio.load(f'{nifti}/i16_rot.nii', canonical=True).array
    assert np.array_equal(niio.from_canonical(fused, vol.affine), vol.array)


def test_from_canonical_errors(niio):
    with pytest.raises(ValueError):
        niio.from_canonical(np.zeros((3, 3)), np.eye(4))
    with pytest.raises(ValueError):
        niio.from_canonical(np.zeros((3, 3, 3), dtype=np.complex128), np.eye(4))
    with pytest.raises(ValueError):
        niio.from_canonical(np.zeros((3, 3, 3)), np.eye(3))


@pytest.mark.parametrize('order, image_class', [('<', 'Nifti1Image'), ('>', 'Nifti1Image'), ('<', 'Nifti2Image')])
def test_header_fields_and_extensions(tmp_path, nib, niio, order, image_class):
    image_class = getattr(nib, image_class)
    array = np.random.default_rng(1).integers(0, 100, (6, 5, 4, 3)).astype(np.int16)
    sform = rotation_affine((0, 1, 2), (-1, 1, 1))
    qform = rotation_affine((0, 1, 2), (-1, 1, 1), shift=(10., 20., 30.))
    image = image_class(array, sform)
    header = image.header
    image.set_sform(sform, 4)
    image.set_qform(qform, 2)
    header.set_dim_info(freq=1, phase=0, slice=2)
    header['slice_code'], header['slice_start'], header['slice_end'] = 3, 1, 4
    header['slice_duration'], header['toffset'] = 0.5, -2.0
    header.set_xyzt_units('micron', 'msec')
    if order == '>':
        image = image_class(array, sform, header.as_byteswapped('>'))
        header = image.header  # (drops extensions)
    for code, data in [(4, b'<afni/>'.ljust(24, b'\0')), (44, b'{"a": 1}\n'.ljust(8, b'\0'))]:
        header.extensions.append(nib.nifti1.Nifti1Extension(code, data))
    path = f'{tmp_path}/header.nii'
    nib.save(image, path)

    vol = niio.load(path)
    h = vol.header
    assert (h.sform_code, h.qform_code) == (4, 2)
    assert np.allclose(vol.affine, sform) and np.allclose(h.qform, qform, atol=1e-5)
    fields = h.dim_info, h.slice_code, h.slice_start, h.slice_end, h.slice_duration, h.toffset, h.xyzt_units
    assert fields == (int(header['dim_info']), 3, 1, 4, 0.5, -2.0, 3 | 16)
    nib_extensions = [(ext.code, ext.content) for ext in nib.load(path).header.extensions]
    assert h.extensions == nib_extensions == [(4, b'<afni/>'), (44, b'{"a": 1}\n')]
    assert np.array_equal(vol.array, array)

    for nifti2 in (False, True):
        out = f'{tmp_path}/out{int(nifti2)}.nii.gz'
        niio.save(out, vol, nifti2=nifti2)
        saved = nib.load(out)
        saved_header = saved.header
        assert int(saved_header['sform_code']) == 4 and int(saved_header['qform_code']) == 2
        assert np.allclose(saved.get_qform(), qform, atol=1e-4) and np.allclose(saved.get_sform(),
                                                                                sform)
        assert saved_header['slice_code'] == 3 and saved_header['slice_duration'] == 0.5
        assert saved_header.get_xyzt_units() == ('micron', 'msec')
        assert saved_header.get_dim_info() == header.get_dim_info()
        assert [(ext.code, ext.content) for ext in saved_header.extensions] == h.extensions
        assert np.array_equal(np.asanyarray(saved.dataobj), array)

    back = niio.from_nibabel(vol.to_nibabel())
    assert back.header.extensions == h.extensions and np.allclose(back.header.qform, h.qform)
    assert (back.header.sform_code, back.header.slice_code, back.header.xyzt_units) == (4, 3, 19)
    canonical = vol.canonical()
    ref = nib.as_closest_canonical(nib.load(path))
    assert np.allclose(canonical.header.qform, ref.get_qform(), atol=1e-4)
    assert np.allclose(canonical.affine, ref.affine)
    assert np.allclose(niio.load(path, canonical=True).header.qform, canonical.header.qform)


def test_plain_file_has_no_qform_or_extensions(nifti, nib, niio):
    header = niio.load(f'{nifti}/i16_sform.nii').header
    assert header.qform is None and header.extensions == []
    assert header.xyzt_units == int(nib.load(f'{nifti}/i16_sform.nii').header['xyzt_units'])


@pytest.mark.parametrize('perm, signs', [((0, 1, 2), (1, 1, 1)), ((1, 0, 2), (1, -1, 1)), ((2, 0, 1), (-1, -1, 1))])
def test_axis_codes(tmp_path, nib, niio, perm, signs):
    affine = rotation_affine(perm, signs)
    array = np.random.default_rng(1).integers(0, 100, (5, 4, 3, 2)).astype(np.int16)
    path = f'{tmp_path}/axes.nii'
    niio.save(path, array, affine=affine, header=niio.Header(dim_info=1 | 2 << 2 | 3 << 4))
    vol = niio.load(path)
    image = nib.load(path)
    assert vol.axcodes == ''.join(nib.aff2axcodes(affine))
    ornt = nib.orientations
    for codes in ('LPS', 'PIR', 'ras'):
        want = image.as_reoriented(ornt.ornt_transform(ornt.io_orientation(affine),
                                                       ornt.axcodes2ornt(codes.upper())))
        got = vol.canonical(codes)
        assert np.array_equal(got.array, np.asanyarray(want.dataobj)) and np.allclose(got.affine, want.affine), codes
        assert got.axcodes == codes.upper()
        assert got.header.dim_info == int(want.header['dim_info']), codes
        assert np.array_equal(niio.load(path, canonical=codes).array, got.array), codes
        canonical, canonical_affine = niio.to_canonical(array, affine, codes)
        assert np.array_equal(canonical, got.array) and np.allclose(canonical_affine, got.affine), codes
        assert np.array_equal(niio.from_canonical(canonical, affine, codes), array), codes
    for bad in ('RAR', 'LP', 'XYZ'):
        with pytest.raises(ValueError):
            vol.canonical(bad)


def test_first_volume(nifti, niio):
    for path in fixtures(nifti):
        if '_4d' not in path:
            continue
        full = niio.load(path)
        first = niio.load(path, first_volume=True)
        assert first.array.ndim == 3 and np.array_equal(first.array, full.array[..., 0]), path
        assert np.allclose(first.affine, full.affine), path
        fused = niio.load(path, first_volume=True, canonical=True, dtype=np.float32).array
        want = niio.Volume(full.array[..., 0], full.affine, full.spacing[:3], full.scl_slope,
                           full.scl_inter)
        assert np.array_equal(fused, want.canonical().scaled()), path
    vol = niio.load(f'{nifti}/i16_sform.nii.gz')
    assert np.array_equal(niio.load(f'{nifti}/i16_sform.nii.gz', first_volume=True).array,
                          vol.array)


def test_first_volume_of_saved_files(tmp_path, niio):
    array = np.random.default_rng(1).integers(-1000, 1000, (30, 20, 10, 12)).astype(np.int16)
    for ext in NIFTI_EXTS:
        for chunk_bytes in (0, 8192):
            path = f'{tmp_path}/4d{ext}'
            niio.save(path, array, chunk_bytes=chunk_bytes)
            assert np.array_equal(niio.load(path, first_volume=True).array, array[..., 0]), (ext, chunk_bytes)


  # DICOM (--data)
def same_bytes(a, b):
    def raw(x):  # bytes too: float NaNs and RGB need no special case
        return np.ascontiguousarray(x).view(np.uint8)
    return a.shape == b.shape and a.dtype == b.dtype and np.array_equal(raw(a), raw(b))


@pytest.mark.parametrize('ds', [pytest.param('dcm_qa', marks=pytest.mark.full),
                                pytest.param('dcm_qa_philips', marks=pytest.mark.data)])
def test_load_dicom(ds, note):
    need(*NIBABEL_DEPS)
    import nibabel as nib
    niio = import_niio()
    root = dataset(ds)
    check = Checker()
    vols = niio.load_dicom(root)
    skipped = vols.skipped
    check(len(vols) > 0, 'got series')
    with tempfile.TemporaryDirectory() as t:
        subprocess.run([exe, 'dicom', root, t, 'nii'], capture_output=True, check=True)
        files = sorted((f for f in os.listdir(t) if f.endswith('.nii')),
                       key=lambda f: int(f[:-4].rsplit('_', 1)[1]))
        check(len(files) == len(vols), f'{len(files)} files vs {len(vols)} volumes')
        for v, f in zip(vols, files):  # both sorted by series number
            ref = nib.load(f'{t}/{f}')
            unscaled = ref.dataobj.get_unscaled() if hasattr(ref.dataobj, 'get_unscaled') else ref.dataobj
            check(np.array_equal(v.array, np.asanyarray(unscaled)), f'data {f}')
            check(np.allclose(v.affine, ref.affine, atol=1e-4), f'affine {f}')
            check(v.array.shape == ref.shape
                  and v.b_values.shape == ((ref.shape[3],) if v.array.ndim == 4 else (1,)), f'shape/b {f}')
            check(v.array.flags.f_contiguous, 'F-order')
        by_num = {}
        for v in vols:
            by_num.setdefault(v.series_number, []).append(v)
        for f in sorted(f for f in os.listdir(t) if f.endswith('.bvec')):
            cli_bvec = np.loadtxt(f'{t}/{f}').reshape(3, -1)
            cli_bval = np.loadtxt(f'{t}/{f[:-5]}.bval').reshape(-1)
            check(any(v.b_values.shape == cli_bval.shape and np.allclose(v.b_values, np.maximum(cli_bval, 0), atol=1e-3)
                      and np.allclose(v.bvecs_fsl(), cli_bvec, atol=3e-6)
                      for v in by_num.get(int(f.split('_')[0]), [])), f'bvec {f}')
    a = vols[0].array
    del vols
    gc.collect()
    # would segfault if the owner were freed early
    check(a.sum() is not None, 'array survives after list is dropped')
    lib = niio._lib
    h = lib.niio_dicom_open(os.fsencode(root), niio._ALL_SERIES)
    check(not lib.niio_dicom_get(h, 9999) and lib.niio_error() == b'BadIndex',
          'niio_dicom_get(9999) is NULL')
    check(not lib.niio_dicom_get_skipped(h, 9999), 'niio_dicom_get_skipped(9999) is NULL')
    s = lib.niio_dicom_get(h, 0).contents
    first = lib.niio_dicom_file(h, C.cast(s.src_files, C.POINTER(C.c_uint32))[0])
    check(first is not None and os.path.isfile(os.path.join(root, os.fsdecode(first))),
          'niio_dicom_file names a file')
    number = s.series_number
    lib.niio_dicom_close(h)
    one = niio.load_dicom(root, series=number)
    check(len(one) >= 1 and all(v.series_number == number for v in one), 'load_dicom(series=)')

    base = niio.load_dicom(root)
    modes = {'canonical+f32': dict(canonical=True, dtype=np.float32),
             'canonical': dict(canonical=True),
             'f32': dict(dtype=np.float32)}
    for name, kw in modes.items():
        got = niio.load_dicom(root, **kw)
        check(len(got) == len(base), f'{name}: series count')
        for b, g in zip(base, got):
            tag = f'{name} {b.series_number} {b.name}'
            ref = b.canonical() if kw.get('canonical') else b
            if kw.get('dtype') is not None:
                ref_arr, ref_slope = ref.scaled(), 1.0
            else:
                ref_arr, ref_slope = ref.array, ref.scl_slope
            check(same_bytes(g.array, ref_arr), f'{tag}: data')
            check(np.allclose(g.affine, ref.affine) and np.allclose(g.spacing, ref.spacing),
                  f'{tag}: affine/spacing')
            check(g.scl_slope == ref_slope, f'{tag}: slope')
            check(np.array_equal(g.b_values, b.b_values)
                  and (b.b_vectors is None or np.array_equal(g.b_vectors, b.b_vectors)), f'{tag}: b')

    tested = 0  # out= needs a folder with exactly one series
    for d in sorted(x for x, _, _ in os.walk(root) if x != root and '.git' not in x):
        if tested == 3:
            break
        try:
            one = niio.load_dicom(d)
        except OSError:
            continue
        if len(one) != 1:
            continue
        tested += 1
        ref = one[0].canonical().scaled()
        buf = np.empty(ref.shape, np.float32, order='F')
        r = niio.load_dicom(d, canonical=True, dtype=np.float32, out=buf)
        check(r[0].array is buf and same_bytes(buf, ref), f'out= buffer ({d})')
        if len(base) > 1:
            try:
                niio.load_dicom(root, out=buf)
                check(False, 'out= with several series must fail')
            except ValueError:
                check(True, 'out= with several series')
    check(tested > 0, 'no single-series folder for the out= test')
    note(check.verdict('python dicom', f'; {len(skipped)} skipped {skipped[:2]}'))
