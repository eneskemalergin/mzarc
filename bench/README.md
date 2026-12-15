<!-- markdownlint-disable MD013 MD033 MD041 -->

# Benchmarks

How small, how fast, and with how much memory mzarc compresses mzML files, next to zstd, gzip, xz, and MScompress. The sizes are from 19 files of different instruments, speed and memory from three of them.

What you get back after decompressing:

- **mzarc exact, zstd, gzip, and xz:** the identical file.
- **mzarc lossy:** the file with its m/z and intensity values rounded slightly, within [fixed limits](#what-the-lossy-mode-changes).
- **MScompress:** a file with the same values, which is not identical to the original.

## In short

- **Size:** mzarc exact makes smaller archives than `zstd -3`, `gzip -6`, and `xz -6` on all 19 files. Compared with the best of the three they are 0.6% to 7.5% smaller (median 2.3%) where the mzML stores its peaks with zlib, as most do, and 8.3% to 30.9% where it stores them uncompressed.
- **Speed and memory:** mzarc exact is at least as fast as `zstd -3`, at 1.1 to 1.4 times its speed, and needs at most 5.3 MiB of memory. `xz -6` takes 80 to 212 times as long to compress.
- **Lossy mode:** the archives are 5% to 41% of the mzML. Compressing takes 3.5 to 8.2 times as long as with mzarc exact, and decompressing 5.8 to 8.9 times.
- **MScompress:** the archives are smaller than those of mzarc exact on 7 of the 19 files, by 2.7% to 22.4%. Decompressing takes 82 to 196 times as long, and it needs 257 to 960 MiB of memory.

## Size, speed, and memory

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/1-overview-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/1-overview-light.png">
    <img src="figures/1-overview-light.png" alt="Bars of archive size, speed of compressing and decompressing, and peak memory for mzarc exact, mzarc lossy, zstd, gzip, xz, and MScompress, on three mzML files" width="100%">
  </picture>
</p>

- Speed is in MiB of mzML per second. Memory is the peak while compressing or decompressing, whichever is higher.
- `-3` and `-6` are the default compression levels of zstd, gzip, and xz.
- mzarc is timed again for every version, the other tools are not, so their times are from an earlier day. The machine is the same, but its speed varies from day to day. Differences in speed below 20% mean nothing.

<details>
<summary>Every number on 15HCD, with four threads too</summary>

| Method                  | Threads | After decompressing | Size (MiB) | % of mzML | Compress (MiB/s) | Decompress (MiB/s) | Memory, compress | Memory, decompress |
| ----------------------- | ------- | ------------------- | ---------: | --------: | ---------------: | -----------------: | ---------------: | -----------------: |
| mzarc exact             | 1 / 1   | identical file      |      22.66 |    30.00% |            420.3 |            1,084.3 |             5.28 |               3.03 |
| mzarc lossy             | 1 / 1   | rounded peaks       |      12.45 |    16.48% |            119.9 |              179.6 |            10.78 |              12.78 |
| zstd -3 --single-thread | 1 / 1   | identical file      |      23.63 |    31.27% |            332.5 |              938.6 |             5.34 |               4.64 |
| gzip -6                 | 1 / 1   | identical file      |      24.29 |    32.14% |             58.9 |              424.9 |             1.82 |               1.64 |
| xz -6 -T1               | 1 / 1   | identical file      |      23.39 |    30.96% |              5.3 |               83.1 |            94.85 |              10.09 |
| MScompress -t1          | 1 / 1   | same values         |      21.63 |    28.63% |             84.3 |               13.2 |           254.54 |             256.68 |
| zstd -3 -T4             | 4 / 1   | identical file      |      23.61 |    31.26% |            946.7 |              916.2 |            74.61 |               4.64 |
| pigz -6 -p1             | 1 / 1   | identical file      |      24.08 |    31.87% |            113.2 |              408.6 |             2.91 |               2.23 |
| pigz -6 -p4             | 4 / 4   | identical file      |      24.08 |    31.87% |            407.2 |              474.1 |             4.66 |               2.17 |
| xz -6 -T4               | 4 / 4   | identical file      |      23.40 |    30.97% |             13.7 |              201.7 |           427.10 |             116.80 |
| MScompress -t4          | 4 / 4   | same values         |      21.62 |    28.62% |            212.1 |               37.4 |           272.41 |             214.97 |

| Method                  | Compress (ms) | IQR (ms) | Decompress (ms) | IQR (ms) | Runs |   Measured |
| ----------------------- | ------------: | -------: | --------------: | -------: | ---: | ---------: |
| mzarc exact             |         179.8 |      6.3 |            69.7 |      3.0 |   15 | 2026-12-23 |
| mzarc lossy             |         630.0 |     19.1 |           420.7 |      9.0 |   15 | 2026-12-23 |
| zstd -3 --single-thread |         227.2 |      1.0 |            80.5 |      0.4 |    5 | 2026-12-04 |
| gzip -6                 |       1,282.5 |     13.4 |           177.8 |      2.3 |    5 | 2026-12-04 |
| xz -6 -T1               |      14,312.2 |    716.0 |           909.2 |     21.6 |    5 | 2026-12-04 |
| MScompress -t1          |         896.3 |     10.4 |         5,722.0 |     28.1 |    5 | 2026-12-04 |
| zstd -3 -T4             |          79.8 |      7.4 |            82.5 |      0.8 |    5 | 2026-12-04 |
| pigz -6 -p1             |         667.5 |      8.4 |           184.9 |     10.5 |    5 | 2026-12-04 |
| pigz -6 -p4             |         185.5 |      7.2 |           159.3 |     21.2 |    5 | 2026-12-04 |
| xz -6 -T4               |       5,498.5 |    109.8 |           374.6 |      3.6 |    5 | 2026-12-04 |
| MScompress -t4          |         356.2 |      6.4 |         2,020.8 |     30.4 |    5 | 2026-12-04 |

- Threads are given for compressing / decompressing. Memory is the peak in MiB. IQR is the interquartile range: how far the middle half of the runs is spread.
- In 4 of 22 timings the IQR is above 5% of the median. The widest: `pigz -6 -p4` decompressing 13%, `zstd -3 -T4` compressing 9%, `pigz -6 -p1` decompressing 6%.
- The load of the machine (averages over 1, 5, and 15 minutes) was 14.02 15.92 13.36 before mzarc's runs and 13.43 15.67 13.33 after them.

</details>

<details>
<summary>Every number on KOR2491, with four threads too</summary>

| Method                  | Threads | After decompressing | Size (MiB) | % of mzML | Compress (MiB/s) | Decompress (MiB/s) | Memory, compress | Memory, decompress |
| ----------------------- | ------- | ------------------- | ---------: | --------: | ---------------: | -----------------: | ---------------: | -----------------: |
| mzarc exact             | 1 / 1   | identical file      |      52.99 |    70.99% |            451.7 |              715.1 |             3.28 |               2.53 |
| mzarc lossy             | 1 / 1   | rounded peaks       |      25.99 |    34.82% |             55.3 |               80.8 |             4.53 |               3.53 |
| zstd -3 --single-thread | 1 / 1   | identical file      |      54.11 |    72.49% |            398.4 |              650.7 |             5.15 |               4.61 |
| gzip -6                 | 1 / 1   | identical file      |      54.86 |    73.49% |             23.9 |              216.5 |             1.88 |               1.65 |
| xz -6 -T1               | 1 / 1   | identical file      |      53.74 |    71.99% |              2.2 |               38.3 |            94.91 |              10.16 |
| MScompress -t1          | 1 / 1   | same values         |      49.97 |    66.94% |             35.5 |                3.6 |           288.96 |             450.73 |
| zstd -3 -T4             | 4 / 1   | identical file      |      54.08 |    72.45% |            812.1 |              637.2 |            86.65 |               4.67 |
| pigz -6 -p1             | 1 / 1   | identical file      |      54.54 |    73.06% |             52.5 |              248.8 |             2.90 |               2.16 |
| pigz -6 -p4             | 4 / 4   | identical file      |      54.54 |    73.06% |            195.0 |              265.5 |             5.16 |               2.17 |
| xz -6 -T4               | 4 / 4   | identical file      |      53.68 |    71.92% |              6.5 |              105.9 |           448.34 |             153.13 |
| MScompress -t4          | 4 / 4   | same values         |      50.02 |    67.01% |            104.0 |               12.5 |           406.73 |             429.11 |

| Method                  | Compress (ms) | IQR (ms) | Decompress (ms) | IQR (ms) | Runs |   Measured |
| ----------------------- | ------------: | -------: | --------------: | -------: | ---: | ---------: |
| mzarc exact             |         165.3 |      7.7 |           104.4 |      8.0 |   15 | 2026-12-23 |
| mzarc lossy             |       1,349.0 |     68.7 |           923.9 |     75.2 |   15 | 2026-12-23 |
| zstd -3 --single-thread |         187.4 |      8.3 |           114.7 |      1.8 |    5 | 2026-12-04 |
| gzip -6                 |       3,122.0 |     43.9 |           344.8 |      9.6 |    5 | 2026-12-04 |
| xz -6 -T1               |      33,215.1 |    423.8 |         1,951.1 |    151.6 |    5 | 2026-12-04 |
| MScompress -t1          |       2,104.2 |      5.3 |        20,457.1 |     16.0 |    5 | 2026-12-04 |
| zstd -3 -T4             |          91.9 |      6.0 |           117.2 |      5.8 |    5 | 2026-12-04 |
| pigz -6 -p1             |       1,421.3 |      7.5 |           300.1 |      2.7 |    5 | 2026-12-04 |
| pigz -6 -p4             |         382.8 |      9.8 |           281.1 |     19.2 |    5 | 2026-12-04 |
| xz -6 -T4               |      11,458.6 |    346.4 |           704.7 |     20.4 |    5 | 2026-12-04 |
| MScompress -t4          |         717.6 |      8.3 |         5,952.0 |     27.8 |    5 | 2026-12-04 |

- Threads are given for compressing / decompressing. Memory is the peak in MiB. IQR is the interquartile range: how far the middle half of the runs is spread.
- In 6 of 22 timings the IQR is above 5% of the median. The widest: `mzarc lossy` decompressing 8%, `xz -6 -T1` decompressing 8%, `mzarc exact` decompressing 8%.
- The load of the machine (averages over 1, 5, and 15 minutes) was 13.43 15.67 13.33 before mzarc's runs and 12.24 15.15 13.28 after them.

</details>

<details>
<summary>Every number on crosslink, with four threads too</summary>

| Method                  | Threads | After decompressing | Size (MiB) | % of mzML | Compress (MiB/s) | Decompress (MiB/s) | Memory, compress | Memory, decompress |
| ----------------------- | ------- | ------------------- | ---------: | --------: | ---------------: | -----------------: | ---------------: | -----------------: |
| mzarc exact             | 1 / 1   | identical file      |     265.35 |    70.61% |            522.6 |              907.9 |             4.28 |               2.78 |
| mzarc lossy             | 1 / 1   | rounded peaks       |      63.63 |    16.93% |            110.5 |              155.2 |             5.20 |               4.53 |
| zstd -3 --single-thread | 1 / 1   | identical file      |     267.01 |    71.05% |            472.7 |              638.0 |             5.15 |               4.45 |
| gzip -6                 | 1 / 1   | identical file      |     269.97 |    71.84% |             25.6 |              248.5 |             1.83 |               1.62 |
| xz -6 -T1               | 1 / 1   | identical file      |     270.54 |    71.99% |              2.5 |               37.6 |            94.91 |              10.08 |
| MScompress -t1          | 1 / 1   | same values         |     276.53 |    73.58% |             67.9 |               10.4 |           630.95 |             960.10 |
| zstd -3 -T4             | 4 / 1   | identical file      |     266.97 |    71.04% |          1,501.1 |              639.2 |            91.15 |               4.66 |
| pigz -6 -p1             | 1 / 1   | identical file      |     268.74 |    71.51% |             54.6 |              263.2 |             2.73 |               2.20 |
| pigz -6 -p4             | 4 / 4   | identical file      |     268.74 |    71.51% |            207.0 |              276.6 |             5.15 |               2.16 |
| xz -6 -T4               | 4 / 4   | identical file      |     270.54 |    71.99% |              9.7 |              144.1 |           592.61 |             262.05 |
| MScompress -t4          | 4 / 4   | same values         |     276.61 |    73.60% |            168.8 |               28.7 |           773.46 |           1,379.36 |

| Method                  | Compress (ms) | IQR (ms) | Decompress (ms) | IQR (ms) | Runs |   Measured |
| ----------------------- | ------------: | -------: | --------------: | -------: | ---: | ---------: |
| mzarc exact             |         719.1 |     98.0 |           414.0 |     20.2 |    9 | 2026-12-23 |
| mzarc lossy             |       3,400.6 |     85.3 |         2,421.1 |    210.9 |    9 | 2026-12-23 |
| zstd -3 --single-thread |         795.0 |      6.0 |           589.1 |      8.3 |    3 | 2026-12-04 |
| gzip -6                 |      14,673.3 |    134.0 |         1,512.4 |     11.5 |    3 | 2026-12-04 |
| xz -6 -T1               |     152,271.1 |  4,821.0 |        10,006.6 |    137.8 |    3 | 2026-12-04 |
| MScompress -t1          |       5,538.6 |     62.4 |        35,984.4 |    210.0 |    3 | 2026-12-04 |
| zstd -3 -T4             |         250.4 |     13.3 |           588.0 |      3.8 |    3 | 2026-12-04 |
| pigz -6 -p1             |       6,880.1 |    351.3 |         1,427.7 |     19.5 |    3 | 2026-12-04 |
| pigz -6 -p4             |       1,815.5 |     32.2 |         1,358.8 |     32.2 |    3 | 2026-12-04 |
| xz -6 -T4               |      38,586.8 |  1,249.7 |         2,608.6 |      6.3 |    3 | 2026-12-04 |
| MScompress -t4          |       2,226.3 |     47.9 |        13,104.1 |    168.0 |    3 | 2026-12-04 |

- Threads are given for compressing / decompressing. Memory is the peak in MiB. IQR is the interquartile range: how far the middle half of the runs is spread.
- In 4 of 22 timings the IQR is above 5% of the median. The widest: `mzarc exact` compressing 14%, `mzarc lossy` decompressing 9%, `zstd -3 -T4` compressing 5%.
- The load of the machine (averages over 1, 5, and 15 minutes) was 12.24 15.15 13.28 before mzarc's runs and 9.21 12.97 12.69 after them.

</details>

## Size on 19 files

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/2-files-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/2-files-light.png">
    <img src="figures/2-files-light.png" alt="Archive size on every file for mzarc exact, mzarc lossy, the smallest of zstd, gzip, and xz, and MScompress, with how much smaller mzarc exact is than the smallest of the three" width="100%">
  </picture>
</p>

- **Peaks stored with zlib:** an exact archive has to give back the identical file, so it keeps the zlib data. It only drops the Base64 encoding, which makes up a quarter of that data in an mzML. The rest of what it saves is XML text.
- **Peaks stored uncompressed:** here mzarc exact compresses the peaks too, so it saves much more.
- **MScompress** unpacks the zlib data and makes new zlib data when it decompresses. That can make its archive smaller, and it is why its file is not identical.
- **The lossy mode** saves nothing more on a file without peaks, or with peaks that need no rounding.

<details>
<summary>All sizes, and where the files are from</summary>

| File           | Instrument and method        | Dataset   | mzML (MiB) | Spectra | mzarc exact | mzarc lossy | zstd -3 | gzip -6 |  xz -6 | MScompress |
| -------------- | ---------------------------- | --------- | ---------: | ------: | ----------: | ----------: | ------: | ------: | -----: | ---------: |
| 15HCD          | Orbitrap Lumos negative mode | PXD075509 |       75.6 |   9,001 |      30.00% |      16.48% |  31.27% |  32.14% | 30.96% |     28.63% |
| KOR2491        | Waters profile mode          | -         |       74.6 |   1,004 |      70.99% |      34.82% |  72.49% |  73.49% | 71.99% |     66.94% |
| crosslink      | Orbitrap XL profile MS1      | PXD070424 |      375.8 |   4,633 |      70.61% |      16.93% |  71.05% |  71.84% | 71.99% |     73.58% |
| qtrap-mrm      | QTRAP 6500 MRM chromatograms | PXD066465 |        3.0 |       0 |       5.66% |       5.62% |   8.29% |   9.98% |  6.17% |      fails |
| agilent-gc     | Agilent GC-MS                | -         |       11.8 |   2,594 |      27.09% |      11.25% |  28.09% |  28.94% | 27.91% |     21.02% |
| fusion-prm     | Orbitrap Fusion PRM          | PXD006618 |       14.7 |   2,103 |      26.36% |      12.61% |  27.17% |  28.27% | 27.09% |     25.00% |
| orbitrap-tmt   | Orbitrap TMT MS2 spectra     | -         |       20.1 |   2,732 |      15.39% |      11.67% |  26.45% |  31.19% | 22.27% |     26.41% |
| iontrap-ms2    | Ion trap MS2 spectra         | -         |       34.2 |   4,535 |      15.12% |      11.38% |  23.35% |  25.58% | 21.51% |     23.31% |
| tripletof      | TripleTOF 5600 DDA           | -         |       38.4 |   1,502 |      64.43% |      25.72% |  65.04% |  66.47% | 65.64% |     65.49% |
| shimadzu-gc    | Shimadzu GC-MS               | -         |       43.4 |   7,100 |       4.58% |       4.57% |   9.71% |  10.95% |  5.77% |      8.63% |
| waters-uv      | Waters DDA with UV spectra   | -         |       85.7 |  18,373 |      21.35% |      11.36% |  22.15% |  23.35% | 22.09% |     19.76% |
| ms1-only       | LC-MS with MS1 only          | -         |      105.1 |   2,029 |      70.68% |      31.95% |  71.28% |  72.15% | 72.02% |     71.28% |
| waters-ms1-ms2 | Waters MS1 and MS2           | -         |      153.2 |   2,725 |      70.55% |      37.26% |  70.96% |  72.13% | 71.65% |     71.09% |
| velos          | Orbitrap Velos profile MS1   | -         |      195.3 |   1,814 |      71.99% |      15.79% |  72.40% |  73.34% | 73.38% |     82.94% |
| timstof-ms2    | timsTOF MS2 spectra          | -         |      243.8 |  40,106 |      16.47% |       9.82% |  18.70% |  19.40% | 17.80% |     17.24% |
| lumos-dda      | Orbitrap Lumos DDA           | PXD005209 |      306.9 |  31,758 |      39.84% |      22.47% |  40.93% |  42.00% | 40.86% |     38.77% |
| zenotof        | ZenoTOF 7600 MS2 spectra     | -         |      374.4 |  71,082 |      23.88% |       9.85% |  25.03% |  25.93% | 24.55% |     24.54% |
| timstof-ms1    | timsTOF MS1 spectra          | -         |      391.6 |   2,389 |      74.01% |      40.63% |  74.48% |  75.06% | 75.04% |     74.48% |
| exploris-dia   | Orbitrap Exploris 480 DIA    | PXD060810 |      578.2 |  64,053 |      36.13% |      20.26% |  37.04% |  38.19% | 36.99% |     34.43% |

- Sizes are percentages of the mzML.
- `MScompress -t1` fails on qtrap-mrm: it ended with an error.
- The files with a dataset number belong to datasets of [PRIDE](https://www.ebi.ac.uk/pride/): `15HCD_1.mzML` (PXD075509), `20080_L8B1_crosslink_1.mzML` (PXD070424), `Drug_substance_3_scheduled_MRM.mzML` (PXD066465), `1fmol_HSP90_SILpepmix_PRM.mzML` (PXD006618), `JC_BIOID_Neg_01.mzML` (PXD005209), `20231123_DIA_ASD_ADHD_sample_B01_12.mzML` (PXD060810). ThermoRawFileParser 2.0.0 made those of fusion-prm, lumos-dda, and exploris-dia from raw files.

</details>

## What takes the space

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/3-parts-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/3-parts-light.png">
    <img src="figures/3-parts-light.png" alt="Bars split into XML text and peak data, for four mzML files and their exact and lossy archives" width="100%">
  </picture>
</p>

The XML text is 61% of 15HCD, 4% of KOR2491, and 6% of crosslink. In the exact archives it takes 1.0%, 0.1%, and 0.2% of the size of the mzML. The rest is peak data, and that decides how small an archive can get. The last file stores its peaks uncompressed, so mzarc exact can shrink those too.

## When compressing saves time

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/4-network-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/4-network-light.png">
    <img src="figures/4-network-light.png" alt="Lines of the total time to compress, send, and decompress a file at each connection speed, compared with sending the mzML as it is, for six tools on three files" width="100%">
  </picture>
</p>

Compressing a file, sending it, and decompressing it is faster than sending the mzML as it is on every connection slower than this:

| Tool        |      15HCD |    KOR2491 |  crosslink |
| ----------- | ---------: | ---------: | ---------: |
| mzarc exact | 1.8 Gbit/s | 674 Mbit/s | 818 Mbit/s |
| mzarc lossy | 504 Mbit/s | 180 Mbit/s | 450 Mbit/s |
| zstd -3     | 1.4 Gbit/s | 570 Mbit/s | 659 Mbit/s |
| gzip -6     | 294 Mbit/s |  48 Mbit/s |  55 Mbit/s |
| xz -6       |  29 Mbit/s |   5 Mbit/s |   5 Mbit/s |
| MScompress  |  68 Mbit/s |   9 Mbit/s |  20 Mbit/s |

The two lines of mzarc cross between 107 Mbit/s and 361 Mbit/s, depending on the file. On slower connections mzarc lossy takes less time in total, because it sends less. On faster ones mzarc exact does, because it computes less.

## What four threads change

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/5-threads-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/5-threads-light.png">
    <img src="figures/5-threads-light.png" alt="Speed and memory of zstd, pigz, xz, and MScompress on one thread and on four, with mzarc's one thread beside them, on three files" width="100%">
  </picture>
</p>

mzarc uses one thread. `zstd -3` compresses 2.0 to 3.2 times as fast with four threads as with one. That is 1.8 to 2.9 times as fast as mzarc exact, for 75 to 91 MiB of memory instead of 5.1 to 5.3. zstd always decompresses on one thread.

## What the lossy mode changes

Every value in the 19 files was compared with the original:

- **m/z** changes by at most 0.000001 Da, which is 0.002 ppm at m/z 500. The largest change found is 0.000001 Da.
- **Intensity** changes by at most 0.0244% of its value (1/4096). The largest change found is 0.0244%.
- **Nothing else changes:** metadata, chromatograms, and other arrays come back as they were. Only the array lengths, the index, and the checksum of the mzML are made to fit.

## Where other tools are better

Compared with mzarc exact, on one thread unless it says otherwise:

- **Size:** `MScompress` is smaller on 7 of the 19 files, by 2.7% to 22.4%: Orbitrap Lumos negative mode, Waters profile mode, Agilent GC-MS, Orbitrap Fusion PRM, Waters DDA with UV spectra, Orbitrap Lumos DDA, and Orbitrap Exploris 480 DIA.
- **Speed:** `zstd -3` with four threads compresses 1.8 to 2.9 times as fast on all three timed files.
- **Memory:** `gzip -6` needs 1.8 to 1.9 MiB on all three timed files, mzarc exact 3.3 to 5.3 MiB.

## How it is measured

- **Checks.** An archive counts only after it was decompressed and compared with the original: byte by byte with `cmp`, or value by value with [`validation/compare.zig`](../validation/compare.zig) for MScompress and mzarc lossy. If a tool fails, the page says so and why.
- **Not checked:** the archives of `zstd -3`, `gzip -6`, and `xz -6` on the 16 files that are not timed. Only their size was taken.
- **Timing.** Each command runs once without being timed, so that the file is in memory, and then 3 to 15 times. The median counts. If the middle half of the times spreads over more than 10% of the median, all runs are repeated, at most twice, and the steadiest set counts. [zebrac](https://github.com/eneskemalergin/zebrac) measures time and peak memory.
- **Programs.** mzarc is the release build. zstd, gzip, xz, and pigz are the packages of the Linux distribution, and MScompress is built from source.

## Limits

- It is one machine, with other programs running on it. Compare the tools with each other, not with times from elsewhere.
- Speed and memory are from three files only.
- No other lossy tool is compared with mzarc lossy yet.

## Run it

```bash
bash bench/setup.sh              # the Python environment for the figures
bash tools/build_mscompress.sh   # MScompress
bash bench/run.sh                # all files, then this page
bash bench/run.sh FILE.mzML      # one file of your own, with a report below tmp/bench/runs/
bash bench/run.sh --check        # tests the benchmark itself
```

- `run.sh` needs Zig 0.16.0, zebrac 0.6.2 (Linux only), jq, and the tools it compares. It finds the files of [inputs.tsv](inputs.tsv) by their size, below `~/Github/data/mzml` or the folder that `MZARC_DATA` names.
- It times mzarc and takes the results of the other tools from the last run, which makes it a matter of minutes. `--peers` times those again too, which takes about an hour.
- Between two releases, `--version` names the version that the build is for, as in `--version 0.6.0`.
- [results/rows.tsv](results/rows.tsv) has every number, one row for each tool and file. [results/files.tsv](results/files.tsv) says what is in each file and how its run went. [report.py](report.py) makes this page from them, with the words of [page.md](page.md).

## Versions

- `mzarc 0.6.0`: 2026-12-23
- `MScompress 1.0.16`: 2026-12-04 and 2026-12-23
- `pigz 2.8`: 2026-12-04
- `zstd 1.6.0`, `gzip 1.14`, and `xz 5.8.2`: 2026-12-03 and 2026-12-04
- mzarc is built from commit `afdad68` with Zig 0.16.0 and zmz 0.2.0, the library that reads mzML for the lossy mode.
- AMD Ryzen 9 3950X 16-Core Processor, Linux 7.3.10-300.fc45.x86_64 x86_64 GNU/Linux, frequency governor powersave, `zebrac 0.6.2`
