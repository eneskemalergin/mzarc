# test/fixtures/

Two small mzML files, written by hand, that the tests and `tools/smoke_test.sh` archive and restore. Both have four spectra and one chromatogram, and no index.

`small.mzML` covers:

- 64-bit and 32-bit arrays, zlib and uncompressed;
- array terms given directly and through referenceable parameter groups;
- m/z values out of order, with a tie;
- a spectrum without peaks and a chromatogram;
- retention times in minutes and in seconds, and a spectrum without one.

`edge.mzML` is `small.mzML` with two changes: the intensity array of the first spectrum holds 64-bit integers, the first above 2^53, and its retention time names its unit only by accession.
