#!/usr/bin/env bash

# Check for debug flag
DEBUG=true
if [[ "$1" == "--debug" ]]; then
  DEBUG=true
fi

debug() {
  $DEBUG && echo "[DEBUG] $*"
}

ledger_dir=$HOME/accounts
latest_file=$ledger_dir/latest.journal
rates_file=$ledger_dir/journals/rates/rates_mf.journal
defunct_commodities_file=$ledger_dir/journals/rates/rates_mf_defunct.journal
date=$(date -I)

debug "Ledger directory: $ledger_dir"
debug "Latest journal file: $latest_file"
debug "Rates file: $rates_file"
debug "Defunct commodities file: $defunct_commodities_file"
debug "Date string: $date"

print_rates() {
  debug "Filtering NAV data for relevant commodities..."
  grep -f /tmp/ledger-mf-commodities /tmp/NAVAll_${date}.txt \
    | tr -d '\r' \
    | awk -F";" '{printf("\"%s\";%s;%s;",$2,"₹"$5,$4);system("date -d "$6" +%Y-%m-%d")}' \
    | awk -F";" '{print "P",$4,$1,$2 "\t""  ; "$3}' \
    | sort \
    | sponge -a $rates_file
  debug "NAV data appended to $rates_file"
}

deduplicate_rates() {
  debug "Deduplicating entries in $rates_file..."
  awk ' !x[$0]++' $rates_file \
    | sponge $rates_file
  debug "Deduplication complete"
}

if type hledger &>/dev/null; then
  debug "Using hledger to get list of MF commodities"
  hledger bal assets --no-conf --layout=bare -0 -N | awk '{print $2}' | grep 'INF' > /tmp/ledger-mf-commodities
elif type ledger &>/dev/null; then
  debug "Using ledger to get list of MF commodities"
  ledger -f $latest_file commodities | grep -o '\bINF\w*' | grep -v -x -f $defunct_commodities_file > /tmp/ledger-mf-commodities
else
  echo "Neither ledger nor hledger is present"
  exit 1
fi

debug "Commodities to lookup:"
debug "$(cat /tmp/ledger-mf-commodities)"

if [ -s /tmp/NAVAll_${date}.txt ]; then
  debug "NAV file already downloaded"
  tail -n 30 $rates_file
  exit
else
  debug "Downloading NAV file..."
  curl -L https://portal.amfiindia.com/spages/NAVAll.txt -o /tmp/NAVAll_${date}.txt
fi

print_rates
deduplicate_rates
tail -n 30 $rates_file

