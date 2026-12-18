#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Standalone UFS Weather Model Metrics Aggregator (Jenkins-Free)
#
# Required Environment Variables (or pass via CLI flags):
#   JOB_PATH      e.g., "ufs-weather-model/nightly"
#   BUILD_ID      e.g., "399" or "PR-4/22"
#   PLATFORMS     Space-separated list of platforms, e.g., "derecho orion"
#   COMPILERS     Space-separated list of compilers, e.g., "intel gnu"
#
# Optional Environment Variables:
#   S3_BUCKET_URL Default: "https://amazonaws.com"
#   OUTPUT_DIR    Default: "./metrics_output"
# ==============================================================================

S3_BUCKET_URL="${S3_BUCKET_URL:-https://amazonaws.com}"
OUTPUT_DIR="${OUTPUT_DIR:-$(pwd)/metrics_output}"
JOB_PATH="${JOB_PATH:-}"
BUILD_ID="${BUILD_ID:-}"
PLATFORMS="${PLATFORMS:-}"
COMPILERS="${COMPILERS:-intel}"

usage() {
    cat <<EOF
Usage: $(basename "$0") -j <job_path> -b <build_id> -p "<platforms>" [-c "<compilers>"] [-o <output_dir>]

Options:
  -j  Job path in S3 (e.g., ufs-weather-model/nightly)
  -b  Build identifier (e.g., 399 or PR-4/22)
  -p  Space-separated target platforms (e.g., "derecho orion")
  -c  Space-separated target compilers (default: "intel")
  -o  Output directory (default: ./metrics_output)
EOF
    exit 1
}

while getopts "j:b:p:c:o:h" opt; do
    case "$opt" in
        j) JOB_PATH="$OPTARG" ;;
        b) BUILD_ID="$OPTARG" ;;
        p) PLATFORMS="$OPTARG" ;;
        c) COMPILERS="$OPTARG" ;;
        o) OUTPUT_DIR="$OPTARG" ;;
        h|*) usage ;;
    esac
done

if [[ -z "$JOB_PATH" || -z "$BUILD_ID" || -z "$PLATFORMS" ]]; then
    echo "Error: JOB_PATH (-j), BUILD_ID (-b), and PLATFORMS (-p) are required." >&2
    usage
fi

# Clean trailing slashes
BUILD_ID="${BUILD_ID%/}"
CI_DIR="${OUTPUT_DIR}/${JOB_PATH}/${BUILD_ID}"

rm -rf "${CI_DIR}"
mkdir -p "${CI_DIR}"

# ==============================================================================
# Helper Functions
# ==============================================================================

function csv2json() {
    jq -R --arg DEL "${delimiter:-,}" '
        split($DEL) as $h |
        reduce inputs as $in ([]; . += [
            $in | split($DEL) | . as $a |
            reduce range(0, length) as $i ({}; .[$h[$i]] = $a[$i])
        ])
    '
}

function env2json() {
    local env_file="$1"
    if [[ ! -s "$env_file" ]]; then
        echo "{}"
        return 0
    fi
    # Safely parse KEY=VALUE lines without spaces or leading underscores into valid JSON
    grep -E '^[^_[:space:]][^=[:space:]]*=' "$env_file" | jq -Rn '
        reduce inputs as $line ({"builder": "standalone"};
            ($line | index("=")) as $idx |
            if $idx then
                .[$line[0:$idx]] = $line[$idx+1:]
            else
                .
            end
        )
    '
}

function getFromS3() {
    local filename="$1"
    local url="${S3_BUCKET_URL}/jobs/${JOB_PATH}/${BUILD_ID}/${filename}"
    rm -f "$filename"
    echo "Fetching: $url" >&2
    curl -s -k -f "${CURL_PROXY:-}" "$url" -o "$filename" || return 1
}

function diskUsage() {
    local in_filename="$1"
    if [[ ! -s "$in_filename" ]]; then
        echo '[]'
        return 0
    fi
    grep -v "^Disk usage:" "$in_filename" | grep ',' | csv2json
}

function getTaskDetails() {
    local det_filename="$1"
    if [[ ! -s "$det_filename" ]]; then
        echo '[]'
        return 0
    fi

    local exp_name="unknown"
    local tasks_json="[]"

    while IFS= read -r record; do
        if [[ "$record" =~ ^ExperimentName: ]]; then
            exp_name=$(echo "$record" | cut -d: -f2- | sed 's/^ //')
            continue
        fi

        # Normalize incomplete records
        [[ "$record" =~ \]$ ]] && record="${record}( MB)"

        local detail
        detail=$(echo "$record" | awk -F' -- ' '{print $2}')
        [[ -z "$detail" ]] && continue

        local normalized
        normalized=$(echo "$detail" | tr -d "'" | sed 's/( MB)/(0 MB)/1')

        local type task wall_time duration mbytes status reason
        type=$(echo "$normalized" | awk '{print $1}')
        task=$(echo "$normalized" | awk '{print $2}')

        if [[ "$type" != "COMPILE" && "$type" != "TEST" ]]; then
            continue
        fi

        # Extract bracketed [WallTime, Duration]
        local bracket_content
        bracket_content=$(echo "$normalized" | sed -n 's/.*\[\(.*\)\].*/\1/p')
        wall_time=$(echo "$bracket_content" | cut -d',' -f1 | tr -d ' ')
        duration=$(echo "$bracket_content" | cut -d',' -f2 | tr -d ' ')
        [[ -z "$wall_time" ]] && wall_time="null"
        [[ -z "$duration" ]] && duration="null"

        if [[ "$type" == "TEST" ]]; then
            mbytes=$(echo "$normalized" | sed -n 's/.*(\([0-9.]*\) MB).*/\1/p')
            mbytes="${mbytes:-0}"
        else
            mbytes=0
        fi

        local result_part
        result_part=$(echo "$record" | awk -F' -- ' '{print $1}')
        status=$(echo "$result_part" | cut -d: -f1 | tr -d ' ')
        reason=$(echo "$result_part" | grep ':' | cut -d: -f2- | sed 's/^ //')

        tasks_json=$(jq -c \
            --arg type "$type" \
            --arg task "$task" \
            --arg wt "$wall_time" \
            --arg dur "$duration" \
            --argjson mb "$mbytes" \
            --arg st "$status" \
            --arg rsn "$reason" \
            '. + [{
                type: $type,
                task: $task,
                WallTime: $wt,
                Duration: $dur,
                mbytes: $mb,
                Status: $st,
                Reason: $rsn
            }]' <<< "$tasks_json")
    done < "$det_filename"

    jq -n \
        --arg exp "$exp_name" \
        --argjson tasks "$tasks_json" \
        '[{
            ExperimentName: $exp,
            Status: "COMPLETE",
            tasks: $tasks
        }]'
}

function downloadArtifacts() {
    local platform_lc="${1,,}"
    local compiler="$2"

    rm -rf expt_dirs logs
    mkdir -p logs

    echo "Downloading environment and stats for ${platform_lc}-${compiler}..." >&2
    getFromS3 "${platform_lc}-properties.txt" || true
    getFromS3 "${platform_lc}-env.txt" || true

    local files=(
        "env.txt" "init-env.txt" "build-env.txt"
        "time-wm_init.json" "time-wm_build.json" "time-wm_test.json"
        "disk-usageInitialize.csv" "disk-usageBuild.csv" "disk-usageTest.csv"
    )
    for f in "${files[@]}"; do
        getFromS3 "${platform_lc}-${compiler}-${f}" || true
    done

    local res_file="wm_test_results-${platform_lc}-${compiler}.txt"
    local log_tgz="wm_test_logs-${platform_lc}-${compiler}.tgz"

    if getFromS3 "$res_file" && [[ -s "$res_file" ]]; then
        if getFromS3 "$log_tgz" && [[ -s "$log_tgz" ]]; then
            tar -C logs --exclude="*/tests/WE2E/*" -xzf "$log_tgz" 2>/dev/null || true
        fi

        local suite
        suite=$(head -n 1 "$res_file" | cut -d: -f2- | sed 's/^ //')
        local reg_log="logs/RegressionTests_${platform_lc}.log"

        {
            echo "ExperimentName: ${suite}"
            if [[ -f "$reg_log" ]]; then
                grep -E "Time: | Completed: |Result: " "$reg_log" \

                    | sed 's| Date/||g; s|Total Time:|Duration:|1; s| Completed:|Completed:|g' || true
            fi
        } > "logs/wm_test_summary-${platform_lc}-${compiler}.txt"

        {
            echo "ExperimentName: ${suite}"
            if [[ -f "$reg_log" ]] && grep -E " -- COMPILE | -- TEST " "$reg_log" >> "logs/wm_test_results-${platform_lc}-${compiler}.txt"; then
                echo "Status: COMPLETED" >> "logs/wm_test_summary-${platform_lc}-${compiler}.txt"
            else
                echo "Status: INCOMPLETE" >> "logs/wm_test_summary-${platform_lc}-${compiler}.txt"
            fi
        } > "logs/wm_test_results-${platform_lc}-${compiler}.txt"
    fi
}

function buildStageJson() {
    local stage_name="$1"
    local script_name="$2"
    local platform="$3"
    local compiler="$4"
    local branch="$5"
    local timestamp="$6"
    local stats_file="$7"
    local tests_file="${8:-}"

    local stats="null"
    local result="MISSING"
    if [[ -s "$stats_file" ]]; then
        stats=$(jq -c '.' "$stats_file" 2>/dev/null || echo "null")
        result="SUCCESS"
    fi

    local tests="[]"
    if [[ -n "$tests_file" && -s "$tests_file" ]]; then
        tests=$(jq -c '.' "$tests_file" 2>/dev/null || echo "[]")
        if grep -q '"Status": "FAIL"' "$tests_file"; then
            result="FAILURE"
        fi
    fi

    jq -n \
        --arg name "$stage_name" \
        --arg script "$script_name" \
        --arg ts "$timestamp" \
        --arg plat "$platform" \
        --arg comp "$compiler" \
        --arg br "$branch" \
        --arg res "$result" \
        --argjson stats "$stats" \
        --argjson tests "$tests" \
        '{
            name: $name,
            type: "CI",
            run: {
                dateTime: $ts,
                builtOn: $plat,
                platform: $plat,
                compiler: $comp,
                branch: $br,
                result: $res,
                steps: [{
                    name: $script,
                    displayName: "Shell Script",
                    displayDescription: $script,
                    result: $res,
                    tests: $tests
                }]
            },
            stats: $stats
        }'
}

function processPlatformCompiler() {
    local platform="$1"
    local compiler="$2"
    local platform_lc="${platform,,}"
    local work_dir="${CI_DIR}/${platform}-${compiler}"

    mkdir -p "$work_dir"
    (
        cd "$work_dir"
        downloadArtifacts "$platform_lc" "$compiler"

        # Convert environment files to JSON
