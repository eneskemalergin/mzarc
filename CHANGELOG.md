<!-- markdownlint-disable MD024 MD034 -->

# Changelog

All notable changes to mzarc are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project follows [Semantic Versioning](https://semver.org/). Until 1.0, any version may change the commands and the archive format.

## [Unreleased]

## [0.6.0] - 2026-12-15

mzarc is a file compressor and nothing else: the second way in, through Dump V1 files, is gone. Exact archives are the same as in 0.5.0, and take less time and memory. Lossy archives are smaller on most files and keep the intensities more exactly.

Three changes need action:

- **Restore older archives with the version that wrote them.** This version reads its own archives and the exact ones of 0.5.0. It refuses lossy archives of earlier versions, exact archives from before 0.5.0, and archives of Dump V1 files, with the error `ArchiveFromEarlierVersion`.
- **Compare files with [mzDiff](https://github.com/eneskemalergin/mzDiff) in place of `validate`.** `validate` compared two Dump V1 files. mzDiff compares the mzML files themselves and shows what differs.
- **Adapt scripts that read what the commands print.** All three commands print `mode`, `archive bytes`, and `document bytes` now. `encode` called the last line `source bytes`, and `decode` called it `output bytes`. The first line of both, with the names of the two files, is gone. So are `file`, `kind`, `codec`, and `stream bytes` in the text of `inspect`. Its JSON still has `file`, but not the other three.

### Added

- **Version** (`mzarc --version`): the program says which version it is.

### Changed

- **Lossy archives** (`encode --lossy`):
  - They are smaller on most files. Before, the archive of a file with few peaks could be larger than the exact one.
  - An intensity changes by at most 0.025% and keeps its sign. Before, the limit depended on the largest value of its array and was wider. The limit for m/z is the same.
  - Ion mobility, chromatograms, and all other arrays in zlib take less space too. They come back with the same values, and with new zlib data.
  - An array that cannot be decoded, a wrong index, and a wrong checksum no longer stop the command. The array and the index stay as they are, and the restored file gets a checksum that fits.
- **Speed and memory** (`encode`, `decode`): both modes are faster, above all on CPUs without AVX2. The exact mode needs less memory, and the lossy mode needs several times as much as before.
- **Command line**:
  - `encode` takes a file of any name. Before, it took one that does not end in `.mzML` for a Dump V1 file.
  - Options can stand before the file as well as after it, and `--help` works after a command too.
  - An error says in words what is wrong, and names the file that it is about, whether that is the input or the output.
  - mzarc ends with status 1 when it gets no command.
- **Existing outputs** (`encode`, `decode`): the old file stays in place until the new one is complete, even when the command is killed. On btrfs and ext4, replacing a file takes longer because of that.
- **Program size**: the program is less than half as large.

### Removed

- **Dump V1** (`dump`, `dump-inspect`, `validate`, `validate-adversarial`): these commands are gone. `encode` stores a Dump V1 file like any other file now, without knowing what is in it. The options that only served them went too: `--intensity-quant`, `--mz-rans-min-gain`, `--intensity-rans-min-gain`, `--verbose-blocks`, `--verbose-timing`, and `--blocks`.
- **Build option** (`-Dexact-v3`): there is only one kind of program. It uses AVX2 on CPUs that have it.

### Fixed

- **Interrupted commands** (`encode`, `decode`): Ctrl-C deletes the unfinished output. Before, it stayed in the folder, under a name of 16 letters and digits.

## [0.5.0] - 2026-12-05

This release gives exact mzML archives a new codec: a stream of blocks that splits the document's text, numbers, and arrays and codes each with what suits it, in one pass with memory bounded by the block size. On 19 test documents its archives are smaller than every gzip, zstd, and xz setting tried. It also moves to zmz 0.2.0 with zipir 0.5.0, adopts mzArc's logo, and measures every benchmark method from the mzML file. Exact archives written by earlier versions still decode; Dump V1 and its archives are unchanged.

### Changed

- **Dependencies:**
  - Builds on zmz 0.2.0 with zipir 0.5.0 (were 0.1.1 and 0.3.1). Dump V1 output, Dump V1 archives, and every restored document are unchanged. `NOTICE` follows zmz's: zipir's libdeflate notice now covers its Huffman loop, and the libzstd notice is added for zipir's zstd code, which mzarc does not call yet.
- **mzML archives:**
  - Exact mzML archives use a new codec (codec 2 in the header): the document streams through in 512 KiB blocks, numbers in the XML go to per-slot columns, canonical Base64 arrays leave the text as bytes and are split into byte planes, delta or decimal streams, repeated arrays become references, and every chunk is coded with the smallest of raw deflate and order-0 or order-1 rANS. On 19 test documents of 3 MB to 606 MB the archives are 1.4% to 31% smaller than `xz -6`'s and smaller than every gzip, zstd, and xz setting tried (up to `zstd -19 --long` and `xz -9e`), and peak memory follows the block size, not the file or its arrays: 2.3 to 4.0 MiB to decode and 4.0 to 7.8 MiB to encode those documents. Decode checks each block against fixed limits before it allocates for it, so a crafted archive cannot take it past a few tens of MiB. Archives written by earlier versions still decode. On x86-64, a release build carries a second copy of the codec built for x86-64-v3 (AVX2) and uses it on CPUs that support it; both copies write the same archive bytes, as does the aarch64 build. `-Dexact-v3=false` leaves the second copy out, for a binary of 1.1 MB instead of 1.9 MB.
  - Lossy mzML archives are compressed with zipir's `even` preset instead of `dense`. Archive bytes change; the restored documents do not.
  - `decode` and `inspect` stop as soon as an mzML archive runs past the length its header declares (`StreamLengthMismatch`). The lengths used to be compared at the end, after a small damaged or crafted archive could have written far more than it declares.
- **Commands:**
  - `inspect` reports a document archive's codec (`codec:` and `"codec"`).
  - A command that writes over an existing file moves the old file aside before putting the new one in place, instead of renaming over it, which made btrfs and ext4 write the whole new file out before the rename returned: decoding a 79 MB document over an earlier output takes a third less time. A failed command still leaves the destination as it was. A command killed between the two steps leaves the old file next to the destination, under a name of 16 hexadecimal digits.
- **Repository:**
  - Replaces the README logo with mzArc's mark from the data utilities' family: an archive box cinched by an amber strap, a mass spectrum on its front, standing on the family's feet with the Zig Z. The divider becomes the family's chain of XML elements, set after the header and before the haiku. `assets/` also carries the wide header (`alt/`) and the social card. `NOTICE` names every file in `assets/` as adapting the Zig logo (CC BY-SA 4.0).
- **Benchmarking:**
  - The harness moves to `bench/` and measures every method from the mzML file, in three groups: whole-document archives, spectra-only archives, and lossy archives. A spectra-only mzarc time includes the `mzarc dump` conversion, and the general-purpose compressors no longer run on the Dump V1 file.
  - When MScompress's own round trip fails its check on an input, the report lists it as not measured, with the reason, and the run goes on.
  - `bench/README.md` compares three inputs (15HCD, KOR2491, crosslink), each with its own report. The figures come in light and dark versions that follow the reader's theme; matplotlib in a pinned `bench/venv` draws them instead of gnuplot.

### Fixed

- **Lossy mzML archives:**
  - Keep an array exact when a CDATA section holds its whole Base64 text; the restored document used to lose the section's closing `]]>`.
  - `encode --lossy` names the spectrum and the array it cannot decode, as `dump` does, instead of the error alone.
  - `encode --lossy` refuses a file whose document is not mzML (`NotMzml`). It used to archive any well-formed XML file. Exact archives still store any file.

## [0.4.1] - 2026-11-23

This maintenance release fixes values that `mzarc dump` and lossy mzML archives could get wrong, makes every command refuse arguments it would otherwise ignore, and moves to zmz 0.1.1 with zipir 0.3.1, which decodes zlib arrays faster with byte-identical output. The format and Dump V1 are unchanged.

### Changed

- **Dependencies:**
  - Builds on zmz 0.1.1 with zipir 0.3.1 (were 0.1.0 and 0.2.1). Every output is byte-identical; zlib decoding is faster: on the 79 MB reference mzML, `dump` takes 11% less time, exact archive decode 6%, and lossy archive encode 5%.
  - `dump` and lossy mzML encode refuse a zlib array whose block declares more than 30 distance codes (`InvalidData`), as zlib does; mzarc 0.4.0 accepted it when the extra codes were unused. Exact mzML archives store such a document unchanged.
- **Licensing:**
  - `NOTICE` adds the libdeflate notice that zipir 0.3.1 carries for its decoding tables and loops.
- **CI:**
  - Runs on pull requests to `main` and on release tags, on Ubuntu and on macOS 15 (Apple Silicon) instead of `macos-latest`, whose newest image pool can run out of runners; a merge to `main` no longer repeats the pull request's run.
- **CLI:**
  - `encode`, `decode`, `dump`, and `inspect` refuse an argument they do not read, a repeated option, an option before the input path, and a missing `-o` value, naming the argument. A misspelled flag such as `--lossyy`, `--intensity-quant=2048`, or a second `-o` used to be ignored silently.
  - `encode` refuses `--intensity-quant` without `--lossy`; `inspect` refuses `--json` with `--blocks`, and `--blocks` on an mzML archive; `decode` refuses `--verbose-timing` on an mzML archive. Each used to be ignored.

### Fixed

- **mzML input (`mzarc dump`):**
  - Converts a retention time in minutes when the unit is named only by accession (`UO:0000031`), as the reference converter does; it used to be stored as seconds.
  - Keeps the precursor m/z when another field of the selected ion, such as `charge state`, is malformed; it used to be written as zero. A malformed precursor m/z is refused.
  - Rounds an integer intensity to f32 once; values above 2^53 used to round twice.
  - Refuses a finite retention time beyond the f32 range instead of writing infinity.
- **Lossy mzML archives:**
  - Keep an array exact when a comment, processing instruction, or CDATA section splits its Base64 text; such bytes used to be dropped from the restored document.
  - Keep an array exact when its start tag is longer than 64 KiB, instead of refusing the document (`TagTooLong`).
  - Rewrite only the real `encodedLength` attribute; text such as `encodedLength="7"` inside another attribute's value used to be rewritten instead.
- **Validation:**
  - `mzarc validate-adversarial` fails on a directory with no `.bin` file instead of passing with nothing checked.

## [0.4.0] - 2026-11-23

This release reads and writes mzML natively through the zmz library. `mzarc dump` replaces the Python converter, and `mzarc encode` and `decode` archive complete mzML documents: exactly, or with lossy spectrum arrays and every other byte kept. Every command now stays within bounded memory on large inputs. Format 1.0 remains a development format until it is declared use-ready.

### Added

- **mzML archives:**
  - `mzarc encode input.mzML` stores a complete mzML document. Exact mode restores it byte for byte; `--lossy` quantizes spectrum m/z (f64) and intensity arrays and keeps every other byte, rebuilding `encodedLength`, index offsets, `indexListOffset`, and `fileChecksum`. `mzarc decode` restores these archives. `mzarc inspect` checks one as completely as `decode` (stream, records, lengths, and checksums) without writing the document, and reports the document's restored size.
  - Lossy mzML archives restore f64 m/z arrays that hold only f32 values exactly, so decoded documents keep their source size instead of growing 11% to 19% on zlib-compressed inputs.
  - `mzarc validate --mode=mzml-lossy` checks a lossy mzML round trip through Dump V1: every peak is either unchanged or carries the lossy m/z and intensity transform within its bound.
- **mzML input:**
  - Adds `mzarc dump <input.mzML> -o <output.bin>`, a native mzML to Dump V1 converter built on the zmz library. Its output matches the Python reference converter byte for byte on the checked inputs, and a failed dump leaves an existing destination unchanged.

### Changed

- **CLI:**
  - Prints command results to standard output: the Dump V1 `encode` and `decode` confirmations, `inspect`, `dump-inspect`, and `--help`. Standard error keeps errors, usage after a mistake, and the `--verbose-*` diagnostics.
- **Performance:**
  - Decodes lossy archives 17% to 31% faster on the checked inputs by computing each intensity level once per block. Decoded output is unchanged.
  - Encodes lossy archives 6% to 16% faster on the checked inputs by finding each block's intensity range with one `log1p`. Archives are unchanged.
- **Build:**
  - Fetches zmz 0.1.0 by URL and hash, so a fresh clone builds without a sibling checkout.
- **Checksums:**
  - Computes block checksums with wthecksum `crc32`, the author's own CRC-32 library, vendored in `vendor/crc32`. Stored checksums and the format are unchanged.
- **Repository:**
  - Replaces the README logo with the mz tool family's mark, and adds a footer separator and an icon. The separator adapts the Zig logo, and the files in `assets/` are licensed CC BY-SA 4.0 (see `NOTICE`).
  - Adds `NOTICE` with the notices of the software compiled into the executable (zmz, zipir, and Arm's exp and log tables), and includes it in the Zig package.
- **Benchmarking:**
  - Creates the Dump V1 input with `mzarc dump` instead of Python, and records the pinned zmz version in the report.
  - Uses `zig` and `zebrac` from `PATH` and reads local data from `~/Github/data/mzml` or `MZARC_DATA`.
  - Measures mzarc's exact mzML archive beside the peers on the original document, both lossy profiles with their observed errors, `mzarc dump` ingest, and the wall time and peak RSS of `validate`, `dump-inspect`, and `inspect`.
  - Reports median wall time with its interquartile range, flags operations whose spread exceeds 5%, records the load average and CPU governor, and computes the key findings from the measured rows.

### Fixed

- **Lossy m/z:**
  - Rejects an m/z value whose quantized code rounds to 2^64 instead of crashing during lossy encode.
- **CLI:**
  - `mzarc encode`, `decode`, and `dump` refuse an output path that names the input file, including through a symbolic link, instead of replacing the input with their output.
  - `mzarc dump-inspect` prints the mean of the two middle peak counts as the median for an even spectrum count.
  - `mzarc inspect --json` escapes the file path, so a path with a quote or backslash still gives valid JSON.
- **Memory:**
  - `mzarc validate` and `mzarc dump-inspect` read Dump V1 files one record at a time instead of loading them whole. On a 322 MB DIA dump, peak memory falls from 1.15 GiB and 740 MiB to about 2 MiB, with the same output. Both reject a record above 524,288 peaks or a file above 500,000 records, the limits the codec accepts.
  - `mzarc inspect` checks an archive one block at a time instead of loading it whole: about 14 MiB instead of 156 MiB on a 151 MB DIA archive, with the same output.

### Removed

- **Repository:**
  - Removes the tracked zebrac binary; install zebrac 0.6.2 on `PATH` instead.
  - Removes the CRC code adapted from `crc32fast` and its license notice.
- **CLI:**
  - Removes the benchmark-only `benchmark-rans-core` command.
- **Python:**
  - Removes the Python mzML converter, its `uv` environment, and its Dependabot group; `mzarc dump` replaces the converter.

## [0.3.0] - 2026-08-13

This codec-focused release comes before native mzML I/O. It makes lossless m/z bit exact, caps file and block work so memory stays bounded, strengthens malformed-input checks, and trims the Zig source package. Format 1.0 remains a development format until it is declared use-ready.

### Added

- **Benchmarking:**
  - Adds a direct comparison against gzip, pigz, zstd, xz, and native MScompress.
  - Adds a native MScompress builder and optional Gnuplot summaries without a Python plotting stack.

### Changed

- **Format and fidelity:**
  - Preserves every supported lossless m/z value with the same f64 bits.
  - Uses four interleaved rANS states for faster decoding at a small archive cost. Earlier development archives must be regenerated.
- **Resources:**
  - Adds explicit file and block limits, rejects excessive work before allocation, and lowers encode and decode RSS.
- **Validation:**
  - Recomputes the lossy m/z transform instead of accepting a loose tolerance.
  - Checks lossy intensity in `log1p` space and accepts the matching custom intensity level.
- **Packaging:**
  - Ships only the Zig build, source, tests, smoke check, licenses, README, and changelog.
- **Benchmark reporting:**
  - Records commands, tool versions, validation rules, and measured results in `benchmark/report.md`.

### Fixed

- **Lossy intensity:**
  - Uses `expm1` for reconstruction so the smallest positive f32 values do not collapse to zero.

### Removed

- **Benchmarking:**
  - Removes the former Python reporting stack and old generated benchmark output.

## [0.2.5] - 2026-08-09

Format 1.0 gains its current development layout, and file commands move to bounded block processing. Checksums also gain a fast x86-64 path with a portable fallback.

### Added

- **Format:**
  - Stores the first m/z value directly and compresses the remaining differences.
- **Checksums:**
  - Selects PCLMUL at runtime on supported x86-64 processors and uses portable slicing-by-8 elsewhere.

### Changed

- **File processing:**
  - Keeps compact metadata plus one active block instead of retaining all peak data.
  - Leaves an existing destination unchanged when encode or decode fails.
- **Performance:**
  - Removes repeated work and shortens temporary allocation lifetimes in both file commands.

### Removed

- **Build:**
  - Removes the unused `-Dforce_scalar` option.
- **Compatibility:**
  - Removes readers for earlier development layouts that were never declared use-ready.

## [0.2.0] - 2026-05-04

This tagged release fixes the macOS timing path, refreshes CI and public documentation, and establishes the MIT-licensed project baseline.

### Added

- **Project:**
  - Adds the MIT license.

### Changed

- **CI and documentation:**
  - Updates the Zig setup action and rewrites the README around measured results and prototype status.

### Fixed

- **Portability:**
  - Uses Zig's cross-platform clock API and safe timestamp conversion on macOS.
- **Timing output:**
  - Avoids invalid percentages when an operation completes within the timer resolution.

## [0.1.13] - 2026-05-04

The comparison suite expands beyond general-purpose codecs with mass-spectrometry formats, fixed-worker rows, and repeatable benchmark baselines.

### Added

- **Comparators:**
  - Adds mzMLb, MS-Numpress, MScompress, pigz, and multi-worker zstd rows.
- **Baselines:**
  - Adds versioned benchmark snapshots for later comparisons.

### Changed

- **Reporting:**
  - Includes external tools throughout the benchmark tables and figures.
  - Simplifies the reporting code and fixes missing external rows.

## [0.1.12] - 2026-05-04

File encode and decode now reuse temporary block memory. This lowers allocation overhead and exposes optional timing output for both commands.

### Added

- **CLI:**
  - Adds `--verbose-timing` to encode and decode.

### Changed

- **Memory:**
  - Reuses caller-owned scratch storage between blocks instead of creating fresh block arenas.
- **Encoding:**
  - Writes block headers through one fixed buffer rather than many small appends.

## [0.1.11] - 2026-05-04

Block decoding now rejects corrupt arithmetic and decoded-size mismatches instead of silently narrowing values. Compressible raw intensity streams can also use rANS.

### Added

- **Compression:**
  - Tries rANS before storing lossless raw f32 intensity bytes unchanged.

### Fixed

- **Decoder safety:**
  - Rejects scan, retention-time, packing, and decoded-size overflows.
- **Retention time:**
  - Handles the negative-zero to positive-zero edge case without unsigned underflow.

## [0.1.10] - 2026-05-03

The block format and numeric error rules gain their first detailed documentation and checks. The release also tightens the then-current lossless m/z validator.

### Added

- **Format:**
  - Documents block headers, flags, payload layouts, and the rANS frequency table.
- **Validation:**
  - Adds numeric checks for m/z and intensity modes, including extreme values.
- **Build:**
  - Adds the temporary `-Dforce_scalar` development option.

### Changed

- **Validation:**
  - Tightens the former lossless m/z tolerance from `1e-5` Da to `1e-9` Da.

## [0.1.9] - 2026-05-03

The original block module splits into smaller encode, decode, and shared components. Flags, modes, and file behavior stay the same.

### Changed

- **Code organization:**
  - Separates block encoding, decoding, shared types, and the public block surface.

## [0.1.8] - 2026-05-03

Block operations gain clear temporary-memory ownership. Block-local arenas and file-read scratch substantially reduce peak memory without changing output.

### Changed

- **Memory:**
  - Moves temporary block allocations into block-local arenas.
  - Gives Dump V1 file reads one local arena for their temporary I/O state.

## [0.1.7] - 2026-05-03

rANS and FOR decoding do less repeated work, several corrupt-input paths close, and command output becomes portable. The format and modes stay the same.

### Changed

- **Decode performance:**
  - Splits the FOR decode paths and removes repeated checks from the rANS loop.
- **Output:**
  - Uses portable streaming output and handles messages larger than the fixed buffer.

### Fixed

- **Safety:**
  - Removes a double free and rejects arithmetic overflow in metadata and m/z reconstruction.

## [0.1.6] - 2026-05-03

Fixtures move under `test/`, block error paths become stricter, and Dump V1 writing starts using caller-owned allocation.

### Changed

- **Fixtures:**
  - Moves fixtures and adversarial data under `test/`.
- **Ownership:**
  - Makes Dump V1 writing use the caller's allocator.

### Fixed

- **Decoder safety:**
  - Rejects overflow and removes duplicate cleanup in corrupt-data paths.
- **Portability:**
  - Replaces Linux-only standard output calls with Zig I/O.

## [0.1.5] - 2026-03-27

This tagged performance release removes repeated rANS candidate work and combines the per-spectrum m/z analysis pass.

### Changed

- **Performance:**
  - Reuses rANS decisions during decode and analyzes m/z widths in one pass.

## [0.1.4] - 2026-03-26

Encode and decode perform less repeated work without changing the archive format.

### Changed

- **Performance:**
  - Avoids rechecking rejected rANS candidates and streamlines decode work.

## [0.1.3] - 2026-03-25

Order-0 rANS now compresses packed m/z and lossy intensity streams when it clears a caller-selected minimum gain.

### Added

- **Compression:**
  - Adds deterministic 12-bit rANS for m/z and intensity payloads.
  - Adds separate minimum-gain controls for the two streams.
- **Inspection:**
  - Adds per-block byte accounting to JSON inspection output.

## [0.1.2] - 2026-03-24

Split-top-byte coding compresses the high intensity byte separately while retaining the lower three bytes exactly.

### Added

- **Compression:**
  - Adds split-top-byte and raw-intensity block layouts with explicit flags.

## [0.1.1] - 2026-03-23

The first repeatable local correctness gate and release build path arrive alongside automated benchmark comparison.

### Added

- **Verification:**
  - Adds local encode, decode, and validation checks plus frozen-fixture integrity.
- **Benchmarking:**
  - Adds automated comparison with a saved baseline.

### Changed

- **Build:**
  - Fixes the ReleaseFast selection used by the release command.

## [0.1.0] - 2026-03-22

The first tagged codec release introduces Dump V1, the `.mzarc` container, lossless and lossy modes, and the core CLI.

### Added

- **Codec:**
  - Adds delta transforms, FOR packing, block headers, and versioned file metadata.
- **Modes:**
  - Adds lossless coding and configurable log-scale intensity quantization.
- **CLI:**
  - Adds `encode`, `decode`, `inspect`, and `dump-inspect`.
- **Interchange:**
  - Adds the flat Dump V1 spectrum representation and reader.
- **Benchmarking:**
  - Adds the first multi-format comparison tool.

## [0.0.1] - 2026-03-21

The initial prototype bootstraps mzarc as a Zig codec experiment with Python mzML ingestion and a basic block encoder and decoder.

### Added

- **Project:**
  - Adds the Zig build, initial codec skeleton, and mzML-to-dump converter.

[0.6.0]: https://github.com/eneskemalergin/mzarc/releases/tag/v0.6.0
[0.5.0]: https://github.com/eneskemalergin/mzarc/releases/tag/v0.5.0
[0.4.1]: https://github.com/eneskemalergin/mzarc/releases/tag/v0.4.1
[0.4.0]: https://github.com/eneskemalergin/mzarc/releases/tag/v0.4.0
[0.2.0]: https://github.com/eneskemalergin/mzarc/releases/tag/v0.2.0
[0.1.5]: https://github.com/eneskemalergin/mzarc/releases/tag/v0.1.5
[0.1.0]: https://github.com/eneskemalergin/mzarc/releases/tag/v0.1.0
