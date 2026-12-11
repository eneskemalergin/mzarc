<!-- markdownlint-disable MD013 MD033 MD041 -->

# KOR2491.mzML

74.65 MiB of mzML holding 1,004 spectra and 17,311,478 peaks. Every method reads this file and every percentage and speed is relative to its size, so the rows compare directly.

## Key findings

- **Whole document, byte exact:** `mzarc exact` writes 52.99 MiB, 70.99% of the mzML, 1.29% smaller than the smallest general-purpose archive, `xz -6 -T4 [P]` (71.92%). It encodes at 319.05 MiB/s and decodes at 670.80 MiB/s, second-fastest to encode and the fastest to decode among the 5 single-threaded methods (`zstd -3 --single-thread` is the fastest other at 398.35 and 650.70 MiB/s), with 5.05 and 3.45 MiB peak RSS.
- **Same values, other bytes:** `MScompress -t1` writes 49.97 MiB, 66.94% of the mzML, and restores the values but not the bytes. `mzarc exact` is 6.05% larger than that, encodes 9.0 times as fast, and decodes 184 times as fast.
- **Lossy:** the lossy archive is 44.44% of the mzML, 37.40% smaller than the exact archive. After a round trip every m/z is unchanged, because the arrays hold f32 values, and `log1p` of an intensity is off by 0.000270 at most.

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
| mzarc exact             | 1 / 1   | same bytes    |      52.99 |    70.99% |       319.05 |       670.80 |             5.05 |             3.45 |
| gzip -6                 | 1 / 1   | same bytes    |      54.86 |    73.49% |        23.91 |       216.49 |             1.88 |             1.65 |
| pigz -6 -p1             | 1 / 1   | same bytes    |      54.54 |    73.06% |        52.52 |       248.78 |             2.90 |             2.16 |
| pigz -6 -p4 [P]         | 4 / 4   | same bytes    |      54.54 |    73.06% |       195.02 |       265.51 |             5.16 |             2.17 |
| zstd -3 --single-thread | 1 / 1   | same bytes    |      54.11 |    72.49% |       398.35 |       650.70 |             5.15 |             4.61 |
| zstd -3 -T4 [P]         | 4 / 1   | same bytes    |      54.08 |    72.45% |       812.14 |       637.18 |            86.65 |             4.67 |
| xz -6 -T1               | 1 / 1   | same bytes    |      53.74 |    71.99% |         2.25 |        38.26 |            94.91 |            10.16 |
| xz -6 -T4 [P]           | 4 / 4   | same bytes    |      53.68 |    71.92% |         6.51 |       105.93 |           448.34 |           153.13 |
| MScompress -t1          | 1 / 1   | same values   |      49.97 |    66.94% |        35.47 |         3.65 |           288.96 |           450.73 |
| MScompress -t4 [P]      | 4 / 4   | same values   |      50.02 |    67.01% |       104.03 |        12.54 |           406.73 |           429.11 |
| mzarc lossy             | 1 / 1   | within bounds |      33.17 |    44.44% |        43.47 |        47.44 |             2.59 |             2.53 |

| Method                  | Encode (ms) | IQR (ms) | Decode (ms) | IQR (ms) |
| ----------------------- | ----------: | -------: | ----------: | -------: |
| mzarc exact             |       234.0 |     13.3 |       111.3 |      5.9 |
| gzip -6                 |     3,122.0 |     43.9 |       344.8 |      9.6 |
| pigz -6 -p1             |     1,421.3 |      7.5 |       300.1 |      2.7 |
| pigz -6 -p4 [P]         |       382.8 |      9.8 |       281.1 |     19.2 |
| zstd -3 --single-thread |       187.4 |      8.3 |       114.7 |      1.8 |
| zstd -3 -T4 [P]         |        91.9 |      6.0 |       117.2 |      5.8 |
| xz -6 -T1               |    33,215.1 |    423.8 |     1,951.1 |    151.6 |
| xz -6 -T4 [P]           |    11,458.6 |    346.4 |       704.7 |     20.4 |
| MScompress -t1          |     2,104.2 |      5.3 |    20,457.1 |     16.0 |
| MScompress -t4 [P]      |       717.6 |      8.3 |     5,952.0 |     27.8 |
| mzarc lossy             |     1,717.2 |     25.5 |     1,573.4 |     16.9 |

## Errors of the lossy archive

The largest error in the whole file, and what the format allows there:

- m/z: 0 of 0.000001 Da
- `log1p` of an intensity: 0.000270 of 0.000542
- Arrays coded with loss: 2008 of 2011; the others stay exact

The lossy mode keeps an array exact when it cannot hold it: 32-bit m/z, unsupported compression, negative or non-finite intensity. A 64-bit m/z array whose values are all f32 comes back exact.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/memory-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/memory-light.png">
    <img src="figures/memory-light.png" alt="Peak RSS of every method on this file, encode and decode" width="100%">
  </picture>
</p>

## Run context

- Source: `<data root>/KOR2491.mzML`
- Measured: 2026-12-04T05:23:05-07:00
- Host: AMD Ryzen 9 3950X 16-Core Processor; Linux 7.3.6-200.fc44.x86_64 x86_64 GNU/Linux
- CPU frequency governor: schedutil
- Load average (1, 5, 15 min): 3.69 2.95 2.98 before the build, 1.99 2.45 2.74 after the last measurement
- mzarc build: stripped ReleaseFast, single-threaded
- Sampling: 5 measurements per operation after one warmup
- Parallel rows: 4 workers, marked `[P]`; the Threads column gives encode / decode
- Timing: median wall time with its interquartile range (IQR); MiB/s is the mzML size divided by the median
- Peak RSS: median zebrac direct-child RSS
- Spread: 5 of 22 timings have an IQR above 5% of their median (largest: `xz -6 -T1` decode 7.8%, `pigz -6 -p4 [P]` decode 6.8%, `zstd -3 -T4 [P]` encode 6.5%); compare those only after a repeat run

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
