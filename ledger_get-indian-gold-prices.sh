#!/usr/bin/env bash
# ==============================================================================
# Script: get_gold_rate.sh
# Purpose: Fetches latest gold rates from IBJA using JSON data from hidden fields.
# ==============================================================================
set -euo pipefail

# Configuration
ledger_dir="$HOME/accounts"
rates_file="$ledger_dir/journals/rates/rates_gold.journal"
gold_purities=("999" "916") # 24K and 22K
gold_symbols=("GOLD999" "GOLD916")
date_iso=$(date -I)

# Required tools check
command -v jq >/dev/null 2>&1 || { echo >&2 "jq is required."; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo >&2 "python3 is required."; exit 1; }

# Temporary files
temp_html=$(mktemp)
trap 'rm -f "$temp_html"' EXIT

# Fetch HTML
echo "Fetching gold rates from IBJA..."
curl -s "https://ibjarates.com/" --output "$temp_html" --insecure

# Extract JSON from hidden field 'Hdn'
# This field contains historical data used for charts and is more stable than scraping tables.
raw_json=$(grep 'id="Hdn"' "$temp_html" | sed 's/.*value=\"//;s/".*//' | head -n1)

if [[ -z "$raw_json" ]]; then
    echo "Error: Could not find 'Hdn' field in IBJA HTML. The website structure might have changed."
    exit 1
fi

# Decode HTML entities and parse
# Note: JSON values are typically per 10g for gold. 
# We divide by 10 to get the price per 1 gram as per existing journal convention.
decoded_json=$(python3 -c "import html, sys; print(html.unescape(sys.stdin.read()))" <<< "$raw_json")

# Process each purity defined in configuration
for i in "${!gold_purities[@]}"; do
    purity="${gold_purities[i]}"
    symbol="${gold_symbols[i]}"
    json_key="purity${purity}"
    
    # Extract latest date and rate from the JSON arrays
    # JSON Date format: "dd/mm/yyyy"
    latest_date_raw=$(echo "$decoded_json" | jq -r '.labels[-1]')
    
    # Convert date to yyyy-mm-dd for hledger
    # Using awk for simple reformatting
    latest_date=$(echo "$latest_date_raw" | awk -F/ '{print $3"-"$2"-"$1}')
    
    # Get the last numeric rate in the array
    latest_rate_raw=$(echo "$decoded_json" | jq -r ".${json_key}[-1]")
    
    if [[ -n "$latest_rate_raw" && "$latest_rate_raw" != "null" ]]; then
        # Calculate price per 1 gram (JSON value / 10)
        rate=$(awk "BEGIN {printf \"%.2f\", $latest_rate_raw / 10}")
        
        # Check if this specific price directive already exists to avoid duplicates
        if grep -q "P $latest_date \"$symbol\" ₹$rate" "$rates_file" 2>/dev/null; then
            echo "Rate for $symbol on $latest_date (₹$rate) already exists."
        else
            echo "P $latest_date \"$symbol\" ₹$rate" | tee -a "$rates_file"
        fi
    else
        echo "Warning: Could not extract rate for $symbol from JSON."
    fi
done

# Final cleanup: deduplicate the journal file while preserving order
awk '!seen[$0]++' "$rates_file" > "${rates_file}.tmp" && mv "${rates_file}.tmp" "$rates_file"

echo "Gold rates update complete."
tail -n 5 "$rates_file"
