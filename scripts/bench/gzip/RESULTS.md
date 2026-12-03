# Gzip baselines: OpenNeuro .nii.gz as published

Produced by [scripts/bench/bench_gzip.py](../bench_gzip.py) ([README](../README.md#bench_gzippy) defines the readers); raw numbers in [results.csv](results.csv). Every reader returns the stored-dtype array; best of 3 per file.

- Machine: AMD Ryzen 9 5950X 16-Core Processor, 32 logical cores, 126 GB RAM, Linux 6.17.0-35-generic, NVMe
- niio: zig 0.17.1, ReleaseFast, 16 threads
- Python 3.12.7, numpy 2.5.5, nibabel 5.5.0, indexed_gzip 1.10.3, rapidgzip 0.16.2, pigz 2.8; parallel readers get 16 threads
- Date: 2026-11-28

## Summary

Whole set = summed time over the files; speed-up = reader time / niio time, median over the files.

| cache | reader | whole set | median speed-up of niio |
|---|---|---:|---:|
| warm | niio | 1.14 s | - |
| warm | nibabel | 9.66 s | 8.8x |
| warm | nibabel+indexed_gzip | 8.04 s | 8.7x |
| warm | pigz | 8.32 s | 7.3x |
| warm | rapidgzip | 1.41 s | 1.6x |
| cold | niio | 1.27 s | - |
| cold | nibabel | 9.98 s | 7.8x |
| cold | nibabel+indexed_gzip | 8.71 s | 7.8x |
| cold | pigz | 8.47 s | 6.1x |
| cold | rapidgzip | 1.58 s | 1.5x |

34 files, 1253 MB compressed. pigz and rapidgzip only decompress (no NIfTI parsing).
rapidgzip is faster than niio on 3 of 34 files (warm; 53, 56, 307 MB).

## Per file (warm cache, ms)

| dataset | MB | niio | nibabel | nibabel+indexed_gzip | pigz | rapidgzip |
|---|---:|---:|---:|---:|---:|---:|
| ds005752 | 2 | 5 | 23 | 43 | 18 | 11 |
| ds002411 | 12 | 17 | 151 | 134 | 126 | 29 |
| ds000120 | 19 | 19 | 183 | 167 | 142 | 29 |
| ds006021 | 12 | 14 | 123 | 102 | 91 | 23 |
| ds003027 | 2 | 2 | 12 | 46 | 10 | 4 |
| ds003778 | 9 | 8 | 78 | 84 | 67 | 15 |
| ds005090 | 1 | 3 | 7 | 24 | 7 | 6 |
| ds002543 | 4 | 7 | 55 | 42 | 43 | 11 |
| ds001818 | 10 | 7 | 75 | 77 | 58 | 14 |
| ds003452 | 21 | 15 | 145 | 137 | 123 | 23 |
| ds001745 | 11 | 8 | 83 | 86 | 62 | 15 |
| ds008861 | 4 | 4 | 38 | 28 | 23 | 9 |
| ds004632 | 4 | 2 | 14 | 53 | 14 | 5 |
| ds001740 | 20 | 34 | 272 | 209 | 213 | 51 |
| ds000244 | 42 | 73 | 477 | 366 | 431 | 73 |
| ds005849 | 63 | 96 | 700 | 463 | 572 | 128 |
| ds002278 | 56 | 65 | 504 | 400 | 488 | 49 |
| ds004835 | 34 | 26 | 259 | 186 | 225 | 34 |
| ds004636 | 47 | 37 | 387 | 325 | 334 | 47 |
| ds002685 | 53 | 131 | 766 | 534 | 587 | 110 |
| ds003949 | 30 | 32 | 280 | 230 | 215 | 52 |
| ds004569 | 109 | 129 | 936 | 716 | 767 | 156 |
| ds005581 | 100 | 34 | 442 | 362 | 378 | 35 |
| ds005630 | 30 | 20 | 211 | 216 | 183 | 32 |
| ds007067 | 86 | 50 | 516 | 455 | 522 | 65 |
| ds000241 | 36 | 29 | 295 | 263 | 254 | 42 |
| ds004443 | 307 | 127 | 1375 | 1156 | 1330 | 102 |
| ds003097 | 17 | 31 | 230 | 192 | 192 | 49 |
| ds007313 | 14 | 7 | 88 | 114 | 72 | 11 |
| ds004627 | 54 | 43 | 417 | 337 | 347 | 72 |
| ds001907 | 19 | 49 | 337 | 259 | 279 | 73 |
| ds004962 | 6 | 3 | 25 | 67 | 25 | 6 |
| ds005605 | 11 | 7 | 82 | 94 | 65 | 17 |
| ds004054 | 7 | 10 | 77 | 69 | 61 | 18 |
