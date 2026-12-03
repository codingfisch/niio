import os
import sys
import struct
import ctypes
import importlib.metadata
import numpy as np
from pathlib import Path
from collections.abc import Sequence
from dataclasses import dataclass, field, replace, KW_ONLY

__all__ = ['load', 'save', 'load_dicom', 'from_nibabel', 'set_threads', 'to_canonical',
           'from_canonical', 'Volume', 'Header', 'SeriesList']
try:
    __version__ = importlib.metadata.version('niio')
except importlib.metadata.PackageNotFoundError:  # imported from a checkout without installing
    __version__ = '0+unknown'
# order is part of the C ABI (bindings/c/niio.h)
_DTYPES = [np.uint8, np.int8, np.uint16, np.int16, np.uint32, np.int32, np.uint64, np.int64,
           np.float32, np.float64, np.dtype([('R', np.uint8), ('G', np.uint8), ('B', np.uint8)])]
_DTYPE_CODE = {np.dtype(dtype): code for code, dtype in enumerate(_DTYPES)}
_DOUBLE_PTR, _INT_PTR = ctypes.POINTER(ctypes.c_double), ctypes.POINTER(ctypes.c_int32)
_Path = str | os.PathLike


class _Info(ctypes.Structure):
    _fields_ = [('dtype', ctypes.c_uint32), ('ndim', ctypes.c_uint32),
                ('shape', ctypes.c_uint64 * 7), ('data', ctypes.c_void_p),
                ('data_len', ctypes.c_uint64), ('spacing', ctypes.c_double * 7),
                ('affine', ctypes.c_double * 16),
                ('scl_slope', ctypes.c_double), ('scl_inter', ctypes.c_double),
                ('cal_min', ctypes.c_double), ('cal_max', ctypes.c_double),
                ('qform', ctypes.c_double * 16),
                ('slice_duration', ctypes.c_double), ('toffset', ctypes.c_double),
                ('slice_start', ctypes.c_int64), ('slice_end', ctypes.c_int64),
                ('sform_code', ctypes.c_int32), ('qform_code', ctypes.c_int32),
                ('dim_info', ctypes.c_int32), ('slice_code', ctypes.c_int32),
                ('xyzt_units', ctypes.c_int32), ('read_only', ctypes.c_int32),
                ('extensions', ctypes.c_void_p), ('extensions_len', ctypes.c_uint64),
                ('descrip', ctypes.c_char * 80)]


class _Series(ctypes.Structure):
    _fields_ = [('info', _Info), ('name', ctypes.c_char_p), ('series_number', ctypes.c_int32),
                ('n_volumes', ctypes.c_uint32),
                ('b_values', _DOUBLE_PTR), ('b_vectors', _DOUBLE_PTR),
                ('tr_ms', ctypes.c_double), ('te_ms', ctypes.c_double),
                ('uneven_spacing', ctypes.c_int32), ('n_files', ctypes.c_uint32),
                ('src_files', ctypes.c_void_p), ('src_frames', ctypes.c_void_p),
                ('sop_uids', ctypes.c_void_p), ('sop_uids_len', ctypes.c_uint64)]


class _Skipped(ctypes.Structure):
    _fields_ = [('series_number', ctypes.c_int32), ('name', ctypes.c_char_p),
                ('reason', ctypes.c_char_p)]


class _SaveOptions(ctypes.Structure):
    _fields_ = [('level', ctypes.c_int32), ('nifti_version', ctypes.c_int32),
                ('chunk_bytes', ctypes.c_int64)]


_ALL_SERIES = -2 ** 31
_TO_F32, _TO_F32_SCALED, _INVERSE = 2, 6, 1  # niio_transform flags


def _bind():
    name = {'win32': 'niio.dll', 'darwin': 'libniio.dylib'}.get(sys.platform, 'libniio.so')
    here = Path(__file__).resolve().parent
    paths = [os.environ.get('NIIO_LIB'), here / name, here.parents[2] / 'zig-out' / 'lib' / name]
    path = next((p for p in paths if p and Path(p).exists()), None)
    if path is None:
        raise ImportError(f'{name} not found: run `zig build lib -Doptimize=ReleaseFast`')
    lib = ctypes.CDLL(str(path))
    ptr, string, handle, integer = ctypes.POINTER, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_int
    i32, u32, u64 = ctypes.c_int32, ctypes.c_uint32, ctypes.c_uint64
    signatures = {
        'niio_info_init': (None, [ptr(_Info)]),
        'niio_open': (handle, [string, u32]),
        'niio_get_info': (ptr(_Info), [handle]),
        'niio_close': (None, [handle]),
        'niio_save': (integer, [string, ptr(_Info), ptr(_SaveOptions)]),
        'niio_set_threads': (None, [integer]),
        'niio_transform': (integer, [ptr(_Info), _INT_PTR, _INT_PTR, u32, handle, u64]),
        'niio_orient_plan': (integer, [_DOUBLE_PTR, ptr(u64), string, _INT_PTR, _INT_PTR, _DOUBLE_PTR]),
        'niio_bvecs_fsl': (None, [_DOUBLE_PTR, _DOUBLE_PTR, u64, _DOUBLE_PTR]),
        'niio_error': (string, []),
        'niio_dicom_open': (handle, [string, i32]),
        'niio_dicom_count': (u32, [handle]),
        'niio_dicom_get': (ptr(_Series), [handle, u32]),
        'niio_dicom_skipped_count': (u32, [handle]),
        'niio_dicom_get_skipped': (ptr(_Skipped), [handle, u32]),
        'niio_dicom_file': (string, [handle, u32]),
        'niio_dicom_close': (None, [handle]),
        'niio_abi_layout': (string, []),
    }
    for function, (restype, argtypes) in signatures.items():
        getattr(lib, function).restype, getattr(lib, function).argtypes = restype, argtypes
    theirs, ours = lib.niio_abi_layout().decode(), _abi_layout()
    if theirs != ours:
        differ = next((a for a, b in zip(ours.split(), theirs.split()) if a != b), ours.split()[-1])
        raise ImportError(f'libniio and this package disagree on struct layouts (at {differ}): reinstall both')
    return lib


def _abi_layout():
    structs = (('Info', _Info), ('Series', _Series), ('Skipped', _Skipped))
    return '; '.join(_layout(name, struct) for name, struct in structs)


def _layout(name, struct):
    fields = ' '.join(f'{field}@{getattr(struct, field).offset}' for field, _ in struct._fields_)
    return f'{name} {ctypes.sizeof(struct)}: {fields}'


_lib = _bind()


class _KeepAlive:
    def __init__(self, handle, close):  # closes the Zig handle with the last numpy view
        self.handle, self.close = handle, close

    def __del__(self):
        self.close(self.handle)


def _array(info, owner):
    buffer = (ctypes.c_char * info.data_len).from_address(info.data)
    buffer._owner = owner  # every view keeps the handle alive
    shape = tuple(info.shape[:info.ndim])
    array = np.frombuffer(buffer, dtype=np.dtype(_DTYPES[info.dtype])).reshape(shape, order='F')
    array.flags.writeable = not info.read_only
    return array


def _error(path):
    return OSError(f'{path}: {_lib.niio_error().decode()}')


def _double_ptr(array):
    return array.ctypes.data_as(_DOUBLE_PTR)


def _int3(values):
    return (ctypes.c_int32 * 3)(*map(int, values))


def _plan(affine, shape, codes='RAS'):
    affine, transform = np.ascontiguousarray(affine, dtype=np.float64), np.empty((4, 4))
    perm, flip = _int3([0] * 3), _int3([0] * 3)
    shape = (ctypes.c_uint64 * 3)(*shape[:3])
    if _lib.niio_orient_plan(_double_ptr(affine), shape, codes.encode(), perm, flip,
                             _double_ptr(transform)):
        raise ValueError(f'bad axis codes {codes!r}: one of R/L, A/P, S/I each, e.g. "LPS"')
    return list(perm), list(map(bool, flip)), transform


def _extensions(info):
    raw, extensions, offset = ctypes.string_at(info.extensions, info.extensions_len), [], 0
    while offset < len(raw):  # records were checked by the library
        size, code = struct.unpack_from('<ii', raw, offset)
        # padding dropped, as nibabel
        extensions.append((code, raw[offset + 8:offset + size].rstrip(b'\0')))
        offset += size
    return extensions


def _pack_extensions(extensions):
    records = []
    for code, data in extensions:
        pad = -(len(data) + 8) % 16
        records.append(struct.pack('<ii', 8 + len(data) + pad, code) + bytes(data) + bytes(pad))
    return b''.join(records)


def _volume(info, owner, path, canonical, dtype, scale, out, **fields):
    # `info` points into memory that `owner` keeps alive
    if dtype is not None and np.dtype(dtype) != np.float32:
        raise ValueError('dtype must be None (keep the stored type) or numpy.float32')
    to_float32 = dtype is not None
    scale = to_float32 if scale is None else bool(scale)
    if scale and not to_float32:
        raise ValueError('scale=True needs dtype=numpy.float32')
    affine, spacing = np.array(info.affine).reshape(4, 4), np.array(info.spacing[:info.ndim])
    slope, inter = info.scl_slope, info.scl_inter
    # all zeros = the affine
    qform = np.array(info.qform).reshape(4, 4) if any(info.qform) else None
    header = Header(info.sform_code, info.qform_code, qform, info.dim_info,
                    info.slice_code, info.slice_start, info.slice_end, info.slice_duration,
                    info.toffset, info.xyzt_units, info.descrip.decode(errors='replace'), _extensions(info))
    fields.update(cal_min=info.cal_min, cal_max=info.cal_max, header=header)
    if not (canonical or to_float32 or out is not None):
        return Volume(_array(info, owner), affine, spacing, slope, inter, **fields)
    if info.ndim < 3:
        raise ValueError('canonical / dtype loading needs at least 3 dimensions')
    shape = tuple(info.shape[:info.ndim])
    if canonical:
        codes = 'RAS' if canonical is True else canonical
        perm, flip, voxel_transform = _plan(affine, shape, codes)
    else:
        perm, flip, voxel_transform = [0, 1, 2], [False] * 3, np.eye(4)
    out_shape = tuple(shape[axis] for axis in perm) + shape[3:]
    out_dtype = np.dtype(np.float32 if to_float32 else _DTYPES[info.dtype])
    if out is None:
        out = np.empty(out_shape, out_dtype, order='F')
    elif not ((out.shape, out.dtype) == (out_shape, out_dtype) and out.flags.f_contiguous
              and out.flags.writeable):
        raise ValueError(f'out must be a writeable F-contiguous {out_dtype} array of shape {out_shape}')
    flags = (_TO_F32_SCALED if scale else _TO_F32) if to_float32 else 0
    if _lib.niio_transform(ctypes.byref(info), _int3(perm), _int3(flip), flags, out.ctypes.data,
                           out.nbytes):
        raise _error(path)
    spacing[:3] = spacing[perm]
    fields['header'] = fields['header'].regridded(voxel_transform)
    return Volume(out, affine @ voxel_transform, spacing, *(1., 0.) if scale else (slope, inter),
                  **fields)


@dataclass
class Header:
    sform_code: int = 1  # `qform` None: equals the affine
    qform_code: int = 1
    qform: np.ndarray | None = None
    dim_info: int = 0
    slice_code: int = 0
    slice_start: int = 0
    slice_end: int = 0
    slice_duration: float = 0.
    toffset: float = 0.
    xyzt_units: int = 10
    descrip: str = ''  # at most 80 bytes as UTF-8 (longer text is cut)
    extensions: list[tuple[int, bytes]] = field(default_factory=list)

    def regridded(self, transform: np.ndarray) -> 'Header':
        # `transform`: new voxel indices -> stored ones
        new_axis = [0] + [int(np.abs(transform[i, :3]).argmax()) + 1 for i in range(3)]
        dim_info = sum(new_axis[(self.dim_info >> shift) & 3] << shift for shift in (0, 2, 4))
        qform = None if self.qform is None else self.qform @ transform
        return replace(self, qform=qform, dim_info=dim_info)


@dataclass
class Volume:
    array: np.ndarray  # `array` is F order
    affine: np.ndarray
    spacing: np.ndarray
    scl_slope: float = 1.
    scl_inter: float = 0.
    _: KW_ONLY
    cal_min: float = 0.
    cal_max: float = 0.
    series_number: int | None = None
    name: str | None = None
    tr_ms: float | None = None
    te_ms: float | None = None
    b_values: np.ndarray | None = None
    b_vectors: np.ndarray | None = None
    uneven_spacing: bool = False
    header: Header = field(default_factory=Header)

    @property
    def shape(self) -> tuple[int, ...]:
        return self.array.shape

    @property
    def dtype(self) -> np.dtype:
        return self.array.dtype

    @property
    def axcodes(self) -> str:
        perm, flip, _ = _plan(self.affine, self.shape)  # e.g. 'LPS', as nibabel's aff2axcodes
        codes = [''] * 3
        for axis in range(3):
            codes[perm[axis]] = ('LPI' if flip[axis] else 'RAS')[axis]
        return ''.join(codes)

    def scaled(self) -> np.ndarray:
        slope, inter = np.float32(self.scl_slope), np.float32(self.scl_inter)
        return self.array.astype(np.float32) * slope + inter

    def canonical(self, codes: str = 'RAS') -> 'Volume':
        # a view; 'RAS' as nibabel's as_closest_canonical
        perm, flip, transform = _plan(self.affine, self.shape, codes)
        array = np.transpose(self.array, perm + list(range(3, self.array.ndim)))
        array = np.flip(array, [axis for axis in range(3) if flip[axis]])
        spacing = np.array(self.spacing)
        spacing[:3] = spacing[perm]
        return replace(self, array=array, affine=self.affine @ transform, spacing=spacing,
                       header=self.header.regridded(transform))

    def to_nibabel(self):
        import nibabel as nib  # shares the data
        image = nib.Nifti1Image(self.array, self.affine)
        nib_header = image.header
        nib_header.set_zooms(tuple(map(float, self.spacing)))
        if (self.scl_slope, self.scl_inter) not in ((1., 0.), (0., 0.)):
            nib_header.set_slope_inter(self.scl_slope, self.scl_inter)
        nib_header['cal_min'], nib_header['cal_max'] = self.cal_min, self.cal_max
        nib_header['descrip'] = _descrip(self.header.descrip)
        image.set_sform(self.affine, int(self.header.sform_code))
        image.set_qform(self.affine if self.header.qform is None else self.header.qform,
                        int(self.header.qform_code))
        for key in ('dim_info', 'slice_code', 'slice_start', 'slice_end', 'slice_duration',
                    'toffset',
                    'xyzt_units'):
            nib_header[key] = getattr(self.header, key)
        nib_header.extensions.extend(nib.nifti1.Nifti1Extension(code, data) for code,
                                     data in self.header.extensions)
        return image

    def bvecs_fsl(self) -> np.ndarray:
        if self.b_vectors is None:  # (3, n_volumes) along the voxel axes; `b_vectors` are world RAS
            raise ValueError('only diffusion series from load_dicom() have gradient directions')
        affine = np.ascontiguousarray(self.affine, dtype=np.float64)
        directions = np.ascontiguousarray(self.b_vectors, dtype=np.float64).reshape(-1, 3)
        out = np.empty_like(directions)
        _lib.niio_bvecs_fsl(_double_ptr(affine), _double_ptr(directions), len(directions),
                            _double_ptr(out))
        return out.T

    def __repr__(self) -> str:
        label = f'{self.series_number} {self.name!r}, ' if self.name is not None else ''
        spacing = tuple(round(float(s), 4) for s in self.spacing)
        return f'Volume({label}shape={self.shape}, dtype={self.dtype}, spacing={spacing})'


class SeriesList(list):
    skipped: Sequence[tuple[int, str, str]] = ()  # `skipped`: (series_number, name, reason)


def set_threads(n: int = 0) -> None:
    _lib.niio_set_threads(int(n))  # 0 = auto ($NIIO_THREADS), 1 = none


def _reorient(array, affine, inverse, codes):
    array, affine = np.asanyarray(array), np.asarray(affine, dtype=np.float64)
    if array.ndim < 3:
        raise ValueError('array needs at least 3 dimensions')
    if array.dtype.itemsize not in (1, 2, 3, 4, 8) or array.dtype.hasobject:
        raise ValueError(f'unsupported dtype {array.dtype}')
    if affine.shape != (4, 4):
        raise ValueError('affine must be 4x4')
    # shape: only for transform
    perm, flip, transform = _plan(affine, [1, 1, 1] if inverse else array.shape, codes)
    source, shape = np.asfortranarray(array), list(array.shape)
    for axis in range(3):
        shape[perm[axis] if inverse else axis] = array.shape[axis if inverse else perm[axis]]
    out = np.empty(shape, source.dtype, order='F')
    # the bytes of any element type move as the unsigned type of their size (or RGB24)
    info = _Info()
    _lib.niio_info_init(ctypes.byref(info))
    info.dtype, info.ndim = {1: 0, 2: 2, 3: 10, 4: 4, 8: 6}[source.dtype.itemsize], array.ndim
    info.shape[:array.ndim] = array.shape
    info.data, info.data_len = source.ctypes.data, source.nbytes
    if _lib.niio_transform(ctypes.byref(info), _int3(perm), _int3(flip), _INVERSE if inverse else 0,
                           out.ctypes.data, out.nbytes):
        raise OSError(_lib.niio_error().decode())
    return out, affine @ transform


def to_canonical(array: np.ndarray, affine: np.ndarray, codes: str = 'RAS') -> tuple[np.ndarray, np.ndarray]:
    return _reorient(array, affine, False, codes)  # returns (copy, new affine)


def from_canonical(array: np.ndarray, affine: np.ndarray, codes: str = 'RAS') -> np.ndarray:
    return _reorient(array, affine, True, codes)[0]  # `affine` is the original one


def load(path: _Path, *, canonical: bool | str = False, dtype: type | np.dtype | None = None, scale: bool | None = None,
         out: np.ndarray | None = None, first_volume: bool = False) -> Volume:
    # `out`: your own F-contiguous buffer, e.g. pinned torch memory for the GPU copy:
    #   tensor = torch.empty(shape[::-1], pin_memory=True).permute(2, 1, 0)  # shape of the 3D array
    #   niio.load(path, canonical=True, dtype=np.float32, out=tensor.numpy())
    handle = _lib.niio_open(os.fsencode(path), int(first_volume))
    if not handle:
        raise _error(path)
    owner = _KeepAlive(handle, _lib.niio_close)
    return _volume(_lib.niio_get_info(handle).contents, owner, path, canonical, dtype, scale, out)


def from_nibabel(image) -> Volume:
    nib_header = image.header
    spacing = np.array(nib_header.get_zooms())
    cal = {key: float(nib_header[key]) for key in ('cal_min', 'cal_max') if key in nib_header}
    if 'sform_code' not in nib_header:  # not NIfTI
        return Volume(np.asanyarray(image.dataobj), np.array(image.affine), spacing, **cal)
    qform, qform_code = nib_header.get_qform(coded=True)
    if qform_code == 0 or np.allclose(qform, image.affine, rtol=0, atol=0.01):
        qform = None
    keys = ('dim_info', 'slice_code', 'slice_start', 'slice_end', 'slice_duration', 'toffset',
            'xyzt_units')
    fields = {key: nib_header[key].item() for key in keys}
    descrip = nib_header['descrip'].item().split(b'\0')[0].decode(errors='replace')
    header = Header(int(nib_header['sform_code']), int(qform_code), qform, **fields,
                    descrip=descrip,
                    extensions=[(ext.code, ext.content) for ext in nib_header.extensions])
    return Volume(np.asanyarray(image.dataobj), np.array(image.affine), spacing, **cal,
                  header=header)


def save(path: _Path, array: np.ndarray | Volume, affine: np.ndarray | None = None,
         spacing: Sequence[float] | np.ndarray | None = None, level: int | None = None, scl_slope: float = 1.,
         scl_inter: float = 0., nifti2: bool = False, chunk_bytes: int | None = None, cal_min: float = 0.,
         cal_max: float = 0., header: Header | None = None) -> None:
    if isinstance(array, Volume):
        vol = array
        return save(path, vol.array, vol.affine, vol.spacing, level, vol.scl_slope, vol.scl_inter,
                    nifti2,
                    chunk_bytes, vol.cal_min, vol.cal_max, vol.header)
    array, header = np.asarray(array), header or Header()
    dtype = array.dtype.newbyteorder('=')
    if dtype not in _DTYPE_CODE:
        raise ValueError(f'unsupported dtype {array.dtype}')
    if not 1 <= array.ndim <= 7:
        raise ValueError('array must have 1-7 dimensions')
    array, spacing_7d = np.asfortranarray(array, dtype=dtype), np.ones(7)
    if spacing is not None:
        spacing_7d[:len(spacing)] = spacing
    affine = np.diag([*spacing_7d[:3], 1.]) if affine is None else np.asarray(affine, dtype=float)
    info = _Info()
    _lib.niio_info_init(ctypes.byref(info))
    info.dtype, info.ndim = _DTYPE_CODE[dtype], array.ndim
    info.shape[:array.ndim], info.spacing[:] = list(array.shape), spacing_7d
    info.affine[:] = affine.reshape(16)
    info.scl_slope, info.scl_inter = scl_slope, scl_inter
    info.cal_min, info.cal_max = cal_min, cal_max
    info.data, info.data_len = array.ctypes.data, array.nbytes
    info.sform_code, info.qform_code = header.sform_code, header.qform_code
    if header.qform is not None:  # else all zeros = the affine
        info.qform[:] = np.asarray(header.qform, dtype=float).reshape(16)
    for key in ('dim_info', 'slice_code', 'xyzt_units', 'slice_start', 'slice_end',
                'slice_duration', 'toffset'):
        setattr(info, key, getattr(header, key))
    info.descrip = _descrip(header.descrip)
    extensions = _pack_extensions(header.extensions)
    info.extensions = ctypes.cast(ctypes.c_char_p(extensions), ctypes.c_void_p)
    info.extensions_len = len(extensions)
    # the C options: 0 = default level / automatic chunks, < 0 = one stream
    chunks = 0 if chunk_bytes is None else -1 if chunk_bytes == 0 else chunk_bytes
    options = _SaveOptions(level or 0, 2 if nifti2 else 1, chunks)
    if _lib.niio_save(os.fsencode(path), ctypes.byref(info), ctypes.byref(options)):
        raise _error(path)


def _descrip(text):
    return text.encode()[:80]  # cut to 80 bytes


def load_dicom(directory: _Path, *, canonical: bool | str = False, dtype: type | np.dtype | None = None,
               scale: bool | None = None, out: np.ndarray | None = None, series: int | None = None) -> SeriesList:
    # `series`: only this series number; the other options work as in `load`
    handle = _lib.niio_dicom_open(os.fsencode(directory),
                                  _ALL_SERIES if series is None else int(series))
    if not handle:
        raise _error(directory)
    owner, n_series = _KeepAlive(handle, _lib.niio_dicom_close), _lib.niio_dicom_count(handle)
    if out is not None and n_series != 1:
        raise ValueError('out can only be given when the directory holds exactly one series')
    result = SeriesList()
    for i in range(n_series):
        s = _lib.niio_dicom_get(handle, i).contents
        n_volumes = s.n_volumes
        result.append(_volume(
            s.info, owner, directory, canonical, dtype, scale, out,
            series_number=s.series_number, name=s.name.decode(errors='replace'), tr_ms=s.tr_ms, te_ms=s.te_ms,
            b_values=np.array(s.b_values[:n_volumes]), uneven_spacing=bool(s.uneven_spacing),
            b_vectors=np.array(s.b_vectors[:3 * n_volumes]).reshape(-1, 3)))
    result.skipped = []
    for i in range(_lib.niio_dicom_skipped_count(handle)):
        k = _lib.niio_dicom_get_skipped(handle, i).contents
        result.skipped.append((k.series_number, k.name.decode(errors='replace'), k.reason.decode()))
    return result
