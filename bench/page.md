<!-- markdownlint-disable MD013 MD033 MD041 -->

# Benchmarks

mzarc beside the tools people use to shrink mzML files: the size of the archives on $files files from different instruments, and speed and memory on $timed of them. Everything is relative to the mzML file.

- **Size:** mzarc's exact archive is smaller than those of `zstd -3`, `gzip -6`, and `xz -6` on $ahead files: by $gain_zlib where the arrays of the mzML are in zlib already, as in most files, and by $gain_plain where they are not.
- **Speed and memory:** it takes $pace, and at most $memory MiB on files of up to $largest MiB. `xz -6` takes $xz_compress times as long to compress.
- **Lossy mode:** its archives are $lossy_size of the mzML. It takes $lossy_compress times as long to compress as the exact mode, and $lossy_restore times as long to restore.
- **MScompress** gives back the same values, not the same bytes. Its archives are smaller than mzarc's exact ones on $other_ahead files, by $other_gain. It takes $other_restore times as long to restore, and up to $other_memory MiB of memory.

## Size, speed, and memory

$figure_overview

Every tool runs on one thread. mzarc is measured for every version and the others only once, so the rows are of different days, and speeds within $close of each other count as equal.

$every_number

## Size on $files files

$figure_files

- Most mzML files keep their arrays in zlib. The exact mode has to give that zlib data back byte for byte, so it stores it as it is, and gains on the text and numbers around it. Where a file has no zlib, it compresses the arrays too.
- MScompress undoes the zlib and later makes its own, so its archive can be smaller, and the restored file has other bytes.
- The lossy mode gains nothing on a file without peaks, or with peaks that need no rounding.

<details>
<summary>The sizes, and where the files are from</summary>

$sizes

- Sizes are percentages of the mzML.
$failures
- The files with a dataset number belong to datasets of [PRIDE](https://www.ebi.ac.uk/pride/): $public. ThermoRawFileParser 2.0.0 made those of fusion-prm, lumos-dda, and exploris-dia from raw files.

</details>

## Where the bytes are

$figure_parts

Text and numbers are $text_before. In the exact archives they take $text_after of the mzML. The rest is arrays, and how far an archive can shrink depends on them.

## When compressing pays

$figure_network

Compressing, sending, and restoring one after the other takes less time than sending the mzML as it is, as long as the connection is slower than this:

$break_even

Which of mzarc's modes is quicker depends on the connection too: up to $lossy_until the lossy one, because it sends less, and above that the exact one, because it works faster.

## What four threads change

$figure_threads

mzarc uses one thread. With four, `zstd -3` compresses $four_faster times as fast as mzarc, and needs $four_memory MiB instead of $one_memory. It restores on one thread, whatever it is told.

## What the lossy mode changes

Every peak of these files was compared with the original. The limits are those of the format ([how it works](../README.md#how-it-works)):

- **m/z:** at most 0.000001 Da, which is 0.002 ppm at m/z 500. The largest change found is $mz_change Da.
- **Intensity:** at most 1/4096 of its value, or 0.0244%. The largest change found is $intensity_change.
- **Everything else:** nothing. Metadata, chromatograms, other arrays, and the XML text stay as they are.

## Where mzarc is not best

Against the exact mode, on one thread unless it says otherwise:

$not_best

## How the numbers are taken

- **Right first.** An archive is restored and checked before its size or time counts. `cmp` compares the bytes. For MScompress and the lossy mode, [`validation/compare.zig`](../validation/compare.zig) compares every array of the restored file with the original. A tool that fails is named, with what went wrong.
- **Medians.** Each command runs once without timing and then $runs times, each time into a file that does not exist yet. [zebrac](https://github.com/eneskemalergin/zebrac) starts it without a shell, and measures time and peak memory. The input is in the page cache.
- **Steady.** Runs whose quartile range is above a tenth of their median are made again, at most twice, and the steadiest ones count.
- **Once for the others.** The rows of the other tools are kept, because neither they nor the files change. The machine is the same, but its speed on a day is not, so speeds within $close of each other count as equal.
- **The program people get.** mzarc is the stripped release build for any CPU of its kind. The other tools are those of the Linux distribution, and MScompress is built from its source.

## Limits

- One machine, with other programs running on it. Read the times beside each other, not as what another machine takes.
- Only $timed files are timed.
$unchecked
- mzarc's lossy mode has no other lossy tool beside it here. MS-Numpress works inside an mzML, on single arrays.

## Run it

```bash
bash bench/setup.sh              # the Python environment of this page
bash tools/build_mscompress.sh   # MScompress
bash bench/run.sh                # every file, and then this page
bash bench/run.sh FILE.mzML      # one file of your own
bash bench/run.sh --check        # the harness itself
```

- `run.sh` needs Zig 0.16.0, zebrac 0.6.2 (Linux only), jq, and the tools it compares. It finds each file of [inputs.tsv](inputs.tsv) by its size, below `~/Github/data/mzml` or the folder that `MZARC_DATA` names.
- It measures mzarc and uses the rows of the other tools again, which takes a few minutes. `--peers` measures those anew, which takes about an hour.
- [results/rows.tsv](results/rows.tsv) has every measured number, one row for each method on each file, and [results/files.tsv](results/files.tsv) what is in each file and how its run went.
- [report.py](report.py) makes this page and its figures from them. The words are in [page.md](page.md), with a name where a number goes.
- One file of your own gets a report below `tmp/bench/runs/`, and changes nothing here.

## Versions

$versions
- mzarc is built from commit `$commit` with Zig $zig and zmz $zmz.
- $cpu, $host, frequency governor $governor, `$zebrac`
