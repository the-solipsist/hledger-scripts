#!/usr/bin/env bash

# This script fetches the exchange rates of various cryptocurrencies
# from different online services and updates a ledger file with the latest prices.

set -euo pipefail # This makes the script exit on any error, undefined variable, or failed command in a pipeline.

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
key_file="${ledger_dir}/scripts/key_${service}-api.key"

tmp=/tmp # This is a temporary directory to store intermediate files.

# Validate service
valid_services=("alphavantage" "coingecko" "coinmarketcap" "currencybeacon")
if [[ ! " ${valid_services[*]} " =~ " ${service} " ]]; then
    echo "Error: Invalid service '$service'. Valid services are: ${valid_services[*]}"
    exit 1
fi

echo "Using service: $service"

# This block of code downloads the list of cryptocurrencies from the chosen service and stores it in a file.
if [[ "${service}" == "coingecko" ]]; then
  curl -s -X GET "https://api.coingecko.com/api/v3/coins/markets?vs_currency=usd&order=market_cap_desc&per_page=250" -H "accept: application/json" > "${tmp}/cryptocurrency-list-coingecko"
  jq -r '.[].symbol' "${tmp}/cryptocurrency-list-coingecko" > "${tmp}/cryptocurrency-list"
elif [[ "${service}" == "alphavantage" ]]; then
  curl -s https://www.alphavantage.co/digital_currency_list/ | awk -F',' '{print $1}' > "${tmp}/cryptocurrency-list"
  if [[ -f "$key_file" ]]; then . "$key_file"; else echo "Error: Key file $key_file not found"; exit 1; fi
elif [[ "${service}" == "currencybeacon" ]]; then
  curl -s https://currencybeacon.com/cryptocurrencies | grep br | cut -d '<' -f5 | cut -d '>' -f2 > "${tmp}/cryptocurrency-list"
  if [[ -f "$key_file" ]]; then . "$key_file"; else echo "Error: Key file $key_file not found"; exit 1; fi
elif [[ "${service}" == "coinmarketcap" ]]; then
  if [[ -f "$key_file" ]]; then . "$key_file"; else echo "Error: Key file $key_file not found"; exit 1; fi
  curl -s "https://pro-api.coinmarketcap.com/v1/cryptocurrency/listings/latest?limit=250&CMC_PRO_API_KEY=${key}" > "${tmp}/cryptocurrency-list-coinmarketcap"
  jq -r '.data[].symbol' "${tmp}/cryptocurrency-list-coinmarketcap" > "${tmp}/cryptocurrency-list"
fi

# This block of code extracts the ISO 4217 codes for currencies from a file and stores them in another file.
grep alpha_3 "${iso_4217_file}" | cut -d'"' -f4 > "${tmp}/iso-4217.txt"

# This block of code uses hledger to get the list of commodities from the ledger file,
# filters out the ones that are not cryptocurrencies or have symbols like $, ₹, €, £, ₤,
# and stores the valid cryptocurrencies in another file.
hledger -f "${all_file}" commodities \
  | grep -i -Fw -f "${tmp}/cryptocurrency-list" \
  | grep -Fxv -f "${tmp}/iso-4217.txt" \
  | grep -vE '\$|₹|€|£|₤|SLT' \
  | sed '/^$/d' \
  > "${tmp}/valid-cryptocurrencies"

# This line reads the valid cryptocurrencies into an array.
readarray -t cryptocurrencies < "${tmp}/valid-cryptocurrencies"

# This line prints the cryptocurrencies and the base currencies that will be used for conversion.
printf '%s, ' "Cryptocurrencies: " "${cryptocurrencies[@]}"; printf '\n'
printf '%s, ' "Base currencies: " "${base_symbol[@]}"; printf '\n\n'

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
      printf "%s\n" "${cryptocurrency}"
    elif [[ "${service}" == "coingecko" ]]; then
      sym="${base_symbol[n]}"
      printf "\ncryptocurrency = %s\nsym = %s\n" "${cryptocurrency,,}" "${sym}"
      crypto_id=$(jq --arg sym "${cryptocurrency,,}" -r 'first(.[] | select(.symbol==$sym)) | .id' "${tmp}/cryptocurrency-list-coingecko")
      # This block of code handles some special cases where the cryptocurrency symbols aren't in the coingecko API.
      if  [[ "${cryptocurrency,,}" == "slt" ]]; then
        printf "SYM=slt override\n"
        crypto_id="smartlands"
      fi
      sleep 6s; # rate limit to keep the API happy
      printf "crypto_id = %s\n" "${crypto_id}"
      site="https://api.coingecko.com/api/v3/simple/price?ids=${crypto_id}&vs_currencies=${bc,,}"
      printf "%s\n" "${site}"
    elif [[ "${service}" == "coinmarketcap" ]]; then
      #sym="${base_symbol[n]}"
      #printf "\ncryptocurrency = %s\nsym = %s\n" "${cryptocurrency,,}" "${sym}"
      #crypto_id=$(jq --arg sym "${cryptocurrency,,}" -r 'first(.[] | select(.symbol==$sym)) | .id' "${tmp}/cryptocurrency-list-coinmarketcap")
      ## This block of code handles some special cases where the cryptocurrency symbols aren't in the coingecko API.
      if  [[ "${cryptocurrency,,}" == "slt" ]]; then
        printf "SYM=slt override\n"
        cryptocurrency="smartlands"
      fi
      #sleep 6s; # rate limit to keep the API happy
      printf "crypto_id = %s\n" "${cryptocurrency}"
      #site="https://api.coingecko.com/api/v3/simple/price?ids=${crypto_id}&vs_currencies=${bc,,}"
      site="https://pro-api.coinmarketcap.com/v2/tools/price-conversion?CMC_PRO_API_KEY=${key}&amount=1&symbol=${cryptocurrency}&convert=${bc,,}"
      printf "%s\n" "${site}"
      printf "%s\n" "${bc}"
    fi
    # This block of code fetches the exchange rate from the service, formats it as a ledger price directive, and appends it to the rates file.
    curl -s "${site}" | \
    extract_rate "${service}" "${bc}" | \
    awk -v c="${cryptocurrency}" -v d="${base_symbol[n]}" '{print "P",strftime("%Y-%m-%d"),c,d$1}' | \
    tee -a "${rates_file}"
  done
  (( n=n+1 )) # This increments the base currency index.
  printf "n = %s\n\n\n" "${n}"
done

# This line removes any duplicate lines from the rates file and overwrites it with the unique lines.
awk ' !x[$0]++' "${rates_file}" | sponge "${rates_file}"

# This line prints the last 16 lines of the rates file.
tail -n 16 "${rates_file}"