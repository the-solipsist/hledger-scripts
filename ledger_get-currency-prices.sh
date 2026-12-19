#!/usr/bin/env bash
#
# Fetches latest currency exchange rates and updates hledger prices.
# Uses the selected API to validate which commodities are actual currencies.
#
# Usage: get_currency_prices.sh [options] [service]
#   service: currencybeacon (default), alphavantage, fixer, currconv, frankfurter
#
# Examples:
#   get_currency_prices.sh                          # Default: fetch with progress
#   get_currency_prices.sh --quiet                  # Silent mode for cron/systemd
#   get_currency_prices.sh --debug=2 frankfurter    # Verbose, free ECB API (no key)
#
# frankfurter (https://frankfurter.dev) is a free, no-key API based on ECB daily
# reference rates. It covers ~30 major currencies; unsupported codes are skipped.

set -euo pipefail

# ==============================================================================
# Configuration & Argument Parsing
# ==============================================================================

DEBUG_LEVEL="${DEBUG_LEVEL:-1}"
base_currency="INR"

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
            cat << 'EOF'
Usage: get_currency_prices.sh [options] [service]

Fetches latest currency exchange rates and updates hledger prices.

Options:
  -q, --quiet       Quiet mode (no output unless error)
  --debug=LEVEL     Set debug level (0=Quiet, 1=Info, 2=Verbose)
  -h, --help        Show this help message

Arguments:
  service           API service to use:
                    currencybeacon (default), alphavantage, fixer, currconv,
                    frankfurter (free, no key, ECB daily reference rates)

Examples:
  get_currency_prices.sh                    # Fetch with progress info
  get_currency_prices.sh --quiet            # Silent mode (for systemd)
  get_currency_prices.sh --debug=2 fixer    # Verbose, use Fixer API
  get_currency_prices.sh --debug=2 frankfurter  # Verbose, free no-key API
EOF
            exit 0
            ;;
        *)
            args+=("$1")
            shift
            ;;
    esac
done
set -- "${args[@]}"

# Set service from remaining arguments (or default)
service="${1:-currencybeacon}"

# ==============================================================================
# Logging Functions
# ==============================================================================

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

# ==============================================================================
# Setup
# ==============================================================================

ledger_dir="$HOME/accounts"
rates_file="$ledger_dir/journals/rates/rates_currency.journal"
latest_file="$ledger_dir/latest.journal"
key_file="$ledger_dir/scripts/rates/key_${service}-api.key"
[[ -f "$key_file" ]] || key_file="$ledger_dir/scripts/key_${service}-api.key"

# Validate service choice
valid_services=("alphavantage" "currencybeacon" "currconv" "fixer" "frankfurter")
if [[ " ${valid_services[*]} " != *" ${service} "* ]]; then
    echo "Error: Invalid service '$service'. Valid services are: ${valid_services[*]}" >&2
    exit 1
fi

# Load API Key (frankfurter is a free, no-key API)
if [[ "$service" == "frankfurter" ]]; then
    log_info "Frankfurter API: no key required"
elif [[ -f "$key_file" ]]; then
    # shellcheck disable=SC1090
    . "$key_file"
    log_debug "Loaded API key for $service"
else
    echo "Error: API key file not found at $key_file" >&2
    exit 1
fi

# Create temp files
temp_dir=$(mktemp -d)
currency_list="$temp_dir/currency-list"
ledger_commodities_file="$temp_dir/ledger-commodities"
ledger_currencies="$temp_dir/ledger-currencies"
valid_currencies="$temp_dir/valid-currencies"

trap 'rm -rf "$temp_dir"' EXIT

log_info "Using service: $service"

# ==============================================================================
# Step 1: Fetch Valid Currency List from API
# ==============================================================================

log_verbose "Fetching valid currency list from $service..."

if [[ "$service" == "alphavantage" ]]; then
    curl -s "https://www.alphavantage.co/physical_currency_list/" | \
        awk -F',' '{print $1}' > "$currency_list"
elif [[ "$service" == "currencybeacon" ]]; then
    curl -sL "https://api.currencybeacon.com/v1/currencies?api_key=${key}" | \
        jq -r '.response[].short_code' > "$currency_list"
elif [[ "$service" == "frankfurter" ]]; then
    # ECB-supported currencies (the API's own list ensures cross-referencing works)
    curl -sL "https://api.frankfurter.dev/v1/currencies" | \
        jq -r 'keys[]' > "$currency_list"
else
    # For other services, create a basic list of major currencies
    # These services validate on their end
    echo -e "USD\nEUR\nGBP\nCHF\nJPY\nAUD\nCAD\nCNY\nSGD\nHKD\nTHB\nKRW\nINR\nAED\nSAR\nZAR\nBRL\nMXN\nSEK\nNOK\nDKK\nNZD" > "$currency_list"
fi

log_debug "Fetched $(wc -l < "$currency_list") valid currencies"

# ==============================================================================
# Step 2: Extract Commodities from Ledger
# ==============================================================================

log_verbose "Extracting commodities from ledger..."

# Get all commodities from asset balances (column 4 in bare layout)
hledger -f "$latest_file" bal assets --layout=bare -0 -N 2>/dev/null | \
    awk '{print $4}' > "$ledger_commodities_file"

readarray -t ledger_commodities < "$ledger_commodities_file"

log_debug "Found ${#ledger_commodities[@]} commodities in ledger"

# ==============================================================================
# Step 3: Extract 3-Letter Currency Codes
# ==============================================================================

# Filter to 3-letter or 6-letter codes, extract first 3 letters
# This handles: USD (direct) and INF966L01BF7 (extract INF, but INF isn't a currency)
for c in "${ledger_commodities[@]}"; do
    if [[ "${#c}" == 6 || "${#c}" == 3 ]]; then
        echo "${c}" | cut -b1-3 >> "$ledger_currencies"
    fi
done

log_debug "Extracted $(sort -u "$ledger_currencies" | wc -l) unique 3-letter codes"

# ==============================================================================
# Step 4: Cross-Reference with Valid Currencies
# ==============================================================================

# Keep only codes that are in both the ledger AND the API's valid currency list
# This automatically filters out:
# - Cryptocurrencies (BTC, ETH, etc. - not in API list)
# - Reward points (SRZ, YRP, YRZ - not in API list)  
# - Mutual fund codes (INF, INE - not in API list)
# - Base currency (INR - handled separately)

grep -w -o -f "$currency_list" "$ledger_currencies" | sort -u > "$valid_currencies"
readarray -t foreign_currencies < "$valid_currencies"

if [[ ${#foreign_currencies[@]} -eq 0 ]]; then
    log_info "No foreign currencies found in ledger. Nothing to fetch."
    exit 0
fi

log_info "Currencies to fetch: ${foreign_currencies[*]}"

# ==============================================================================
# Step 5: Fetch Rates
# ==============================================================================

for foreign_currency in "${foreign_currencies[@]}"; do
    log_verbose "Fetching rate for $foreign_currency..."
    
    if [[ "$service" == "alphavantage" ]]; then
        site="https://www.alphavantage.co/query?function=CURRENCY_EXCHANGE_RATE&from_currency=${foreign_currency}&to_currency=${base_currency}&apikey=${key}"
        extract_rate() { jq -r '.[]["5. Exchange Rate"]'; }
        sleep 15s  # Rate limit
    elif [[ "$service" == "fixer" ]]; then
        site="http://data.fixer.io/api/convert?access_key=${key}&from=${foreign_currency}&to=${base_currency}&amount=1"
        extract_rate() { jq -r '.result'; }
    elif [[ "$service" == "frankfurter" ]]; then
        # Free ECB-based API. Some ledger currencies aren't covered (e.g. AED,
        # EGP, LKR, PKR, VND) — those are skipped with a warning, not errored.
        site="https://api.frankfurter.dev/v1/latest?from=${foreign_currency}&to=${base_currency}"
        log_verbose "URL: $site"
        rate=$(curl -sL --max-time 30 "$site" | jq -r '.rates.INR')
        if [[ "$rate" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
            echo "P $(date -I) $foreign_currency ₹$rate" >> "$rates_file"
        else
            log_info "Warning: Frankfurter has no rate for $foreign_currency (skipping)"
        fi
        continue
    elif [[ "$service" == "currconv" ]]; then
        site="https://free.currconv.com/api/v7/convert?q=${foreign_currency}_${base_currency}&compact=yes&apiKey=${key}"
        extract_rate() { jq -r '.results[].val'; }
    elif [[ "$service" == "currencybeacon" ]]; then
        site="https://api.currencybeacon.com/v1/convert?from=${foreign_currency}&to=${base_currency}&amount=1&api_key=${key}"
        log_debug "URL: ${site/${key}/****}"
        extract_rate() { jq -r '.value'; }
    fi
    
    # Fetch and append rate
    if [[ "$DEBUG_LEVEL" -ge 2 ]]; then
        echo "$site"
    fi
    
    curl -s "$site" | \
        extract_rate | \
        awk -v c="$foreign_currency" '{print "P",strftime("%Y-%m-%d"),c,"₹"$1}' >> "$rates_file"
done

# ==============================================================================
# Step 6: Deduplicate and Verify
# ==============================================================================

# Remove duplicate entries while preserving order
awk '!seen[$0]++' "$rates_file" | sponge "$rates_file"

log_info "Success: Rates updated in $rates_file"

if [[ "$DEBUG_LEVEL" -ge 1 ]]; then
    echo ""
    echo "Latest rates:"
    tail -n 10 "$rates_file"
fi
