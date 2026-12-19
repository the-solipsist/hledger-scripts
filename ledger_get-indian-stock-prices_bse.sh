#!/usr/bin/env bash

set -euo pipefail

# Debug levels: 0=Quiet, 1=Info, 2=Verbose
# Default to environment variable or 1 (Info) if not set.
DEBUG_LEVEL="${DEBUG_LEVEL:-1}"

usage() {
    echo "Usage: $0 [options]"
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

log_verbose() {
    if [[ "$DEBUG_LEVEL" -ge 2 ]]; then
        echo "[VERBOSE] $*"
    fi
}

log_price() {
    if [[ "$DEBUG_LEVEL" -ge 2 ]]; then
        echo "[PRICE] $*"
    fi
}

ledger_dir="$HOME/accounts"
rates_file="$ledger_dir/journals/rates/rates_stocks.journal"
url="https://www.bseindia.com/download/BhavCopy/Equity"

date=$(date "+%d%m%y")
date_iso=$(date "+%Y%m%d")
n=0

print_rates() {
  log_verbose "Processing BSE BhavCopy..."
  cat "/tmp/BhavCopy_BSE_CM_0_0_0_${date_iso}_F_0000.CSV" \
    | grep -f /tmp/hledger-stock-commodities \
    | sort \
    | tr -d '\r' \
    | awk -F"," '{print "P", $1, "\x22" $7 "\x22", "₹" $18 "\t" "  ; " $8}' \
    | sponge -a "$rates_file"
  log_info "Rates appended to $rates_file"
}

log_debug "Fetching stock commodities from ledger..."
hledger commodities | grep -E '^IN.[0-9]+' > /tmp/hledger-stock-commodities

ok=0
if [ -s "/tmp/EQ_ISINCODE_${date}.zip" ]; then
  log_info "BSE BhavCopy already exists."
  if [[ "$DEBUG_LEVEL" -ge 2 ]]; then
    tail -n 10 "$rates_file"
  fi
  exit
else
  log_info "Downloading BSE BhavCopy..."
  while [ "$n" -ge 0 ] && [ "$n" -lt 30 ] && [ "$ok" -eq 0 ]; do
    date=$(date -d "- $n days" "+%d%m%y")
    date_iso=$(date -d "- $n days" "+%Y%m%d")
    full_url="$url/BhavCopy_BSE_CM_0_0_0_${date_iso}_F_0000.CSV"

    curl_opts=( --silent --location --output-dir "/tmp" --fail --remote-name --max-time 30)
    # Using '|| true' to prevent exit on 404 since we handle it in the loop
    code=$(curl -w "%{http_code}" "${curl_opts[@]}" "$full_url" || echo "404")
    local_csv="/tmp/BhavCopy_BSE_CM_0_0_0_${date_iso}_F_0000.CSV"

    if [[ "$code" != "200" ]]; then
      ((n=n+1))
      log_debug "Download failed with $code, trying previous day."
      log_debug "n=$n"
      continue
    fi

    # BSE returns HTTP 200 with an HTML page when the BhavCopy is not yet
    # published. Treat it as unavailable rather than scraping garbage.
    if head -c 200 "$local_csv" 2>/dev/null | grep -q '<' ; then
      log_info "Downloaded file is not a BhavCopy (HTML page), trying previous day"
      log_debug "n=$n"
      ((n=n+1))
      continue
    fi

    ok=1
    n=-1
    log_debug "Download successful."
    log_debug "n=$n"
    log_debug "full_url=$full_url"
    log_debug "code=$code"
  done
fi

if [[ "$ok" -eq 1 ]]; then
  print_rates
else
  echo "No valid BSE BhavCopy found in the last 30 days" >&2
  exit 1
fi
log_info "Deduplicating rates..."
awk ' !x[$0]++' "$rates_file" \
  | sponge "$rates_file"

if [[ "$DEBUG_LEVEL" -ge 3 ]]; then
  tail -n 10 "$rates_file"
fi