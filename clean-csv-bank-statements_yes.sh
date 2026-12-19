#!/usr/bin/env bash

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

log_info "Processing Yes Bank statement: $FILE"

log_debug "Removing lines before 'Txn'..."
sed -i.bak '/^Txn/,$!d' "$FILE"	# delete lines before the line starting with 'Txn'

log_debug "Removing single quotes..."
sed -i "s/'//g" "$FILE"		# remove all single quotes

log_debug "Removing leading whitespace..."
sed -i 's/^[ \t]*//' "$FILE"		# remove all tabs

log_debug "Removing empty lines..."
sed -i '/^$/d' "$FILE"		# 

log_debug "Removing 'Specified' lines..."
sed -i '/^Specified/ d' "$FILE"	# remove lines starting with "Specified"

log_debug "Removing 'Account' lines..."
sed -i '/^Account/ d' "$FILE"	# remove lines starting with "Account"

log_debug "Removing 'Opening' lines..."
sed -i '/^Opening/ d' "$FILE"	# remove lines starting with "Closing"

log_debug "Removing 'Closing' lines..."
sed -i '/^Closing/ d' "$FILE"	# remove lines 

log_debug "Removing first line if it starts with 'Txn' (header)..."
sed -i '1n;/^Txn/d' "$FILE"

log_debug "Removing duplicates..."
awk -i inplace '!a[$0]++' "$FILE"

log_info "Processing complete for $FILE"
