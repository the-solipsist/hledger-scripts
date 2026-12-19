#!/usr/bin/env bash
###############################################################################
# Script to download latest rates for NPS schemes and save the price in ledger
#  format
# Primary source: npsnav.in JSON API (https://npsnav.in/api/latest) — free, no
#  key; returns every scheme's NAV in one call. Data matches the official CRA.
# Fallback: official NPS CRA (Protean/NSDL) daily NAV archive, downloaded as a
#  zipped CSV from npscra.proteantech.in.
# Use the scheme ID (e.g. "SM001001") as the commodity symbol for the NPS units.
# You can find the scheme ID from this website:
#  https://npscra.nsdl.co.in/nav-search.php
# The scheme IDs follow the pattern SMXXXYYY
#  where XXX = PFM number (from 001 to 010, as of 2021-01-28)
#  and YYY = scheme number (from 001 to 014, depending on which
#  schemes are offered by the PFM)
###############################################################################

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
    if [[ "$DEBUG_LEVEL" -ge 4 ]]; then
        echo "[DEBUG] $*"
    fi
}

log_price() {
    if [[ "$DEBUG_LEVEL" -ge 2 ]]; then
        echo "[PRICE] $*"
    fi
}

log_verbose() {
    if [[ "$DEBUG_LEVEL" -ge 2 ]]; then
        echo "[VERBOSE] $*"
    fi
}

log_debug() {
    if [[ "$DEBUG_LEVEL" -ge 4 ]]; then
        echo "[DEBUG] $*"
    fi
}

log_verbose() {
    if [[ "$DEBUG_LEVEL" -ge 2 ]]; then
        echo "[VERBOSE] $*"
    fi
}

log_info "=== Script started ==="

ledger_dir=~/accounts
rates_file=$ledger_dir/journals/rates/rates_nps.journal
log_debug "Ledger dir: $ledger_dir"
log_debug "Rates file: $rates_file"

# Check if rates file exists and is writable
if [[ ! -f $rates_file ]]; then
  log_info "WARNING: Rates file does not exist: $rates_file"
else
  log_debug "Rates file exists and has $(wc -l < "$rates_file") lines"
fi

log_debug "Running: hledger commodities | grep -o '\bSM\w*'"
hledger commodities | grep -o '\bSM\w*' > /tmp/hledger-nps-commodities
commodity_count=$(wc -l < /tmp/hledger-nps-commodities)
log_info "Found $commodity_count NPS commodities"
if [[ "$DEBUG_LEVEL" -ge 2 && $commodity_count -gt 0 ]]; then
  log_debug "Commodities found:"
  log_debug "$(cat /tmp/hledger-nps-commodities)"
fi

# ============================================================================
# Primary source: npsnav.in JSON API (https://npsnav.in/nps-api)
# One call returns every NPS scheme; NAVs match the official CRA archive.
# ============================================================================
nps_updated=0
readarray -t nps_codes < <(grep -v '^[[:space:]]*$' /tmp/hledger-nps-commodities)

log_info "Fetching NPS NAVs from npsnav.in API..."
api_json=$(curl -s --max-time 30 "https://npsnav.in/api/latest" || true)
if [[ -n "$api_json" ]] && echo "$api_json" | jq -e '.data | length > 0' >/dev/null 2>&1; then
    for code in "${nps_codes[@]}"; do
        entry=$(echo "$api_json" | jq -r --arg c "$code" '.data[] | select(."Scheme Code"==$c) | [.NAV, ."Last Updated", ."Scheme Name"] | @tsv')
        if [[ -n "$entry" ]]; then
            read -r nav date_raw scheme <<< "$entry"
            if [[ -n "$nav" && "$nav" != "null" ]]; then
                # Convert DD-MM-YYYY to YYYY-MM-DD for hledger
                iso=$(printf '%s-%s-%s' "${date_raw:6:4}" "${date_raw:3:2}" "${date_raw:0:2}")
                printf 'P %s "%s" ₹%s\t  ; %s\n' "$iso" "$code" "$nav" "$scheme" >> "$rates_file"
                nps_updated=$((nps_updated + 1))
            else
                log_debug "No NAV for $code in npsnav.in API"
            fi
        else
            log_debug "No npsnav.in entry for $code"
        fi
    done
    log_info "Updated $nps_updated NPS NAVs from npsnav.in API"
else
    log_info "Warning: npsnav.in API unavailable; falling back to official CRA archive..."
fi

# ============================================================================
# Fallback: official NPS CRA (Protean/NSDL) NAV archive — zipped CSV per day.
# ============================================================================
if [[ $nps_updated -eq 0 ]]; then
n=0
date=$(date "+%d%m%Y")
log_debug "Today's date (ddmmyyyy format): $date"

print_rate() {
  log_debug "=== Entering print_rate function ==="
  log_info "Processing file: /tmp/NAV_File_$ddmmyyyy.zip"
  
  if [[ ! -f /tmp/NAV_File_$ddmmyyyy.zip ]]; then
    echo "ERROR: ZIP file not found: /tmp/NAV_File_$ddmmyyyy.zip" >&2
    return 1
  fi
  
  log_verbose "Unzipping and processing NAV file..."
  local temp_output=$(mktemp)

  # The NAV CSV is inside a ZIP archive (current server format); the .out
  # member holds the data. Older archives were plain gzip — handle both.
  if unzip -t "/tmp/NAV_File_$ddmmyyyy.zip" >/dev/null 2>&1; then
    decompress_cmd=(unzip -p "/tmp/NAV_File_$ddmmyyyy.zip" 'NAV_File_*.out')
  else
    decompress_cmd=(gunzip -kc "/tmp/NAV_File_$ddmmyyyy.zip")
  fi

  "${decompress_cmd[@]}" 2>/dev/null \
    | tee >(log_verbose "Raw CSV lines: $(wc -l)") \
    | grep -f /tmp/hledger-nps-commodities \
    | tee >(log_verbose "Lines matching commodities: $(wc -l)") \
    | sort \
    | awk -F"," '{printf("\"%s\";%s;%s;",$4,"₹"$6,$5);system("date -d "$1" --iso-8601");}' \
    | awk -F';' '$4 ~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}$/ && $1 != "" && $2 != "" {print "P",$4,$1,$2 "\t""  ; "$3}' \
    | tee "$temp_output" \
    | sponge -a $rates_file
  
  local new_entries=$(wc -l < "$temp_output")
  log_info "Added $new_entries new rate entries to $rates_file"
  if [[ "$DEBUG_LEVEL" -ge 3 ]]; then
    log_verbose "Sample entries added:"
    head -n 3 "$temp_output" >&2
  fi
  rm -f "$temp_output"

  log_debug "=== Exiting print_rate function ==="
}

# Only reuse a cached archive if it's actually a valid NAV archive — a 404
# HTML page saved by a failed download must not be treated as today's file.
if [ -s /tmp/NAV_File_${date}.zip ] \
  && (unzip -t /tmp/NAV_File_${date}.zip >/dev/null 2>&1 \
      || gzip -t /tmp/NAV_File_${date}.zip >/dev/null 2>&1); then
  log_info "Today's NAV file already exists: /tmp/NAV_File_${date}.zip"
  log_debug "File size: $(ls -lh /tmp/NAV_File_${date}.zip | awk '{print $5}')"
  log_info "Showing last 6 lines of rates file:"
  if [[ "$DEBUG_LEVEL" -ge 2 ]]; then
      tail -n 6 $rates_file
  fi
  log_info "=== Script finished (cached file used) ==="
  exit
else
  log_info "Today's NAV file not found. Starting download loop..."
  while [[ $n -ge 0 && $n -lt 30 ]]; do
    ddmmyyyy=$(date -d "- $n days" "+%d%m%Y")
    url="https://www.npscra.proteantech.in/download/NAV_File_$ddmmyyyy.zip"
    log_debug "Attempt $n: Trying date $ddmmyyyy"
    log_debug "URL: $url"

    code=$(curl -sOL -H 'User-Agent: Mozilla/5.0' -w '%{http_code}' "$url" --output-dir /tmp/ --max-time 30)
    log_debug "HTTP response code: $code"

    if [[ $code != 200 ]]; then
      log_debug "Not a valid download (HTTP $code). Trying previous day."
      (( n=n+1 ))
      continue
    fi

    # The site returns HTTP 200 with an HTML error page for days where the
    # NAV file is not published yet. Only accept actual NAV archives — the
    # server currently serves ZIP files (it used to serve gzip) — otherwise
    # the HTML gets scraped into garbage price directives.
    if ! unzip -t "/tmp/NAV_File_$ddmmyyyy.zip" >/dev/null 2>&1 \
      && ! gzip -t "/tmp/NAV_File_$ddmmyyyy.zip" 2>/dev/null; then
      log_info "Downloaded file is not a NAV archive (HTTP $code), trying previous day"
      (( n=n+1 ))
      continue
    fi

    log_info "File downloaded successfully (HTTP $code)"
    log_debug "Downloaded file size: $(ls -lh /tmp/NAV_File_$ddmmyyyy.zip 2>/dev/null | awk '{print $5}')"
    n=-1
    print_rate
    log_debug "Breaking out of download loop"
  done
fi
fi

log_info "Removing duplicate entries from rates file..."
original_lines=$(wc -l < "$rates_file")
awk ' !x[$0]++' $rates_file | sponge $rates_file
final_lines=$(wc -l < "$rates_file")
log_info "Removed $((original_lines - final_lines)) duplicate lines"
log_debug "Final rates file has $final_lines lines"

log_info "=== Script finished successfully ==="

