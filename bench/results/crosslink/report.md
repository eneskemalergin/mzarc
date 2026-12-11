<!-- markdownlint-disable MD013 MD033 MD041 -->

# 20080_L8B1_crosslink_1.mzML

375.81 MiB of mzML holding 4,633 spectra and 33,889,014 peaks. Every method reads this file and every percentage and speed is relative to its size, so the rows compare directly.

## Key findings

- **Whole document, byte exact:** `mzarc exact` writes 265.35 MiB, 70.61% of the mzML, 0.61% smaller than the smallest general-purpose archive, `zstd -3 -T4 [P]` (71.04%). It encodes at 434.09 MiB/s and decodes at 832.08 MiB/s, second-fastest to encode and the fastest to decode among the 5 single-threaded methods (`zstd -3 --single-thread` is the fastest other at 472.74 and 637.96 MiB/s), with 6.30 and 4.25 MiB peak RSS.
- **Same values, other bytes:** `MScompress -t1` writes 276.53 MiB, 73.58% of the mzML, and restores the values but not the bytes. `mzarc exact` is 4.04% smaller than that, encodes 6.4 times as fast, and decodes 80 times as fast.
- **Lossy:** the lossy archive is 15.78% of the mzML, 77.65% smaller than the exact archive. After a round trip m/z is off by 0.000001 Da at most, and `log1p` of an intensity is off by 0.000561 at most.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/tradeoff-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/tradeoff-light.png">
    <img src="figures/tradeoff-light.png" alt="Archive size against encode and decode speed for every method on this file" width="100%">
  </picture>
</p>

## Archives

The column Restores says what comes back: the same bytes, the same values in other bytes, or values within the limits of the lossy mode. `cmp` checks the first, and `validation/compare.zig` the other two, by comparing every array of the restored file with the original.

| Method                  | Threads | Restores      | Size (MiB) | % of mzML | Encode MiB/s | Decode MiB/s | Encode RSS (MiB) | Decode RSS (MiB) |
| ----------------------- | ------- | ------------- | ---------: | --------: | -----------: | -----------: | ---------------: | ---------------: |
| mzarc exact             | 1 / 1   | same bytes    |     265.35 |    70.61% |       434.09 |       832.08 |             6.30 |             4.25 |
| gzip -6                 | 1 / 1   | same bytes    |     269.97 |    71.84% |        25.61 |       248.49 |             1.83 |             1.62 |
| pigz -6 -p1             | 1 / 1   | same bytes    |     268.74 |    71.51% |        54.62 |       263.23 |             2.73 |             2.20 |
| pigz -6 -p4 [P]         | 4 / 4   | same bytes    |     268.74 |    71.51% |       207.01 |       276.58 |             5.15 |             2.16 |
| zstd -3 --single-thread | 1 / 1   | same bytes    |     267.01 |    71.05% |       472.74 |       637.96 |             5.15 |             4.45 |
| zstd -3 -T4 [P]         | 4 / 1   | same bytes    |     266.97 |    71.04% |     1,501.09 |       639.19 |            91.15 |             4.66 |
| xz -6 -T1               | 1 / 1   | same bytes    |     270.54 |    71.99% |         2.47 |        37.56 |            94.91 |            10.08 |
| xz -6 -T4 [P]           | 4 / 4   | same bytes    |     270.54 |    71.99% |         9.74 |       144.07 |           592.61 |           262.05 |
| MScompress -t1          | 1 / 1   | same values   |     276.53 |    73.58% |        67.85 |        10.44 |           630.95 |           960.10 |
| MScompress -t4 [P]      | 4 / 4   | same values   |     276.61 |    73.60% |       168.81 |        28.68 |           773.46 |         1,379.36 |
| mzarc lossy             | 1 / 1   | within bounds |      59.31 |    15.78% |       104.49 |        95.53 |             3.37 |             3.53 |

| Method                  | Encode (ms) | IQR (ms) | Decode (ms) | IQR (ms) |
| ----------------------- | ----------: | -------: | ----------: | -------: |
| mzarc exact             |       865.8 |      4.1 |       451.7 |      2.8 |
| gzip -6                 |    14,673.3 |    134.0 |     1,512.4 |     11.5 |
| pigz -6 -p1             |     6,880.1 |    351.3 |     1,427.7 |     19.5 |
| pigz -6 -p4 [P]         |     1,815.5 |     32.2 |     1,358.8 |     32.2 |
| zstd -3 --single-thread |       795.0 |      6.0 |       589.1 |      8.3 |
| zstd -3 -T4 [P]         |       250.4 |     13.3 |       588.0 |      3.8 |
| xz -6 -T1               |   152,271.1 |  4,821.0 |    10,006.6 |    137.8 |
| xz -6 -T4 [P]           |    38,586.8 |  1,249.7 |     2,608.6 |      6.3 |
| MScompress -t1          |     5,538.6 |     62.4 |    35,984.4 |    210.0 |
| MScompress -t4 [P]      |     2,226.3 |     47.9 |    13,104.1 |    168.0 |
| mzarc lossy             |     3,596.6 |     40.2 |     3,934.0 |     54.1 |

## Errors of the lossy archive

The largest error in the whole file, and what the format allows there:

- m/z: 0.000001 of 0.000001 Da
- `log1p` of an intensity: 0.000561 of 0.001122
- Arrays coded with loss: 9264 of 9269; the others stay exact

The lossy mode keeps an array exact when it cannot hold it: 32-bit m/z, unsupported compression, negative or non-finite intensity. A 64-bit m/z array whose values are all f32 comes back exact.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/memory-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/memory-light.png">
    <img src="figures/memory-light.png" alt="Peak RSS of every method on this file, encode and decode" width="100%">
  </picture>
</p>

## Run context

- Source: `<data root>/20080_L8B1_crosslink_1.mzML`
- Measured: 2026-12-04T05:49:15-07:00
- Host: AMD Ryzen 9 3950X 16-Core Processor; Linux 7.3.6-200.fc44.x86_64 x86_64 GNU/Linux
- CPU frequency governor: schedutil
- Load average (1, 5, 15 min): 2.07 2.46 2.75 before the build, 2.87 3.03 2.87 after the last measurement
- mzarc build: stripped ReleaseFast, single-threaded
- Sampling: 3 measurements per operation after one warmup
- Parallel rows: 4 workers, marked `[P]`; the Threads column gives encode / decode
- Timing: median wall time with its interquartile range (IQR); MiB/s is the mzML size divided by the median
- Peak RSS: median zebrac direct-child RSS
- Spread: 2 of 22 timings have an IQR above 5% of their median (largest: `zstd -3 -T4 [P]` encode 5.3%, `pigz -6 -p1` encode 5.1%); compare those only after a repeat run

## Validation boundaries

- `mzarc exact`, gzip, pigz, zstd, and xz reproduce the mzML file byte for byte.
- MScompress restores every array with the same values, not necessarily the document's bytes.
- `mzarc lossy` restores every peak unchanged or within its limit, and every other byte of the document; the test suite checks the latter.

## Limits

- One file and one acquisition shape; the benchmark index compares several.
- The lossy row trades bounded spectrum error for size; it is no lossless result.
- The runner does not clear filesystem caches, randomize operation order, isolate CPUs, or control system load and CPU frequency. The load average and spread lines show how quiet the run was.
- Wall time and RSS are measurements from one host, not portable guarantees.

## Tool versions

- mzarc: `v0.5.0` at `7eef7ac`; Zig `0.16.0`; mzML reading by zmz `0.2.0`
- Measurement: `zebrac 0.6.2`
- General-purpose compressors: `gzip 1.14`; `pigz 2.8`; `zstd 1.6.0`; `xz 5.8.2`
- Peer for mass spectra: `MScompress 1.0.16`
- Report: `jq-1.8.1`; `matplotlib 3.11.2`

## Machine-readable rows

The full-precision rows sit beside this report; the tables above round them.

- [exact.tsv](exact.tsv), [values.tsv](values.tsv), [lossy.tsv](lossy.tsv): method, threads, validation, artifact bytes, percent of mzML, encode median, IQR (ms), MiB/s, RSS (MiB), the same four for decode, encode and decode mean and SD (ms), median instructions, and mzML bytes.
- [lossy-errors.tsv](lossy-errors.tsv): method, max m/z error (Da), max log1p intensity error, its limit, arrays transformed.
- [context.tsv](context.tsv): the run context and tool versions above.
