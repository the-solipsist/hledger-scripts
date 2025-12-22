#!/usr/bin/env bash

set -euo pipefail

ledger_dir="$HOME/accounts"
rates_file="$ledger_dir/journals/rates/rates_stocks.journal"
url="https://www.bseindia.com/download/BhavCopy/Equity"

date=$(date "+%d%m%y")
date_iso=$(date "+%Y%m%d")
n=0

print_rates() {
  cat "/tmp/BhavCopy_BSE_CM_0_0_0_${date_iso}_F_0000.CSV" \
    | grep -f /tmp/hledger-stock-commodities \
    | sort \
    | tr -d '\r' \
    | awk -F"," '{print "P", $1, "\x22" $7 "\x22", "₹" $18 "\t" "  ; " $8}' \
    | sponge -a "$rates_file"
}

hledger commodities | grep -E '^IN.[0-9]+' > /tmp/hledger-stock-commodities

if [ -s "/tmp/EQ_ISINCODE_${date}.zip" ]; then
  tail -n 10 "$rates_file"
  exit
else
  while [ "$n" -gt -1 ];  do
    date=$(date -d "- $n days" "+%d%m%y")
    date_iso=$(date -d "- $n days" "+%Y%m%d")
    full_url="$url/BhavCopy_BSE_CM_0_0_0_${date_iso}_F_0000.CSV"

    curl_opts=( --silent --location --output-dir "/tmp" --fail --remote-name)
    # Using '|| true' to prevent exit on 404 since we handle it in the loop
    code=$(curl -w "%{http_code}" "${curl_opts[@]}" "$full_url" || echo "404")
    
    if [[ "$code" = "200" ]]; then
      n=-1
      echo "n=$n"
      echo "full_url=$full_url"
      echo "code=$code"
    else
      ((n=n+1))
      echo "n=$n"
      echo "$full_url"
      echo "$code"
    fi
  done
fi

print_rates
awk ' !x[$0]++' "$rates_file" \
  | sponge "$rates_file"
tail -n 10 "$rates_file"