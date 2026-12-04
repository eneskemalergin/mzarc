<!-- markdownlint-disable MD013 MD033 MD041 -->

# KOR2491.mzML

74.65 MiB of mzML holding 1,004 spectra (1,004 MS1, 0 MS2) and 17,311,478 peaks. Every method reads this file and every percentage and speed is relative to its size, so the rows compare directly; what each archive restores differs by section.

## Key findings

- **Whole document, byte exact:** `mzarc exact` writes 52.99 MiB, 70.99% of the mzML, 1.29% smaller than the smallest general-purpose archive, `xz -6 -T4 [P]` (71.92%). It encodes at 319.05 MiB/s and decodes at 670.80 MiB/s, second-fastest to encode and the fastest to decode among the 5 single-threaded methods (`zstd -3 --single-thread` is the fastest other at 398.35 and 650.70 MiB/s), with 5.05 and 3.45 MiB peak RSS.
- **Spectra only:** `mzarc dump` then `mzarc encode` keep the Dump V1 fields in 82.03 MiB, 109.89% of the mzML, 64.16% larger than `MScompress -t1` (66.94%). Counting the 0.421 s conversion, the path runs at 71.12 MiB/s of mzML, 2.00x the speed of `MScompress -t1`; decoding returns Dump V1 records, where MScompress writes an mzML document.
- **Lossy:** the lossy document archive is 44.44% of the mzML, 37.40% smaller than the exact archive. Largest observed errors: m/z unchanged (its arrays hold f32 values, which the profile restores exactly), and log1p intensity 0.000270262 against a format-wide limit of 0.005415332.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/tradeoff-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/tradeoff-light.png">
    <img src="figures/tradeoff-light.png" alt="Archive size against encode and decode speed for every method on this file" width="100%">
  </picture>
</p>

## Whole document, byte exact

Each archive restores the mzML file byte for byte, checked with `cmp` before and after timing. gzip, pigz, zstd, and xz are general-purpose compressors; mzarc's exact archive models the document's spectrum arrays.

| Method                  | Threads | Size (MiB) | % of mzML | Encode MiB/s | Decode MiB/s | Encode RSS (MiB) | Decode RSS (MiB) |
| ----------------------- | ------- | ---------: | --------: | -----------: | -----------: | ---------------: | ---------------: |
| mzarc exact             | 1 / 1   |      52.99 |    70.99% |       319.05 |       670.80 |             5.05 |             3.45 |
| gzip -6                 | 1 / 1   |      54.86 |    73.49% |        23.91 |       216.49 |             1.88 |             1.65 |
| pigz -6 -p1             | 1 / 1   |      54.54 |    73.06% |        52.52 |       248.78 |             2.90 |             2.16 |
| pigz -6 -p4 [P]         | 4 / 4   |      54.54 |    73.06% |       195.02 |       265.51 |             5.16 |             2.17 |
| zstd -3 --single-thread | 1 / 1   |      54.11 |    72.49% |       398.35 |       650.70 |             5.15 |             4.61 |
| zstd -3 -T4 [P]         | 4 / 1   |      54.08 |    72.45% |       812.14 |       637.18 |            86.65 |             4.67 |
| xz -6 -T1               | 1 / 1   |      53.74 |    71.99% |         2.25 |        38.26 |            94.91 |            10.16 |
| xz -6 -T4 [P]           | 4 / 4   |      53.68 |    71.92% |         6.51 |       105.93 |           448.34 |           153.13 |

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

## Spectra only

These archives keep the spectra, not the document. `mzarc spectra` is `mzarc dump` (mzML to Dump V1) followed by `mzarc encode`; its encode time is the sum of the two measured steps, and its decode returns the Dump V1 records. MScompress reads the mzML directly and decodes to an mzML document. Both are checked by converting what they restore to Dump V1 and comparing it byte for byte with the reference dump.

| Method             | Threads | Size (MiB) | % of mzML | Encode MiB/s | Decode MiB/s | Encode RSS (MiB) | Decode RSS (MiB) |
| ------------------ | ------- | ---------: | --------: | -----------: | -----------: | ---------------: | ---------------: |
| mzarc spectra      | 1 / 1   |      82.03 |   109.89% |        71.12 |       157.71 |            20.57 |            15.24 |
| MScompress -t1     | 1 / 1   |      49.97 |    66.94% |        35.47 |         3.65 |           288.96 |           450.73 |
| MScompress -t4 [P] | 4 / 4   |      50.02 |    67.01% |       104.03 |        12.54 |           406.73 |           429.11 |

| Method             | Encode (ms) | IQR (ms) | Decode (ms) | IQR (ms) |
| ------------------ | ----------: | -------: | ----------: | -------: |
| mzarc spectra      |     1,049.6 |     11.6 |       473.3 |     20.4 |
| MScompress -t1     |     2,104.2 |      5.3 |    20,457.1 |     16.0 |
| MScompress -t4 [P] |       717.6 |      8.3 |     5,952.0 |     27.8 |

## Lossy archives

The lossy archives trade bounded m/z and intensity error for size; the exact archive is the first row for reference. `mzarc spectra lossy` adds the measured `mzarc dump` to its encode, like `mzarc spectra`.

| Method              | Validation           | Size (MiB) | % of mzML | Encode MiB/s | Decode MiB/s | Encode RSS (MiB) | Decode RSS (MiB) |
| ------------------- | -------------------- | ---------: | --------: | -----------: | -----------: | ---------------: | ---------------: |
| mzarc exact         | byte exact           |      52.99 |    70.99% |       319.05 |       670.80 |             5.05 |             3.45 |
| mzarc lossy         | mzML lossy bounds    |      33.17 |    44.44% |        43.47 |        47.44 |             2.59 |             2.53 |
| mzarc spectra lossy | Dump V1 lossy bounds |      59.02 |    79.06% |        50.02 |       128.51 |            22.07 |            15.23 |

Largest errors `mzarc validate` observed after the timed runs:

- `mzarc lossy`: m/z 0.000000000000 Da, log1p intensity 0.000270262 (format-wide limit 0.005415332); arrays transformed: 2008 of 2011.
- `mzarc spectra lossy`: m/z 0.000001000000 Da, log1p intensity 0.000270788 (format-wide limit 0.005415332); arrays transformed: every array.

The document profile keeps an array exact when the profile cannot hold it: 32-bit m/z, unsupported compression, negative or non-finite intensity. A transformed f64 m/z array whose values are all f32 decodes to its source values exactly. Errors are measured over the values that changed.

## Steps of the spectra path

Each step of `mzarc spectra`, then the commands that check and describe its round trip. `validate` reads both dumps, so its input counts both; every command reads one record or one block at a time.

| Step                 | Input (MiB) | Output (MiB) | Median (ms) | IQR (ms) | Input MiB/s | Peak RSS (MiB) |
| -------------------- | ----------: | -----------: | ----------: | -------: | ----------: | -------------: |
| `mzarc dump`         |       74.65 |       198.14 |       421.4 |      2.7 |      177.13 |           2.51 |
| `mzarc encode`       |      198.14 |        82.03 |       628.2 |      8.9 |      315.42 |          20.57 |
| `mzarc decode`       |       82.03 |       198.14 |       473.3 |     20.4 |      173.30 |          15.24 |
| `mzarc validate`     |      396.28 |            - |        73.7 |      1.1 |    5,377.25 |           1.76 |
| `mzarc dump-inspect` |      198.14 |            - |        31.6 |      0.5 |    6,261.12 |           1.01 |
| `mzarc inspect`      |       82.03 |            - |       397.2 |      5.1 |      206.51 |          15.01 |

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
- Peak RSS: median zebrac direct-child RSS; for a summed path, the larger step's
- Spread: 5 of 26 timings have an IQR above 5% of their median (largest: `xz -6 -T1` decode 7.8%, `pigz -6 -p4 [P]` decode 6.8%, `zstd -3 -T4 [P]` encode 6.5%); compare those only after a repeat run

## Validation boundaries

- `mzarc exact`, gzip, pigz, zstd, and xz reproduce the mzML file byte for byte.
- `mzarc spectra` reproduces the reference Dump V1 byte for byte, and `mzarc validate --mode=lossless` accepts it.
- MScompress reproduces the fields Dump V1 keeps, not necessarily the document bytes: its decoded mzML goes through `mzarc dump` and must equal the reference dump byte for byte.
- `mzarc lossy` passes `mzarc validate --mode=mzml-lossy` on the Dump V1 of its decoded document: every peak is unchanged or carries the same transform within the same limit. The archive restores every other document byte; the test suite checks that.
- `mzarc spectra lossy` passes `mzarc validate --mode=lossy`: metadata exact, every m/z equal to its quantized value, and intensity within the format-wide log1p limit.

## Limits

- One file and one acquisition shape; the benchmark index compares several.
- The lossy rows trade bounded spectrum error for size; compare them with each other and with the exact archive, not as lossless results.
- The runner does not clear filesystem caches, randomize operation order, isolate CPUs, or control system load and CPU frequency. The load average and spread lines show how quiet the run was.
- Wall time and RSS are measurements from one host, not portable guarantees.

## Tool versions

- mzarc: `v0.5.0` at `7eef7ac`; Zig `0.16.0`; mzML reading by zmz `0.2.0`
- Measurement: `zebrac 0.6.2`
- General-purpose compressors: `gzip 1.14`; `pigz 2.8`; `zstd 1.6.0`; `xz 5.8.2`
- Spectra compressor: `MScompress 1.0.16`
- Report: `jq-1.8.1`; `matplotlib 3.11.2`

## Machine-readable rows

The full-precision rows sit beside this report; the tables above round them.

- [exact.tsv](exact.tsv), [spectra.tsv](spectra.tsv), [lossy.tsv](lossy.tsv): method, threads, validation, artifact bytes, percent of mzML, encode median, IQR (ms), MiB/s, RSS (MiB), the same four for decode, encode and decode mean and SD (ms), median instructions, and mzML bytes.
- [lossy-errors.tsv](lossy-errors.tsv): method, max m/z error (Da), max log1p intensity error, format-wide log1p limit, arrays transformed.
- [steps.tsv](steps.tsv): step, input bytes, output bytes, median and IQR (ms), input MiB/s, peak RSS (MiB), median instructions.
- [context.tsv](context.tsv): the run context and tool versions above.
