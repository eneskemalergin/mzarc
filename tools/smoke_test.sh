#!/usr/bin/env bash

set -euo pipefail

usage() {
    cat <<'EOF'
Usage: tools/smoke_test.sh [options]

Options:
  --mzarc FILE     mzarc binary (default: zig-out/bin/mzarc).
  -h, --help       Show this help.
EOF
}

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
mzarc="$repo_root/zig-out/bin/mzarc"
small="$repo_root/test/fixtures/small.mzML"
edge="$repo_root/test/fixtures/edge.mzML"

while (($#)); do
    case "$1" in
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

scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/mzarc-smoke.XXXXXX")
cleanup() {
    # The smoke checks write only plain files directly under the scratch directory.
    rm -f -- "${scratch:?}"/*
    rmdir -- "${scratch:?}"
}
trap cleanup EXIT

run_quiet() {
    local label=$1 output
    shift
    if output=$("$@" 2>&1); then
        echo "PASS $label"
        return
    fi
    printf '%s\n' "$output" >&2
    echo "FAIL $label" >&2
    return 1
}

# Runs a command that must succeed and print a line for each pattern: LABEL PATTERN... -- COMMAND...
run_printing() {
    local label=$1 output pattern
    local -a patterns=()
    shift
    while [[ $1 != -- ]]; do
        patterns+=("$1")
        shift
    done
    shift
    if ! output=$("$@" 2>&1); then
        printf '%s\n' "$output" >&2
        echo "FAIL $label" >&2
        return 1
    fi
    for pattern in "${patterns[@]}"; do
        if [[ $'\n'$output$'\n' != *$'\n'$pattern$'\n'* ]]; then
            printf '%s\n' "$output" >&2
            echo "FAIL $label does not print: $pattern" >&2
            return 1
        fi
    done
    echo "PASS $label"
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

expect_same() {
    if ! cmp -s "$2" "$3"; then
        echo "FAIL $1" >&2
        return 1
    fi
    echo "PASS $1"
}

check_exact() {
    local name file
    for file in "$small" "$edge" "$repo_root/tools/smoke_test.sh"; do
        name=$(basename "$file" .mzML)
        run_quiet "$name exact encode" "$mzarc" encode "$file" -o "$scratch/$name.mzarc"
        run_quiet "$name exact decode" "$mzarc" decode "$scratch/$name.mzarc" -o "$scratch/$name.out"
        expect_same "$name exact archive restores the file" "$file" "$scratch/$name.out"
    done
    run_printing 'exact inspect' 'mode: exact' "document bytes: $(wc -c <"$small" | tr -d ' ')" -- \
        "$mzarc" inspect "$scratch/small.mzarc"
}

check_lossy() {
    run_printing 'lossy encode' 'mode: lossy' -- "$mzarc" encode "$small" -o "$scratch/lossy.mzarc" --lossy
    run_quiet 'lossy decode' "$mzarc" decode "$scratch/lossy.mzarc" -o "$scratch/lossy.mzML"
    run_printing 'lossy inspect' 'mode: lossy' "document bytes: $(wc -c <"$scratch/lossy.mzML" | tr -d ' ')" -- \
        "$mzarc" inspect "$scratch/lossy.mzarc"
}

check_damage() {
    head -c $(($(wc -c <"$scratch/lossy.mzarc") - 9)) "$scratch/lossy.mzarc" >"$scratch/cut.mzarc"
    expect_rejection 'inspect rejects a truncated lossy archive' '' 'TruncatedInput' "$mzarc" inspect "$scratch/cut.mzarc"
    head -c $(($(wc -c <"$scratch/small.mzarc") - 9)) "$scratch/small.mzarc" >"$scratch/cut.mzarc"
    printf 'keep' >"$scratch/kept"
    expect_rejection 'decode rejects a truncated exact archive' '' 'error: ' "$mzarc" decode "$scratch/cut.mzarc" -o "$scratch/kept"
    if [[ $(<"$scratch/kept") != keep ]]; then
        echo 'FAIL a failed decode replaced its destination' >&2
        return 1
    fi
    echo 'PASS a failed decode keeps its destination'
    # The header of an archive that held a dump of spectra, as versions up to 0.5.0 wrote them.
    { printf 'MZAR\001\000\000\000\007\000\000\000'; head -c 20 /dev/zero; } >"$scratch/dump.mzarc"
    expect_rejection 'decode names an archive of an earlier version' '' 'error: ArchiveFromEarlierVersion' \
        "$mzarc" decode "$scratch/dump.mzarc" -o "$scratch/rejected"

    # A lossy encode names the array it cannot decode.
    sed 's/scan=11" defaultArrayLength="3"/scan=11" defaultArrayLength="4"/' "$small" >"$scratch/bad-length.mzML"
    local place='spectrum_ordinal=0; array_position=0; expected=32; actual=24; unit=bytes'
    expect_rejection 'lossy encode names an array of the wrong length' '' "$place" \
        "$mzarc" encode "$scratch/bad-length.mzML" -o "$scratch/rejected" --lossy
    # A spectrum inside the array does not change where the array is.
    sed 's|<binary>|<spectrum id="inner"><binary>|; s|</binary>|</binary></spectrum>|' "$scratch/bad-length.mzML" >"$scratch/nested.mzML"
    expect_rejection 'lossy encode names an array that holds a spectrum' '' "$place" \
        "$mzarc" encode "$scratch/nested.mzML" -o "$scratch/rejected" --lossy
}

check_json_path() {
    local quoted="$scratch/a\"b.mzarc" output escaped
    escaped=${quoted//\"/\\\"}
    cp "$scratch/small.mzarc" "$quoted"
    output=$("$mzarc" inspect "$quoted" --json 2>&1)
    if [[ $output != *"\"file\":\"$escaped\""* ]]; then
        printf '%s\n' "$output" >&2
        echo 'FAIL inspect json escapes the path' >&2
        return 1
    fi
    echo 'PASS inspect json escapes the path'
}

check_output_is_input() {
    local copy="$scratch/same.mzML" archive="$scratch/same.mzarc" link="$scratch/same-link.mzML"
    cp "$small" "$copy"
    ln -s "$copy" "$link"
    cp "$scratch/small.mzarc" "$archive"
    local -a cases=(
        "encode|$copy|$copy|--lossy"
        "encode|$copy|$scratch/./same.mzML|"
        "encode|$copy|$link|"
        "decode|$archive|$archive|"
    )
    local entry command input output flag
    for entry in "${cases[@]}"; do
        IFS='|' read -r command input output flag <<<"$entry"
        expect_rejection "$command${flag:+ $flag} refuses its input as the output: ${output#"$scratch/"}" '' 'error: OutputIsInput' \
            "$mzarc" "$command" "$input" -o "$output" ${flag:+"$flag"}
    done
    expect_same 'a refused encode leaves its input unchanged' "$small" "$copy"
    expect_same 'a refused decode leaves its input unchanged' "$scratch/small.mzarc" "$archive"
}

check_arguments() {
    expect_rejection 'encode rejects an unknown option' '' 'unexpected argument --lossyy' \
        "$mzarc" encode "$small" -o "$scratch/rejected" --lossyy
    expect_rejection 'encode rejects a repeated output' '' '-o is given more than once' \
        "$mzarc" encode "$small" -o "$scratch/rejected" -o "$scratch/rejected"
    expect_rejection 'encode rejects an option of another command' '' '--json does not apply to this command' \
        "$mzarc" encode "$small" -o "$scratch/rejected" --json
    expect_rejection 'encode needs an output' '' 'an output path is required' "$mzarc" encode "$small"
    expect_rejection 'an unknown command' '' 'InvalidArguments' "$mzarc" dump "$small" -o "$scratch/rejected"
    if [[ -e $scratch/rejected ]]; then
        echo 'FAIL a rejected command wrote an output' >&2
        return 1
    fi
    echo 'PASS a rejected command writes no output'
}

# Runs a command under a 24 MiB address-space limit.
bounded() {
    (ulimit -v 24576 && "$@")
}

# Every command holds one block or one spectrum at a time, so a file larger than the limit passes
# through each of them. Only Linux enforces the limit, so other hosts skip the check.
check_bounded_memory() {
    local file="$scratch/large.mzML"
    if [[ $(uname -s) != Linux ]]; then
        echo 'SKIP bounded memory (the address-space limit needs Linux)'
        return
    fi
    awk '/<spectrum index="0"/ { copying = 1 }
        copying { block = block $0 "\n" }
        !copying { print }
        /<\/spectrum>/ && copying { copying = 0; for (i = 0; i < 24000; i++) printf "%s", block }' "$small" >"$file"
    run_quiet 'bounded encode' bounded "$mzarc" encode "$file" -o "$scratch/large.mzarc"
    run_quiet 'bounded inspect' bounded "$mzarc" inspect "$scratch/large.mzarc"
    run_quiet 'bounded decode' bounded "$mzarc" decode "$scratch/large.mzarc" -o "$scratch/large.out"
    expect_same 'bounded exact archive restores the file' "$file" "$scratch/large.out"
    run_quiet 'bounded lossy encode' bounded "$mzarc" encode "$file" -o "$scratch/large.mzarc" --lossy
    run_quiet 'bounded lossy decode' bounded "$mzarc" decode "$scratch/large.mzarc" -o "$scratch/large.out"
}

run_quiet 'help' "$mzarc" --help
check_exact
check_lossy
check_damage
check_json_path
check_output_is_input
check_arguments
check_bounded_memory
