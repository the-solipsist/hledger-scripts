#!/usr/bin/env bash
# ==============================================================================
# Script: get_gold_rate.sh
# Purpose: Fetches latest gold rates from IBJA using JSON data from hidden fields.
# ==============================================================================
set -euo pipefail

# Debug levels: 0=Quiet, 1=Info, 2=Verbose
# Default to environment variable or 1 (Info) if not set.
DEBUG_LEVEL="${DEBUG_LEVEL:-1}"

usage() {
    echo "Usage: $0 [options] [date]"
    echo ""
    echo "Fetch gold rates from IBJA and update hledger prices."
    echo ""
    echo "Options:"
    echo "  -q, --quiet       Quiet mode (no output unless error)"
    echo "  --debug           Enable verbose debug output"
    echo "  --debug=LEVEL     Set debug level (0=Quiet, 1=Info, 2=Verbose)"
    echo "  --dry-run         Preview without writing to rates file"
    echo "  -h, --help        Show this help message"
    echo ""
    echo "Date:"
    echo "  (none)              Live mode: fetch latest rate"
    echo "  YYYY-MM-DD          Fetch rate for a specific date"
    echo "  YYYY-MM-DD..YYYY-MM-DD  Fetch rates for a date range"
    echo "  -N                  Fetch rates for last N days"
    echo ""
    echo "Examples:"
    echo "  $0                              # Latest rate"
    echo "  $0 2026-09-15                   # Rate for 15-Sep-2026"
    echo "  $0 2026-09-01..2026-09-15       # Rates for a range"
    echo "  $0 -7                           # Last 7 days"
    echo "  $0 --dry-run -7                 # Preview without writing"
}

# Parse arguments
args=()
date_arg=""
dry_run=false
while [[ $# -gt 0 ]]; do
    case $1 in
        -q|--quiet)
            DEBUG_LEVEL=0
            shift
            ;;
        --debug)
            DEBUG_LEVEL=2
            shift
            ;;
        --debug=*)
            DEBUG_LEVEL="${1#*=}"
            shift
            ;;
        --dry-run)
            dry_run=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            if [[ -n "$date_arg" ]]; then
                echo "Error: multiple date arguments provided" >&2
                exit 1
            fi
            date_arg="$1"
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

# Configuration
ledger_dir="$HOME/accounts"
rates_file="$ledger_dir/journals/rates/rates_gold.journal"
gold_purities=("999" "916") # 24K and 22K
gold_symbols=("GOLD999" "GOLD916")

# Required tools check
command -v jq >/dev/null 2>&1 || { echo >&2 "jq is required."; exit 1; }

# Temporary files
temp_html=$(mktemp)
trap 'rm -f "$temp_html"' EXIT

# Parse date argument into an ISO range (same convention as get_mf_nav.sh).
# Empty date_arg = live mode (latest only).
backfill=false
range_start=""
range_end=""
range_label=""
if [[ -n "$date_arg" ]]; then
    backfill=true
    if [[ "$date_arg" =~ ^-?[0-9]+$ ]]; then
        # Relative days: -7 means "last 7 days including today".
        days="${date_arg#-}"
        range_start=$(date -d "-${days} days" "+%Y-%m-%d")
        range_end=$(date "+%Y-%m-%d")
        range_label="last $days days (${range_start} to ${range_end})"
    elif [[ "$date_arg" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2})\.\.([0-9]{4}-[0-9]{2}-[0-9]{2})$ ]]; then
        range_start="${BASH_REMATCH[1]}"
        range_end="${BASH_REMATCH[2]}"
        range_label="$range_start to $range_end"
    elif [[ "$date_arg" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
        range_start="$date_arg"
        range_end="$date_arg"
        range_label="$date_arg"
    else
        echo "Error: Invalid date: '$date_arg'. Use YYYY-MM-DD, YYYY-MM-DD..YYYY-MM-DD, or -N" >&2
        exit 1
    fi
    # Validate dates are parseable.
    date -d "$range_start" "+%Y-%m-%d" >/dev/null || { echo "Error: Invalid start date: '$range_start'" >&2; exit 1; }
    date -d "$range_end" "+%Y-%m-%d" >/dev/null || { echo "Error: Invalid end date: '$range_end'" >&2; exit 1; }
    log_info "Fetching gold rates for $range_label..."
fi

# Convert a raw date (dd/mm/yyyy or YYYY-MM-DD) to ISO YYYY-MM-DD.
to_iso() {
    local raw="$1"
    if [[ "$raw" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
        echo "$raw"
    else
        echo "$raw" | awk -F/ '{print $3"-"$2"-"$1}'
    fi
}

# Emit one price directive (per 10g raw value -> per 1g journal line).
# Honours --dry-run: print instead of appending.
write_entry() {
    local iso_date="$1" symbol="$2" raw10g="$3"
    if [[ -z "$raw10g" || "$raw10g" == "null" ]]; then
        return 0
    fi
    local rate
    rate=$(awk "BEGIN {printf \"%.2f\", $raw10g / 10}")
    local line="P $iso_date \"$symbol\" ₹$rate"
    if [[ "$dry_run" == true ]]; then
        echo "[DRY-RUN] $line"
    else
        if grep -q "P $iso_date \"$symbol\" ₹$rate" "$rates_file" 2>/dev/null; then
            log_debug "Rate for $symbol on $iso_date (₹$rate) already exists."
        else
            log_verbose "Adding rate: $line"
            echo "$line" >> "$rates_file"
        fi
    fi
}

# Fetch HTML
log_info "Fetching gold rates from IBJA..."
# Do not let a failed scrape abort the script — it triggers the API fallback below.
curl -s -A "Mozilla/5.0" "https://ibjarates.com/" --output "$temp_html" --max-time 30 || true

# Extract JSON from hidden field 'HdnGold'
# This field contains historical data used for charts and is more stable than scraping tables.
# (Field was renamed from 'Hdn' to 'HdnGold' in ~Jan 2026.)
raw_json=$(grep 'id="HdnGold"' "$temp_html" | sed 's/.*value=\"//;s/".*//' | head -n1 || true)

decoded_json=""
if [[ -n "$raw_json" ]]; then
    # Decode HTML entities to get the raw JSON
    decoded_json=$(echo "$raw_json" | sed 's/&quot;/"/g')
fi

matched=0
if [[ -n "$decoded_json" ]]; then
    # Primary source covers both live and backfill: labels[] + purity arrays.
    count=$(echo "$decoded_json" | jq -r '.labels | length')
    if [[ "$backfill" == true ]]; then
        for ((idx = 0; idx < count; idx++)); do
            raw_date=$(echo "$decoded_json" | jq -r ".labels[$idx]")
            iso_date=$(to_iso "$raw_date")
            # ISO dates compare lexicographically.
            if [[ "$iso_date" < "$range_start" || "$iso_date" > "$range_end" ]]; then
                continue
            fi
            for i in "${!gold_purities[@]}"; do
                raw_rate=$(echo "$decoded_json" | jq -r ".purity${gold_purities[i]}[$idx] // \"null\"")
                write_entry "$iso_date" "${gold_symbols[i]}" "$raw_rate"
                matched=$((matched + 1))
            done
        done
        log_info "Found $matched gold entries for $range_label (primary HTML source)"
    else
        # Live mode: latest entry only.
        # Note: JSON values are per 10g for gold. We divide by 10 to get the price
        # per 1 gram as per existing journal convention.
        latest_date_raw=$(echo "$decoded_json" | jq -r '.labels[-1]')
        latest_date=$(to_iso "$latest_date_raw")
        for i in "${!gold_purities[@]}"; do
            latest_rate_raw=$(echo "$decoded_json" | jq -r ".purity${gold_purities[i]}[-1]")
            write_entry "$latest_date" "${gold_symbols[i]}" "$latest_rate_raw"
        done
    fi
else
    # Fallback: IBJA's official API is a paid subscription, so on HTML scrape
    # failure use the unofficial JSON wrapper (ibja-api.vercel.app), which mirrors
    # the same IBJA data.
    if [[ "$backfill" == true ]]; then
        # /history returns recent AM/PM rows (limited window, ~1 week); prefer
        # the PM close, fall back to AM when PM isn't published yet.
        log_info "IBJA HTML scrape failed; trying ibja-api.vercel.app/history fallback..."
        api_json=$(curl -s --max-time 30 "https://ibja-api.vercel.app/history" || true)
        if [[ -z "$api_json" ]] || ! echo "$api_json" | jq -e '.am' >/dev/null 2>&1; then
            echo "Error: Could not obtain gold rates from IBJA (HTML scrape and /history fallback both failed)." >&2
            exit 1
        fi
        while IFS= read -r raw_date; do
            [[ -z "$raw_date" ]] && continue
            iso_date=$(to_iso "$raw_date")
            if [[ "$iso_date" < "$range_start" || "$iso_date" > "$range_end" ]]; then
                continue
            fi
            p999=$(echo "$api_json" | jq -r --arg d "$raw_date" '([.pm[] | select(.date==$d) | .gold_999] | first) // ([.am[] | select(.date==$d) | .gold_999] | first) // "null"')
            p916=$(echo "$api_json" | jq -r --arg d "$raw_date" '([.pm[] | select(.date==$d) | .gold_916] | first) // ([.am[] | select(.date==$d) | .gold_916] | first) // "null"')
            write_entry "$iso_date" "GOLD999" "$p999"
            write_entry "$iso_date" "GOLD916" "$p916"
            matched=$((matched + 2))
        done < <(echo "$api_json" | jq -r '[.am[].date, .pm[].date] | unique[]' 2>/dev/null || true)
        log_info "Found $matched gold entries for $range_label (/history fallback)"
    else
        log_info "IBJA HTML scrape failed; trying ibja-api.vercel.app fallback..."
        api_json=$(curl -s --max-time 30 "https://ibja-api.vercel.app/latest" || true)
        if [[ -n "$api_json" ]] && [[ "$(echo "$api_json" | jq -r '.date // "null"')" != "null" ]]; then
            # Normalize the API response to the same {labels, purityNNN} shape used
            # below. Prefer the PM close; fall back to AM when PM isn't published yet.
            decoded_json=$(echo "$api_json" | jq -c \
                '{labels: [.date],
                  purity999: [.lblGold999_PM // .lblGold999_AM],
                  purity916: [.lblGold916_PM // .lblGold916_AM]}')
        fi
        if [[ -z "$decoded_json" ]]; then
            echo "Error: Could not obtain gold rates from IBJA (HTML scrape and API fallback both failed)." >&2
            exit 1
        fi
        latest_date_raw=$(echo "$decoded_json" | jq -r '.labels[-1]')
        latest_date=$(to_iso "$latest_date_raw")
        for i in "${!gold_purities[@]}"; do
            latest_rate_raw=$(echo "$decoded_json" | jq -r ".purity${gold_purities[i]}[-1]")
            write_entry "$latest_date" "${gold_symbols[i]}" "$latest_rate_raw"
        done
    fi
fi

if [[ "$dry_run" == true ]]; then
    log_info "Dry-run: no changes written."
else
    # Final cleanup: deduplicate journal file while preserving order
    awk '!seen[$0]++' "$rates_file" > "${rates_file}.tmp" && mv "${rates_file}.tmp" "$rates_file"
fi

log_price "Gold rates update complete."
if [[ "$DEBUG_LEVEL" -ge 3 ]]; then
  tail -n 5 "$rates_file"
fi
