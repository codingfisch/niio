# niio (JavaScript)

NIfTI and DICOM loading, reorientation to RAS+ or any axis codes (forward and inverse) and NIfTI writing with the header kept, compiled to a ~300 KB WebAssembly module (no imports,
no dependencies). Runs on the main thread, in Workers and in Node >= 20. Part of [niio](https://github.com/codingfisch/niio).

```js
import {init, gzip} from 'niio';
const niio = await init();                          // pass a URL / bytes / Module to override the wasm location

const v = niio.loadNifti(bytes, {firstVolume: true}); // .nii / .nii.gz / .nii.zst as a Uint8Array; 4D -> first 3D volume only
const p = niio.loadNifti(imgBytes, {hdr: hdrBytes});  // NIfTI pair / Analyze 7.5: the .img, with its .hdr
const x = v.toFloat32();                           // Float32Array copy, scl_slope / scl_inter applied
const plan = niio.orientPlan(v.affine, v.shape);   // RAS+: {perm, flip, affine: canonical 4x4, shape: canonical, t}
const canon = niio.reorient(x, v.shape, plan);     // new Float32Array in the RAS+ grid
// ... run something on `canon`, e.g. produce a uint8 mask of the same shape ...
const mask = niio.reorient(maskCanon, plan.shape, plan, {inverse: true});  // back in the original voxel grid
const nii = niio.writeNifti({dtype: 'u8', shape: v.shape, spacing: v.spacing, affine: v.affine, header: v.header, data: mask});
const lps = niio.orientPlan(v.affine, v.shape, 'LPS');  // any axis codes; use regridHeader(v.header, lps) to write in that grid
const gz = await gzip(nii);                        // optional, uses CompressionStream
v.free(); p.free();

const series = niio.loadDicom([u8, ...]);          // one Uint8Array per file; {series: 5}: decode only series number 5
series[0].seriesNumber, .name, .shape, .affine, .nVolumes, .bValues, .bVectors, .trMs, .teMs, .nSlices, .nFiles
series[0].bvecsFsl()       // as in an FSL .bvec file
series[0].sourceFiles[k]   // index into the array passed in, for slice k = volume * nSlices + z
series[0].sopUids[k]       // SOP instance UID of that slice
series.skipped             // [{seriesNumber, name, reason}] of series that could not be built
series.free();
```

[demo.html](https://github.com/codingfisch/niio/blob/main/bindings/js/demo.html) draws a slice of a NIfTI file in the browser (how to serve it: its first lines).

Types: `niio.d.ts`. Install from a checkout: `zig build wasm && cd bindings/js && npm run build && npm pack`.

## Conventions

- **Voxel layout** is niio's: **x fastest** (Fortran order), `shape[0]` = x. `data` is little endian. Axes >= 3 (time, ...) are
  independent volumes: `reorient` only moves the first three axes. If your code uses C order (z fastest), index `x + nx*(y + ny*z)`.
- **Orientation:** the affine maps voxel indices (i, j, k, 1) to world RAS mm. `orientPlan(affine, shape)` gives the permutation + flips that
  bring a volume to RAS+ exactly as `nibabel.as_closest_canonical` does (`orientPlan(affine, shape, 'LPS')`: any axis codes, as nibabel's
  `as_reoriented`); `reorient(..., {inverse: true})` undoes it for any element type (the inverse is exact; casting is not part of it). The
  original affine is the one to write with the original-grid result. DICOM gradient directions (`bVectors`) are in the same RAS frame.
- **Element types:** `v.dtype` is a name (`'u8'`, `'i8'`, `'u16'`, `'i16'`, `'u32'`, `'i32'`, `'u64'`, `'i64'`, `'f32'`, `'f64'`, `'rgb24'`),
  `v.array` the matching typed array (`DTYPES` lists them with their constructors). `reorient` accepts any typed array of 1, 2, 4 or 8 bytes
  per element (rgb24: Uint8Array with `{elementSize: 3}`) and returns the same type, so a brain can be written back in the input dtype.
- **4D, `firstVolume`:** `ndim` becomes 3 and `shape` has 3 entries; gzip / zstd files are decoded only as far as the first volume
  reaches (files written by niio skip whole members / frames), which bounds time and memory.
- **Header:** `v.header` holds the other NIfTI fields, `descrip` included (`Header` in [niio.d.ts](niio.d.ts)). `writeNifti` writes
  NIfTI-1. Writing a reoriented image: pass `regridHeader(v.header, plan)` with `plan.affine`, so the qform and `dimInfo` follow the new
  grid. Errors (size mismatch, a dimension > 32767) throw. The wasm build has no compressors: gzip with `gzip()` (CompressionStream).

## Memory rules

- Every `loadNifti` / `loadDicom` result holds wasm memory until its `free()` (several can be alive at once). A DICOM result goes when the
  list or every one of its series is freed.
- `v.data` / `v.array` are **views into wasm memory** and are re-created on every access: wasm memory can grow on any later call,
  which detaches older views (their `length` becomes 0). Do not keep them across calls; copy with `v.copyData()`, `v.array.slice()` or
  `v.toFloat32()`. Inputs that are such views are copied before use.
- Inputs are copied into wasm memory. A plain `.nii` stays there until `v.free()` (its `data` is a zero-copy view of it); compressed
  input and DICOM files are released as soon as they are decoded. `reorient` / `writeNifti` copy in, work and free before they return.
- wasm32 memory is limited to 4 GB and never shrinks (`niio.memoryBytes`). Free volumes as soon as they are dead; use `firstVolume`
  for large 4D files.

## DICOM series list

Localizers, derived images (trace / ADC), each echo, phase images and magnitude / phase pairs are separate series. To pre-select the most
plausible 3D T1: most slices (`nSlices`) and near-isotropic `spacing`; `name` is the series description. Files that are not DICOM, and
series that cannot be decoded, are left out.

## Raw wasm exports

Without this wrapper, `niio.wasm` has no imports. It exports the C ABI of [niio.h](https://github.com/codingfisch/niio/blob/main/bindings/c/niio.h) except the functions that take
paths, `niio_dicom_file` and `niio_set_threads` (so: `niio_open_memory`, `niio_save_memory` with `NIIO_NII` only, `niio_transform` without
casts, `niio_dicom_open_memory`, ...), plus `malloc` / `free` for input buffers. Pointers are 32-bit; 64-bit fields and parameters are BigInt in JS; `niio_abi_layout()` gives the
struct field offsets.
