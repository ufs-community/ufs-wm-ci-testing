#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Standalone UFS Weather Model CSV Chart Generator (Jenkins-Free)
#
# Extracts stage durations and regression test wall times from *-buildStats.json
# files and formats them into single-row CSVs for dashboard plotting.
# ==============================================================================

JOB_PATH="${JOB_PATH:-}"
BUILD_ID="${BUILD_ID:-}"
INPUT_DIR="${INPUT_DIR:-$(pwd)/metrics_output}"
OUTPUT_DIR="${OUTPUT_DIR:-$(pwd)/plots_output}"

# Fixed column order for consistent CSV headers across runs
COLUMNS=(
    "derecho-intel"
    "gaeac5-intel"
    "gaeac6-intel"
    "gaeac7-intel"
    "hera-intel"
    "hera-gnu"
    "hercules-intel"
    "orion-intel"
    "ursa-intel"
)

usage() {
    cat <<EOF
Usage: $(basename "$0") -j <job_path> -b <build_id> [-i <input_dir>] [-o <output_dir>]

Options:
  -j  Job path matching the collector output (e.g., ufs-weather-model/nightly)
  -b  Build identifier (e.g., develop/399 or PR-4/22)
  -i  Base directory containing *-buildStats.json (default: ./metrics_output)
  -o  Output directory for generated CSVs (default: ./plots_output)
EOF
    exit 1
}

while getopts "j:b:i:o:h" opt; do
    case "$opt" in
        j) JOB_PATH="$OPTARG" ;;
        b) BUILD_ID="$OPTARG" ;;
        i) INPUT_DIR="$OPTARG" ;;
        o) OUTPUT_DIR="$OPTARG" ;;
        h|*) usage ;;
    esac
done

if [[ -z "$JOB_PATH" || -z "$BUILD_ID" ]]; then
    echo "Error: JOB_PATH (-j) and BUILD_ID (-b) are required." >&2
    usage
fi

BUILD_ID="${BUILD_ID%/}"
STATS_DIR="${INPUT_DIR}/${JOB_PATH}/${BUILD_ID}"

if [[ ! -d "$STATS_DIR" ]]; then
    echo "Error: Stats directory not found: $STATS_DIR" >&2
    exit 1
fi

mkdir -p "$OUTPUT_DIR"

# ==============================================================================
# Helper Functions
# ==============================================================================

function to_decimal_minutes() {
    local value="$1"
    if [[ -z "$value" || "$value" == "null" ]]; then
        echo ""
        return 0
    fi

    # Case 1: HH:MM:SS or MM:SS format
    if [[ "$value" == *:* ]]; then
        local sec=0
        IFS=':' read -r -a parts <<< "$value"
        for part in "${parts[@]}"; do
            # Strip decimals if present (e.g., 12.45 -> 12) and force base-10
            local clean_part="${part%%.*}"
            clean_part="${clean_part:-0}"
            sec=$(( sec * 60 + 10#$clean_part ))
        done
        awk -v s="$sec" 'BEGIN { printf "%.2f", s / 60 }'
        return 0
    fi

    # Case 2: Raw numeric seconds (e.g., from .stats.time.real)
    if [[ "$value" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        awk -v s="$value" 'BEGIN { printf "%.2f", s / 60 }'
        return 0
    fi

    echo "$value"
}

function generate_csv() {
    local jq_query="$1"
    local chart_name="$2"
    local csv_file="${OUTPUT_DIR}/${chart_name}.csv"

    declare -A row_data
    for col in "${COLUMNS[@]}"; do
        row_data["$col"]=""
    done

    echo "#### Extracting metric for '${chart_name}'..."
    for json_file in "${STATS_DIR}"/*-buildStats.json; do
        [[ -e "$json_file" ]] || continue

        # Extract <platform>-<compiler> from filename
        local platform_compiler
        platform_compiler=$(basename "$json_file" -buildStats.json)

        local raw_val
        raw_val=$(jq -r "$jq_query // empty" "$json_file" 2>/dev/null | head -n 1)

        local formatted_val
        formatted_val=$(to_decimal_minutes "$raw_val")

        echo "  ${platform_compiler}: ${raw_val:-null} -> ${formatted_val:-empty} min"
        row_data["$platform_compiler"]="$formatted_val"
    done

    # Write Header Row
    {
        printf "built-in"
        for col in "${COLUMNS[@]}"; do
            printf ",%s" "$col"
        done
        printf "\n"

        # Write Data Row
        printf ""
        for col in "${COLUMNS[@]}"; do
            printf ",%s" "${row_data[$col]}"
        done
        printf "\n"
    } > "$csv_file"

    echo "#### Wrote: $csv_file"
}

# ==============================================================================
# Main Execution
# ==============================================================================

rm -f "${OUTPUT_DIR}"/Initialize-*.csv "${OUTPUT_DIR}"/Build-*.csv "${OUTPUT_DIR}"/Test-*.csv "${OUTPUT_DIR}/WallTime.csv"

# Determine branch/PR prefix for chart filenames
BRANCH_PREFIX=$(dirname "$BUILD_ID")
if [[ "$BUILD_ID" =~ ^PR- ]]; then
    CHART_SUFFIX="pipeline"
elif [[ "$BRANCH_PREFIX" != "." ]]; then
    CHART_SUFFIX="$BRANCH_PREFIX"
else
    CHART_SUFFIX="default"
fi

# 1. Generate Stage Duration CSVs (in decimal minutes)
# Uses .stats.time.real (from S3 time-wm_*.json) with fallback to legacy durationInMillis
for stage in "Initialize" "Build" "Test"; do
    stage_query=".stages[] | select(.name==\"${stage}\") | (.stats.time.real // ((.run.steps[]?.durationInMillis // empty) / 1000))"
    generate_csv "$stage_query" "${stage}-${CHART_SUFFIX}"
done

# 2. Generate Control Test WallTime CSV (in decimal minutes)
walltime_query='.stages[] | select(.name=="Test") | .run.steps[]?.tests[]? | select(.ExperimentName=="control_p8 intel") | .tasks[]? | select(.task=="control_p8_intel") | .WallTime'
generate_csv "$walltime_query" "WallTime"

echo "Done."
