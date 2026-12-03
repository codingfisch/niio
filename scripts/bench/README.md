# Benchmarks

Benchmarks are not tests: nothing here is checked in CI.

| Script | What |
|---|---|
| `scripts/bench/bench_openneuro.py download\|run\|report <datadir>` | 36 real OpenNeuro scans vs nibabel: [openneuro/RESULTS.md](openneuro/RESULTS.md) |
| `scripts/bench/bench_gzip.py run\|report <datadir>` | the published `.nii.gz` of that set vs nibabel + indexed_gzip, pigz, rapidgzip; warm and cold cache: [gzip/RESULTS.md](gzip/RESULTS.md) |
| `scripts/bench/bench_nifti.py <tmpdir>` | canonical float32 transform for each axis layout, synthetic volumes |
| `zig build bench-inflate -Doptimize=ReleaseFast -- <files.gz>` | Zig inflate and `parallel_gunzip` vs libdeflate, outputs compared (`scripts/bench/bench_inflate.zig`) |

`run` writes `results.csv` and `env.json` and then the report; `report` rewrites `RESULTS.md` from those two offline.
The OpenNeuro data lives in `<datadir>/openneuro` (1.2 GB; one of the 36 files, ds008813, is no longer downloadable).

## parallel_gunzip
Measured 2026-11 on the 35 published `.nii.gz` files of the OpenNeuro set ([src/parallel_gunzip.zig](../../src/parallel_gunzip.zig) explains the method).
- No candidate start was ever wrong: 0 re-decodes, 1 buffer regrow.
- ~65% of chunk output stays in u16 marker mode on image data (zero runs copy from earlier zero runs, so references into
  the unknown window never die out): 2x memory traffic and a resolve pass.
- First-touching fresh memory costs ~0.2 s/GB on macOS and does not scale with threads.
- 16 slots x 4 MiB chunks (8 threads); 2 MiB chunks save ~50-80 MB but are ~3% slower, so 4 MiB stays.
- The final CRC32 is one serial pass, ~5% of the time.

## Other
- Threads are spawned per call with 2 MiB stacks (2026-11-28, Ryzen 9 5950X, Linux): spawn + join of 15 threads 0.27
  ms per call, 1.5 ms with std's 16 MiB default (4 MiB: 0.86 ms, transparent huge pages). End to end on the 35 OpenNeuro
  files (canonical float32, best of 5): 2.03 -> 2.00 s.
- Decoding chunked `.nii.gz` / `.nii.zst` piece by piece into the fused transform's output (tried, dropped): no speed
  gain, peak memory on an 87 MB fMRI 300 -> 225 MB.

## bench_gzip.py
Linux only (cold cache). The files are those of `bench_openneuro.py` (`download` fetches them), as published: mostly
single gzip streams, so niio decodes them with parallel_gunzip. Every reader returns the image in its stored dtype as
a numpy array:
```text
niio                 niio.load(path).array
nibabel              nib.load(path).dataobj.get_unscaled(), Python's gzip
nibabel+indexed_gzip the same with indexed_gzip installed (what nibabel picks when it is)
pigz                 pigz -dc -p <threads> | np.frombuffer (pigz decodes on one thread; the pipe costs ~1 ms/MB)
rapidgzip            rapidgzip.open(path, parallelization=<threads>).readinto(a numpy buffer of ISIZE bytes)
```
Warm = best of N with the file in the page cache. Cold = best of N, each after posix_fadvise(DONTNEED) evicted the file
(clean pages, no root needed). Needs numpy, nibabel, indexed_gzip, rapidgzip, pigz and a release build of libniio.

## bench_openneuro.py
The 36 files of `openneuro/pick.csv` were picked, without downloading any image, from the headers of 364 random
OpenNeuro images (one per dataset, seeded sample per BIDS suffix): grouped by modality (anat; anat-hr = anat > 60 MB
uncompressed; bold; dwi; pet) x dtype (i16, f32, u16, other) x scaled x whether x stays the fastest axis; per group the
median-size file, in groups of >= 20 also the 10th / 90th percentile; files of 0.5-700 MB only, a few large ones dropped
to keep the download at ~1.3 GB.

Each file is timed as published (`orig`: a single gzip stream from dcm2niix / pigz / Python, or plain .nii) and
re-encoded by niio as `nii`, `gz` (multi-member gzip, level 6) and `zst` (level 3); the copies are written to a temp
folder next to the data and deleted after the file. Tasks, each a fresh load from the path, best of N with a warm page
cache:
```text
stored     the array in its stored dtype      niio.load(p).array
                                              np.asanyarray(nib.load(p).dataobj)
f32        float32, scl_slope/inter applied   niio.load(p, dtype=np.float32)
                                              nib.load(p, mmap=False).get_fdata(dtype=np.float32)
canon_f32  as f32, reoriented to RAS+         niio.load(p, canonical=True, dtype=np.float32)
                                              nib.as_closest_canonical(img).get_fdata(dtype=np.float32)
```
For plain .nii, `stored` is a memory map in both libraries (nothing is read); the f32 tasks load nibabel images with
mmap=False, as unscaled float32 would otherwise come back as a memory map, so both return data in memory. nibabel reads
.nii.gz with Python's gzip (indexed_gzip not installed) and cannot read .nii.zst. niio uses all cores; f32 is also
timed with one thread. Needs numpy, nibabel and a release build of libniio.
