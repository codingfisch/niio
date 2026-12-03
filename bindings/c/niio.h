/* niio C ABI: link libniio (`zig build lib`). 64-bit targets.
 *
 * Conventions: functions returning int give 0 on success and -1 on error, functions returning a
 * pointer give NULL on error; niio_error() then names the error ("FileNotFound", "BadInfo", ...)
 * for the calling thread. Handles may be read from several threads at once. Structs returned by
 * the library stay valid until their handle is closed. Voxels are x fastest (Fortran order),
 * little endian; matrices are row-major 4x4 and map voxel indices (i, j, k, 1) to world RAS mm. */
#ifndef NIIO_H
#define NIIO_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef char niio_needs_64bit_pointers[sizeof(void *) == 8 ? 1 : -1];

/* dtype codes */
enum {
    NIIO_U8, NIIO_I8, NIIO_U16, NIIO_I16, NIIO_U32, NIIO_I32, NIIO_U64, NIIO_I64, NIIO_F32, NIIO_F64,
    NIIO_RGB24 /* 3 x u8 interleaved */
};

/* An image and its NIfTI header fields. To save or transform your own array, niio_info_init()
 * one, then set dtype, ndim, shape, data, data_len and whatever else you know. */
typedef struct {
    uint32_t dtype;          /* NIIO_* */
    uint32_t ndim;           /* 1..7 */
    uint64_t shape[7];       /* entries from ndim on are 1 */
    const void *data;
    uint64_t data_len;       /* bytes */
    double spacing[7];       /* in xyzt_units */
    double affine[16];       /* the sform */
    double scl_slope, scl_inter; /* value = stored * slope + inter (not applied to data) */
    double cal_min, cal_max; /* display window in scaled units; both 0 = none */
    double qform[16];        /* all zeros = same as affine */
    double slice_duration, toffset;
    int64_t slice_start, slice_end;
    int32_t sform_code, qform_code; /* 0 unknown, 1 scanner, 2 aligned, 3 Talairach, 4 MNI, 5 template */
    int32_t dim_info, slice_code;   /* 0..255 */
    int32_t xyzt_units;      /* spatial | temporal unit code (10 = mm + s) */
    int32_t read_only;       /* set by the library: data is a view of the input (file mapping or
                              * niio_open_memory bytes), not a copy */
    const void *extensions;  /* NIfTI extension records as stored: (int32 esize, int32 ecode,
                              * esize - 8 bytes), little endian */
    uint64_t extensions_len;
    char descrip[80];        /* NUL-padded; no NUL when all 80 bytes are used */
} niio_info;

/* Defaults: everything 0 except spacing 1, affine identity, scl_slope 1, sform_code and
 * qform_code 1 (scanner), xyzt_units 10 (mm + s). DICOM series carry these header fields too. */
void niio_info_init(niio_info *info);

/* ── NIfTI ── */

typedef struct niio_image niio_image;
enum { NIIO_FIRST_VOLUME = 1 }; /* only the first 3D volume of a 4D+ image (ndim 3; compressed
                                 * files are decoded only that far) */

/* .nii / .nii.gz / .nii.zst, or a .hdr / .img pair (either name). */
niio_image *niio_open(const char *path, uint32_t flags);
/* The same from memory; hdr: the .hdr of a pair (bytes being the .img), else NULL. hdr is read
 * only during the call; bytes must stay valid until niio_close if read_only is set, else it can be
 * freed at once. */
niio_image *niio_open_memory(const void *bytes, uint64_t len, const void *hdr, uint64_t hdr_len,
                             uint32_t flags);
const niio_info *niio_get_info(const niio_image *img);
void niio_close(niio_image *img); /* NULL is fine */

enum { NIIO_NII, NIIO_NII_GZ, NIIO_NII_ZST }; /* containers */
/* All zeros (or a NULL pointer) = defaults. */
typedef struct {
    int32_t level;          /* 0 = default (gzip 6, zstd 3); gzip 1..12, zstd 1..22 */
    int32_t nifti_version;  /* 0 or 1: NIfTI-1; 2: NIfTI-2 (dimensions above 32767) */
    int64_t chunk_bytes;    /* compressed: 0 = automatic (volumes >= 2 MiB become ~1 MiB gzip
                             * members / zstd frames, which niio decodes on several threads and
                             * every reader accepts), < 0 = one stream, > 0 = piece size */
} niio_save_options;

/* Write info as NIfTI; the extension of path picks the container. */
int niio_save(const char *path, const niio_info *info, const niio_save_options *opt);
/* The same into a new buffer of *len bytes (free with niio_free). Wasm: NIIO_NII only. */
uint8_t *niio_save_memory(const niio_info *info, uint32_t container, const niio_save_options *opt,
                          uint64_t *len);
void niio_free(void *p);

/* ── orientation ── */

/* The perm / flip that bring an image to the orientation of axis codes, one of R/L, A/P, S/I each
 * ("RAS" = nibabel's as_closest_canonical, "LPS" for ITK): output axis w is input axis perm[w],
 * reversed if flip[w]. shape: the first three dimensions. t maps new voxel indices to stored ones
 * (new affine = affine * t). -1 for bad codes. */
int niio_orient_plan(const double affine[16], const uint64_t shape[3], const char *codes,
                     int32_t perm[3], int32_t flip[3], double t[16]);

enum {
    NIIO_INVERSE = 1,    /* undo the plan: in is in the grid the plan produced (its shape) */
    NIIO_TO_F32 = 2,     /* cast to float32 (not RGB24; not in the wasm build) */
    NIIO_TO_F32_SCALED = 6, /* cast to float32 and apply scl_slope / scl_inter */
};
/* Apply a perm / flip to in's voxels (axes >= 3 are kept, ndim >= 3) into out, in one threaded,
 * tiled pass. out holds voxels * (NIIO_TO_F32 ? 4 : bytes per voxel) bytes; data and out are aligned
 * to the element size and do not overlap. Identity perm / flip with NIIO_TO_F32_SCALED = a cast. */
int niio_transform(const niio_info *in, const int32_t perm[3], const int32_t flip[3], uint32_t flags,
                   void *out, uint64_t out_len);

/* Threads for decoding, encoding and niio_transform: 0 = automatic ($NIIO_THREADS, else CPU
 * count up to 16), 1 = none. */
void niio_set_threads(int n);

/* ── DICOM ── */

typedef struct niio_dicom niio_dicom;
typedef struct {
    niio_info info;
    const char *name;        /* series description, UTF-8 */
    int32_t series_number;
    uint32_t n_volumes;      /* shape[3] for 4D, else 1 */
    const double *b_values;  /* n_volumes; -1 = unknown */
    const double *b_vectors; /* n_volumes x 3 unit gradient directions in world RAS (the frame of
                              * the affine); 0,0,0 for b = 0 */
    double tr_ms, te_ms;
    int32_t uneven_spacing;  /* slice positions not evenly spaced (affine uses the mean step) */
    uint32_t n_files;        /* distinct input files that contributed */
    /* per stored slice, index volume * shape[2] + z: */
    const uint32_t *src_files;  /* input file: niio_dicom_file(), or the index into niio_dicom_open_memory's list */
    const uint32_t *src_frames; /* frame (enhanced multi-frame) or mosaic tile in it, else 0 */
    const char *sop_uids;       /* SOP instance UIDs, each NUL-terminated, concatenated */
    uint64_t sop_uids_len;      /* bytes, including the NULs */
} niio_series;
typedef struct {
    int32_t series_number;
    const char *name;
    const char *reason;      /* e.g. "UnsupportedTransferSyntax" */
} niio_skipped;

#define NIIO_ALL_SERIES INT32_MIN
/* Every series below a directory (recursive), or only the one with this series number (the others
 * are parsed but not decoded). Files that are not DICOM are ignored; series that cannot be built
 * are listed by niio_dicom_get_skipped. */
niio_dicom *niio_dicom_open(const char *dir, int32_t series);
/* The same from n files in memory, read only during the call. */
niio_dicom *niio_dicom_open_memory(const void *const *files, const uint64_t *sizes, uint32_t n,
                                   int32_t series);
uint32_t niio_dicom_count(const niio_dicom *d);
const niio_series *niio_dicom_get(const niio_dicom *d, uint32_t i);           /* NULL: i >= count */
uint32_t niio_dicom_skipped_count(const niio_dicom *d);
const niio_skipped *niio_dicom_get_skipped(const niio_dicom *d, uint32_t i);  /* NULL: i >= count */
/* Path of input file i relative to the directory; NULL for out of range or niio_dicom_open_memory */
const char *niio_dicom_file(const niio_dicom *d, uint32_t i);
void niio_dicom_close(niio_dicom *d); /* NULL is fine */

/* FSL .bvec directions of n world (RAS) unit vectors (n x 3): along the stored voxel axes of
 * affine, x flipped when it is right-handed. out: n x 3. */
void niio_bvecs_fsl(const double affine[16], const double *dirs, uint64_t n, double *out);

/* ── misc ── */

const char *niio_error(void);
/* Sizes and field offsets of the structs in this build, for bindings that mirror them:
 * "Info <size>: dtype@0 ndim@4 ...; Series <size>: ...; Skipped <size>: ..." */
const char *niio_abi_layout(void);

#ifdef __cplusplus
}
#endif
#endif
