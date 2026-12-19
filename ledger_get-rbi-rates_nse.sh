#!/usr/bin/env bash
# ----------------------------------------------------------------------------
# Fetch RBI/FBIL reference rates from NSE
#   - Date format: DD-MM-YYYY
#   - Earliest available date: 29-08-2008
# ----------------------------------------------------------------------------

set -euo pipefail

UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36"

EARLIEST_DATE="29-08-2008"

today() {
    date +%d-%m-%Y
}

days_ago() {
    local days=${1:-30}
    date -d "-${days} days" +%d-%m-%Y 2>/dev/null || date -v-"${days}d" +%d-%m-%Y
}

date_is_before() {
    local d1="$1" d2="$2"
    local y1=${d1:6:4}${d1:3:2}${d1:0:2}
    local y2=${d2:6:4}${d2:3:2}${d2:0:2}
    [[ "$y1" < "$y2" ]]
}

from=""
to=""
format="json"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --from)  from="$2"; shift 2 ;;
        --to)    to="$2";   shift 2 ;;
        --csv)   format="csv"; shift ;;
        --days)  from=$(days_ago "$2"); to=$(today); shift 2 ;;
        -h|--help)
            echo "Usage: $0 [--from DD-MM-YYYY] [--to DD-MM-YYYY] [--days N] [--csv]"
            echo "  Default: last 30 days"
            echo "  Earliest allowed from date: $EARLIEST_DATE"
            exit 0
            ;;
        *)
            if [[ -z "$from" ]]; then from="$1"
            elif [[ -z "$to" ]]; then to="$1"
            fi
            shift
            ;;
    esac
done

to=${to:-$(today)}
from=${from:-$(days_ago 30)}

if ! [[ "$from" =~ ^[0-3][0-9]-[01][0-9]-[12][0-9]{3}$ ]] || \
   ! [[ "$to"   =~ ^[0-3][0-9]-[01][0-9]-[12][0-9]{3}$ ]]; then
    echo "Error: Dates must be in DD-MM-YYYY format" >&2
    exit 1
fi

if date_is_before "$from" "$EARLIEST_DATE"; then
    echo "Error: Data is only available from $EARLIEST_DATE onwards." >&2
    echo "       Requested from date '$from' is too early." >&2
    exit 1
fi

if date_is_before "$to" "$EARLIEST_DATE"; then
    echo "Warning: Requested range ends before data availability ($EARLIEST_DATE)." >&2
    echo "         Result will be empty." >&2
fi

url="https://www.nseindia.com/api/historicalOR/rbi-reference-rate-stats?from=${from}&to=${to}"

echo "→ Fetching: ${from} → ${to}" >&2

data=$(curl -s --fail \
    -H "User-Agent: $UA" \
    -H "Accept: application/json, */*;q=0.8" \
    "$url") || {
        echo "Request failed (possible rate-limit, invalid range, or endpoint issue)" >&2
        exit 2
    }

if echo "$data" | grep -q '"data": *\[\]'; then
    echo "Note: No data returned for this range." >&2
fi

if [[ "$format" == "csv" ]]; then
    echo "$data" | jq -r '
        (.data[0] | keys_unsorted | join(",")),
        (.data[] | [to_entries[] | .value // "null"] | join(","))
    ' 2>/dev/null || echo "$data"
else
    echo "$data" | jq . 2>/dev/null || echo "$data"
fi
