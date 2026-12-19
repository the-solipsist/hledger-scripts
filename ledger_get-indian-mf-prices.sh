#!/usr/bin/env bash
# Fetches mutual fund NAVs from AMFI and updates hledger prices.
# Live mode (no date) downloads NAVAll.txt for today.
# Historical mode (with date/range) uses AMFI's NAV report CSV.
#
# Examples:
#   get_mf_nav.sh                          # Today's NAVs
#   get_mf_nav.sh 2026-03-31               # NAVs for a specific date
#   get_mf_nav.sh 2026-03-01..2026-03-31   # NAVs for a range
#   get_mf_nav.sh -7                       # Last 7 days
#   get_mf_nav.sh --dry-run 2026-03-31     # Preview without writing

set -euo pipefail

# ─────────────────────────────────────────────
# Paths
# ─────────────────────────────────────────────
ledger_dir="$HOME/accounts"
rates_file="$ledger_dir/journals/rates/rates_mf.journal"
rates_dir=$(dirname "$rates_file")
stocks_file="$ledger_dir/journals/rates/rates_stocks.journal"
navall_base="/tmp/NAVAll"

# ─────────────────────────────────────────────
# Flags
# ─────────────────────────────────────────────
debug=false
dry_run=false

# ─────────────────────────────────────────────
# Argument parsing
# ─────────────────────────────────────────────
date_arg=""
manual_isin_file=""

for arg in "$@"; do
    case $arg in
        --debug) debug=true ;;            # Enable verbose debug output
        --debug=*) ;;                      # Silently accept --debug=N (from update-prices.sh)
        --dry-run) dry_run=true ;;         # Preview without writing to rates file
        --isin-list=*) manual_isin_file="${arg#*=}" ;;  # Use file instead of hledger
        -h|--help)
            echo "Usage: $0 [options] [date]"
            echo ""
            echo "Fetch mutual fund NAVs from AMFI and update hledger prices."
            echo ""
            echo "Options:"
            echo "  --debug             Enable debug output"
            echo "  --dry-run           Print entries without writing to rates file"
            echo "  --isin-list=FILE    Read ISINs from file instead of hledger"
            echo "  -h, --help          Show this help message"
            echo ""
            echo "Date:"
            echo "  (none)              Live mode: fetch today's NAVs (NAVAll.txt)"
            echo "  YYYY-MM-DD          Fetch NAVs for a specific date"
            echo "  YYYY-MM-DD..YYYY-MM-DD  Fetch NAVs for a date range"
            echo "  -N                  Fetch NAVs for last N days"
            echo ""
            echo "Examples:"
            echo "  $0                              # Today's NAVs"
            echo "  $0 2026-03-31                   # NAVs for 31-Mar-2026"
            echo "  $0 --dry-run 2026-01-01..2026-03-31  # Preview Q1 2026"
            exit 0
            ;;
        *)
            # Positional argument: date (YYYY-MM-DD, range, or relative days)
            if [ -n "$date_arg" ]; then
                echo "Error: multiple date arguments provided" >&2
                exit 1
            fi
            date_arg="$arg"
            ;;
    esac
done

# ─────────────────────────────────────────────
# Logging helpers
# ─────────────────────────────────────────────

debug_log() {
    if [ "$debug" = true ]; then
        echo "[DEBUG] $*" >&2
    fi
}

info() {
    echo "[INFO] $*" >&2
}

error_exit() {
    echo "[ERROR] $*" >&2
    exit 1
}

deduplicate_rates() {
    debug_log "Deduplicating entries in $rates_file..."
    awk '!x[$0]++' "$rates_file" | sponge "$rates_file"
    debug_log "Deduplication complete"
}

# ============================================================================
# ISIN list
# ============================================================================

# Get the list of INF-prefixed commodities from either a manual file or hledger.
# These are the mutual fund ISINs we need NAVs for.
if [ -n "$manual_isin_file" ]; then
    # Use user-supplied file (one ISIN per line, blank lines stripped).
    readarray -t isin_array < <(grep -v '^[[:space:]]*$' "$manual_isin_file")
else
    # Extract from hledger: take INF-prefixed commodities with non-zero balance.
    debug_log "Extracting ISINs using hledger..."
    isin_list=$(hledger bal assets --layout=bare -0 -N -O csv 2>/dev/null \
        | awk -F'","' '{print $2}' | grep 'INF' || true)
    if [ -z "$isin_list" ]; then
        error_exit "No ISINs found to process."
    fi
    readarray -t isin_array <<< "$isin_list"
fi

# Filter out ISINs that are already priced via rates_stocks.journal (e.g. ETFs).
if [ -f "$stocks_file" ]; then
    filtered_isins=()
    for isin in "${isin_array[@]}"; do
        if grep -q "$isin" "$stocks_file"; then
            debug_log "Skipping $isin — already covered by rates_stocks.journal"
        else
            filtered_isins+=("$isin")
        fi
    done
    isin_array=("${filtered_isins[@]}")
    if [ ${#isin_array[@]} -eq 0 ]; then
        error_exit "No MF-specific ISINs to process (all handled by rates_stocks.journal)."
    fi
fi

# Warn if the rates directory doesn't exist (write will fail later).
if [ ! -d "$rates_dir" ]; then
    echo "[WARN] Rates directory does not exist: $rates_dir" >&2
fi

debug_log "Found ${#isin_array[@]} MF ISINs to process"

# ============================================================================
# Live mode: download NAVAll.txt and extract today's NAVs
# ============================================================================

if [ -z "$date_arg" ]; then
    today=$(date -I)
    # Cache the downloaded file by date so repeated runs avoid re-downloading.
    nav_file="${navall_base}_${today}.txt"

    if [ ! -f "$nav_file" ]; then
        info "Downloading NAVAll.txt for $today..."
        curl -sSfL "https://portal.amfiindia.com/spages/NAVAll.txt" -o "$nav_file" \
            || error_exit "Failed to download NAVAll.txt"
        # AMFI sometimes redirects to an HTML page. Detect and abort if so.
        if head -1 "$nav_file" | grep -qi '<!DOCTYPE html\|<html\|<head'; then
            error_exit "NAVAll.txt is an HTML page. URL may have changed."
        fi
    else
        debug_log "Using cached NAVAll.txt: $nav_file"
    fi

    # NAVAll.txt format (since ~Aug 2026):
    #   Scheme Code;ISIN Growth;ISIN Reinvest;Scheme Name;Plan;Option;NAV;Date
    # AMFI added the Plan/Option columns, shifting NAV from field 5 to field 7.
    # ISIN is in field 2 or 3, NAV in field 7, scheme name in field 4, date in field 8.
    for isin in "${isin_array[@]}"; do
        result=$(awk -F';' -v isin="$isin" '
            $2 == isin || $3 == isin {
                print $7 "|" $4 "|" $8
                exit
            }
        ' "$nav_file")

        if [ -n "$result" ]; then
            nav_val="${result%%|*}"
            rest="${result#*|}"
            scheme_name="${rest%|*}"
            nav_date_str="${rest##*|}"
            # Prefer the NAV's own date from the file (correct on holidays/weekends);
            # fall back to today if the field is missing.
            nav_date=$(date -d "$nav_date_str" "+%Y-%m-%d" 2>/dev/null || echo "$today")
            line="P $nav_date \"$isin\" ₹$nav_val\t  ; $scheme_name"
            if [ "$dry_run" = true ]; then
                echo "[DRY-RUN] $line"
            else
                echo -e "$line" >> "$rates_file"
            fi
        else
            echo "[WARN] ISIN $isin not found in NAVAll.txt." >&2
        fi
    done

# ============================================================================
# Historical mode: AMFI CSV by date, range, or relative days
# ============================================================================

else
    amfi_start=""
    amfi_end=""
    range_label=""

    # Parse the date argument into AMFI's DD-Mon-YYYY format.
    if [[ "$date_arg" =~ ^-?[0-9]+$ ]]; then
        # Relative days: -7 means "last 7 days including today".
        days="${date_arg#-}"
        amfi_start=$(date -d "-${days} days" "+%d-%b-%Y")
        amfi_end=$(date "+%d-%b-%Y")
        range_label="last $days days (${amfi_start} to ${amfi_end})"
    elif [[ "$date_arg" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2})\.\.([0-9]{4}-[0-9]{2}-[0-9]{2})$ ]]; then
        # Explicit range: YYYY-MM-DD..YYYY-MM-DD.
        start_date="${BASH_REMATCH[1]}"
        end_date="${BASH_REMATCH[2]}"
        amfi_start=$(date -d "$start_date" "+%d-%b-%Y")
        amfi_end=$(date -d "$end_date" "+%d-%b-%Y")
        range_label="$start_date to $end_date"
    elif [[ "$date_arg" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
        # Single date: YYYY-MM-DD.
        amfi_start=$(date -d "$date_arg" "+%d-%b-%Y")
        amfi_end="$amfi_start"
        range_label="$date_arg"
    else
        error_exit "Invalid date: '$date_arg'. Use YYYY-MM-DD, YYYY-MM-DD..YYYY-MM-DD, or -N"
    fi

    info "Fetching NAVs for $range_label..."

    # Download the AMFI CSV for the requested date range.
    # Returns all schemes at once, no per-ISIN API calls needed.
    amfi_url="https://portal.amfiindia.com/DownloadNAVHistoryReport_Po.aspx"
    amfi_url+="?tp=1&frmdt=${amfi_start}&todt=${amfi_end}"

    temp_csv=$(mktemp)
    if ! curl -sL --max-time 30 "$amfi_url" -o "$temp_csv"; then
        rm -f "$temp_csv"
        error_exit "Failed to download NAV data for $range_label"
    fi
    if head -1 "$temp_csv" | grep -qi '<!DOCTYPE html\|<html\|<head'; then
        rm -f "$temp_csv"
        error_exit "AMFI returned an HTML page instead of CSV data for $range_label"
    fi

    # CSV format (since ~Aug 2026): Scheme Code;NAV Name;Plan;Option;
    # ISIN Div Payout/ISIN Growth;ISIN Div Reinvestment;Net Asset Value;Date
    # AMFI added Plan/Option columns and reordered fields, so ISIN is now in
    # fields 5/6 and NAV in field 7 (was 3/4 and 5). Date is field 8.
    # Data lines start with a digit (section headers and blanks are filtered out).
    matched=0
    for isin in "${isin_array[@]}"; do
        results=$(awk -F';' -v isin="$isin" '
            $1 ~ /^[0-9]+$/ && ($5 == isin || $6 == isin) && $7 != "" {
                print $7 "|" $8 "|" $2
            }
        ' "$temp_csv")

        if [ -n "$results" ]; then
            while IFS='|' read -r nav_val date_str scheme_name; do
                nav_date=$(date -d "$date_str" "+%Y-%m-%d")
                line="P $nav_date \"$isin\" ₹$nav_val\t  ; $scheme_name"
                if [ "$dry_run" = true ]; then
                    echo "[DRY-RUN] $line"
                else
                    echo -e "$line" >> "$rates_file"
                fi
                matched=$((matched + 1))
            done <<< "$results"
        else
            debug_log "ISIN $isin not found in historical data for $range_label"
        fi
    done

    rm -f "$temp_csv"
    info "Found $matched NAV entries for $range_label"
fi

# ============================================================================
# Finalize
# ============================================================================

if [ "$dry_run" = false ]; then
    # Remove duplicate price lines (same date + ISIN + NAV combo).
    deduplicate_rates
    # Show the last 30 entries so the user can verify what was written.
    tail -n 30 "$rates_file"
fi
