#!/usr/bin/env bash
###############################################################################
# Script to download latest rates for NPS schemes and save the price in ledger
#  format
# Use the scheme ID (e.g. "SM001001") as the commodity symbol for the NPS units.
# You can find the scheme ID from this website:
#  https://npscra.nsdl.co.in/nav-search.php
# The scheme IDs follow the pattern SMXXXYYY
#  where XXX = PFM number (from 001 to 010, as of 2021-01-28)
#  and YYY = scheme number (from 001 to 014, depending on which
#  schemes are offered by the PFM)
###############################################################################

# Enable debug mode (set to 1 to enable, 0 to disable)
DEBUG=1

debug_log() {
  if [[ $DEBUG -eq 1 ]]; then
    echo "[DEBUG $(date '+%Y-%m-%d %H:%M:%S')] $*" >&2
  fi
}

debug_log "=== Script started ==="

ledger_dir=~/accounts
rates_file=$ledger_dir/journals/rates/rates_nps.journal
debug_log "Ledger dir: $ledger_dir"
debug_log "Rates file: $rates_file"

# Check if rates file exists and is writable
if [[ ! -f $rates_file ]]; then
  debug_log "WARNING: Rates file does not exist: $rates_file"
else
  debug_log "Rates file exists and has $(wc -l < "$rates_file") lines"
fi

debug_log "Running: hledger commodities | grep -o '\bSM\w*'"
hledger commodities | grep -o '\bSM\w*' > /tmp/hledger-nps-commodities
commodity_count=$(wc -l < /tmp/hledger-nps-commodities)
debug_log "Found $commodity_count NPS commodities"
if [[ $DEBUG -eq 1 && $commodity_count -gt 0 ]]; then
  debug_log "Commodities found:"
  cat /tmp/hledger-nps-commodities >&2
fi

n=0
date=$(date "+%d%m%Y")
debug_log "Today's date (ddmmyyyy format): $date"

print_rate() {
  debug_log "=== Entering print_rate function ==="
  debug_log "Processing file: /tmp/NAV_File_$ddmmyyyy.zip"
  
  if [[ ! -f /tmp/NAV_File_$ddmmyyyy.zip ]]; then
    debug_log "ERROR: ZIP file not found: /tmp/NAV_File_$ddmmyyyy.zip"
    return 1
  fi
  
  debug_log "Unzipping and processing NAV file..."
  local temp_output=$(mktemp)
  
  gunzip -k </tmp/NAV_File_$ddmmyyyy.zip \
    | tee >(debug_log "Raw CSV lines: $(wc -l)") \
    | grep -f /tmp/hledger-nps-commodities \
    | tee >(debug_log "Lines matching commodities: $(wc -l)") \
    | sort \
    | awk -F"," '{printf("\"%s\";%s;%s;",$4,"₹"$6,$5);system("date -d "$1" --iso-8601");}' \
    | awk -F';' '{print "P",$4,$1,$2 "\t""  ; "$3}' \
    | tee "$temp_output" \
    | sponge -a $rates_file
  
  local new_entries=$(wc -l < "$temp_output")
  debug_log "Added $new_entries new rate entries to $rates_file"
  if [[ $DEBUG -eq 1 && $new_entries -gt 0 ]]; then
    debug_log "Sample entries added:"
    head -n 3 "$temp_output" >&2
  fi
  rm -f "$temp_output"
  
  debug_log "=== Exiting print_rate function ==="
}

if [ -s /tmp/NAV_File_${date}.zip ]; then
  debug_log "Today's NAV file already exists: /tmp/NAV_File_${date}.zip"
  debug_log "File size: $(ls -lh /tmp/NAV_File_${date}.zip | awk '{print $5}')"
  debug_log "Showing last 6 lines of rates file:"
  tail -n 6 $rates_file
  debug_log "=== Script finished (cached file used) ==="
  exit
else
  debug_log "Today's NAV file not found. Starting download loop..."
  while [[ $n -gt -1 ]]; do
    ddmmyyyy=$(date -d "- $n days" "+%d%m%Y")
    url="https://www.npscra.proteantech.in/download/NAV_File_$ddmmyyyy.zip"
    debug_log "Attempt $n: Trying date $ddmmyyyy"
    debug_log "URL: $url"
    
    code=$(curl -fOL -w '%{http_code}' "$url" --output-dir /tmp/)
    debug_log "HTTP response code: $code"
    
    if [[ $code = 404 ]]; then
      debug_log "File not found (404). Incrementing n to $((n+1))"
      (( n=n+1 ))
    else
      debug_log "File downloaded successfully (HTTP $code)"
      debug_log "Downloaded file size: $(ls -lh /tmp/NAV_File_$ddmmyyyy.zip 2>/dev/null | awk '{print $5}')"
      n=-1
      print_rate
      debug_log "Breaking out of download loop"
    fi
  done
fi

debug_log "Removing duplicate entries from rates file..."
original_lines=$(wc -l < "$rates_file")
awk ' !x[$0]++' $rates_file | sponge $rates_file
final_lines=$(wc -l < "$rates_file")
debug_log "Removed $((original_lines - final_lines)) duplicate lines"
debug_log "Final rates file has $final_lines lines"

debug_log "Showing last 6 lines of rates file:"
tail -n 6 $rates_file

debug_log "=== Script finished successfully ==="

