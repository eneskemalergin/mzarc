<!-- markdownlint-disable MD013 MD033 MD041 -->

# 15HCD_1.mzML

75.55 MiB of mzML holding 9,001 spectra and 2,668,458 peaks. Every method reads this file and every percentage and speed is relative to its size, so the rows compare directly.

## Key findings

- **Whole document, byte exact:** `mzarc exact` writes 22.67 MiB, 30.00% of the mzML, 3.09% smaller than the smallest general-purpose archive, `xz -6 -T1` (30.96%). It encodes at 303.45 MiB/s and decodes at 890.99 MiB/s, second-fastest in both directions among the 5 single-threaded methods (`zstd -3 --single-thread` is the fastest other at 332.46 and 938.56 MiB/s), with 8.98 and 4.55 MiB peak RSS.
- **Same values, other bytes:** `MScompress -t1` writes 21.63 MiB, 28.63% of the mzML, and restores the values but not the bytes. `mzarc exact` is 4.81% larger than that, encodes 3.6 times as fast, and decodes 67 times as fast.
- **Lossy:** the lossy archive is 20.56% of the mzML, 31.49% smaller than the exact archive. After a round trip every m/z is unchanged, because the arrays hold f32 values, and `log1p` of an intensity is off by 0.000643 at most.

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
| mzarc exact             | 1 / 1   | same bytes    |      22.67 |    30.00% |       303.45 |       890.99 |             8.98 |             4.55 |
| gzip -6                 | 1 / 1   | same bytes    |      24.29 |    32.14% |        58.91 |       424.87 |             1.82 |             1.64 |
| pigz -6 -p1             | 1 / 1   | same bytes    |      24.08 |    31.87% |       113.18 |       408.62 |             2.91 |             2.23 |
| pigz -6 -p4 [P]         | 4 / 4   | same bytes    |      24.08 |    31.87% |       407.23 |       474.14 |             4.66 |             2.17 |
| zstd -3 --single-thread | 1 / 1   | same bytes    |      23.63 |    31.27% |       332.46 |       938.56 |             5.34 |             4.64 |
| zstd -3 -T4 [P]         | 4 / 1   | same bytes    |      23.61 |    31.26% |       946.75 |       916.22 |            74.61 |             4.64 |
| xz -6 -T1               | 1 / 1   | same bytes    |      23.39 |    30.96% |         5.28 |        83.10 |            94.85 |            10.09 |
| xz -6 -T4 [P]           | 4 / 4   | same bytes    |      23.40 |    30.97% |        13.74 |       201.69 |           427.10 |           116.80 |
| MScompress -t1          | 1 / 1   | same values   |      21.63 |    28.63% |        84.29 |        13.20 |           254.54 |           256.68 |
| MScompress -t4 [P]      | 4 / 4   | same values   |      21.62 |    28.62% |       212.10 |        37.39 |           272.41 |           214.97 |
| mzarc lossy             | 1 / 1   | within bounds |      15.53 |    20.56% |        69.95 |       106.66 |             2.51 |             1.78 |

| Method                  | Encode (ms) | IQR (ms) | Decode (ms) | IQR (ms) |
| ----------------------- | ----------: | -------: | ----------: | -------: |
| mzarc exact             |       249.0 |      9.1 |        84.8 |      5.2 |
| gzip -6                 |     1,282.5 |     13.4 |       177.8 |      2.3 |
| pigz -6 -p1             |       667.5 |      8.4 |       184.9 |     10.5 |
| pigz -6 -p4 [P]         |       185.5 |      7.2 |       159.3 |     21.2 |
| zstd -3 --single-thread |       227.2 |      1.0 |        80.5 |      0.4 |
| zstd -3 -T4 [P]         |        79.8 |      7.4 |        82.5 |      0.8 |
| xz -6 -T1               |    14,312.2 |    716.0 |       909.2 |     21.6 |
| xz -6 -T4 [P]           |     5,498.5 |    109.8 |       374.6 |      3.6 |
| MScompress -t1          |       896.3 |     10.4 |     5,722.0 |     28.1 |
| MScompress -t4 [P]      |       356.2 |      6.4 |     2,020.8 |     30.4 |
| mzarc lossy             |     1,080.0 |     13.8 |       708.3 |     17.0 |

## Errors of the lossy archive

The largest error in the whole file, and what the format allows there:

- m/z: 0 of 0.000001 Da
- `log1p` of an intensity: 0.000643 of 0.001289
- Arrays coded with loss: 18002 of 18007; the others stay exact

The lossy mode keeps an array exact when it cannot hold it: 32-bit m/z, unsupported compression, negative or non-finite intensity. A 64-bit m/z array whose values are all f32 comes back exact.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/memory-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/memory-light.png">
    <img src="figures/memory-light.png" alt="Peak RSS of every method on this file, encode and decode" width="100%">
  </picture>
</p>

## Run context

- Source: `<data root>/PXD075509/15HCD_1.mzML`
- Measured: 2026-12-04T05:11:33-07:00
- Host: AMD Ryzen 9 3950X 16-Core Processor; Linux 7.3.6-200.fc44.x86_64 x86_64 GNU/Linux
- CPU frequency governor: schedutil
- Load average (1, 5, 15 min): 1.67 2.10 2.81 before the build, 3.75 2.95 2.98 after the last measurement
- mzarc build: stripped ReleaseFast, single-threaded
- Sampling: 5 measurements per operation after one warmup
- Parallel rows: 4 workers, marked `[P]`; the Threads column gives encode / decode
- Timing: median wall time with its interquartile range (IQR); MiB/s is the mzML size divided by the median
- Peak RSS: median zebrac direct-child RSS
- Spread: 5 of 22 timings have an IQR above 5% of their median (largest: `pigz -6 -p4 [P]` decode 13.3%, `zstd -3 -T4 [P]` encode 9.2%, `mzarc exact` decode 6.1%); compare those only after a repeat run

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
