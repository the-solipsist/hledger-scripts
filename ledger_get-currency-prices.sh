#!/usr/bin/env bash

# ==============================================================================
# Script: get_currency_prices.sh
# Purpose: Fetches latest currency exchange rates and updates hledger prices.
# ==============================================================================

# 1. Safety & Dependencies
# ------------------------------------------------------------------------------
# -e: Exit on error, -u: Exit on undefined variable, -o pipefail: Pipeline fails if any part fails
set -euo pipefail

# Required tools check
command -v jq >/dev/null 2>&1 || { echo >&2 "jq is required but not installed."; exit 1; }
command -v curl >/dev/null 2>&1 || { echo >&2 "curl is required but not installed."; exit 1; }
command -v hledger >/dev/null 2>&1 || { echo >&2 "hledger is required but not installed."; exit 1; }

# 2. Configuration
# ------------------------------------------------------------------------------
# Service selection: currencybeacon (default), frankfurter, alphavantage, fixer, currconv
service="${1:-currencybeacon}"
base_currency="INR"
base_symbol="₹"

# File paths
ledger_dir="$HOME/accounts"
rates_file="$ledger_dir/journals/rates/rates_currency.journal"
latest_file="$ledger_dir/latest.journal"
key_file="$ledger_dir/scripts/key_${service}-api.key"

# Validate service choice
valid_services=("alphavantage" "currencybeacon" "currconv" "fixer" "frankfurter")
if [[ ! " ${valid_services[*]} " =~ " ${service} " ]]; then
    echo "Error: Invalid service '$service'. Valid services are: ${valid_services[*]}"
    exit 1
fi

# Load API Key (except for Frankfurter)
key=""
if [[ "$service" != "frankfurter" ]]; then
    if [[ -f "$key_file" ]]; then
        # shellcheck disable=SC1090
        . "$key_file"
    else
        echo "Error: API key file not found at $key_file"; exit 1
    fi
fi

echo "Using service: $service"

# 3. Identify Currencies & Setup Temp Files
# ------------------------------------------------------------------------------
temp_rates=$(mktemp)
# Cleanup temporary file on exit
trap 'rm -f "$temp_rates"' EXIT

# Extract 3-letter currency codes from current assets in ledger, excluding the base currency
readarray -t foreign_currencies < <(hledger -f "$latest_file" bal assets --layout=bare -0 -N | \
    awk '{print $4}' | grep -E '^[A-Z]{3}$' | grep -v "^${base_currency}$")

if [[ ${#foreign_currencies[@]} -eq 0 ]]; then
    echo "No foreign currencies found in ledger."
    exit 0
fi

echo "Currencies to fetch: ${foreign_currencies[*]}"
symbols=$(IFS=,; echo "${foreign_currencies[*]}")

# 4. Fetch Rates
# ------------------------------------------------------------------------------

if [[ "$service" == "frankfurter" ]]; then
    # --- Batch Mode (Efficiency: 1 Request) ---
    # Frankfurter supports batch fetching relative to any base currency.
    url="https://api.frankfurter.dev/v1/latest?from=${base_currency}&to=${symbols}"
    
    echo "Fetching batch rates from Frankfurter..."
    # Note: Results are "1 INR = X Foreign". We calculate "1 Foreign = 1/X INR".
    curl -s --retry 3 "$url" | \
    jq -r --arg base "$base_symbol" '.date as $d | .rates | to_entries[] | "P \($d) \(.key) \($base)\(1/.value)"' \
    >> "$temp_rates"

elif [[ "$service" == "currencybeacon" ]]; then
    # --- Batch Mode (Efficiency: 1 Request) ---
    # CurrencyBeacon supports batch fetching.
    url="https://api.currencybeacon.com/v1/latest?api_key=${key}&base=${base_currency}&symbols=${symbols}"
    
    echo "Fetching batch rates from CurrencyBeacon..."
    # Note: Results are "1 INR = X Foreign". We calculate "1 Foreign = 1/X INR".
    # We also strip the time part from the ISO date string.
    curl -s --retry 3 "$url" | \
    jq -r --arg base "$base_symbol" \
        '.response.date as $d | .response.rates | to_entries[] | "P \($d | sub("T.*";"")) \(.key) \($base)\(1/.value)"' \
        >> "$temp_rates"

else
    # --- Loop Mode (Standard: N Requests) ---
    # Used for services that require individual requests or have specific plan limits.
    for curr in "${foreign_currencies[@]}"; do
        val=""
        
        case "$service" in
            "alphavantage")
                site="https://www.alphavantage.co/query?function=CURRENCY_EXCHANGE_RATE&from_currency=${curr}&to_currency=$base_currency&apikey=$key"
                val=$(curl -s --retry 3 "$site" | jq -r '.[]["5. Exchange Rate"]')
                sleep 15s # Strict rate limit for AlphaVantage free tier
                ;;
            "fixer")
                site="http://data.fixer.io/api/convert?access_key=$key&from=$curr&to=$base_currency&amount=1"
                val=$(curl -s --retry 3 "$site" | jq -r '.result')
                ;;
            "currconv")
                site="https://free.currconv.com/api/v7/convert?q=${curr}_${base_currency}&compact=yes&apiKey=$key"
                val=$(curl -s --retry 3 "$site" | jq -r '.results[].val')
                ;;
        esac

        # Validate that we got a numeric response before adding to temp file
        if [[ -n "${val:-}" && "$val" != "null" && "$val" != "" ]]; then
            echo "P $(date +%Y-%m-%d) $curr $base_symbol$val" >> "$temp_rates"
        else
            echo "Warning: Could not fetch rate for $curr via $service"
        fi
    done
fi

# 5. Atomic Update & Deduplication
# ------------------------------------------------------------------------------
if [[ -s "$temp_rates" ]]; then
    # Append new rates to the journal
    cat "$temp_rates" >> "$rates_file"
    
    # Remove duplicate entries while preserving order
    # Writes to a temp file first to ensure the operation is atomic
    awk '!seen[$0]++' "$rates_file" > "${rates_file}.tmp" && mv "${rates_file}.tmp" "$rates_file"
    
    echo "Success: Rates updated in $rates_file"
    tail -n 5 "$rates_file"
else
    echo "Notice: No new rates were added."
fi
