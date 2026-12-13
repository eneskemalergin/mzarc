<!-- markdownlint-disable MD013 MD033 MD041 -->

# KOR2491.mzML

74.65 MiB of mzML holding 1,004 spectra and 17,311,478 peaks. Every method reads this file and every percentage and speed is relative to its size, so the rows compare directly.

## Key findings

- **Whole document, byte exact:** `mzarc exact` writes 52.99 MiB, 70.99% of the mzML, 1.29% smaller than the smallest general-purpose archive, `xz -6 -T4 [P]` (71.92%). It encodes at 482.43 MiB/s and decodes at 837.62 MiB/s, `zstd -3 --single-thread`, the fastest other on one thread, at 398.35 and 650.70 MiB/s. Its peak RSS is 3.53 and 2.28 MiB.
- **Same values, other bytes:** `MScompress -t1` writes 49.97 MiB, 66.94% of the mzML, and restores the values but not the bytes. `mzarc exact` is 6.05% larger than that, encodes 13.6 times as fast, and decodes 230 times as fast.
- **Lossy:** `mzarc lossy` writes 25.99 MiB, 34.82% of the mzML, 50.96% smaller than the exact archive. It encodes at 56.89 MiB/s and decodes at 75.64 MiB/s, with 4.53 and 3.75 MiB peak RSS. Of all its peaks, no m/z changed, and no intensity by more than 0.0241%.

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
| mzarc exact             | 1 / 1   | same bytes    |      52.99 |    70.99% |       482.43 |       837.62 |             3.53 |             2.28 |
| gzip -6                 | 1 / 1   | same bytes    |      54.86 |    73.49% |        23.91 |       216.49 |             1.88 |             1.65 |
| pigz -6 -p1             | 1 / 1   | same bytes    |      54.54 |    73.06% |        52.52 |       248.78 |             2.90 |             2.16 |
| pigz -6 -p4 [P]         | 4 / 4   | same bytes    |      54.54 |    73.06% |       195.02 |       265.51 |             5.16 |             2.17 |
| zstd -3 --single-thread | 1 / 1   | same bytes    |      54.11 |    72.49% |       398.35 |       650.70 |             5.15 |             4.61 |
| zstd -3 -T4 [P]         | 4 / 1   | same bytes    |      54.08 |    72.45% |       812.14 |       637.18 |            86.65 |             4.67 |
| xz -6 -T1               | 1 / 1   | same bytes    |      53.74 |    71.99% |         2.25 |        38.26 |            94.91 |            10.16 |
| xz -6 -T4 [P]           | 4 / 4   | same bytes    |      53.68 |    71.92% |         6.51 |       105.93 |           448.34 |           153.13 |
| MScompress -t1          | 1 / 1   | same values   |      49.97 |    66.94% |        35.47 |         3.65 |           288.96 |           450.73 |
| MScompress -t4 [P]      | 4 / 4   | same values   |      50.02 |    67.01% |       104.03 |        12.54 |           406.73 |           429.11 |
| mzarc lossy             | 1 / 1   | within bounds |      25.99 |    34.82% |        56.89 |        75.64 |             4.53 |             3.75 |

| Method                  | Encode (ms) | IQR (ms) | Decode (ms) | IQR (ms) |
| ----------------------- | ----------: | -------: | ----------: | -------: |
| mzarc exact             |       154.7 |      1.8 |        89.1 |      2.4 |
| gzip -6                 |     3,122.0 |     43.9 |       344.8 |      9.6 |
| pigz -6 -p1             |     1,421.3 |      7.5 |       300.1 |      2.7 |
| pigz -6 -p4 [P]         |       382.8 |      9.8 |       281.1 |     19.2 |
| zstd -3 --single-thread |       187.4 |      8.3 |       114.7 |      1.8 |
| zstd -3 -T4 [P]         |        91.9 |      6.0 |       117.2 |      5.8 |
| xz -6 -T1               |    33,215.1 |    423.8 |     1,951.1 |    151.6 |
| xz -6 -T4 [P]           |    11,458.6 |    346.4 |       704.7 |     20.4 |
| MScompress -t1          |     2,104.2 |      5.3 |    20,457.1 |     16.0 |
| MScompress -t4 [P]      |       717.6 |      8.3 |     5,952.0 |     27.8 |
| mzarc lossy             |     1,312.1 |    228.8 |       986.9 |    194.4 |

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/memory-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/memory-light.png">
    <img src="figures/memory-light.png" alt="Peak RSS of every method on this file, encode and decode" width="100%">
  </picture>
</p>

## Run context

- Source: `<data root>/KOR2491.mzML`
- Measured on 2026-12-23, 15 runs of each command after one that is not timed: `mzarc 0.5.0-13-gafdad68`
- Measured on 2026-12-04, 5 runs of each command after one that is not timed: `gzip 1.14`, `pigz 2.8`, `zstd 1.6.0`, `xz 5.8.2`, `MScompress 1.0.16`
- mzarc: commit `afdad68`, stripped ReleaseFast, single-threaded; Zig `0.16.0`, zmz `0.2.0`
- Host: AMD Ryzen 9 3950X 16-Core Processor; Linux 7.3.10-300.fc45.x86_64 x86_64 GNU/Linux; governor powersave
- Load average (1, 5, 15 min): 7.50 6.87 9.51 before mzarc's runs, 7.62 6.97 9.43 after them
- Parallel rows: 4 workers, marked `[P]`; the Threads column gives encode / decode
- Timing: median wall time with its interquartile range (IQR); MiB/s is the mzML size divided by the median
- Peak RSS: median of the process, by `zebrac 0.6.2`
- Spread: 5 of 22 timings have an IQR above 5% of their median (largest: `mzarc lossy` decode 19.7%, `mzarc lossy` encode 17.4%, `xz -6 -T1` decode 7.8%)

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
