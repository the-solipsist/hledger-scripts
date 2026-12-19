# hledger-scripts

A collection of Bash scripts (plus one Python helper) for fetching authoritative market prices (Stocks, Mutual Funds, Gold, NPS, Crypto, Currency, RBI reference rates) and formatting them for [hledger](https://hledger.org/).

These scripts prioritize **official, authoritative sources** for maximum accuracy and reliability:

- **Indian Stocks:** Parsed directly from the official **BSE Bhavcopy** (daily trade report CSVs).
- **Mutual Funds:** Fetched from the **Association of Mutual Funds in India (AMFI)** master NAV file (live) or AMFI's NAV report CSV (historical dates/ranges).
- **NPS (National Pension System):** Primary source **npsnav.in** JSON API (matches the official CRA data); fallback is the **Protean (NSDL) CRA** daily NAV archive.
- **Gold Rates:** Extracted from **IBJA (India Bullion and Jewellers Association)**, the benchmark rate-setting organization for bullion in India.
- **RBI Reference Rates:** NSE's `historicalOR/rbi-reference-rate-stats` JSON endpoint (same FBIL series; `rbi.org.in` blocks some egress IPs).

Separately, this repo also includes:
- **Bank Import Helpers:** cleaning scripts for Kotak Mahindra and YES Bank CSV statements.
- **TT Rate Audit:** downloads Indian banks' published Telegraphic Transfer (TT) / FX card rates and compares them against the RBI/FBIL reference rate and against rates actually applied in the ledger.

## Scripts

### Price fetchers (append `P` directives to rates journals)

### 1. Indian Stocks (`ledger_get-indian-stock-prices_bse.sh`)
Downloads the daily BSE Bhavcopy CSV, extracts closing prices for stocks defined in your ledger, and formats them.

### 2. Mutual Funds (`ledger_get-indian-mf-prices.sh`)
- Live mode (no date): downloads AMFI's `NAVAll.txt` and extracts today's NAVs.
- Historical mode: date, `YYYY-MM-DD..YYYY-MM-DD` range, or `-N` (last N days) via AMFI's NAV report CSV. `--dry-run` previews without writing.

### 3. Gold Rates (`ledger_get-indian-gold-prices.sh`)
Fetches 24K (999) and 22K (916) Gold rates from IBJA. Prices are normalized to per-gram for consistency. Accepts a single date, a range, or `-N` for the last N days; `--dry-run` previews.

### 4. NPS NAVs (`ledger_get-indian-nps-prices.sh`)
Downloads NAVs from the npsnav.in JSON API, falling back to the Protean (NSDL) CRA daily NAV ZIP archive. Uses the CRA scheme ID (e.g. `SM001001`) as the commodity symbol.

### 5. Currency Rates (`ledger_get-currency-prices.sh`)
Fetches exchange rates for all currencies found in your ledger.
- Services: `currencybeacon` (default), `alphavantage`, `fixer`, `currconv`, `frankfurter` (free ECB-sourced API, no key needed).
- Usage: `./ledger_get-currency-prices.sh [options] [service]`

### 6. Cryptocurrency (`ledger_get-crypto-prices.sh`)
Fetches latest crypto prices in your base currency (INR/USD).
- Services: `alphavantage`, `coingecko`, `coinmarketcap`, `currencybeacon`.
- Commodities held under `Assets:Rewards` (e.g. reward points/miles) are excluded so an exchange-listed namesake coin is never priced as a reward balance.

### 7. RBI Reference Rates (`ledger_get-rbi-rates_nse.sh`)
Prints RBI/FBIL reference rates from NSE's JSON endpoint to stdout (JSON by default, `--csv` for CSV). Dates are `DD-MM-YYYY` (default: last 30 days; earliest available 29-08-2008). Writes nothing — pipe it into your own pipeline.

### Python helper

### 8. Bank TT Rates (`fetch_tt_rates.py`)
Downloads daily TT / FX-card rates from **IOB**, **PNB**, **SBI** and **YES Bank**, persists them idempotently as CSVs under `$LEDGER_DIR/data/`, then:
- compares today's published TT Buy rates against the RBI/FBIL reference rate (from a local archive CSV if one exists, else downloaded from the [rbi-forex-reference-rates](https://github.com/the-solipsist/rbi-forex-reference-rates) dataset; a sibling `update_rbi_archive.py`, if you keep one alongside, refreshes the local archive first), and
- compares inward remittances recorded in the ledger against both the RBI/FBIL rate and the bank's published TT Buy rate.

Options: `--banks iob,pnb,sbi,yes`, `--currency USD`, `--no-fetch`, `--no-rbi-update`, `--rbi-url URL` (online archive override; default `$RBI_ARCHIVE_URL` or the dataset repo), `--no-compare`, `--since YYYY-MM-DD`, `--limit N`, `--dry-run`. Requires `requests`, `beautifulsoup4` and `pypdf`.

### Bank Import Helpers

### 9. YES Bank (`clean-csv-bank-statements_yes.sh`)
### 10. Kotak Mahindra (`clean-csv-bank-statements_kotak-mahindra.sh`)

Clean raw bank CSV statement downloads into a normalised form for `hledger import`. Usage: `./clean-csv-bank-statements_<bank>.sh [options] <csv_file>` (`--help` for options).

## Installation

1. **Clone the repository:**
   ```bash
   git clone git@github.com:the-solipsist/hledger-scripts.git
   ```

2. **Dependencies:**
   `curl`, `jq`, `hledger`, `sponge` (from moreutils), `awk`, and `python3` (for `fetch_tt_rates.py`, which additionally needs `requests`, `beautifulsoup4`, `pypdf`).

3. **Configuration:**
   - The shell scripts default to a ledger directory of `$HOME/accounts` (`ledger_dir` near the top of each script — edit to taste); fetched prices are appended to per-asset journals under `$ledger_dir/journals/rates/` (`rates_stocks.journal`, `rates_mf.journal`, `rates_gold.journal`, `rates_nps.journal`, `rates_currency.journal`, `rates_crypto.journal`).
   - The Python script uses the `LEDGER_DIR` environment variable (default `~/accounts`) for data files and `latest.journal`.
   - Scripts that require API keys look for `key_<service>-api.key` files containing `key="YOUR_KEY"`, first in `$ledger_dir/scripts/rates/` then `$ledger_dir/scripts/`:
     - `key_currencybeacon-api.key`, `key_coinmarketcap-api.key`, `key_alphavantage-api.key`, `key_fixer-api.key`, `key_currconv-api.key`
   - Every script accepts `-q/--quiet`, `--debug[=LEVEL]` and `-h/--help`; price fetchers and the Python helper support `--dry-run`.

## License

All code is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.
