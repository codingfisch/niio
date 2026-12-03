export type DTypeName = 'u8' | 'i8' | 'u16' | 'i16' | 'u32' | 'i32' | 'u64' | 'i64' | 'f32' | 'f64' | 'rgb24';
export interface DType {
  /** the dtype code of the C ABI (index into DTYPES) */
  code: number;
  name: DTypeName;
  ctor: new (...a: any[]) => ArrayBufferView & { length: number };
  bytes: number;
}
export const DTYPES: DType[];
/** the DType of a typed array (never rgb24) */
export function dtypeOf(array: ArrayBufferView): DType;

/** 4x4 row-major, nested or flat */
export type Affine = number[][] | number[];
export type TypedArray = Int8Array | Uint8Array | Int16Array | Uint16Array | Int32Array | Uint32Array | Float32Array
  | Float64Array | BigInt64Array | BigUint64Array;

/** NIfTI header fields kept on a load / write round trip. Codes: 0 unknown, 1 scanner, 2 aligned,
 * 3 Talairach, 4 MNI, 5 template. */
export interface Header {
  /** code of the sform, which is `affine` */
  sformCode: number;
  qformCode: number;
  /** voxel -> world 4x4 when it differs from `affine` (by more than 0.01), else null. Stored as a
   * quaternion + pixdim: its column lengths are `spacing`, only its rotation and offset are kept */
  qform: number[][] | null;
  /** frequency / phase / slice axis (1-based, 0 = unknown), 2 bits each */
  dimInfo: number;
  sliceCode: number;
  sliceStart: number;
  sliceEnd: number;
  sliceDuration: number;
  toffset: number;
  /** units of `spacing`: spatial | temporal code (10 = mm + s) */
  xyztUnits: number;
  /** free text, at most 80 bytes as UTF-8 (longer text is cut) */
  descrip: string;
  /** e.g. {code: 44, data: JSON bytes}; JS-owned copies, trailing NULs dropped (as nibabel), padded again on write */
  extensions: { code: number; data: Uint8Array }[];
}

/** the header of DICOM series and new arrays */
export function defaultHeader(): Header;
/** the header on the grid `plan` produced: the qform moves along, dimInfo names the new axes */
export function regridHeader(header: Header, plan: Pick<OrientPlan, 'perm' | 't'>): Header;

export interface Volume {
  dtype: DTypeName;
  ndim: number;
  shape: number[];
  spacing: number[];
  /** voxel -> world (RAS), 4x4 row-major */
  affine: number[][];
  sclSlope: number;
  sclInter: number;
  /** display window suggested by the file (scaled units); both 0 = none */
  calMin: number;
  calMax: number;
  /** the other NIfTI header fields (defaultHeader() for DICOM) */
  header: Header;
  readonly alive: boolean;
  /** voxel bytes, x fastest, little endian: a view into wasm memory, re-created on every access; invalid after
   *  free() */
  readonly data: Uint8Array;
  /** typed view (copy when unaligned) of `data` */
  readonly array: TypedArray;
  /** copy as float32 with sclSlope / sclInter applied */
  toFloat32(): Float32Array;
  /** JS-owned copy of `data` */
  copyData(): Uint8Array;
  /** releases the wasm memory; idempotent */
  free(): void;
}

export interface DicomSeries extends Volume {
  seriesNumber: number;
  name: string;
  nVolumes: number;
  /** one per volume, -1 = unknown */
  bValues: number[];
  /** unit gradient direction per volume in world (RAS) coordinates, the frame of `affine`; [0, 0, 0] for b = 0 */
  bVectors: number[][];
  /** slice positions are not evenly spaced (the affine uses the mean step) */
  unevenSpacing: boolean;
  trMs: number;
  teMs: number;
  /** shape[2] */
  nSlices: number;
  /** distinct input files that contributed */
  nFiles: number;
  /** per stored slice (volume * nSlices + z): index into the `files` array given to loadDicom */
  sourceFiles: number[];
  /** per stored slice: frame (enhanced multi-frame) or mosaic tile in that file, else 0 */
  sourceFrames: number[];
  /** per stored slice: SOP instance UID */
  sopUids: string[];
  /** gradient directions as in an FSL .bvec file: 3 rows of nVolumes, along the voxel axes */
  bvecsFsl(): number[][];
}

export interface DicomResult extends Array<DicomSeries> {
  /** series that could not be built, e.g. reason 'UnsupportedTransferSyntax' */
  skipped: { seriesNumber: number; name: string; reason: string }[];
  /** frees every series (the wasm memory goes once all series of a result are freed) */
  free(): void;
}

export interface OrientPlan {
  /** new axis w comes from stored axis perm[w] */
  perm: number[];
  flip: boolean[];
  /** new voxel -> world */
  affine: number[][];
  /** new shape (first three dimensions) */
  shape: number[];
  /** new voxel indices (i,j,k,1) -> stored ones */
  t: number[][];
}

export interface WriteSpec {
  dtype: DTypeName;
  shape: number[];
  spacing?: number[];
  affine?: Affine;
  sclSlope?: number;
  sclInter?: number;
  calMin?: number;
  calMax?: number;
  /** missing fields (or no header) take defaultHeader()'s values */
  header?: Partial<Header>;
  data: ArrayBufferView;
}

export class Niio {
  /** `hdr`: the .hdr of a NIfTI pair / Analyze image, `bytes` being its .img (either may be .gz / .zst) */
  loadNifti(bytes: Uint8Array, opts?: { firstVolume?: boolean; hdr?: Uint8Array }): Volume;
  /** one Uint8Array per file; `series`: decode only the series with this number */
  loadDicom(files: Uint8Array[], opts?: { series?: number }): DicomResult;
  /** an uncompressed NIfTI-1 file (gzip it with `gzip`) */
  writeNifti(v: WriteSpec): Uint8Array;
  /** like nibabel's as_closest_canonical for any orientation: codes = one of R/L, A/P, S/I each, e.g. 'LPS'
   *  (default 'RAS') */
  orientPlan(affine: Affine, shape: number[], codes?: string): OrientPlan;
  /** `shape`: of `array`, 3 to 7 entries; `inverse`: `array` is in the grid the plan produced */
  reorient<T extends ArrayBufferView>(array: T, shape: number[], plan: Pick<OrientPlan, 'perm' | 'flip'>,
                                      opts?: { inverse?: boolean; elementSize?: number; out?: T }): T;
  /** size of the wasm memory, which grows but never shrinks */
  readonly memoryBytes: number;
  /** the raw wasm exports (the C ABI of niio.h) */
  readonly exports: WebAssembly.Exports;
}

export function init(
  wasm?: string | URL | Uint8Array | ArrayBuffer | WebAssembly.Module | Response | Promise<Response>,
): Promise<Niio>;
/** gzip with the platform's CompressionStream (browsers, Node >= 18) */
export function gzip(bytes: Uint8Array): Promise<Uint8Array>;
