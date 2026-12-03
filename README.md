# niio
**`pip install niio`** for fast loading of NIfTI and DICOM into NumPy arrays!

## Usage
Load and save NIfTI (`.nii`, `.nii.gz`, `.nii.zst`, `.hdr` / `.img`):
```python
import niio

x = niio.load('brain.nii.gz')
x.array, x.affine, x.spacing
niio.save('brain.nii.zst', x)
```
Work in RAS+ and save in the original orientation:
```python
arr = niio.load('brain.nii.gz', canonical=True, dtype='float32').array
mask = niio.from_canonical(arr > 100, x.affine)
niio.save('mask.nii.gz', mask.astype('uint8'), x.affine)
```
Load a DICOM folder, one volume per series:
```python
for x in niio.load_dicom('dicom_dir/'):
    print(x.name, x.array.shape)
```
DICOM from all major vendors is supported, including compressed pixel data.

## Command line
Build it from a clone with [Zig 0.17.1](https://ziglang.org/download/) via `zig build -Doptimize=ReleaseFast`, then:
```bash
zig-out/bin/niio dicom dicom_dir/ out/ nii.gz      # DICOM to NIfTI + BIDS sidecars
zig-out/bin/niio info brain.nii.gz                 # print header
zig-out/bin/niio convert brain.nii.gz brain.nii    # uncompress (or .nii.zst for faster loading)
```

## More
There are JavaScript (WebAssembly) and C interfaces.
Development: `pip install -e .` (needs Zig), then `pytest test`.

niio is validated against [dcm2niix](https://github.com/rordenlab/dcm2niix) by Chris Rorden and contributors, and
its GE slice timing is derived from dcm2niix code. Please cite
[Li et al. (2016)](https://doi.org/10.1016/j.jneumeth.2016.03.001).

## Technical details
<details>
<summary><b>Show details</b></summary>

- **Core:** Zig. It builds natively and for WebAssembly; see
  [third-party code](https://github.com/codingfisch/niio/blob/main/src/vendor/THIRD_PARTY.md).
- **Layout:** [src/load.zig](https://github.com/codingfisch/niio/blob/main/src/load.zig) turns bytes into a volume. Python calls the core via `ctypes`
  ([bindings/python](https://github.com/codingfisch/niio/blob/main/bindings/python/niio/__init__.py)), JavaScript via wasm
  ([bindings/js](https://github.com/codingfisch/niio/blob/main/bindings/js)), C via [niio.h](https://github.com/codingfisch/niio/blob/main/bindings/c/niio.h).
- **Gzip:** `.nii.gz` is decoded on several threads: files written by niio are independent gzip members
  ([src/decompress.zig](https://github.com/codingfisch/niio/blob/main/src/decompress.zig)), single streams from other tools are decoded speculatively in chunks
  ([src/parallel_gunzip.zig](https://github.com/codingfisch/niio/blob/main/src/parallel_gunzip.zig)).
- **DICOM validation:** series equal to dcm2niix 1.0.20240202 on the dcm_qa sets.
  bval / bvec agree for GE, Philips (classic and enhanced), UIH, Canon, Toshiba and Siemens (CSA and XA).

  | Vendor | Variants | Series |
  |---|---|---|
  | Siemens | classic, mosaic, XA enhanced | 49/49, mosaic 8/8, DTI 5/5 |
  | GE | | 29/29 |
  | Philips | classic, enhanced | 7/7 |
  | Canon / Toshiba | | 11/11 / 5/5 |
  | UIH | incl. mosaic | 6/6 |
  | Agfa / NIH | | 2/2 / 8/8 |

- **DICOM geometry:** x = column index, y = row index, z = ascending position along the slice normal; the affine is
  NIfTI RAS+. Data is not flipped to match dcm2niix's layout.
- **DICOM pixel values:** only the linear rescale is applied. MONOCHROME1 is kept as stored (as dcm2niix): it is a
  display rule applied after the rescale, so inverting would change the values (HU, counts); the sidecar records it and
  the CLI warns on stderr.
- **DICOM text:** decoded to UTF-8 when copied out (`charset.zig`). dcm2niix reads every set as Latin-1 (UTF-8 comes out
  double-encoded); we do not copy that. File names are ASCII: Latin-1 letters
  lose their accents (as dcm2niix), other characters become `_`.
- **Siemens mosaic** (this and the vendor bullets below are checked against dcm2niix): the CSA header (0029,1010) gives
  slice count, b-value, gradient and slice normal; the first tile is centred inside the IPP corner; slice order follows
  the CSA normal.
- **UIH mosaic:** private tile size / count, and a per-tile IPP in (0065,1051).
- **Philips:** "precise" scaling slope = 1/SS, intercept = RI/(RS*SS) from (2005,100E) (per frame: (2005,140F)). The
  isotropic b>0 trace / ADC volume becomes its own series (classic: (2001,1004) == 'I'; enhanced: ISOTROPIC).
  `AcquisitionNumber` is unreliable, so volumes are ordered by temporal position, instance number, then time.
- **Enhanced multi-frame:** per-frame position / rescale / b-value / gradient; frames of different image type or echo
  form separate series; frame order = last DimensionIndexValues component, then frame acquisition time, then
  TemporalPositionIndex (puts Philips b=0 last; ASL SOURCE in file order).
- **Fragmented frames:** several fragments per frame without an offset table are split at the codestream end marker FF
  D9 (JPEG Lossless / JPEG-LS / baseline / JPEG 2000; not RLE).
- **12-bit data in 16-bit words** (`dcm_qa_12bit`): unused bits are masked / sign-extended using BitsStored and HighBit
  (`series.zig: fixBits`).
- **Grouping:** series that differ only by series number but share UID and SOP instance UID stay separate; GE's `ADD`
  ImageType token is ignored.
- **Siemens XA "interoperability" exports** (every volume its own series UID and number 1000*s+v, AcquisitionNumber = v)
  are merged back into one series when a bucket holds two or more such numbers (`series.zig: Key.isXaSplitVolume`); a
  series that keeps one number (DWI) is untouched.
- **Non-image objects** sharing a series UID are ignored (`parse.isNonImage`: no pixel data, raw data / SR / PDF SOP
  classes, Secondary Capture without position).
- **Gantry tilt** (`dcm_qa_ct`): the plain output keeps the shear and the exact IPP slice step (dcm2niix writes
  step*cos(tilt) with the same shear, which misplaces the last slice by ~7 mm). `-t y` also writes `<name>_Tilt`
  (`untilt.zig`: per-slice fractional in-plane shift, linear interpolation, fill = volume minimum; same shape as
  dcm2niix's `_Tilt`; `test/test_dicom.py::test_tilt` checks it against the sheared original in world space).
- **Gradients** (`series.zig: gradient`): b-values come from (0018,9087), Siemens (0019,100C) / CSA, GE (0043,1039)
  % 100000, Philips (2001,1003), UIH (0065,1009). The CLI writes FSL-convention bval / bvec (directions along the unit
  voxel axes, x flipped for right-handed affines).

  | Source | Tags | To the patient frame |
  |---|---|---|
  | standard, Philips, Siemens | (0018,9089); Philips (2005,10B0-2); Siemens CSA / (0019,100E) | as is |
  | GE | (0019,10BB-BD) | -x*row - y*col + z*normal |
  | UIH | (0065,1037) | x*row + y*col + z*normal |
  | Canon, phase-encode COL | text "b=1500(0.895,0.000,0.445)" in ImageComments | -x*col - y*row + z*normal |
  | Canon, phase-encode ROW | same | x*row - y*col - z*normal |

- **Codecs:**

  | Transfer syntax | Status |
  |---|---|
  | native (explicit / implicit LE), deflated | yes (`test/test_dicom.py::test_deflated`) |
  | RLE Lossless | yes |
  | JPEG Lossless (process 14, no restart markers) | yes, 1 component |
  | JPEG-LS (lossless, near-lossless) | yes, 1 component; bit-identical to CharLS on 435 streams |
  | JPEG baseline / extended (8 / 12 bit) | yes, 1 component, libjpeg-exact IDCT; 450 streams identical to libjpeg-turbo (12 bit only checked on dcm_qa_jpg, +-1 vs dcm2niix's IDCT) |
  | JPEG 2000 | yes |
  | explicit big endian (retired) | no: the file is counted as not DICOM |
  | PALETTE COLOR | the stored indices are kept (as dcm2niix); the table is not applied |
  | progressive JPEG, 16-bit colour, sample-interleaved JPEG-LS, HTJ2K | no: series skipped with a reason |

- **8-bit colour:** RGB, planar RGB, YBR_FULL and YBR_FULL_422, in native, RLE, JPEG baseline (1x1 / 2x1 / 2x2), JPEG
  Lossless, JPEG-LS (line-interleaved) and JPEG 2000 (RCT / ICT / none). Output is `DType.rgb24` (NIfTI datatype 128, a
  numpy structured dtype), YBR converted to RGB. `test_dicom.py::test_rgb`: 13/13 vs dcm2niix, baseline YBR 4:2:2
  bit-identical to libjpeg-turbo.
- **JPEG 2000** (`jpeg2000.zig` + `jpeg2000_t1.zig`): tiles / tile-parts, layers, all five progressions, precincts, 5/3
  and 9/7, RCT / ICT, SOP / EPH, 1-4 components <= 16 bit, JP2 wrapper; not POC, PPM / PPT, RGN, subsampling. 55/55
  OpenJPEG-encoded variants match (lossy within float rounding).
- **Sidecar** (`sidecar.zig`): header values come from the first image of volume 0 (`series.zig: ref_image`): the
  lowest-z image can belong to a later volume. No patient / institution fields.
- **Sidecar phase encoding:** PhaseEncodingDirection (signed, in the *stored voxel frame*, i = columns, j = rows) only
  where the polarity is stored: Siemens CSA `PhaseEncodingDirectionPositive`, and GE ((0018,9034) or the binary scan
  header in (0043,102A), `parse.zig: gePolarity`). Everything else gets `PhaseEncodingAxis`. 3D acquisitions
  ((0018,0023) = 3D) get neither unless ETL > 1 (as dcm2niix 1.0.20240202).
- **Sidecar, Siemens:** EffectiveEchoSpacing = 1/(BandwidthPerPixelPhaseEncode x PE matrix), TotalReadoutTime =
  EES x (n-1); slice timing from CSA MosaicRefAcqTimes (per-volume jitter of 2.5 ms exists); multiband factor and coil
  name from the protocol text in (0029,1020); with multiband the slice times wrap with period nz/MB. Implausible times
  (negative, beyond TR, whole seconds) are dropped. Interleaved multiband series with corrupt CSA times:
  dcm2niix regenerates the order, we write nothing.
- **Sidecar, GE:** EES = (ceil(lines/round*asset)*round - 1) * (0043,102C) us / (lines-1) (asset = (0043,1083)[0] = 1/R,
  round = 4 with PFF in ScanOptions else 2), TRT = EES*(PE size-1); multiband = (0043,10B6)[0]. Slice timing and
  effective TR are rebuilt from the protocol block in (0025,101B) (`ge_timing.zig`).
- **Sidecar, UIH:** per-tile (0065,1051) items give AcquisitionTime (last tile), SliceTiming (tile times, quantised
  through float32 HHMMSS as dcm2niix does) and TotalReadoutTime = last tile's (0018,9073) ms / 1000 (no bandwidth
  stored); 6/6 identical.
- **Sidecar, Siemens XA enhanced:** EchoNumber from the private string (0021,1106) `X_<echo>_...` when (0018,0086) is
  absent; `PHASE` appended to ImageType from (0008,9208). Private item (0021,10FE or 11FE) in the shared / per-frame
  groups, matched on the element's low byte (the creator slot differs by release): shared 5A / 5B / 5C scanning
  sequence / variant / options; per frame 04 time after start (slice timing), 1C PE polarity, 42 dwell ns, 53 BW/pixel
  PE.
- **Sidecar, enhanced multi-frame:** TR / flip / ETL (0018,9112), bandwidth / frequency (0018,9006), coil (0018,9042),
  FOV geometry (0018,9125), TE per frame (0018,9114), thickness in per-frame pixel measures, Philips scanning sequence
  in (2005,140F).
- **Sidecar pixel fields** (DICOM keywords; dcm2niix writes none, so no baseline): `PhotometricInterpretation`;
  `LossyImageCompression` "01" if any image says so or its codestream is lossy (`pixels.lossyMethod`), plus ratio /
  method; `WindowCenter` / `WindowWidth` in output units (differs from the header only with Philips precise scaling);
  `PixelPaddingValue` / `RangeLimit` in stored units; `VOILUTSequencePresent`.

<!-- external:start -->
- **Comparison:** Generated by `test/test_external.py` (2026-11-13, dcm2niix v1.0.20240202). Regenerate: `python test/data/fetch_data.py DIR --tier all`, then `python test/test_external.py DIR` (public DICOM / NIfTI sets). All cases are in `DIR/external_compare.json`.
  identical = voxels and affine match (DICOM: in canonical orientation for every dcm2niix series; NIfTI: raw voxels, dtype, affine, scaling vs nibabel); CRASH = niio signal / timeout.

  | set / kind | both-fail | dcm2niix-only | differs | identical | niio-only |
  |---|---:|---:|---:|---:|---:|
  | public / dicom | 108 | 122 | 10 | 55 | 30 |
  | public / nifti | 0 | 0 | 1 | 260 | 0 |

- **Comparison, differences and crashes:** accepted ones are explained in `KNOWN_DIVERGENCE` in
  `test/test_external.py`.

  | case | outcome | reason |
  |---|---|---|
  | dicom-test-files/data/WG04/J2KI/CT1_J2KI | differs | 1_: data voxels differ |
  | dicom-test-files/data/WG04/J2KI/CT2_J2KI | differs | 1_: data voxels differ |
  | dicom-test-files/data/WG04/J2KI/MR1_J2KI | differs | 1_: data voxels differ |
  | dicom-test-files/data/WG04/J2KI/MR3_J2KI | differs | 1_: data voxels differ |
  | dicom-test-files/data/WG04/J2KI/MR4_J2KI | differs | 1_real: data voxels differ |
  | dicom-test-files/data/pydicom/rtdose_rle.dcm | differs | 1_: data voxels differ |
  | nibabel/nibabel/nicom/tests/data/0.dcm | differs | 12_CBU_DTI_64D_1A: data voxels differ |
  | nibabel/nibabel/nicom/tests/data/1.dcm | differs | 12_CBU_DTI_64D_1A: data voxels differ |
  | nibabel/nibabel/tests/data/0.dcm | differs | 12_CBU_DTI_64D_1A: data voxels differ |
  | nibabel/nibabel/tests/data/1.dcm | differs | 12_CBU_DTI_64D_1A: data voxels differ |
  | nibabel/nibabel/tests/data/row_major.dconn.nii | differs | affine differs |
<!-- external:end -->

- **Difference to dcm2niix:** two-echo Philips enhanced resting-state series (dcm_qa_enh 1001): niio writes 4+4
  volumes, matching the data set's reference output; dcm2niix 1.0.20240202 writes 8.
- **Difference to dcm2niix:** `dcm_qa_xa30i`: slice step 2.0 vs 2.0001 (affine 0.01 mm), derived ASL maps (`_e1a`) are
  grouped differently, SC colour maps skipped.
- **Gap, JPEG 2000:** non-default code-block styles (bypass, termall, vcausal, segsym, reset) are rejected
  (`Unsupported`): no encoder at hand (`opj_compress -M`) produced test streams for them.
- **Gap, Modality LUT:** a Modality LUT Sequence skips the series (`UnsupportedModalityLut`).
- **Gap, slice spacing:** uneven spacing is flagged (`uneven_spacing`), not equalised (dcm2niix's `_Tilt_Eq`).
- **Gap, Secondary Capture:** RGB images without geometry are not converted (unlike dcm2niix).
- **Gap, test data:** none for non-uniform spacing, CT archives, localizers, GE / Canon enhanced diffusion, Siemens
  files with only the private gradient tag or VOI LUT sequences. MONOCHROME1, LUT sequences and non-ASCII text have only
  synthetic tests.

</details>
