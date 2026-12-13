<!-- markdownlint-disable MD013 MD033 MD041 -->

# 15HCD_1.mzML

75.55 MiB of mzML holding 9,001 spectra and 2,668,458 peaks. Every method reads this file and every percentage and speed is relative to its size, so the rows compare directly.

## Key findings

- **Whole document, byte exact:** `mzarc exact` writes 22.66 MiB, 30.00% of the mzML, 3.11% smaller than the smallest general-purpose archive, `xz -6 -T1` (30.96%). It encodes at 431.88 MiB/s and decodes at 1,161.19 MiB/s, `zstd -3 --single-thread`, the fastest other on one thread, at 332.46 and 938.56 MiB/s. Its peak RSS is 5.25 and 3.03 MiB.
- **Same values, other bytes:** `MScompress -t1` writes 21.63 MiB, 28.63% of the mzML, and restores the values but not the bytes. `mzarc exact` is 4.79% larger than that, encodes 5.1 times as fast, and decodes 88 times as fast.
- **Lossy:** `mzarc lossy` writes 12.45 MiB, 16.48% of the mzML, 45.05% smaller than the exact archive. It encodes at 123.75 MiB/s and decodes at 185.64 MiB/s, with 11.00 and 12.75 MiB peak RSS. Of all its peaks, no m/z changed, and no intensity by more than 0.0244%.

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
| mzarc exact             | 1 / 1   | same bytes    |      22.66 |    30.00% |       431.88 |     1,161.19 |             5.25 |             3.03 |
| gzip -6                 | 1 / 1   | same bytes    |      24.29 |    32.14% |        58.91 |       424.87 |             1.82 |             1.64 |
| pigz -6 -p1             | 1 / 1   | same bytes    |      24.08 |    31.87% |       113.18 |       408.62 |             2.91 |             2.23 |
| pigz -6 -p4 [P]         | 4 / 4   | same bytes    |      24.08 |    31.87% |       407.23 |       474.14 |             4.66 |             2.17 |
| zstd -3 --single-thread | 1 / 1   | same bytes    |      23.63 |    31.27% |       332.46 |       938.56 |             5.34 |             4.64 |
| zstd -3 -T4 [P]         | 4 / 1   | same bytes    |      23.61 |    31.26% |       946.75 |       916.22 |            74.61 |             4.64 |
| xz -6 -T1               | 1 / 1   | same bytes    |      23.39 |    30.96% |         5.28 |        83.10 |            94.85 |            10.09 |
| xz -6 -T4 [P]           | 4 / 4   | same bytes    |      23.40 |    30.97% |        13.74 |       201.69 |           427.10 |           116.80 |
| MScompress -t1          | 1 / 1   | same values   |      21.63 |    28.63% |        84.29 |        13.20 |           254.54 |           256.68 |
| MScompress -t4 [P]      | 4 / 4   | same values   |      21.62 |    28.62% |       212.10 |        37.39 |           272.41 |           214.97 |
| mzarc lossy             | 1 / 1   | within bounds |      12.45 |    16.48% |       123.75 |       185.64 |            11.00 |            12.75 |

| Method                  | Encode (ms) | IQR (ms) | Decode (ms) | IQR (ms) |
| ----------------------- | ----------: | -------: | ----------: | -------: |
| mzarc exact             |       174.9 |     11.3 |        65.1 |      4.6 |
| gzip -6                 |     1,282.5 |     13.4 |       177.8 |      2.3 |
| pigz -6 -p1             |       667.5 |      8.4 |       184.9 |     10.5 |
| pigz -6 -p4 [P]         |       185.5 |      7.2 |       159.3 |     21.2 |
| zstd -3 --single-thread |       227.2 |      1.0 |        80.5 |      0.4 |
| zstd -3 -T4 [P]         |        79.8 |      7.4 |        82.5 |      0.8 |
| xz -6 -T1               |    14,312.2 |    716.0 |       909.2 |     21.6 |
| xz -6 -T4 [P]           |     5,498.5 |    109.8 |       374.6 |      3.6 |
| MScompress -t1          |       896.3 |     10.4 |     5,722.0 |     28.1 |
| MScompress -t4 [P]      |       356.2 |      6.4 |     2,020.8 |     30.4 |
| mzarc lossy             |       610.5 |     53.3 |       407.0 |     15.6 |

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/memory-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/memory-light.png">
    <img src="figures/memory-light.png" alt="Peak RSS of every method on this file, encode and decode" width="100%">
  </picture>
</p>

## Run context

- Source: `<data root>/PXD075509/15HCD_1.mzML`
- Measured on 2026-12-23, 15 runs of each command after one that is not timed: `mzarc 0.5.0-13-gafdad68`
- Measured on 2026-12-04, 5 runs of each command after one that is not timed: `gzip 1.14`, `pigz 2.8`, `zstd 1.6.0`, `xz 5.8.2`, `MScompress 1.0.16`
- mzarc: commit `afdad68`, stripped ReleaseFast, single-threaded; Zig `0.16.0`, zmz `0.2.0`
- Host: AMD Ryzen 9 3950X 16-Core Processor; Linux 7.3.10-300.fc45.x86_64 x86_64 GNU/Linux; governor powersave
- Load average (1, 5, 15 min): 5.17 6.36 9.44 before mzarc's runs, 7.46 6.85 9.52 after them
- Parallel rows: 4 workers, marked `[P]`; the Threads column gives encode / decode
- Timing: median wall time with its interquartile range (IQR); MiB/s is the mzML size divided by the median
- Peak RSS: median of the process, by `zebrac 0.6.2`
- Spread: 7 of 22 timings have an IQR above 5% of their median (largest: `pigz -6 -p4 [P]` decode 13.3%, `zstd -3 -T4 [P]` encode 9.2%, `mzarc lossy` encode 8.7%)

## Validation boundaries

- `mzarc exact`, gzip, pigz, zstd, and xz reproduce the mzML file byte for byte.
- MScompress restores every array with the same values, not necessarily the document's bytes.
- `mzarc lossy` restores every peak unchanged or within its limit, and every other byte of the document; the test suite checks the latter.

## Limits

- One file and one acquisition shape; the benchmark index compares several.
- The lossy row trades bounded spectrum error for size; it is no lossless result.
- A tool is measured again only when it or the file has changed, so rows of different days stand side by side. The host is the same, its speed on a day is not: speeds within 20% of each other count as equal.
- The runner does not clear filesystem caches, randomize operation order, isolate CPUs, or control system load and CPU frequency. The load average and spread lines show how quiet the run was.
- Wall time and RSS are measurements from one host, not portable guarantees.

## Machine-readable rows

[rows.tsv](rows.tsv) has every measured number in full precision, and [context.tsv](context.tsv) the run around them.
