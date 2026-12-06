#!/usr/bin/env bash

set -euo pipefail

usage() {
    cat <<'EOF'
Usage: bench/run.sh [options] input.mzML
       bench/run.sh --check

Options:
  --output DIR    New result directory, under tmp/bench/runs by default. It is
                  named DIR.partial until the run finishes.
  --threads N     Fixed parallel worker count (default: 4).
  --samples N     Exact zebrac sample count per operation, 1 to 10000 (default: 5).
  --sanity        Label parser-example output as a sanity check.
  --check         Run the focused local harness checks.
  -h, --help      Show this help.

Environment:
  MZARC_DATA      Local data root (default: ~/Github/data/mzml).
EOF
}

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
data_root=${MZARC_DATA:-$HOME/Github/data/mzml}

# Removes a scratch tree this script created without a recursive delete: plain files at most
# three levels deep, then the emptied directories. rmdir refuses anything left unexpected.
remove_scratch() {
    local root=$1 entry
    if [[ -z "$root" || ! -d "$root" ]]; then
        return 0
    fi
    for entry in "$root"/*/*/* "$root"/*/* "$root"/*; do
        if [[ -f "$entry" || -L "$entry" ]]; then
            rm -f -- "$entry"
        fi
    done
    for entry in "$root"/*/*/ "$root"/*/; do
        if [[ -d "$entry" ]]; then
            rmdir -- "$entry"
        fi
    done
    rmdir -- "$root"
}

run_checks() {
    local self="$repo_root/bench/run.sh"
    local tiny="$data_root/examples/tiny.pwiz.1.1.mzML"
    local output report_text rows real_cmp
    benchmark_check_root=$(mktemp -d "${TMPDIR:-/var/tmp}/mzarc-benchmark-check.XXXXXX")
    trap 'remove_scratch "${benchmark_check_root:-}"' EXIT

    unset MZARC_BENCH_CHECKING MZARC_BENCH_ZEBRAC MZARC_BENCH_MSCOMPRESS

    fail() {
        echo "FAIL benchmark check: $1" >&2
        exit 1
    }

    expect_failure() {
        local label=$1
        local expected=$2
        shift 2

        if output=$("$@" 2>&1); then
            fail "$label accepted an invalid run"
        fi
        if [[ "$output" != *"$expected"* ]]; then
            printf '%s\n' "$output" >&2
            fail "$label returned the wrong diagnostic"
        fi
        echo "PASS benchmark check: $label"
    }

    [[ -f "$tiny" ]] || fail "missing parser fixture: $tiny"
    expect_failure 'missing input' 'Usage:' bash "$self"
    expect_failure 'unknown option' 'unknown option' bash "$self" --unknown
    expect_failure 'multiple inputs' 'only one mzML input' bash "$self" "$tiny" "$tiny"
    expect_failure 'invalid thread count' '--threads must be a positive integer' \
        bash "$self" --threads 0 --sanity "$tiny"
    expect_failure 'excessive sample count' "10000-sample cap" \
        bash "$self" --samples 10001 --sanity "$tiny"
    expect_failure 'parser fixture benchmark' 'parser examples are sanity inputs' \
        bash "$self" "$tiny"

    mkdir "$benchmark_check_root/existing"
    printf 'keep\n' >"$benchmark_check_root/existing/sentinel"
    expect_failure 'existing output directory' 'output already exists' \
        bash "$self" --sanity --samples 1 \
        --output "$benchmark_check_root/existing" "$tiny"
    [[ $(<"$benchmark_check_root/existing/sentinel") == keep ]] || \
        fail 'existing output directory was modified'

    expect_failure 'missing MScompress' "$benchmark_check_root/missing-mscompress" \
        env MZARC_BENCH_CHECKING=true \
        MZARC_BENCH_MSCOMPRESS="$benchmark_check_root/missing-mscompress" \
        bash "$self" --sanity --samples 1 \
        --output "$benchmark_check_root/missing-tool" "$tiny"
    [[ ! -e "$benchmark_check_root/missing-tool" ]] || \
        fail 'missing tool created output'

    mkdir "$benchmark_check_root/fake"
    cat >"$benchmark_check_root/fake/zebrac" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${1:-} == --version ]]; then
    echo 'zebrac 0.6.2'
    exit 0
fi
json=""
while (($#)); do
    if [[ $1 == --json ]]; then
        json=$2
        shift 2
    else
        shift
    fi
done
[[ -n "$json" ]]
printf '{}\n' >"$json"
EOF
    chmod +x "$benchmark_check_root/fake/zebrac"
    expect_failure 'malformed zebrac result' 'invalid zebrac result' \
        env MZARC_BENCH_CHECKING=true \
        MZARC_BENCH_ZEBRAC="$benchmark_check_root/fake/zebrac" \
        bash "$self" --sanity --samples 1 \
        --output "$benchmark_check_root/malformed" "$tiny"
    [[ ! -e "$benchmark_check_root/malformed" && -d "$benchmark_check_root/malformed.partial" ]] || \
        fail 'a stopped run did not keep its partial name'
    [[ ! -e "$benchmark_check_root/malformed.partial/report.md" ]] || \
        fail 'malformed zebrac result produced a report'

    # A benchmark takes zebrac from PATH, refuses another version, and ignores the replaced tools.
    mkdir "$benchmark_check_root/other-zebrac"
    printf '#!/usr/bin/env bash\necho "zebrac 0.6.3"\n' >"$benchmark_check_root/other-zebrac/zebrac"
    chmod +x "$benchmark_check_root/other-zebrac/zebrac"
    expect_failure 'other zebrac version' 'zebrac 0.6.2 is required, found: zebrac 0.6.3' \
        env PATH="$benchmark_check_root/other-zebrac:$PATH" MZARC_BENCH_CHECKING=true \
        MZARC_BENCH_MSCOMPRESS="$benchmark_check_root/missing-mscompress" \
        bash "$self" --samples 1 \
        --output "$benchmark_check_root/other" "$repo_root/test/fixtures/small.mzML"

    # The fake cmp gets its own PATH entry; the fake zebrac above must not shadow the real one.
    real_cmp=$(command -v cmp) || fail 'cmp is unavailable'
    mkdir "$benchmark_check_root/fake-cmp"
    cat >"$benchmark_check_root/fake-cmp/cmp" <<EOF
#!/usr/bin/env bash
if [[ \$# -eq 2 && \$1 == */source.mzML && \$2 == */gzip/source ]]; then
    echo 'injected byte mismatch' >&2
    exit 1
fi
exec "$real_cmp" "\$@"
EOF
    chmod +x "$benchmark_check_root/fake-cmp/cmp"
    expect_failure 'failed peer validation' 'injected byte mismatch' \
        env PATH="$benchmark_check_root/fake-cmp:$PATH" \
        bash "$self" --sanity --samples 1 \
        --output "$benchmark_check_root/validation" "$tiny"
    [[ ! -e "$benchmark_check_root/validation" && ! -e "$benchmark_check_root/validation.partial/report.md" ]] || \
        fail 'failed validation produced a report'

    if ! output=$(bash "$self" --sanity --samples 1 \
        --output "$benchmark_check_root/success/" "$tiny" 2>&1); then
        printf '%s\n' "$output" >&2
        fail 'complete sanity run'
    fi
    [[ -f "$benchmark_check_root/success/report.md" ]] || \
        fail 'sanity run did not produce a report'
    report_text=$(<"$benchmark_check_root/success/report.md")
    for expected in '# Harness sanity check' 'not benchmark evidence' \
        '## Whole document, byte exact' '## Spectra only' '## Lossy archives' '## Steps of the spectra path' \
        '| mzarc exact ' '| mzarc spectra ' '| MScompress -t1 ' '[P]' 'byte exact' \
        'mzML lossy bounds' 'Dump V1 lossy bounds' 'reference dump' '| IQR ' 'Load average'; do
        [[ "$report_text" == *"$expected"* ]] || \
            fail "report is missing: $expected"
    done
    shopt -s nullglob
    local json_files=("$benchmark_check_root/success/zebrac/"*.json)
    shopt -u nullglob
    ((${#json_files[@]} == 30)) || fail 'sanity run did not retain 30 zebrac results'
    [[ ! -e "$benchmark_check_root/success/figures" ]] || fail 'sanity run drew figures'
    rows=$(wc -l <"$benchmark_check_root/success/exact.tsv")
    ((rows == 8)) || fail 'sanity run did not retain eight byte-exact rows'
    rows=$(wc -l <"$benchmark_check_root/success/spectra.tsv")
    ((rows == 3)) || fail 'sanity run did not retain three spectra-only rows'
    rows=$(wc -l <"$benchmark_check_root/success/lossy.tsv")
    ((rows == 2)) || fail 'sanity run did not retain two lossy rows'
    rows=$(wc -l <"$benchmark_check_root/success/lossy-errors.tsv")
    ((rows == 2)) || fail 'sanity run did not retain two lossy error rows'
    rows=$(wc -l <"$benchmark_check_root/success/steps.tsv")
    ((rows == 6)) || fail 'sanity run did not retain six step rows'
    rows=$(wc -l <"$benchmark_check_root/success/context.tsv")
    ((rows > 20)) || fail 'sanity run did not retain its run context'
    echo 'PASS benchmark check: complete sanity run'

    # A peer whose decoded document fails the check is reported as not measured; the run finishes.
    mkdir "$benchmark_check_root/fake-mscompress"
    cat >"$benchmark_check_root/fake-mscompress/mscompress" <<'FAKE'
#!/usr/bin/env bash
if [[ $1 == --json ]]; then
    printf '{"version":"0.0.0"}\n'
    exit 0
fi
printf '<mzML><binary>\n' >"$4"
FAKE
    chmod +x "$benchmark_check_root/fake-mscompress/mscompress"
    if ! output=$(env MZARC_BENCH_CHECKING=true \
        MZARC_BENCH_MSCOMPRESS="$benchmark_check_root/fake-mscompress/mscompress" \
        bash "$self" --sanity --samples 1 --output "$benchmark_check_root/peer-failure" "$tiny" 2>&1); then
        printf '%s\n' "$output" >&2
        fail 'run with a failing peer'
    fi
    report_text=$(<"$benchmark_check_root/peer-failure/report.md")
    [[ "$report_text" == *'Not measured'* && "$report_text" == *'`MScompress -t1`: its decoded mzML does not parse'* ]] || \
        fail 'report does not list the failing peer'
    rows=$(wc -l <"$benchmark_check_root/peer-failure/failures.tsv")
    ((rows == 2)) || fail 'run did not record both MScompress failures'
    echo 'PASS benchmark check: failing peer reported as not measured'
}

if [[ ${1:-} == --check ]]; then
    (($# == 1)) || {
        usage >&2
        exit 1
    }
    run_checks
    exit 0
fi

threads=4
samples=5
output_dir=""
input=""
sanity=false

while (($#)); do
    case "$1" in
        --output)
            output_dir=${2:?missing directory after --output}
            shift 2
            ;;
        --threads)
            threads=${2:?missing count after --threads}
            shift 2
            ;;
        --samples)
            samples=${2:?missing count after --samples}
            shift 2
            ;;
        --sanity)
            sanity=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "error: unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
        *)
            if [[ -n "$input" ]]; then
                echo "error: only one mzML input is accepted" >&2
                exit 1
            fi
            input=$1
            shift
            ;;
    esac
done

if [[ -z "$input" ]]; then
    usage >&2
    exit 1
fi
if [[ ! "$threads" =~ ^[1-9][0-9]*$ ]]; then
    echo "error: --threads must be a positive integer" >&2
    exit 1
fi
if [[ ! "$samples" =~ ^[1-9][0-9]*$ ]]; then
    echo "error: --samples must be a positive integer" >&2
    exit 1
fi
if ((samples > 10000)); then
    echo "error: --samples cannot exceed zebrac's 10000-sample cap" >&2
    exit 1
fi

if [[ ! -f "$input" ]]; then
    echo "error: input not found: $input" >&2
    exit 1
fi
input=$(realpath "$input")
readonly source_name=${input##*/}
if [[ "$input" == "$(realpath -m "$data_root")/examples/"* && "$sanity" != true ]]; then
    echo 'error: parser examples are sanity inputs, not benchmark inputs' >&2
    echo 'rerun with --sanity to check harness wiring' >&2
    exit 1
fi
source_display=$input
data_root_real=$(realpath -m "$data_root")
if [[ "$input" == "$repo_root/"* ]]; then
    source_display=${input#"$repo_root/"}
elif [[ "$input" == "$data_root_real/"* ]]; then
    source_display="<data root>/${input#"$data_root_real/"}"
fi

if [[ -z "$output_dir" ]]; then
    output_dir="$repo_root/tmp/bench/runs/local-$(date +%Y%m%d-%H%M%S)-$$"
elif [[ "$output_dir" != /* ]]; then
    output_dir="$repo_root/$output_dir"
fi
# A run writes under a name that marks it as unfinished, and takes its own name at the end.
finished_dir=$(realpath -m -- "$output_dir")
readonly finished_dir
readonly output_dir="$finished_dir.partial"
for path in "$finished_dir" "$output_dir"; do
    if [[ -e "$path" ]]; then
        echo "error: output already exists: $path" >&2
        exit 1
    fi
done

zig=$(command -v zig || true)
readonly zig
readonly mzarc="$repo_root/zig-out/bin/mzarc"
zebrac=$(command -v zebrac || true)
mscompress="$repo_root/tools/bin/mscompress-msz"
# `--check` puts its own tools in place of these, in sanity runs only.
if [[ "$sanity" == true && ${MZARC_BENCH_CHECKING:-} == true ]]; then
    zebrac="${MZARC_BENCH_ZEBRAC:-$zebrac}"
    mscompress="${MZARC_BENCH_MSCOMPRESS:-$mscompress}"
fi
readonly zebrac mscompress

for path in "$zig" "$zebrac" "$mscompress"; do
    if [[ -z "$path" || ! -x "$path" ]]; then
        echo "error: required executable not found: ${path:-zig or zebrac on PATH}" >&2
        if [[ "$path" == "$mscompress" ]]; then
            echo "run: bash tools/build_mscompress.sh" >&2
        fi
        exit 1
    fi
done

for command in gzip pigz zstd xz jq; do
    if ! command -v "$command" >/dev/null; then
        echo "error: required benchmark command not found: $command" >&2
        exit 1
    fi
done
readonly python="$repo_root/bench/venv/bin/python"
if [[ ! -x "$python" ]]; then
    echo "error: bench/venv is missing; run: bash bench/setup.sh" >&2
    exit 1
fi
if ! "$python" -I -c 'import matplotlib, numpy, PIL' 2>/dev/null; then
    echo "error: bench/venv cannot load its packages; run: bash bench/setup.sh" >&2
    exit 1
fi
gzip_bin=$(command -v gzip)
pigz_bin=$(command -v pigz)
zstd_bin=$(command -v zstd)
xz_bin=$(command -v xz)
jq_bin=$(command -v jq)
host=$(uname -srmo)
cpu="unknown"
if command -v lscpu >/dev/null; then
    cpu=$(lscpu | awk -F: '/^Model name:/ {sub(/^[[:space:]]+/, "", $2); print $2; exit}')
fi

mzarc_version=$(awk -F'"' '/^[[:space:]]*\.version = "[0-9]+\.[0-9]+\.[0-9]+"/ { print $2; exit }' "$repo_root/build.zig.zon")
changelog_version=$(awk -F'[][]' '/^## \[[0-9]+\.[0-9]+\.[0-9]+\]/ { print $2; exit }' "$repo_root/CHANGELOG.md")
if [[ -z "$mzarc_version" || "$mzarc_version" != "$changelog_version" ]]; then
    echo "error: build version '$mzarc_version' does not match latest changelog version '$changelog_version'" >&2
    exit 1
fi
zig_version=$("$zig" version)
mzarc_commit=$(git -C "$repo_root" rev-parse --short HEAD)
# Only the files that build the binary decide whether the measured code matches the commit.
if [[ -n $(git -C "$repo_root" status --porcelain --untracked-files=no -- src vendor build.zig build.zig.zon) ]]; then
    mzarc_commit+=" (dirty)"
fi
if [[ "$zig_version" != 0.16.0 ]]; then
    echo "error: Zig 0.16.0 is required; $zig reports $zig_version" >&2
    exit 1
fi
# The build fetches zmz by URL and hash, so the pinned package hash names the exact zmz source.
zmz_version=$(awk -F'"' '/^[[:space:]]*\.hash = "zmz-/ { sub(/^zmz-/, "", $2); split($2, part, "-"); print part[1]; exit }' "$repo_root/build.zig.zon")
if [[ ! "$zmz_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: could not read the pinned zmz version from build.zig.zon" >&2
    exit 1
fi
zebrac_version=$("$zebrac" --version)
if [[ "$zebrac_version" != 'zebrac 0.6.2' ]]; then
    echo "error: zebrac 0.6.2 is required, found: $zebrac_version" >&2
    exit 1
fi
zebrac_json_version=${zebrac_version#zebrac }
gzip_version=$("$gzip_bin" --version | sed -n '1p')
pigz_version=$("$pigz_bin" --version)
zstd_version=$("$zstd_bin" --version | sed -E 's/^.* v([^,]+),.*$/zstd \1/')
xz_version=$("$xz_bin" --version | sed -n '1p' | awk '{ print "xz " $NF }')
mscompress_version=$("$mscompress" --json --version | "$jq_bin" -r .version)
jq_version=$("$jq_bin" --version)
matplotlib_version=$("$python" -I -c 'import matplotlib; print(matplotlib.__version__)')
readonly mzarc_version changelog_version zig_version zmz_version mzarc_commit
readonly zebrac_version zebrac_json_version gzip_version pigz_version zstd_version
readonly xz_version mscompress_version jq_version matplotlib_version

cpu_governor=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo unknown)
load_start=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || echo unknown)
readonly cpu_governor load_start

scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/mzarc-benchmark.XXXXXX")
trap 'remove_scratch "$scratch"' EXIT

mkdir -p "$output_dir/zebrac"
cp "$input" "$scratch/source.mzML"

echo "building stripped ReleaseFast mzarc"
cd "$repo_root"
"$zig" build --release=fast \
    --cache-dir "$repo_root/.zig-cache" \
    --summary all

# The untimed reference dump: every spectra-only and lossy row is checked against it.
echo "creating the reference Dump V1"
"$mzarc" dump "$scratch/source.mzML" -o "$scratch/source.bin"
dump_info=$("$mzarc" dump-inspect "$scratch/source.bin" 2>&1)
spectra=$(awk -F': ' '$1 == "spectra" { print $2; exit }' <<<"$dump_info")
total_peaks=$(awk -F': ' '$1 == "total peaks" { print $2; exit }' <<<"$dump_info")
ms1_count=$(awk -F': ' '$1 == "ms1 count" { print $2; exit }' <<<"$dump_info")
ms2_count=$(awk -F': ' '$1 == "ms2 count" { print $2; exit }' <<<"$dump_info")
readonly spectra total_peaks ms1_count ms2_count
for value in "$spectra" "$total_peaks" "$ms1_count" "$ms2_count"; do
    if [[ ! "$value" =~ ^[0-9]+$ ]]; then
        echo 'error: could not read source shape from mzarc dump-inspect' >&2
        exit 1
    fi
done

mzml_bytes=$(stat -c %s "$scratch/source.mzML")
dump_bytes=$(stat -c %s "$scratch/source.bin")
readonly mzml_bytes dump_bytes
readonly rows_exact="$output_dir/exact.tsv"
readonly rows_spectra="$output_dir/spectra.tsv"
readonly rows_lossy="$output_dir/lossy.tsv"
readonly lossy_errors="$output_dir/lossy-errors.tsv"
# Peer methods whose untimed round trip failed: method, then the reason. They are not timed.
readonly failures="$output_dir/failures.tsv"
readonly rows_steps="$output_dir/steps.tsv"
: >"$rows_exact"
: >"$rows_spectra"
: >"$rows_lossy"
: >"$failures"
: >"$lossy_errors"
: >"$rows_steps"

zebrac_command() {
    local command=""
    local argument encoded character
    local index

    for argument in "$@"; do
        encoded=""
        if [[ -z "$argument" ]]; then
            encoded="''"
        else
            for ((index = 0; index < ${#argument}; index++)); do
                character=${argument:index:1}
                case "$character" in
                    [[:alnum:]]|'_'|'.'|'/'|'-'|':'|'='|','|'+'|'@'|'%') encoded+="$character" ;;
                    *) encoded+="\\$character" ;;
                esac
            done
        fi
        if [[ -n "$command" ]]; then
            command+=' '
        fi
        command+="$encoded"
    done
    printf '%s' "$command"
}

measure() {
    local operation_id=$1
    shift
    local command expected_argv
    local json="$output_dir/zebrac/$operation_id.json"

    command=$(zebrac_command "$@")
    expected_argv=$("$jq_bin" -cn --args '$ARGS.positional' -- "$@")

    "$zebrac" --duration 0 \
        --min-samples "$samples" \
        --max-samples "$samples" \
        --warmup 1 \
        --quiet \
        --json "$json" \
        -- "$command"

    if ! "$jq_bin" -e \
        --argjson samples "$samples" \
        --argjson expected_argv "$expected_argv" \
        --arg command "$command" \
        --arg zebrac_version "$zebrac_json_version" \
        '.schema_version == 1 and
         .zebrac_version == $zebrac_version and
         .config.duration_ms == 0 and
         .config.min_samples == $samples and
         .config.max_samples == $samples and
         .config.warmup == 1 and
         .config.allow_failures == false and
         (.results | length) == 1 and
         .results[0].command == $command and
         .results[0].argv == $expected_argv and
         .results[0].sample_count == $samples and
         .results[0].failed_sample_count == 0 and
         .results[0].wall_time.unit == "nanoseconds" and
         .results[0].wall_time.sample_count == $samples and
         (.results[0].wall_time.mean | type == "number") and
         (.results[0].wall_time.std_dev | type == "number") and
         (.results[0].wall_time.median | type == "number") and
         (.results[0].wall_time.q1 | type == "number") and
         (.results[0].wall_time.q3 | type == "number") and
         .results[0].peak_rss.unit == "bytes" and
         .results[0].peak_rss.sample_count == $samples and
         (.results[0].peak_rss.median | type == "number")' \
        "$json" >/dev/null; then
        echo "error: invalid zebrac result: $json" >&2
        return 1
    fi
}

record_row() {
    local rows=$1
    local method=$2
    local thread_class=$3
    local validation=$4
    local input_bytes=$5
    local artifact=$6
    local encode_json=$7
    local decode_json=$8
    local artifact_bytes

    artifact_bytes=$(stat -c %s "$artifact")
    "$jq_bin" -r \
        --arg method "$method" \
        --arg threads "$thread_class" \
        --arg validation "$validation" \
        --argjson input_bytes "$input_bytes" \
        --argjson artifact_bytes "$artifact_bytes" \
        --slurpfile decode "$decode_json" '
        .results[0] as $encode |
        $decode[0].results[0] as $decode |
        [
          $method,
          $threads,
          $validation,
          $artifact_bytes,
          (100 * $artifact_bytes / $input_bytes),
          ($encode.wall_time.median / 1000000),
          (($encode.wall_time.q3 - $encode.wall_time.q1) / 1000000),
          ($input_bytes * 1000000000 / $encode.wall_time.median / 1048576),
          ($encode.peak_rss.median / 1048576),
          ($decode.wall_time.median / 1000000),
          (($decode.wall_time.q3 - $decode.wall_time.q1) / 1000000),
          ($input_bytes * 1000000000 / $decode.wall_time.median / 1048576),
          ($decode.peak_rss.median / 1048576),
          ($encode.wall_time.mean / 1000000),
          ($encode.wall_time.std_dev / 1000000),
          ($decode.wall_time.mean / 1000000),
          ($decode.wall_time.std_dev / 1000000),
          ($encode.instructions.median // ""),
          ($decode.instructions.median // ""),
          $input_bytes
        ] | @tsv' "$encode_json" >>"$rows"
}

# Records a row whose encode runs two measured steps in sequence, such as `mzarc dump` then encode:
# medians and means add, IQRs add (an upper bound), SDs add in quadrature, and peak RSS is the larger
# step's. Columns match record_row.
record_steps_row() {
    local rows=$1
    local method=$2
    local thread_class=$3
    local validation=$4
    local input_bytes=$5
    local artifact=$6
    local first_json=$7
    local second_json=$8
    local decode_json=$9
    local artifact_bytes

    artifact_bytes=$(stat -c %s "$artifact")
    "$jq_bin" -r \
        --arg method "$method" \
        --arg threads "$thread_class" \
        --arg validation "$validation" \
        --argjson input_bytes "$input_bytes" \
        --argjson artifact_bytes "$artifact_bytes" \
        --slurpfile second "$second_json" \
        --slurpfile decode "$decode_json" '
        .results[0] as $first |
        $second[0].results[0] as $then |
        $decode[0].results[0] as $decode |
        ($first.wall_time.median + $then.wall_time.median) as $median |
        [
          $method,
          $threads,
          $validation,
          $artifact_bytes,
          (100 * $artifact_bytes / $input_bytes),
          ($median / 1000000),
          ((($first.wall_time.q3 - $first.wall_time.q1) + ($then.wall_time.q3 - $then.wall_time.q1)) / 1000000),
          ($input_bytes * 1000000000 / $median / 1048576),
          ([$first.peak_rss.median, $then.peak_rss.median] | max / 1048576),
          ($decode.wall_time.median / 1000000),
          (($decode.wall_time.q3 - $decode.wall_time.q1) / 1000000),
          ($input_bytes * 1000000000 / $decode.wall_time.median / 1048576),
          ($decode.peak_rss.median / 1048576),
          (($first.wall_time.mean + $then.wall_time.mean) / 1000000),
          ((($first.wall_time.std_dev | . * .) + ($then.wall_time.std_dev | . * .) | sqrt) / 1000000),
          ($decode.wall_time.mean / 1000000),
          ($decode.wall_time.std_dev / 1000000),
          (if ($first.instructions.median and $then.instructions.median) then $first.instructions.median + $then.instructions.median else "" end),
          ($decode.instructions.median // ""),
          $input_bytes
        ] | @tsv' "$first_json" >>"$rows"
}

# Appends one step row: step, input bytes, output bytes, median ms, IQR ms, input MiB/s, peak RSS MiB,
# and median instructions.
record_step() {
    local label=$1 input_bytes=$2 output_bytes=$3 operation_id=$4
    "$jq_bin" -r --arg label "$label" --argjson input_bytes "$input_bytes" --argjson output_bytes "$output_bytes" '
        .results[0] as $run |
        [
          $label,
          $input_bytes,
          $output_bytes,
          ($run.wall_time.median / 1000000),
          (($run.wall_time.q3 - $run.wall_time.q1) / 1000000),
          ($input_bytes * 1000000000 / $run.wall_time.median / 1048576),
          ($run.peak_rss.median / 1048576),
          ($run.instructions.median // "")
        ] | @tsv' "$output_dir/zebrac/$operation_id.json" >>"$rows_steps"
}

# The spectra path: `mzarc dump` reads the mzML, then the codec archives the dump. Its row adds the
# two measured steps; decoding returns the Dump V1, checked byte for byte against the reference dump.
run_mzarc_spectra() {
    local work="$scratch/spectra"
    mkdir -p "$work"

    "$mzarc" dump "$scratch/source.mzML" -o "$work/source.bin"
    cmp "$scratch/source.bin" "$work/source.bin"
    "$mzarc" encode "$work/source.bin" -o "$work/archive.mzarc"
    "$mzarc" decode "$work/archive.mzarc" -o "$work/decoded.bin"
    cmp "$scratch/source.bin" "$work/decoded.bin"

    measure spectra-dump "$mzarc" dump "$scratch/source.mzML" -o "$work/source.bin"
    cmp "$scratch/source.bin" "$work/source.bin"
    measure spectra-encode "$mzarc" encode "$work/source.bin" -o "$work/archive.mzarc"
    measure spectra-decode "$mzarc" decode "$work/archive.mzarc" -o "$work/decoded.bin"
    cmp "$scratch/source.bin" "$work/decoded.bin"
    "$mzarc" validate "$work/source.bin" "$work/decoded.bin" --mode=lossless >/dev/null

    local archive_bytes
    archive_bytes=$(stat -c %s "$work/archive.mzarc")
    record_steps_row "$rows_spectra" 'mzarc spectra' 'single / single' 'Dump V1 exact' \
        "$mzml_bytes" "$work/archive.mzarc" \
        "$output_dir/zebrac/spectra-dump.json" \
        "$output_dir/zebrac/spectra-encode.json" \
        "$output_dir/zebrac/spectra-decode.json"
    record_step 'mzarc dump' "$mzml_bytes" "$dump_bytes" spectra-dump
    record_step 'mzarc encode' "$dump_bytes" "$archive_bytes" spectra-encode
    record_step 'mzarc decode' "$archive_bytes" "$dump_bytes" spectra-decode
}

# The commands that check and describe the spectra round trip, on the files run_mzarc_spectra validated.
run_mzarc_commands() {
    local work="$scratch/spectra"
    local archive_bytes
    archive_bytes=$(stat -c %s "$work/archive.mzarc")
    "$mzarc" validate "$work/source.bin" "$work/decoded.bin" --mode=lossless >/dev/null
    measure commands-validate "$mzarc" validate "$work/source.bin" "$work/decoded.bin" --mode=lossless
    record_step 'mzarc validate' "$((2 * dump_bytes))" 0 commands-validate
    "$mzarc" dump-inspect "$work/source.bin" >/dev/null
    measure commands-dump-inspect "$mzarc" dump-inspect "$work/source.bin"
    record_step 'mzarc dump-inspect' "$dump_bytes" 0 commands-dump-inspect
    "$mzarc" inspect "$work/archive.mzarc" >/dev/null
    measure commands-inspect "$mzarc" inspect "$work/archive.mzarc"
    record_step 'mzarc inspect' "$archive_bytes" 0 commands-inspect
}

run_mzarc_exact() {
    local work="$scratch/exact"
    mkdir -p "$work"

    "$mzarc" encode "$scratch/source.mzML" -o "$work/archive.mzarc" >/dev/null
    "$mzarc" decode "$work/archive.mzarc" -o "$work/decoded.mzML" >/dev/null
    cmp "$scratch/source.mzML" "$work/decoded.mzML"

    measure exact-mzarc-encode "$mzarc" encode "$scratch/source.mzML" -o "$work/archive.mzarc"
    measure exact-mzarc-decode "$mzarc" decode "$work/archive.mzarc" -o "$work/decoded.mzML"
    cmp "$scratch/source.mzML" "$work/decoded.mzML"
    record_row "$rows_exact" 'mzarc exact' 'single / single' 'byte exact' \
        "$mzml_bytes" "$work/archive.mzarc" \
        "$output_dir/zebrac/exact-mzarc-encode.json" \
        "$output_dir/zebrac/exact-mzarc-decode.json"
}

# Validates a lossy round trip and keeps the largest m/z and log1p intensity errors it observed.
validate_lossy() {
    local method=$1
    local mode=$2
    local decoded=$3
    local arrays=$4
    local output

    output=$("$mzarc" validate "$scratch/source.bin" "$decoded" "--mode=$mode")
    awk -v method="$method" -v arrays="$arrays" '
        $2 == "mz_max_observed_error" { mz = $3 }
        $2 == "intensity_log1p_max_error" { log_error = $3; limit = $5 }
        END {
            if (mz == "" || log_error == "") exit 2
            printf "%s\t%s\t%s\t%s\t%s\n", method, mz, log_error, limit, arrays
        }
    ' <<<"$output" >>"$lossy_errors"
}

run_mzarc_lossy_document() {
    local method='mzarc lossy'
    local work="$scratch/lossy-document"
    mkdir -p "$work"

    local summary arrays
    summary=$("$mzarc" encode "$scratch/source.mzML" -o "$work/archive.mzarc" --lossy)
    arrays=$(awk -F': ' '
        $1 == "arrays coded" { coded = $2 }
        $1 == "arrays kept exact" { kept = $2 }
        END { if (coded == "" || kept == "") exit 2; printf "%d of %d", coded, coded + kept }
    ' <<<"$summary")
    "$mzarc" decode "$work/archive.mzarc" -o "$work/decoded.mzML" >/dev/null
    "$mzarc" dump "$work/decoded.mzML" -o "$work/decoded.bin" >/dev/null
    "$mzarc" validate "$scratch/source.bin" "$work/decoded.bin" --mode=mzml-lossy >/dev/null

    measure lossy-document-encode "$mzarc" encode "$scratch/source.mzML" -o "$work/archive.mzarc" --lossy
    measure lossy-document-decode "$mzarc" decode "$work/archive.mzarc" -o "$work/decoded.mzML"
    "$mzarc" dump "$work/decoded.mzML" -o "$work/decoded.bin" >/dev/null
    validate_lossy "$method" mzml-lossy "$work/decoded.bin" "$arrays"
    record_row "$rows_lossy" "$method" 'single / single' 'mzML lossy bounds' \
        "$mzml_bytes" "$work/archive.mzarc" \
        "$output_dir/zebrac/lossy-document-encode.json" \
        "$output_dir/zebrac/lossy-document-decode.json"
}

# The lossy spectra path: the measured `mzarc dump` of run_mzarc_spectra, then a lossy encode.
run_mzarc_lossy_spectra() {
    local method='mzarc spectra lossy'
    local work="$scratch/lossy-spectra"
    mkdir -p "$work"

    "$mzarc" encode "$scratch/source.bin" -o "$work/archive.mzarc" --lossy
    "$mzarc" decode "$work/archive.mzarc" -o "$work/decoded.bin"
    "$mzarc" validate "$scratch/source.bin" "$work/decoded.bin" --mode=lossy >/dev/null

    measure lossy-spectra-encode "$mzarc" encode "$scratch/source.bin" -o "$work/archive.mzarc" --lossy
    measure lossy-spectra-decode "$mzarc" decode "$work/archive.mzarc" -o "$work/decoded.bin"
    validate_lossy "$method" lossy "$work/decoded.bin" 'every array'
    record_steps_row "$rows_lossy" "$method" 'single / single' 'Dump V1 lossy bounds' \
        "$mzml_bytes" "$work/archive.mzarc" \
        "$output_dir/zebrac/spectra-dump.json" \
        "$output_dir/zebrac/lossy-spectra-encode.json" \
        "$output_dir/zebrac/lossy-spectra-decode.json"
}

# The general-purpose compressors read and restore the whole mzML file byte for byte.
run_gzip() {
    local work="$scratch/gzip"
    mkdir -p "$work"
    cp "$scratch/source.mzML" "$work/source"

    "$gzip_bin" -6 -n -f -k "$work/source"
    "$gzip_bin" -d -f -k "$work/source.gz"
    cmp "$scratch/source.mzML" "$work/source"

    measure exact-gzip-encode "$gzip_bin" -6 -n -f -k "$work/source"
    measure exact-gzip-decode "$gzip_bin" -d -f -k "$work/source.gz"
    cmp "$scratch/source.mzML" "$work/source"
    record_row "$rows_exact" 'gzip -6' 'single / single' 'byte exact' \
        "$mzml_bytes" "$work/source.gz" \
        "$output_dir/zebrac/exact-gzip-encode.json" \
        "$output_dir/zebrac/exact-gzip-decode.json"
}

run_pigz() {
    local workers=$1
    local suffix=$2
    local label=$3
    local thread_class='single / single'
    local work="$scratch/pigz-$suffix"
    if ((workers > 1)); then
        thread_class="fixed-$workers / fixed-$workers helpers"
    fi
    mkdir -p "$work"
    cp "$scratch/source.mzML" "$work/source"

    "$pigz_bin" -6 -p "$workers" -n -f -k "$work/source"
    "$pigz_bin" -d -p "$workers" -f -k "$work/source.gz"
    cmp "$scratch/source.mzML" "$work/source"

    measure "exact-pigz-$suffix-encode" "$pigz_bin" -6 -p "$workers" -n -f -k "$work/source"
    measure "exact-pigz-$suffix-decode" "$pigz_bin" -d -p "$workers" -f -k "$work/source.gz"
    cmp "$scratch/source.mzML" "$work/source"
    record_row "$rows_exact" "$label" "$thread_class" 'byte exact' \
        "$mzml_bytes" "$work/source.gz" \
        "$output_dir/zebrac/exact-pigz-$suffix-encode.json" \
        "$output_dir/zebrac/exact-pigz-$suffix-decode.json"
}

run_zstd() {
    local worker_arg=$1
    local suffix=$2
    local label=$3
    local thread_class=$4
    local work="$scratch/zstd-$suffix"
    mkdir -p "$work"

    "$zstd_bin" -q -3 "$worker_arg" --no-asyncio -f "$scratch/source.mzML" -o "$work/archive.zst"
    "$zstd_bin" -q -d --no-asyncio -f "$work/archive.zst" -o "$work/decoded"
    cmp "$scratch/source.mzML" "$work/decoded"

    measure "exact-zstd-$suffix-encode" "$zstd_bin" -q -3 "$worker_arg" --no-asyncio -f "$scratch/source.mzML" -o "$work/archive.zst"
    measure "exact-zstd-$suffix-decode" "$zstd_bin" -q -d --no-asyncio -f "$work/archive.zst" -o "$work/decoded"
    cmp "$scratch/source.mzML" "$work/decoded"
    record_row "$rows_exact" "$label" "$thread_class" 'byte exact' \
        "$mzml_bytes" "$work/archive.zst" \
        "$output_dir/zebrac/exact-zstd-$suffix-encode.json" \
        "$output_dir/zebrac/exact-zstd-$suffix-decode.json"
}

run_xz() {
    local workers=$1
    local suffix=$2
    local label=$3
    local work="$scratch/xz-$suffix"
    mkdir -p "$work"
    cp "$scratch/source.mzML" "$work/source"

    "$xz_bin" -6 -T "$workers" -f -k "$work/source"
    "$xz_bin" -d -T "$workers" -f -k "$work/source.xz"
    cmp "$scratch/source.mzML" "$work/source"

    measure "exact-xz-$suffix-encode" "$xz_bin" -q -6 -T "$workers" -f -k "$work/source"
    measure "exact-xz-$suffix-decode" "$xz_bin" -q -d -T "$workers" -f -k "$work/source.xz"
    cmp "$scratch/source.mzML" "$work/source"
    record_row "$rows_exact" "$label" "$suffix / $suffix" 'byte exact' \
        "$mzml_bytes" "$work/source.xz" \
        "$output_dir/zebrac/exact-xz-$suffix-encode.json" \
        "$output_dir/zebrac/exact-xz-$suffix-decode.json"
}

# MScompress reads the mzML and keeps the spectra; its decoded document is checked through the same
# Dump V1 converter against the reference dump.
run_mscompress() {
    local workers=$1
    local suffix=$2
    local label=$3
    local work="$scratch/mscompress-$suffix"
    mkdir -p "$work"

    # A peer whose output fails the check is recorded as not measured, and the run goes on.
    if ! "$mscompress" -t "$workers" "$scratch/source.mzML" "$work/archive.msz" ||
        ! "$mscompress" -t "$workers" "$work/archive.msz" "$work/decoded.mzML"; then
        printf '%s\t%s\n' "$label" 'it exited with an error' >>"$failures"
        return 0
    fi
    if ! "$mzarc" dump "$work/decoded.mzML" -o "$work/decoded.bin" >/dev/null 2>"$work/dump.err"; then
        printf '%s\t%s\n' "$label" "its decoded mzML does not parse ($(head -c 160 "$work/dump.err" | tr '\t\n' '  '))" >>"$failures"
        return 0
    fi
    if ! cmp -s "$scratch/source.bin" "$work/decoded.bin"; then
        printf '%s\t%s\n' "$label" 'its decoded spectra differ from the source' >>"$failures"
        return 0
    fi

    measure "spectra-mscompress-$suffix-encode" "$mscompress" -t "$workers" "$scratch/source.mzML" "$work/archive.msz"
    measure "spectra-mscompress-$suffix-decode" "$mscompress" -t "$workers" "$work/archive.msz" "$work/decoded.mzML"
    "$mzarc" dump "$work/decoded.mzML" -o "$work/decoded.bin" >/dev/null
    cmp "$scratch/source.bin" "$work/decoded.bin"
    record_row "$rows_spectra" "$label" "$suffix / $suffix" 'Dump V1 exact' \
        "$mzml_bytes" "$work/archive.msz" \
        "$output_dir/zebrac/spectra-mscompress-$suffix-encode.json" \
        "$output_dir/zebrac/spectra-mscompress-$suffix-decode.json"
}

echo "measuring the whole-document archives"
run_mzarc_exact
run_gzip
run_pigz 1 single 'pigz -6 -p1'
run_pigz "$threads" "fixed-$threads" "pigz -6 -p$threads [P]"
run_zstd --single-thread single 'zstd -3 --single-thread' 'single / single'
run_zstd "-T$threads" "fixed-$threads" "zstd -3 -T$threads [P]" "fixed-$threads / single"
run_xz 1 single 'xz -6 -T1'
run_xz "$threads" "fixed-$threads" "xz -6 -T$threads [P]"

echo "measuring the spectra-only archives"
run_mzarc_spectra
run_mscompress 1 single 'MScompress -t1'
run_mscompress "$threads" "fixed-$threads" "MScompress -t$threads [P]"
run_mzarc_commands

echo "measuring the lossy archives"
run_mzarc_lossy_document
run_mzarc_lossy_spectra
load_end=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || echo unknown)
readonly load_end

# Everything the report states about the run, as key-value rows; bench/report.py reads it with the
# measured rows, and bench/summary.py reads it across inputs.
{
    printf 'kind\t%s\n' "$([[ "$sanity" == true ]] && echo sanity || echo benchmark)"
    printf 'source\t%s\n' "$source_display"
    printf 'source_name\t%s\n' "$source_name"
    printf 'mzml_bytes\t%s\n' "$mzml_bytes"
    printf 'dump_bytes\t%s\n' "$dump_bytes"
    printf 'spectra\t%s\n' "$spectra"
    printf 'peaks\t%s\n' "$total_peaks"
    printf 'ms1\t%s\n' "$ms1_count"
    printf 'ms2\t%s\n' "$ms2_count"
    printf 'measured\t%s\n' "$(date --iso-8601=seconds)"
    printf 'cpu\t%s\n' "$cpu"
    printf 'host\t%s\n' "$host"
    printf 'governor\t%s\n' "$cpu_governor"
    printf 'load_start\t%s\n' "$load_start"
    printf 'load_end\t%s\n' "$load_end"
    printf 'samples\t%s\n' "$samples"
    printf 'threads\t%s\n' "$threads"
    printf 'mzarc\t%s\n' "$mzarc_version"
    printf 'commit\t%s\n' "$mzarc_commit"
    printf 'zig\t%s\n' "$zig_version"
    printf 'zmz\t%s\n' "$zmz_version"
    printf 'zebrac\t%s\n' "$zebrac_version"
    printf 'gzip\t%s\n' "$gzip_version"
    printf 'pigz\t%s\n' "$pigz_version"
    printf 'zstd\t%s\n' "$zstd_version"
    printf 'xz\t%s\n' "$xz_version"
    printf 'mscompress\tMScompress %s\n' "$mscompress_version"
    printf 'jq\t%s\n' "$jq_version"
    printf 'matplotlib\tmatplotlib %s\n' "$matplotlib_version"
} >"$output_dir/context.tsv"

report_args=("$output_dir")
if [[ "$sanity" == true ]]; then
    report_args+=(--sanity)
fi
"$python" -I "$repo_root/bench/report.py" "${report_args[@]}"
mv -T -- "$output_dir" "$finished_dir"
echo "report: $finished_dir/report.md"
