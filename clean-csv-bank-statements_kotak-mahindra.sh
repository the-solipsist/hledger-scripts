#!/bin/bash

# Default debug level (1=Info)
DEBUG_LEVEL="${DEBUG_LEVEL:-1}"

usage() {
    echo "Usage: $0 [options] <csv_file>"
    echo "Options:"
    echo "  -q, --quiet       Quiet mode (no output unless error)"
    echo "  --debug=LEVEL     Set debug level (0=Quiet, 1=Info, 2=Verbose)"
    echo "  -h, --help        Show this help message"
}

# Parse arguments
args=()
while [[ $# -gt 0 ]]; do
    case $1 in
        -q|--quiet)
            DEBUG_LEVEL=0
            shift
            ;;
        --debug=*)
            DEBUG_LEVEL="${1#*=}"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            args+=("$1")
            shift
            ;;
    esac
done
set -- "${args[@]}"

log_info() {
    if [[ "$DEBUG_LEVEL" -ge 1 ]]; then
        echo "[INFO] $*"
    fi
}

log_debug() {
    if [[ "$DEBUG_LEVEL" -ge 2 ]]; then
        echo "[DEBUG] $*"
    fi
}

if [[ -z "$1" ]]; then
    echo "Error: No file specified." >&2
    usage
    exit 1
fi

FILE="$1"

log_info "Processing Kotak Mahindra statement: $FILE"

log_debug "Removing lines before 'Sl' in $FILE"
sed -i.bak '/Sl/,$!d' "$FILE"	# remove lines before "Sl"

log_debug "Removing lines after 'Opening balance' in $FILE"
sed -i '/^Opening/,$d' "$FILE"	# remove lines after "Opening balance"

log_debug "Removing '=\"' patterns in $FILE"
sed -i 's/"="//g' "$FILE"		# remove all "="

log_debug "Cleaning up triple quotes in $FILE"
sed -i 's/\"\"\"/\"/g' "$FILE"	# remove all additional quotes

log_info "Processing complete for $FILE"
