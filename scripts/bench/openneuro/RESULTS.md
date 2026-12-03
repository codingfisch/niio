# Real-data benchmark: OpenNeuro

36 images from 36 OpenNeuro datasets ([pick.csv](pick.csv); picked from the headers of 364 random OpenNeuro images to cover modality, dtype, scaling and axis layout). Produced by [scripts/bench/bench_openneuro.py](../bench_openneuro.py) ([README](../README.md#bench_openneuropy) defines the tasks); raw numbers in [results.csv](results.csv). Times are best of 3 (2 for runs over 4 s) with a warm page cache, each a fresh load from the path.

- Machine: Apple M1, 8 cores, 8 GB RAM, Darwin 27.2.0
- niio: zig 0.17.1, ReleaseFast, 8 threads
- Python 3.12.7, numpy 2.5.5, nibabel 5.5.0 (no indexed_gzip)
- Date: 2026-11-22

## Summary

Speed-up = nibabel time / niio time; median over the files (min-max in brackets). "Whole set" = summed time over all files. `orig` is each file as published (mostly a single gzip stream written by another tool), the others are re-encoded by niio.

| file as | task | median speed-up | whole set nibabel | whole set niio | niio 1 thread |
|---|---|---|---|---|---|
| orig | stored | 3.6x (1.4-14.1) | 4.73 s | 1.20 s |  |
| orig | f32 | 3.2x (1.3-4.7) | 4.93 s | 1.40 s | 3.98 s |
| orig | canon_f32 | 3.3x (1.4-4.8) | 5.07 s | 1.44 s |  |
| nii | stored | both mmap | 0.35 s | 0.01 s |  |
| nii | f32 | 3.3x (2.0-8.0) | 1.08 s | 0.26 s | 0.60 s |
| nii | canon_f32 | 3.4x (1.8-7.9) | 1.17 s | 0.29 s |  |
| gz | stored | 6.8x (2.1-9.6) | 4.60 s | 0.68 s |  |
| gz | f32 | 5.3x (2.1-6.6) | 4.87 s | 0.89 s | 3.93 s |
| gz | canon_f32 | 5.2x (2.1-6.9) | 4.98 s | 0.90 s |  |
| zst | stored | nibabel: no .zst | - | 0.56 s |  |
| zst | f32 | nibabel: no .zst | - | 0.78 s | 3.08 s |
| zst | canon_f32 | nibabel: no .zst | - | 0.79 s |  |

For `nii` / `stored` both libraries return a memory map (milliseconds or less for either).

## By modality (files as published)

| modality | files | MB on disk | f32: nibabel | niio | speed-up | canon_f32: nibabel | niio | speed-up |
|---|---|---|---|---|---|---|---|---|
| anat | 23 | 500 | 2.24 s | 0.64 s | 3.5x | 2.29 s | 0.68 s | 3.4x |
| bold | 6 | 669 | 2.10 s | 0.58 s | 3.7x | 2.16 s | 0.57 s | 3.8x |
| dwi | 5 | 110 | 0.51 s | 0.15 s | 3.3x | 0.53 s | 0.16 s | 3.4x |
| pet | 2 | 18 | 0.08 s | 0.03 s | 3.0x | 0.09 s | 0.03 s | 3.3x |

Size of the 35 published .nii.gz files: 1272 MB; re-encoded by niio as multi-member .nii.gz (level 6): 1257 MB, as .nii.zst (level 3): 1246 MB (uncompressed: 3440 MB).

## Per file

ms; f32 task (canon_f32 in the last two columns). `max diff` = max |niio - nibabel| / max |nibabel| for the canonical float32 arrays of the published file.

| dataset | type | dtype | shape | layout | scaled | MB | orig: nibabel | niio | 1 thread | gz: nibabel | niio | zst: niio | canon: nibabel | niio | max diff |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| ds005752 | FLAIR | f32 | 256x256x42 | LAS |  | 2 | 8.0 | 6.0 | 6.0 | 8.8 | 2.3 | 2.7 | 8.4 | 6.0 | 0.0e+00 |
| ds002411 | T1w | f32 | 208x256x256 | RAS |  | 12 | 53 | 19 | 43 | 53 | 10 | 12 | 54 | 19 | 0.0e+00 |
| ds000120 | T1w | f32 | 224x256x256 | RAS |  | 19 | 78 | 25 | 69 | 65 | 13 | 12 | 78 | 25 | 0.0e+00 |
| ds006021 | T1w | f32 | 256x256x160 | PSR |  | 12 | 50 | 17 | 42 | 47 | 9.2 | 9.7 | 50 | 18 | 0.0e+00 |
| ds003027 | T2w | i16 | 192x36x192 | RAS |  | 2 | 8.4 | 3.3 | 6.9 | 8.1 | 3.9 | 2.1 | 8.5 | 3.3 | 0.0e+00 |
| ds003778 | T1w | i16 | 176x256x256 | RAS |  | 9 | 35 | 13 | 28 | 37 | 7.7 | 7.0 | 35 | 13 | 0.0e+00 |
| ds008813 | T1w | i16 | 256x256x312 | RAS |  | 19 | 71 | 23 | 59 | 73 | 14 | 11 | 71 | 22 | 0.0e+00 |
| ds005090 | T2starw | i16 | 144x192x44 | PSR |  | 1 | 5.1 | 3.7 | 3.6 | 5.1 | 2.4 | 1.9 | 5.8 | 3.8 | 0.0e+00 |
| ds002543 | T1w | i16 | 240x240x220 | LAS | yes | 4 | 30 | 11 | 19 | 33 | 6.2 | 4.9 | 33 | 11 | 9.1e-08 |
| ds001818 | T1w | i16 | 224x224x208 | LAS | yes | 10 | 46 | 13 | 34 | 45 | 7.5 | 5.7 | 49 | 13 | 8.7e-08 |
| ds003452 | T2w | i16 | 208x300x320 | RAS | yes | 21 | 92 | 22 | 70 | 93 | 15 | 12 | 92 | 23 | 1.0e-07 |
| ds001745 | T1w | i16 | 256x256x176 | PSR | yes | 11 | 52 | 14 | 38 | 50 | 8.2 | 6.4 | 55 | 16 | 6.8e-08 |
| ds008861 | T1w | u8 | 256x256x256 | LIA |  | 4 | 21 | 8.4 | 15 | 22 | 5.8 | 4.8 | 21 | 7.6 | 0.0e+00 |
| ds004632 | T2w | i32 | 256x256x15 | RIA | yes | 4 | 12 | 4.2 | 9.6 | 11 | 3.6 | 2.0 | 12 | 4.2 | 0.0e+00 |
| ds005329 | T1w | u16 | 256x256x192 | PSR |  | 25 | 9.2 | 2.9 | 4.7 | 43 | 8.8 | 7.2 | 11 | 4.7 | 0.0e+00 |
| ds001740 | T2w | f32 | 256x320x320 | RAS |  | 20 | 92 | 31 | 72 | 88 | 17 | 23 | 92 | 32 | 0.0e+00 |
| ds000244 | FLAIR | f32 | 512x512x192 | PSR |  | 42 | 181 | 61 | 147 | 161 | 31 | 39 | 182 | 66 | 0.0e+00 |
| ds005849 | angio | f32 | 400x400x150x3 | LAS | yes | 63 | 247 | 79 | 189 | 289 | 51 | 59 | 261 | 83 | 0.0e+00 |
| ds002278 | angio | i16 | 696x768x178 | RAS |  | 56 | 234 | 67 | 188 | 243 | 49 | 51 | 236 | 69 | 0.0e+00 |
| ds004835 | T1w | i16 | 256x384x384 | RAS | yes | 34 | 161 | 35 | 120 | 161 | 26 | 18 | 176 | 37 | 8.6e-08 |
| ds004636 | T2w | i16 | 512x512x216 | IPL | yes | 47 | 230 | 49 | 166 | 218 | 33 | 25 | 238 | 66 | 9.3e-08 |
| ds002685 | FLAIR | i64 | 512x512x192 | PSR |  | 53 | 369 | 95 | 252 | 238 | 42 | 63 | 367 | 104 | 0.0e+00 |
| ds003949 | angio | i32 | 352x448x160 | RAS | yes | 30 | 153 | 37 | 115 | 128 | 20 | 21 | 154 | 37 | 3.5e-08 |
| ds004569 | bold | f32 | 48x64x48x642 | RAS |  | 109 | 345 | 115 | 288 | 333 | 63 | 49 | 367 | 122 | 0.0e+00 |
| ds005581 | bold | f32 | 80x64x34x158 | PLS |  | 100 | 263 | 62 | 239 | 254 | 44 | 28 | 264 | 64 | 0.0e+00 |
| ds005630 | bold | i16 | 64x64x40x144 | LAS |  | 30 | 106 | 32 | 93 | 115 | 22 | 15 | 109 | 31 | 0.0e+00 |
| ds007067 | bold | i16 | 128x128x28x152 | LAS |  | 86 | 300 | 80 | 255 | 305 | 56 | 47 | 307 | 77 | 0.0e+00 |
| ds000241 | bold | i16 | 80x80x42x164 | LAS | yes | 36 | 166 | 41 | 129 | 182 | 28 | 23 | 175 | 41 | 0.0e+00 |
| ds004443 | bold | u16 | 104x104x68x250 | LAS |  | 307 | 925 | 246 | 820 | 935 | 173 | 110 | 940 | 238 | 0.0e+00 |
| ds003097 | dwi | f32 | 112x112x60x33 | LAS |  | 17 | 67 | 27 | 53 | 85 | 16 | 18 | 68 | 30 | 0.0e+00 |
| ds007313 | dwi | i16 | 96x36x24x113 | LAS |  | 14 | 54 | 15 | 48 | 51 | 11 | 6.4 | 56 | 15 | 0.0e+00 |
| ds004627 | dwi | i16 | 128x128x64x62 | LAS |  | 54 | 223 | 61 | 178 | 222 | 41 | 36 | 227 | 61 | 0.0e+00 |
| ds001907 | dwi | i16 | 128x128x75x65 | LAS | yes | 19 | 144 | 43 | 99 | 159 | 26 | 25 | 160 | 44 | 0.0e+00 |
| ds004962 | dwi | i32 | 128x128x15x7 | RIA | yes | 6 | 20 | 6.4 | 17 | 18 | 4.5 | 2.8 | 21 | 6.5 | 6.7e-08 |
| ds005605 | pet | i16 | 59x49x161x24 | RPS | yes | 11 | 45 | 13 | 35 | 50 | 9.0 | 7.1 | 48 | 13 | 0.0e+00 |
| ds004054 | pet | u16 | 344x344x127 | LAS | yes | 7 | 38 | 14 | 26 | 42 | 7.0 | 7.4 | 41 | 14 | 0.0e+00 |
