# hledger-scripts

A collection of Bash (and two Python) scripts for fetching authoritative market prices (Stocks, Mutual Funds, Gold, NPS, Crypto, Currency, RBI reference rates) and formatting them for [hledger](https://hledger.org/).

These scripts prioritize **official, authoritative sources** for maximum accuracy and reliability:

- **Indian Stocks:** Parsed directly from the official **BSE Bhavcopy** (daily trade report CSVs).
- **Mutual Funds:** Fetched from the **Association of Mutual Funds in India (AMFI)** master NAV file (live) or AMFI's NAV report CSV (historical dates/ranges).
- **NPS (National Pension System):** Primary source **npsnav.in** JSON API (matches the official CRA data); fallback is the **Protean (NSDL) CRA** daily NAV archive.
- **Gold Rates:** Extracted from **IBJA (India Bullion and Jewellers Association)**, the benchmark rate-setting organization for bullion in India.
- **RBI Reference Rates:** NSE's `historicalOR/rbi-reference-rate-stats` JSON endpoint (same FBIL series; `rbi.org.in` blocks some egress IPs), with FBIL's own JSON API as an alternative source.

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

### 7. RBI Reference Rates, raw (`ledger_get-rbi-rates_nse.sh`)
Prints RBI/FBIL reference rates from NSE's JSON endpoint to stdout (JSON by default, `--csv` for CSV). Dates are `DD-MM-YYYY` (default: last 30 days; earliest available 29-08-2008). Writes nothing — pipe it into your own pipeline or use `update_rbi_archive.py` below to maintain an archive.

### Python helpers

### 8. RBI Archive Updater (`update_rbi_archive.py`)
Maintains a local RBI/FBIL reference-rate archive (long CSV, wide CSV, and parquet when pandas/pyarrow are available) by merging newly fetched rows idempotently on `(date, currency)`:
- `--source nse` (default): USD/GBP/EUR/JPY via NSE (ranges are walked month-by-month; the endpoint caps responses).
- `--source fbil`: all six currencies (incl. AED, IDR) via FBIL's JSON API.
- `--from/--to YYYY-MM-DD`, `--only-currencies AED,IDR`, `--dry-run`.
- Archive directory defaults to `~/accounts/journals/rates/prices/rbi` (override with `RBI_ARCHIVE_DIR` or `--archive-dir`). Standard library only.

### 9. Bank TT Rates (`fetch_tt_rates.py`)
Downloads daily TT / FX-card rates from **IOB**, **PNB**, **SBI** and **YES Bank**, persists them idempotently as CSVs under `$LEDGER_DIR/data/`, refreshes recent RBI/FBIL rates via `update_rbi_archive.py`, then:
- compares today's published TT Buy rates against the RBI/FBIL reference rate, and
- compares inward remittances recorded in the ledger against both the RBI/FBIL rate and the bank's published TT Buy rate.

Options: `--banks iob,pnb,sbi,yes`, `--currency USD`, `--no-fetch`, `--no-rbi-update`, `--no-compare`, `--since YYYY-MM-DD`, `--limit N`, `--dry-run`. Requires `requests`, `beautifulsoup4` and `pypdf`, plus `update_rbi_archive.py` alongside it.

### Bank Import Helpers

### 10. YES Bank (`clean-csv-bank-statements_yes.sh`)
### 11. Kotak Mahindra (`clean-csv-bank-statements_kotak-mahindra.sh`)

Clean raw bank CSV statement downloads into a normalised form for `hledger import`. Usage: `./clean-csv-bank-statements_<bank>.sh [options] <csv_file>` (`--help` for options).

## Installation

1. **Clone the repository:**
   ```bash
   git clone git@github.com:the-solipsist/hledger-scripts.git
   ```

2. **Dependencies:**
   `curl`, `jq`, `hledger`, `sponge` (from moreutils), `awk`, and `python3` (for the two Python scripts; `fetch_tt_rates.py` additionally needs `requests`, `beautifulsoup4`, `pypdf`).

3. **Configuration:**
   - The shell scripts default to a ledger directory of `$HOME/accounts` (`ledger_dir` near the top of each script — edit to taste); fetched prices are appended to per-asset journals under `$ledger_dir/journals/rates/` (`rates_stocks.journal`, `rates_mf.journal`, `rates_gold.journal`, `rates_nps.journal`, `rates_currency.journal`, `rates_crypto.journal`).
   - The Python scripts use the `LEDGER_DIR` environment variable (default `~/accounts`) for data files and `latest.journal`.
   - Scripts that require API keys look for `key_<service>-api.key` files containing `key="YOUR_KEY"`, first in `$ledger_dir/scripts/rates/` then `$ledger_dir/scripts/`:
     - `key_currencybeacon-api.key`, `key_coinmarketcap-api.key`, `key_alphavantage-api.key`, `key_fixer-api.key`, `key_currconv-api.key`
   - Every script accepts `-q/--quiet`, `--debug[=LEVEL]` and `-h/--help`; price fetchers and the Python helpers support `--dry-run`.

## License

All code is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.
