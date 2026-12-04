<!-- markdownlint-disable MD033 MD041 -->

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo-readme-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/logo-readme-light.svg">
    <img src="assets/logo-readme-light.svg" alt="mzArc" width="180">
  </picture>
</p>

<p align="center">
  Domain-specific compression for mzML-derived mass spectrometry spectra.<br />
  On the current reference file: 75.55 MiB mzML to a 14.46 MiB lossless archive with an exact retained-field round trip.
</p>

<p align="center">
  <a href="#quick-start"><img src="https://img.shields.io/badge/zig-0.16.0-F7A41D?style=flat-square&amp;logo=zig&amp;logoColor=white" alt="Zig 0.16.0" /></a>
  <a href="#format-and-validation"><img src="https://img.shields.io/badge/status-research%20prototype-C17D10?style=flat-square" alt="Research prototype" /></a>
  <a href="CHANGELOG.md#041---2026-11-23"><img src="https://img.shields.io/badge/version-0.4.1-8B5CF6?style=flat-square" alt="Version 0.4.1" /></a>
  <a href="https://github.com/eneskemalergin/mzarc/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/eneskemalergin/mzarc/ci.yml?event=pull_request&amp;style=flat-square&amp;logo=github&amp;label=CI" alt="CI" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-4B9D6E?style=flat-square" alt="MIT License" /></a>
</p>

<p align="center">
  <a href="CHANGELOG.md"><img src="https://img.shields.io/badge/changelog-CHANGELOG-E05D44?style=flat-square" alt="Changelog" /></a>
  <a href="https://github.com/eneskemalergin/mzarc/blob/main/bench/README.md"><img src="https://img.shields.io/badge/benchmarks-6%20inputs-0066CC?style=flat-square" alt="Benchmarks" /></a>
  <a href="https://github.com/eneskemalergin/mzarc/issues"><img src="https://img.shields.io/badge/issues-GitHub-8B5CF6?style=flat-square" alt="GitHub issues" /></a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/footer-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/footer-light.svg">
    <img src="assets/footer-light.svg" alt="" width="480">
  </picture>
</p>

## What mzarc does

`mzarc` is a research codec for mass spectrometry data. It keeps the CLI natively single-threaded and reads mzML through [zmz](https://github.com/eneskemalergin/zmz), a Zig mzML library. It has two archive paths:

```text
mzML -> mzarc encode -> .mzarc -> mzarc decode -> mzML
mzML -> mzarc dump -> Dump V1 -> mzarc encode -> .mzarc -> mzarc decode -> Dump V1
```

- **mzML documents.** Exact mode restores the source file byte for byte. Lossy mode quantizes spectrum m/z (f64) and intensity arrays and changes nothing else; m/z arrays whose values are f32 stored as f64, as many instruments write them, come back exact: metadata, identifiers, other arrays, chromatograms, and XML text stay as they were, and decode rebuilds `encodedLength`, the index offsets, and `fileChecksum` for the new byte positions. The decoded document carries no marker of the lossy step; only the archive records it, so keep or label lossy outputs yourself. On the 75.55 MiB reference file, exact mode writes 31.77% of the source and lossy mode 20.10%.
- **Dump V1 spectra.** Spectrum-aware transforms and entropy coding compress the fields Dump V1 retains, one active block at a time, with a lossless mode and a controlled lossy intensity mode.

The `.mzarc` 1.0 format remains under development, so no mode is use-ready yet.

## Quick start

mzarc uses Zig 0.16.0 from `PATH`. The first build fetches zmz 0.1.1 and its zipir 0.3.1 dependency by URL and hash; wthecksum `crc32` is vendored in `vendor/crc32`. Building, testing, and running mzarc do not require Python.

```bash
zig build --release=fast
```

Archive an mzML document exactly or lossily, check the archive, then restore it. `inspect` reads the whole archive without writing the document and reports its restored size:

```bash
./zig-out/bin/mzarc encode input.mzML -o input.mzarc
./zig-out/bin/mzarc encode input.mzML -o input.lossy.mzarc --lossy
./zig-out/bin/mzarc inspect input.mzarc
./zig-out/bin/mzarc decode input.mzarc -o restored.mzML
```

Check a lossy mzML round trip peak by peak: each value must be unchanged or carry the documented lossy transform within its bound.

```bash
./zig-out/bin/mzarc decode input.lossy.mzarc -o restored.lossy.mzML
./zig-out/bin/mzarc dump input.mzML -o input.bin
./zig-out/bin/mzarc dump restored.lossy.mzML -o restored.lossy.bin
./zig-out/bin/mzarc validate input.bin restored.lossy.bin --mode=mzml-lossy
```

Convert an mzML file to Dump V1, encode its retained spectra, and inspect the archive:

```bash
./zig-out/bin/mzarc dump input.mzML -o input.bin
./zig-out/bin/mzarc encode input.bin -o input.mzarc
./zig-out/bin/mzarc inspect input.mzarc
```

Decode and validate a lossless round trip:

```bash
./zig-out/bin/mzarc decode input.mzarc -o restored.bin
./zig-out/bin/mzarc validate input.bin restored.bin --mode=lossless
```

The release build installs a stripped ReleaseFast binary for the host architecture's baseline CPU. It retains frame pointers and unwind metadata. Run `zig build` for a native-host Debug binary with symbols.

## Benchmark

The [reference report](https://github.com/eneskemalergin/mzarc/blob/main/benchmark/report.md) measures `15HCD_1.mzML` from PXD075509: 9,001 spectra and 2,668,458 peaks. Each operation has five measured samples after one warmup. Rows marked `[P]` use four workers; mzarc remains single-threaded.

| Representation           | Size      | Relative to original mzML |
| ------------------------ | --------: | ------------------------: |
| Original mzML            | 75.55 MiB |                   100.00% |
| mzarc exact (document)   | 24.00 MiB |                    31.77% |
| mzarc lossy (document)   | 15.18 MiB |                    20.10% |
| Dump V1 retained fields  | 30.78 MiB |                    40.74% |
| mzarc lossless (Dump V1) | 14.46 MiB |                    19.14% |

Against the shared Dump V1 input, mzarc writes a 14.46 MiB artifact, 46.99% of that input and 8.22% smaller than single-threaded xz. It records the fastest single-threaded encode at 217.96 MiB/s. zstd decodes faster, while gzip records lower peak RSS.

On the original document, the exact archive restores every byte at 31.77% of the input, 2.62% larger than single-threaded xz; it encodes at 93.09 MiB/s and decodes at 422.28 MiB/s with at most 1.27 MiB peak RSS. The lossy archive is 36.75% smaller than the exact one. This file's m/z arrays hold f32 values, so they come back exact; the largest intensity error is 0.000643 in `log1p`, against a format-wide limit of 0.005415.

The checking commands read one record or one block at a time: `validate` compares the 30.78 MiB dump with its decoded copy at 0.90 MiB peak RSS, `dump-inspect` reads it at 0.90 MiB, and `inspect` checks every block of the lossless archive at 6.43 MiB.

The timings come from one five-sample run on a busy shared host (the report's run context records the load). Compare methods within the report; the absolute speeds move with host load.

<p align="center">
  <img src="https://raw.githubusercontent.com/eneskemalergin/mzarc/main/benchmark/dump-summary.svg" width="900" alt="Artifact size, throughput, and peak RSS for the Dump V1 comparison" />
  <br /><em>Dump V1 comparison. Lower is better for size and RSS; higher is better for throughput.</em>
</p>

These are measured results from one file, one acquisition shape, and one host, taken under heavy unrelated background load (load average 17.2 at the start, 20.9 at the end). Every tool ran in the same batch, so the comparison stays fair, but most timings carry a wide spread; the report flags each one. It records the commands, tool versions, validation boundaries, direct-child RSS, timing spread, the original-mzML and lossy comparisons, `mzarc dump` ingest, and the checking commands.

## Format and validation

Format 1.0 defines Dump V1, its numeric transforms, every stored field, and the reader rejection rules. The codec is single-threaded, preserves global scan order, and leaves an existing destination unchanged when encode or decode fails. It accepts at most 500,000 spectra and 500,000 blocks. Each block is limited to 128 spectra and 524,288 peaks, with derived payload limits checked before proportional allocation or read. These limits keep the measured 64-bit process below the 64 MiB release ceiling; final supported-host confirmation is still pending.

Lossless mode returns every accepted Dump V1 field with the same bits, including each supported f64 m/z value. Lossy m/z uses a nominal half-step of 0.000001 Da at the default scale, plus normal f64 operation rounding. The validator recomputes that transform and requires the decoded f64 bits to match. Intensity error is checked in `log1p` space; its format-wide limit depends on `--intensity-quant` and is about 0.5430% on `1 + intensity` at the default 16,384 levels. A custom validation level must match the value used for encoding.

Format 1.0 is not use-ready yet. Development archives may need regeneration, and compatibility with earlier development layouts is not promised.

Block checksums use CRC-32/ISO-HDLC from wthecksum `crc32`, a Zig library by the same author, vendored in `vendor/crc32` until its own repository is published. It selects PCLMUL or VEX PCLMUL on x86-64 and the CRC32 or PMULL instructions on AArch64 at run time, and keeps a portable table path. The CI workflow runs the Debug and ReleaseFast gates on Ubuntu (x86-64) and macOS (Apple Silicon). Windows and Linux on Arm are not supported claims.

## Development

Run the focused and combined local gates with Zig 0.16.0:

```bash
zig build test --summary all
zig build ci --release=fast --summary all
```

The combined release gate runs ReleaseFast tests, verifies the frozen fixture, checks `mzarc dump` against a small mzML fixture, exercises adversarial, lossless, and lossy CLI round trips and exact and lossy mzML archives, and checks that damaged archives and inputs are rejected, all against the stripped binary. It does not require Python or local mzML data.

The local comparison needs the peers in the [tool notes](tools/README.md), the plotting environment from `bench/setup.sh`, and a local copy of each mzML input; [bench/README.md](bench/README.md#run-it) gives the commands:

```bash
bash bench/run.sh --samples 5 ~/Github/data/mzml/PXD075509/15HCD_1.mzML
```

Repository responsibilities stay narrow:

```text
src/         Zig codec and CLI
test/        Unit, property, malformed-input, fixture, and CLI data
vendor/      wthecksum crc32, vendored unchanged
tools/       Smoke test and peer-build commands
bench/       Benchmark harness, per-input reports and rows, and summary figures
```

Real-data inputs live outside the repository; the benchmark reads them from `~/Github/data/mzml` unless `MZARC_DATA` names another root.

The Zig source package contains the binary build, its tests, the license, and release notes. Benchmarks, peer binaries, and local development files remain repository-only.

## Roadmap

Current directions include:

- Finish supported-host memory and release checks before declaring `.mzarc` use-ready.
- Broaden correctness, performance, and memory checks across acquisition shapes, file sizes, and supported hosts.
- Keep improving archive size, throughput, and RSS where measurements show a material cost.
- Explore DIA-specific coding and native vendor-format readers when representative data and stable interfaces justify them.

Concurrency remains outside the current product scope.

## References

### Formats and compression

- Martens, L. et al. [mzML -- a community standard for mass spectrometry data](https://doi.org/10.1074/mcp.R110.000133). _Molecular & Cellular Proteomics_.
- Bhamber, R. S. et al. (2020). [mzMLb: a future-proof raw mass spectrometry data format based on standards-compliant mzML and optimized for speed and storage requirements](https://doi.org/10.1021/acs.jproteome.0c00192). _Journal of Proteome Research_.
- Duda, J. (2013). [Asymmetric numeral systems: entropy coding combining speed of Huffman coding with compression rate of arithmetic coding](https://arxiv.org/abs/1311.2540). _arXiv:1311.2540_.
- Giesen, F. (2014). [rANS notes](https://fgiesen.wordpress.com/2014/02/02/rans-notes/) and the [ryg_rans reference implementation](https://github.com/rygorous/ryg_rans).
- [ms-numpress](https://github.com/ms-numpress/ms-numpress) and [MScompress](https://github.com/chrisagrams/mscompress), mass-spectrometry compression peers.

### Data and tooling

- [PXD075509](https://www.ebi.ac.uk/pride/archive/projects/PXD075509), the current reference dataset.
- [Zig](https://ziglang.org), the language used for the codec, CLI, and tests.
- [zmz](https://github.com/eneskemalergin/zmz), the Zig mzML library behind `mzarc dump`.
- [zebrac](https://github.com/eneskemalergin/zebrac), the Linux measurement tool used by the reference report.

## License and acknowledgements

**mzarc is licensed under the MIT License.** See [LICENSE](LICENSE) for the full terms. [`NOTICE`](NOTICE) carries the notices of the software compiled into the executable: zmz (Apache-2.0), zipir (MIT), and Arm's exp and log tables (MIT). Include `LICENSE` and `NOTICE` with source and binary distributions. The logo and separator in `assets/` adapt the Zig logo and are licensed CC BY-SA 4.0; `NOTICE` has the details.

**mzarc stands on the shoulders of giants.** I am building the codec in Zig, but rewriting an idea does not erase where it came from. The list below records the design references and the logic mzarc uses from each. The full bibliography, external dependencies, and benchmark peers remain in [References](#references).

- **[rANS and `ryg_rans`](https://github.com/rygorous/ryg_rans)**
  - **Relationship:** Design reference, not vendored code.
  - **Credit:** Jarek Duda for asymmetric numeral systems and Fabian Giesen for the byte-aligned reference implementation and notes.
  - **Terms:** [`ryg_rans` is released into the public domain](https://github.com/rygorous/ryg_rans/blob/master/LICENSE).
  - **Logic used:** The reverse-order encoder, state update, and byte-renormalization model behind order-0 rANS.
  - **How it is used:** `src/rans.zig` implements a local 32-bit rANS codec with 12-bit frequency precision, its own normalized frequency table and wire layout, and mzarc-specific validation.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/footer-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/footer-light.svg">
    <img src="assets/footer-light.svg" alt="" width="480">
  </picture>
</p>

<p align="center"><sub><em>Ions drift to ground</em><br><em>Folded into bit-packed frames -</em><br><em>The machine breathes light.</em></sub></p>
