#!/usr/bin/env bash

set -euo pipefail

usage() {
    cat <<'EOF'
Usage: tools/smoke_test.sh [options]

Options:
  --fixture FILE   Dump V1 fixture (default: test/fixtures/frozen.bin).
  --mzarc FILE     mzarc binary (default: zig-out/bin/mzarc).
  -h, --help       Show this help.
EOF
}

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fixture="$repo_root/test/fixtures/frozen.bin"
mzarc="$repo_root/zig-out/bin/mzarc"
adversarial="$repo_root/test/adversarial"
mzml_fixture="$repo_root/test/fixtures/small.mzML"
mzml_expected="$repo_root/test/fixtures/small.bin"

while (($#)); do
    case "$1" in
        --fixture)
            fixture=${2:?missing file after --fixture}
            shift 2
            ;;
        --mzarc)
            mzarc=${2:?missing file after --mzarc}
            shift 2
            ;;
        -h|--help)
            usage
            exit
            ;;
        *)
            echo "error: unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [[ ! -x "$mzarc" ]]; then
    echo "error: mzarc executable not found: $mzarc" >&2
    exit 1
fi
if [[ ! -f "$fixture" ]]; then
    echo "error: fixture not found: $fixture" >&2
    exit 1
fi
if [[ ! -d "$adversarial" ]]; then
    echo "error: adversarial corpus not found: $adversarial" >&2
    exit 1
fi
if [[ ! -f "$mzml_fixture" || ! -f "$mzml_expected" ]]; then
    echo "error: mzML fixture not found: $mzml_fixture" >&2
    exit 1
fi

scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/mzarc-smoke.XXXXXX")
cleanup() {
    # The smoke checks write only plain files directly under the scratch directory.
    rm -f -- "$scratch"/*
    rmdir -- "$scratch"
}
trap cleanup EXIT

run_quiet() {
    local label=$1
    shift
    local output

    if output=$("$@" 2>&1); then
        echo "PASS $label"
        return
    fi
    printf '%s\n' "$output" >&2
    echo "FAIL $label" >&2
    return 1
}

run_lossy_validation() {
    local output

    if ! output=$(
        "$mzarc" validate "$fixture" "$scratch/lossy.bin" --mode=lossy 2>&1
    ); then
        printf '%s\n' "$output" >&2
        echo "FAIL lossy validation" >&2
        return 1
    fi
    if [[ $output != *"mz_quantized_values exact"* || $output != *"nominal half-step 0.000001000 Da plus f64 rounding"* || $output != *"intensity_log1p_max_error"* ]]; then
        printf '%s\n' "$output" >&2
        echo "FAIL lossy validation contract" >&2
        return 1
    fi
    echo "PASS lossy validation"

    cp "$scratch/lossy.bin" "$scratch/lossy-invalid.bin"
    printf '\0\0\0\0\0\0\0\0' | dd \
        of="$scratch/lossy-invalid.bin" bs=1 seek=28 count=8 conv=notrunc 2>/dev/null
    if output=$("$mzarc" validate "$fixture" "$scratch/lossy-invalid.bin" --mode=lossy 2>&1); then
        echo "FAIL lossy validation mismatch" >&2
        return 1
    fi
    if [[ $output != *"FAIL mz_quantized_values"*"FAIL mz_max_observed_error "* ]]; then
        printf '%s\n' "$output" >&2
        echo "FAIL lossy validation mismatch result" >&2
        return 1
    fi
    echo "PASS lossy validation mismatch"

    run_quiet 'lossy validation of exact values' "$mzarc" validate "$fixture" "$fixture" --mode=lossy
    # The first m/z of the fixture is an f32, so its lowest byte is zero. One unit up it is
    # neither exact nor on the lossy grid, and no error is smaller.
    cp "$fixture" "$scratch/lossy-invalid.bin"
    printf '\001' | dd of="$scratch/lossy-invalid.bin" bs=1 seek=28 conv=notrunc 2>/dev/null
    expect_rejection 'lossy validation of values off the grid' \
        '*FAIL mz_quantized_values*PASS mz_max_observed_error 0.0000000000* Da*' 'error: ValidationFailed' \
        "$mzarc" validate "$fixture" "$scratch/lossy-invalid.bin" --mode=lossy
}

round_trip() {
    local mode=$1
    shift
    local archive="$scratch/$mode.mzarc"
    local decoded="$scratch/$mode.bin"

    run_quiet "$mode encode" "$mzarc" encode "$fixture" -o "$archive" "$@"
    run_quiet "$mode decode" "$mzarc" decode "$archive" -o "$decoded"
    if [[ $mode == lossy ]]; then
        run_lossy_validation
        run_quiet 'lossy explicit quant validation' \
            "$mzarc" validate "$fixture" "$decoded" --mode=lossy --intensity-quant 16384
    else
        run_quiet "$mode validation" "$mzarc" validate "$fixture" "$decoded" "--mode=$mode"
    fi
}

check_mzml_dump() {
    run_quiet 'mzML dump' "$mzarc" dump "$mzml_fixture" -o "$scratch/small.bin"
    if ! cmp -s "$mzml_expected" "$scratch/small.bin"; then
        echo "FAIL mzML dump bytes" >&2
        return 1
    fi
    echo "PASS mzML dump bytes"

    # Byte 4000 is inside the second spectrum, after the dump has started writing.
    head -c 4000 "$mzml_fixture" >"$scratch/truncated.mzML"
    printf 'keep' >"$scratch/existing.bin"
    expect_rejection 'mzML dump rejects a truncated document' '' 'error: InvalidXml' \
        "$mzarc" dump "$scratch/truncated.mzML" -o "$scratch/existing.bin"
    if [[ $(<"$scratch/existing.bin") != keep ]]; then
        echo "FAIL failed mzML dump replaced its destination" >&2
        return 1
    fi
    echo "PASS truncated mzML dump keeps destination"

    # edge.bin was written by the Pyteomics reference converter from edge.mzML.
    run_quiet 'mzML dump edge fixture' "$mzarc" dump "$repo_root/test/fixtures/edge.mzML" -o "$scratch/edge.bin"
    if ! cmp -s "$repo_root/test/fixtures/edge.bin" "$scratch/edge.bin"; then
        echo "FAIL mzML dump edge fixture bytes" >&2
        return 1
    fi
    echo "PASS mzML dump edge fixture bytes"

    # A malformed charge beside a valid precursor m/z must not change the dump.
    sed 's#unitName="m/z"/></selectedIon>#unitName="m/z"/><cvParam cvRef="MS" accession="MS:1000041" name="charge state" value="2+"/></selectedIon>#' \
        "$mzml_fixture" >"$scratch/bad-charge.mzML"
    if cmp -s "$mzml_fixture" "$scratch/bad-charge.mzML"; then
        echo "FAIL bad-charge fixture was not derived" >&2
        return 1
    fi
    run_quiet 'mzML dump with a malformed charge' "$mzarc" dump "$scratch/bad-charge.mzML" -o "$scratch/bad-charge.bin"
    if ! cmp -s "$mzml_expected" "$scratch/bad-charge.bin"; then
        echo "FAIL malformed charge changed the dump" >&2
        return 1
    fi
    echo "PASS malformed charge keeps the precursor m/z"

    # A finite retention time beyond the f32 range is refused, not written as infinity.
    sed 's#value="95.25"#value="1e39"#' "$mzml_fixture" >"$scratch/huge-rt.mzML"
    if cmp -s "$mzml_fixture" "$scratch/huge-rt.mzML"; then
        echo "FAIL huge-rt fixture was not derived" >&2
        return 1
    fi
    printf 'keep' >"$scratch/existing.bin"
    expect_rejection 'mzML dump rejects a retention time beyond f32' '' 'Overflow' \
        "$mzarc" dump "$scratch/huge-rt.mzML" -o "$scratch/existing.bin"
    if [[ $(<"$scratch/existing.bin") != keep ]]; then
        echo "FAIL rejected mzML dump replaced its destination" >&2
        return 1
    fi
}

# One spectrum of zero-valued peaks; $2 is the m/z width in bytes (8 for f64, 4 for f32).
peak_limit_mzml() {
    local peaks=$1 mz_width=$2 mz_term mz_text intensity_text
    mz_term='MS:1000523" name="64-bit float'
    if ((mz_width == 4)); then mz_term='MS:1000521" name="32-bit float'; fi
    mz_text=$(head -c $((peaks * mz_width)) /dev/zero | base64 | tr -d '\n')
    intensity_text=$(head -c $((peaks * 4)) /dev/zero | base64 | tr -d '\n')
    printf '<?xml version="1.0" encoding="utf-8"?>\n<mzML xmlns="http://psi.hupo.org/ms/mzml" version="1.1.0"><run id="r"><spectrumList count="1"><spectrum index="0" id="scan=1" defaultArrayLength="%d"><cvParam cvRef="MS" accession="MS:1000511" name="ms level" value="1"/><binaryDataArrayList count="2"><binaryDataArray encodedLength="%d"><cvParam cvRef="MS" accession="%s"/><cvParam cvRef="MS" accession="MS:1000576" name="no compression"/><cvParam cvRef="MS" accession="MS:1000514" name="m/z array"/><binary>%s</binary></binaryDataArray><binaryDataArray encodedLength="%d"><cvParam cvRef="MS" accession="MS:1000521" name="32-bit float"/><cvParam cvRef="MS" accession="MS:1000576" name="no compression"/><cvParam cvRef="MS" accession="MS:1000515" name="intensity array"/><binary>%s</binary></binaryDataArray></binaryDataArrayList></spectrum></spectrumList></run></mzML>\n' \
        "$peaks" "${#mz_text}" "$mz_term" "$mz_text" "${#intensity_text}" "$intensity_text"
}

check_mzml_dump_peak_limit() {
    local limit=524288 entry width error
    peak_limit_mzml "$limit" 8 >"$scratch/limit.mzML"
    run_quiet 'mzML dump at the peak limit' "$mzarc" dump "$scratch/limit.mzML" -o "$scratch/limit.bin"
    if (($(wc -c <"$scratch/limit.bin") != 28 + 12 * limit)); then
        echo "FAIL mzML dump at the peak limit size" >&2
        return 1
    fi
    # The m/z array's bytes stop the 64-bit case first, the peak count the 32-bit one.
    for entry in '8 LimitExceeded' '4 BlockResourceLimit'; do
        read -r width error <<<"$entry"
        peak_limit_mzml $((limit + 1)) "$width" >"$scratch/over.mzML"
        printf 'keep' >"$scratch/existing.bin"
        expect_rejection "mzML dump rejects one peak over the limit with $((width * 8))-bit m/z" '' "error: $error" \
            "$mzarc" dump "$scratch/over.mzML" -o "$scratch/existing.bin"
        if [[ $(<"$scratch/existing.bin") != keep ]]; then
            echo "FAIL over-limit mzML dump replaced its destination" >&2
            return 1
        fi
    done
    echo "PASS over-limit mzML dump keeps destination"
}

check_dump_inspect_median() {
    local output
    output=$("$mzarc" dump-inspect "$fixture" 2>&1)
    # The frozen fixture has 1,000 spectra; the mean of the two middle peak counts is 66.5.
    if [[ $output != *"median peaks per spectrum: 66.5"* ]]; then
        printf '%s\n' "$output" >&2
        echo "FAIL dump-inspect median" >&2
        return 1
    fi
    echo "PASS dump-inspect median"
}

check_mzml_archives() {
    local source_counts output_counts output
    run_quiet 'mzML exact encode' "$mzarc" encode "$mzml_fixture" -o "$scratch/exact.mzarc"
    run_quiet 'mzML exact decode' "$mzarc" decode "$scratch/exact.mzarc" -o "$scratch/exact.mzML"
    if ! cmp -s "$mzml_fixture" "$scratch/exact.mzML"; then
        echo "FAIL mzML exact round trip bytes" >&2
        return 1
    fi
    echo "PASS mzML exact round trip bytes"

    run_quiet 'mzML lossy encode' "$mzarc" encode "$mzml_fixture" -o "$scratch/lossy-doc.mzarc" --lossy
    run_quiet 'mzML lossy decode' "$mzarc" decode "$scratch/lossy-doc.mzarc" -o "$scratch/lossy.mzML"
    source_counts=$("$mzarc" dump "$mzml_fixture" -o "$scratch/source-dump.bin" | grep -E '^(spectra|total peaks|ms1 count|ms2 count):')
    output_counts=$("$mzarc" dump "$scratch/lossy.mzML" -o "$scratch/lossy-dump.bin" | grep -E '^(spectra|total peaks|ms1 count|ms2 count):')
    if [[ $source_counts != "$output_counts" ]]; then
        echo "FAIL mzML lossy round trip counts" >&2
        return 1
    fi
    echo "PASS mzML lossy round trip counts"

    run_quiet 'mzML lossy bounds validation' \
        "$mzarc" validate "$scratch/source-dump.bin" "$scratch/lossy-dump.bin" --mode=mzml-lossy
    cp "$scratch/lossy-dump.bin" "$scratch/lossy-dump-invalid.bin"
    # Byte 28 is the first m/z of the first spectrum; zero is neither the source value nor its quantization.
    printf '\0\0\0\0\0\0\0\0' | dd \
        of="$scratch/lossy-dump-invalid.bin" bs=1 seek=28 count=8 conv=notrunc 2>/dev/null
    expect_rejection 'mzML lossy bounds validation rejects a changed m/z' '*FAIL mz_quantized_values*FAIL mz_max_observed_error *' 'error: ValidationFailed' \
        "$mzarc" validate "$scratch/source-dump.bin" "$scratch/lossy-dump-invalid.bin" --mode=mzml-lossy
    expect_rejection 'mzML lossy bounds validation rejects --intensity-quant' '' 'error: InvalidArguments' \
        "$mzarc" validate "$scratch/source-dump.bin" "$scratch/lossy-dump.bin" --mode=mzml-lossy --intensity-quant 4096

    output=$("$mzarc" inspect "$scratch/lossy-doc.mzarc" 2>&1)
    if [[ $output != *"kind: source document"* || $output != *"mode: lossy"* ||
        $output$'\n' != *$'\n'"document bytes: $(wc -c <"$scratch/lossy.mzML" | tr -d ' ')"$'\n'* ]]; then
        printf '%s\n' "$output" >&2
        echo "FAIL mzML archive inspect" >&2
        return 1
    fi
    echo "PASS mzML archive inspect"
    # Inspect restores the whole stream, so a cut archive fails as it does in decode.
    head -c $(($(wc -c <"$scratch/lossy-doc.mzarc") - 9)) "$scratch/lossy-doc.mzarc" >"$scratch/cut-doc.mzarc"
    expect_rejection 'mzML archive inspect rejects a truncated archive' '' 'TruncatedInput' \
        "$mzarc" inspect "$scratch/cut-doc.mzarc"

    # A lossy encode names the array it cannot decode, in the words `dump` uses.
    sed 's/scan=11" defaultArrayLength="3"/scan=11" defaultArrayLength="4"/' "$mzml_fixture" >"$scratch/bad-length.mzML"
    local place='spectrum_ordinal=0; array_position=0; expected=32; actual=24; unit=bytes'
    expect_rejection 'mzML dump names an array of the wrong length' '' "$place" \
        "$mzarc" dump "$scratch/bad-length.mzML" -o "$scratch/rejected.bin"
    expect_rejection 'mzML lossy encode names an array of the wrong length' '' "$place" \
        "$mzarc" encode "$scratch/bad-length.mzML" -o "$scratch/rejected.mzarc" --lossy
    # A spectrum inside the array does not change where the array is.
    sed 's|<binary>|<spectrum id="inner"><binary>|; s|</binary>|</binary></spectrum>|' \
        "$scratch/bad-length.mzML" >"$scratch/nested.mzML"
    expect_rejection 'mzML lossy encode names an array that holds a spectrum' '' "$place" \
        "$mzarc" encode "$scratch/nested.mzML" -o "$scratch/rejected.mzarc" --lossy

    expect_rejection 'mzML encode rejects Dump V1 options' '' '--intensity-quant does not apply to mzML input' \
        "$mzarc" encode "$mzml_fixture" -o "$scratch/rejected.mzarc" --intensity-quant 4096
}

check_inspect_json_path() {
    local quoted="$scratch/a\"b.mzarc" output escaped
    escaped=${quoted//\"/\\\"}
    run_quiet 'inspect json fixture encode' "$mzarc" encode "$fixture" -o "$quoted"
    output=$("$mzarc" inspect "$quoted" --json 2>&1)
    if [[ $output != *"\"file\": \"$escaped\""* ]]; then
        printf '%s\n' "$output" >&2
        echo "FAIL inspect json escapes the path" >&2
        return 1
    fi
    run_quiet 'inspect json mzML encode' "$mzarc" encode "$mzml_fixture" -o "$quoted"
    output=$("$mzarc" inspect "$quoted" --json 2>&1)
    if [[ $output != *"\"file\":\"$escaped\""* ]]; then
        printf '%s\n' "$output" >&2
        echo "FAIL inspect json escapes the mzML archive path" >&2
        return 1
    fi
    echo "PASS inspect json escapes the path"
}

check_output_is_input() {
    local copy="$scratch/same.mzML" archive="$scratch/same.mzarc" link="$scratch/same-link.mzML"
    cp "$mzml_fixture" "$copy"
    ln -s "$copy" "$link"
    "$mzarc" encode "$mzml_fixture" -o "$archive" >/dev/null
    cp "$archive" "$scratch/same-before.mzarc"
    local -a cases=(
        "encode|$copy|$copy|--lossy"
        "encode|$copy|$scratch/./same.mzML|"
        "encode|$copy|$link|"
        "dump|$copy|$copy|"
        "decode|$archive|$archive|"
    )
    local entry command input output flag
    for entry in "${cases[@]}"; do
        IFS='|' read -r command input output flag <<<"$entry"
        expect_rejection "$command${flag:+ $flag} refuses its input as the output: ${output#"$scratch/"}" '' 'error: OutputIsInput' \
            "$mzarc" "$command" "$input" -o "$output" ${flag:+"$flag"}
    done
    if ! cmp -s "$mzml_fixture" "$copy" || ! cmp -s "$scratch/same-before.mzarc" "$archive"; then
        echo "FAIL a refused same-path command changed its input" >&2
        return 1
    fi
    echo "PASS a refused command leaves its input unchanged"
}

# Runs a command under a 24 MiB address-space limit.
bounded() {
    (ulimit -v 24576 && "$@")
}

# validate, dump-inspect, and inspect hold one record or block at a time, so they still read a
# dump of 24 fixture copies and its archive under the limit; reading either whole cannot. Only
# Linux enforces the limit, so other hosts skip the check.
check_bounded_memory() {
    local copy
    if [[ $(uname -s) != Linux ]]; then
        echo "SKIP bounded memory (the address-space limit needs Linux)"
        return
    fi
    for copy in $(seq 24); do cat "$fixture"; done >"$scratch/large.bin"
    "$mzarc" encode "$scratch/large.bin" -o "$scratch/large.mzarc" >/dev/null
    run_quiet 'bounded validate' bounded "$mzarc" validate "$scratch/large.bin" "$scratch/large.bin" --mode=lossless
    run_quiet 'bounded dump-inspect' bounded "$mzarc" dump-inspect "$scratch/large.bin"
    run_quiet 'bounded inspect' bounded "$mzarc" inspect "$scratch/large.mzarc" --blocks
    rm -f -- "$scratch/large.bin" "$scratch/large.mzarc"
}

# Runs a command that must fail; checks its stdout and stderr separately.
expect_rejection() {
    local label=$1 stdout_pattern=$2 stderr_pattern=$3
    shift 3
    if "$@" >"$scratch/rejection.out" 2>"$scratch/rejection.err"; then
        echo "FAIL $label accepted" >&2
        return 1
    fi
    if [[ $(<"$scratch/rejection.out") != $stdout_pattern || $(<"$scratch/rejection.err") != *"$stderr_pattern"* ]]; then
        cat "$scratch/rejection.out" "$scratch/rejection.err" >&2
        echo "FAIL $label output" >&2
        return 1
    fi
    echo "PASS $label"
}

check_rejections() {
    local size
    size=$(wc -c <"$fixture")
    head -c $((size - 1)) "$fixture" >"$scratch/short.bin"
    "$mzarc" encode "$fixture" -o "$scratch/fixture.mzarc" >/dev/null
    head -c 5000 "$scratch/fixture.mzarc" >"$scratch/short.mzarc"
    expect_rejection 'validate spectrum count mismatch' 'FAIL spectrum_count expected=*' 'ValidationFailed' \
        "$mzarc" validate "$mzml_expected" "$fixture" --mode=lossless
    expect_rejection 'validate truncated second dump' '' 'UnexpectedEndOfStream' \
        "$mzarc" validate "$fixture" "$scratch/short.bin" --mode=lossless
    expect_rejection 'dump-inspect truncated dump' '' 'UnexpectedEndOfStream' \
        "$mzarc" dump-inspect "$scratch/short.bin"
    expect_rejection 'inspect truncated archive' '' 'UnexpectedEndOfStream' \
        "$mzarc" inspect "$scratch/short.mzarc"
    # Byte 52 is in the first block's header, after the file header: the lowest byte of its
    # earliest retention time.
    "$mzarc" encode "$mzml_expected" -o "$scratch/header.mzarc" --lossy >/dev/null
    printf '\041' | dd of="$scratch/header.mzarc" bs=1 seek=52 conv=notrunc 2>/dev/null
    expect_rejection 'inspect rejects a changed block header' '' 'error: ChecksumMismatch' \
        "$mzarc" inspect "$scratch/header.mzarc"
    expect_rejection 'decode rejects a changed block header' '' 'error: ChecksumMismatch' \
        "$mzarc" decode "$scratch/header.mzarc" -o "$scratch/rejected.bin"
    # Every argument must be one the command reads, given once, so none changes the output silently.
    expect_rejection 'encode rejects an unknown option' '' 'unexpected argument --lossyy' \
        "$mzarc" encode "$fixture" -o "$scratch/rejected.mzarc" --lossyy
    expect_rejection 'encode rejects --intensity-quant without --lossy' '' 'applies only with --lossy' \
        "$mzarc" encode "$fixture" -o "$scratch/rejected.mzarc" --intensity-quant 4096
    expect_rejection 'encode rejects a repeated output' '' '-o is given more than once' \
        "$mzarc" encode "$fixture" -o "$scratch/rejected.mzarc" -o "$scratch/other.mzarc"
    expect_rejection 'inspect rejects --json with --blocks' '' 'no JSON form' \
        "$mzarc" inspect "$scratch/fixture.mzarc" --json --blocks
    expect_rejection 'validate-adversarial rejects a directory without dumps' 'FAIL no .bin files*' 'ValidationFailed' \
        "$mzarc" validate-adversarial "$repo_root/src"
    if [[ -e $scratch/rejected.mzarc || -e $scratch/other.mzarc || -e $scratch/rejected.bin ]]; then
        echo "FAIL a rejected command wrote an output" >&2
        return 1
    fi
}

run_quiet 'help' "$mzarc" --help
check_dump_inspect_median
check_mzml_dump
check_mzml_dump_peak_limit
check_mzml_archives
check_inspect_json_path
check_output_is_input
check_rejections
check_bounded_memory
run_quiet 'adversarial lossless round trips' "$mzarc" validate-adversarial "$adversarial"
round_trip lossless
round_trip lossy --lossy
