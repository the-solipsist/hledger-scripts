#!/usr/bin/env bash

# This script fetches the exchange rates of various cryptocurrencies
# from different online services and updates a ledger file with the latest prices.

set -euo pipefail # This makes the script exit on any error, undefined variable, or failed command in a pipeline.

# Debug levels: 0=Quiet, 1=Info, 2=Verbose
# Default to environment variable or 1 (Info) if not set.
DEBUG_LEVEL="${DEBUG_LEVEL:-1}"

usage() {
    echo "Usage: $0 [options] [service]"
    echo "Options:"
    echo "  -q, --quiet       Quiet mode (no output unless error)"
    echo "  --debug=LEVEL     Set debug level (0=Quiet, 1=Info, 2=Verbose)"
    echo "  -h, --help        Show this help message"
    echo "Arguments:"
    echo "  service           Service to use (default: coinmarketcap)"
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

# Default service or use argument
service="${1:-coinmarketcap}"

# You can specify the base currencies and symbols that you want to convert the cryptocurrencies to:
base_currency=("INR" "USD")
base_symbol=("₹" "USD ")

# You can specify the directory where your ledger files are stored:
ledger_dir="$HOME/accounts"
rates_file="${ledger_dir}/journals/rates/rates_crypto.journal" # This file will store the exchange rates of the cryptocurrencies.
all_file="${ledger_dir}/latest.journal" # This file contains all your ledger transactions.
iso_4217_file=/usr/share/iso-codes/json/iso_4217.json # This file contains the ISO 4217 codes for currencies.
key_file="${ledger_dir}/scripts/rates/key_${service}-api.key"
[[ -f "$key_file" ]] || key_file="${ledger_dir}/scripts/key_${service}-api.key"

tmp=/tmp # This is a temporary directory to store intermediate files.

# Validate service
valid_services=("alphavantage" "coingecko" "coinmarketcap" "currencybeacon")
if [[ " ${valid_services[*]} " != *" ${service} "* ]]; then
    echo "Error: Invalid service '$service'. Valid services are: ${valid_services[*]}" >&2
    exit 1
fi

log_info "Using service: $service"

    # This block of code downloads the list of cryptocurrencies from the chosen service and stores it in a file.
    if [[ "${service}" == "coingecko" ]]; then
      log_debug "Fetching coin list from coingecko..."
      curl -s -X GET --max-time 30 "https://api.coingecko.com/api/v3/coins/markets?vs_currency=usd&order=market_cap_desc&per_page=250" -H "accept: application/json" > "${tmp}/cryptocurrency-list-coingecko"
      jq -r '.[].symbol' "${tmp}/cryptocurrency-list-coingecko" > "${tmp}/cryptocurrency-list"
    elif [[ "${service}" == "alphavantage" ]]; then
      log_debug "Fetching coin list from alphavantage..."
      curl -s --max-time 30 "https://www.alphavantage.co/digital_currency_list/" | awk -F',' '{print $1}' > "${tmp}/cryptocurrency-list"
      if [[ -f "$key_file" ]]; then . "$key_file"; else echo "Error: Key file $key_file not found" >&2; exit 1; fi
    elif [[ "${service}" == "currencybeacon" ]]; then
      log_debug "Fetching coin list from currencybeacon..."
      curl -s --max-time 30 "https://currencybeacon.com/cryptocurrencies" | grep br | cut -d '<' -f5 | cut -d '>' -f2 > "${tmp}/cryptocurrency-list"
      if [[ -f "$key_file" ]]; then . "$key_file"; else echo "Error: Key file $key_file not found" >&2; exit 1; fi
    elif [[ "${service}" == "coinmarketcap" ]]; then
      if [[ -f "$key_file" ]]; then . "$key_file"; else echo "Error: Key file $key_file not found" >&2; exit 1; fi
      log_debug "Fetching coin list from coinmarketcap..."
      # Mask key in debug log
      log_debug "Using API Key: ${key:0:4}****"
      curl -s --max-time 30 "https://pro-api.coinmarketcap.com/v1/cryptocurrency/listings/latest?limit=250&CMC_PRO_API_KEY=${key}" > "${tmp}/cryptocurrency-list-coinmarketcap"
      jq -r '.data[].symbol' "${tmp}/cryptocurrency-list-coinmarketcap" > "${tmp}/cryptocurrency-list"
    fi

# This block of code extracts the ISO 4217 codes for currencies from a file and stores them in another file.
grep alpha_3 "${iso_4217_file}" | cut -d'"' -f4 > "${tmp}/iso-4217.txt"

# This block of code uses hledger to get the list of commodities from the ledger file,
# filters out the ones that are not cryptocurrencies or have symbols like $, ₹, €, £, ₤,
# and stores the valid cryptocurrencies in another file.
log_debug "Filtering commodities from ledger..."
# Reward points and miles are valued in rates_rewards.journal, never from an
# exchange: the Emirates miles commodity used to be named SKY, which an exchange
# also lists as a coin, so the fetcher priced the miles as that coin.  Exclude
# every commodity held under Assets:Rewards.
log_debug "Excluding reward commodities from the crypto list..."
hledger -f "${all_file}" print 'Assets:Rewards' -O json \
  | jq -r '.[].tpostings[] | select(.paccount|startswith("Assets:Rewards")) | .pamount[0].acommodity' \
  | grep -v '^null$' \
  | sort -u > "${tmp}/reward-commodities"

hledger -f "${all_file}" commodities \
  | grep -i -Fw -f "${tmp}/cryptocurrency-list" \
  | grep -Fxv -f "${tmp}/iso-4217.txt" \
  | grep -Fxv -f "${tmp}/reward-commodities" \
  | grep -vE '\$|₹|€|£|₤|SLT' \
  | sed '/^$/d' \
  > "${tmp}/valid-cryptocurrencies"

# This line reads the valid cryptocurrencies into an array.
readarray -t cryptocurrencies < "${tmp}/valid-cryptocurrencies"

# This line prints the cryptocurrencies and the base currencies that will be used for conversion.
if [[ "$DEBUG_LEVEL" -ge 2 ]]; then
    log_verbose "Cryptocurrencies to fetch: ${cryptocurrencies[*]}"
    log_verbose "Base currencies: ${base_symbol[*]}"
fi

n=0 # This is a counter variable to keep track of the base currency index.

# This function takes the service name and the base currency code as arguments and returns the exchange rate from the JSON output of the service.
extract_rate () {
  local service="$1"
  local base="$2"
  if [[ "${service}" == "alphavantage" ]]; then
    jq -r '.[]["5. Exchange Rate"]'
  elif [[ "${service}" == "currencybeacon" ]]; then
    jq -r '.response.value'
  elif [[ "${service}" == "coingecko" ]]; then
    jq -r --arg base "${base}" '.[][$base]'
  elif [[ "${service}" == "coinmarketcap" ]]; then
    jq -r --arg base "${base}" 'first(.data.[].quote.[$base].price)'
  fi
}

# This loop iterates over the base currencies and the cryptocurrencies and gets the exchange rates from the chosen service.
for bc in "${base_currency[@]}"; do
  for cryptocurrency in "${cryptocurrencies[@]}"; do
    # This block of code constructs the URL for the service and sets the sleep time to respect the rate limit of the service.
    if [[ "${service}" == "alphavantage" ]]; then
      site="https://www.alphavantage.co/query?function=CURRENCY_EXCHANGE_RATE&from_currency=${cryptocurrency}&to_currency=${bc}&apikey=${key}"
      sleep 12s #rate limit to keep the API happy
    elif [[ "${service}" == "currencybeacon" ]]; then
      site="https://api.currencybeacon.com/v1/convert?from=${cryptocurrency}&to=${bc}&amount=1&api_key=${key}"
      log_debug "${cryptocurrency}"
    elif [[ "${service}" == "coingecko" ]]; then
      sym="${base_symbol[n]}"
      log_debug "cryptocurrency = ${cryptocurrency,,}"
      log_debug "sym = ${sym}"
      crypto_id=$(jq --arg sym "${cryptocurrency,,}" -r 'first(.[] | select(.symbol==$sym)) | .id' "${tmp}/cryptocurrency-list-coingecko")
      # This block of code handles some special cases where the cryptocurrency symbols aren't in the coingecko API.
      if  [[ "${cryptocurrency,,}" == "slt" ]]; then
        log_debug "SYM=slt override"
        crypto_id="smartlands"
      fi
      sleep 6s; # rate limit to keep the API happy
      log_debug "crypto_id = ${crypto_id}"
      site="https://api.coingecko.com/api/v3/simple/price?ids=${crypto_id}&vs_currencies=${bc,,}"
      log_debug "${site}"
    elif [[ "${service}" == "coinmarketcap" ]]; then
      #sym="${base_symbol[n]}"
      #printf "\ncryptocurrency = %s\nsym = %s\n" "${cryptocurrency,,}" "${sym}"
      #crypto_id=$(jq --arg sym "${cryptocurrency,,}" -r 'first(.[] | select(.symbol==$sym)) | .id' "${tmp}/cryptocurrency-list-coinmarketcap")
      ## This block of code handles some special cases where the cryptocurrency symbols aren't in the coingecko API.
      if  [[ "${cryptocurrency,,}" == "slt" ]]; then
        log_debug "SYM=slt override"
        cryptocurrency="smartlands"
      fi
      #sleep 6s; # rate limit to keep the API happy
      log_debug "crypto_id = ${cryptocurrency}"
      #site="https://api.coingecko.com/api/v3/simple/price?ids=${crypto_id}&vs_currencies=${bc,,}"
      site="https://pro-api.coinmarketcap.com/v2/tools/price-conversion?CMC_PRO_API_KEY=${key}&amount=1&symbol=${cryptocurrency}&convert=${bc,,}"
      # Log site but mask key for Level 2? The user said "The second level enables verbose output, including all debug information and sensitive data".
      # So in Level 2, we can show the key.
      log_debug "${site}"
      log_debug "${bc}"
    fi
    # This block of code fetches the exchange rate from the service, formats it as a ledger price directive, and appends it to the rates file.
    
    # Only tee to stdout if Debug Level >= 2
    if [[ "$DEBUG_LEVEL" -ge 2 ]]; then
      curl -s --max-time 30 "${site}" | \
      extract_rate "${service}" "${bc}" | \
      awk -v c="${cryptocurrency}" -v d="${base_symbol[n]}" '{print "P",strftime("%Y-%m-%d"),c,d$1}' | \
      tee -a "${rates_file}"
    else
      curl -s --max-time 30 "${site}" | \
      extract_rate "${service}" "${bc}" | \
      awk -v c="${cryptocurrency}" -v d="${base_symbol[n]}" '{print "P",strftime("%Y-%m-%d"),c,d$1}' >> "${rates_file}"
    fi

  done
  (( n=n+1 )) # This increments the base currency index.
  log_debug "n = ${n}"
done

# This line removes any duplicate lines from the rates file and overwrites it with the unique lines.
log_info "Deduplicating rates file..."
awk ' !x[$0]++' "${rates_file}" | sponge "${rates_file}"

# This line prints the last 16 lines of rates file.
if [[ "$DEBUG_LEVEL" -ge 3 ]]; then
  tail -n 16 "${rates_file}"
fi