#!/usr/bin/env python3
"""Append NSE's RBI/FBIL reference rates into the local archive CSVs.

Why NSE: rbi.org.in blocks some egress IPs; NSE's
``historicalOR/rbi-reference-rate-stats`` JSON endpoint serves the same
FBIL series with no blocking observed. NSE carries USD/GBP/EUR/JPY only —
AED/IDR rows are left untouched (they need the RBI/FBIL source).

Why monthly chunks: the endpoint silently caps responses at ~70 records,
so ranges are walked month by month. Merging is idempotent: (date,
currency) keys from NSE overwrite archive rows for the four NSE
currencies; everything else is preserved. The wide CSV is rebuilt from
the long CSV; parquet is rewritten when pyarrow/pandas are available,
otherwise skipped with a warning.

Example:
    python3 update_rbi_archive.py --dry-run
    python3 update_rbi_archive.py --from 2026-02-06 --to 2026-09-19
    python3 update_rbi_archive.py --debug 2

The archive directory defaults to ``~/accounts/journals/rates/prices/rbi``
(override with ``RBI_ARCHIVE_DIR`` or ``--archive-dir``). Standard library
only; pandas + pyarrow are used opportunistically to rewrite the parquet.
"""

import argparse
import csv
import json
import os
import sys
import time
import urllib.request
from datetime import date, timedelta
from decimal import Decimal
from pathlib import Path

UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36"
)
BASE = "https://www.nseindia.com/api/historicalOR/rbi-reference-rate-stats"
# Same FBIL JSON endpoint the dataset repo's scripts/update.sh uses
# (fetchfiltered). Reaches all six currencies; reachable from any IP.
FBIL_URL = "https://www.fbil.org.in/wasdm/refrates/fetchfiltered"
# NSE key -> (archive currency, archive unit). NSE JPY is per 100 yen.
NSE_MAP = {"USDINR": ("USD", "1"), "GBPINR": ("GBP", "1"),
           "EURINR": ("EUR", "1"), "JPYINR": ("JPY", "100")}
# FBIL subProdName -> (archive currency, archive unit). Same mapping as
# update.sh's jq filter in the dataset repo.
FBIL_MAP = {"INR / 1 USD": ("USD", "1"), "INR / 1 GBP": ("GBP", "1"),
            "INR / 1 EUR": ("EUR", "1"), "INR / 100 JPY": ("JPY", "100"),
            "INR / 1 AED": ("AED", "1"),
            "INR / 10000 IDR": ("IDR", "10000")}
POLITENESS_SECONDS = 2.0
MONTHS = {"Jan": 1, "Feb": 2, "Mar": 3, "Apr": 4, "May": 5, "Jun": 6,
          "Jul": 7, "Aug": 8, "Sep": 9, "Oct": 10, "Nov": 11, "Dec": 12}

DEFAULT_DIR = Path(os.environ.get(
    "RBI_ARCHIVE_DIR", Path.home() / "accounts/journals/rates/prices/rbi"))
LONG_NAME = "rbi_forex_reference_rates_1998_2026_long.csv"
WIDE_NAME = "rbi_forex_reference_rates_1998_2026_wide.csv"
PARQUET_NAME = "rbi_forex_reference_rates_1998_2026.parquet"


def log_info(msg: str, debug: int) -> None:
    """Print progress unless quiet."""
    if debug >= 1:
        print(f"[INFO] {msg}")


def month_chunks(start: date, end: date) -> list[tuple[date, date]]:
    """Split [start, end] into calendar-month chunks (NSE-safe sizes)."""
    chunks: list[tuple[date, date]] = []
    cur = date(start.year, start.month, 1)
    while cur <= end:
        nxt = date(cur.year + (cur.month == 12), (cur.month % 12) + 1, 1)
        chunk_end = min(end, date.fromordinal(nxt.toordinal() - 1))
        chunks.append((max(cur, start), chunk_end))
        cur = nxt
    return chunks


def fetch_chunk(from_d: date, to_d: date) -> list[dict]:
    """Fetch one chunk from NSE; returns raw record dicts (may be empty)."""
    url = (f"{BASE}?from={from_d.strftime('%d-%m-%Y')}"
           f"&to={to_d.strftime('%d-%m-%Y')}")
    req = urllib.request.Request(
        url, headers={"User-Agent": UA, "Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            body = resp.read().decode("utf-8")
    except Exception as e:  # noqa: BLE001 - any fetch failure = empty chunk
        print(f"[ERROR] request failed {from_d}..{to_d}: {e}", file=sys.stderr)
        return []
    try:
        return json.loads(body).get("data", [])
    except ValueError:
        print(f"[WARN] non-JSON for {from_d}..{to_d}: {body[:80]!r}",
              file=sys.stderr)
        return []


def fetch_fbil_range(from_d: date, to_d: date) -> list[dict]:
    """Fetch one range from FBIL's public JSON API (all six currencies).

    Dates go as Y-M-D without zero padding, per the dataset repo's
    update.sh. No per-request cap observed (a full year returns ~2500
    records), but callers pass month chunks anyway for politeness.
    """
    def ymd(d: date) -> str:
        return f"{d.year}-{d.month}-{d.day}"
    url = (f"{FBIL_URL}?fromDate={ymd(from_d)}&toDate={ymd(to_d)}"
           f"&authenticated=false")
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            body = resp.read().decode("utf-8")
    except Exception as e:  # noqa: BLE001 - any fetch failure = empty range
        print(f"[ERROR] FBIL request failed {from_d}..{to_d}: {e}",
              file=sys.stderr)
        return []
    try:
        data = json.loads(body)
        return data if isinstance(data, list) else []
    except ValueError:
        print(f"[WARN] non-JSON FBIL response {from_d}..{to_d}: "
              f"{body[:80]!r}", file=sys.stderr)
        return []


def to_long_rows_fbil(records: list[dict]) -> list[tuple[str, str, str, str]]:
    """Convert FBIL records to (date, currency, rate, unit) long rows."""
    rows: list[tuple[str, str, str, str]] = []
    for rec in records:
        try:
            iso = str(rec.get("processRunDate", ""))[:10]
            date.fromisoformat(iso)
            cur, unit = FBIL_MAP[str(rec.get("subProdName", "")).strip()]
            rate = str(Decimal(str(rec["rate"])))
        except (KeyError, ValueError, TypeError):
            continue
        rows.append((iso, cur, rate, unit))
    return rows


def to_long_rows(records: list[dict]) -> list[tuple[str, str, str, str]]:
    """Convert NSE records to (date, currency, rate, unit) long rows."""
    rows: list[tuple[str, str, str, str]] = []
    for rec in records:
        try:
            iso = (f"{rec['TRADE_DATE'][7:11]}-"
                   f"{MONTHS[rec['TRADE_DATE'][3:6]]:02d}-"
                   f"{rec['TRADE_DATE'][:2]}")
            date.fromisoformat(iso)
        except (KeyError, ValueError, TypeError):
            continue
        for key, (cur, unit) in NSE_MAP.items():
            if rec.get(key) is not None:
                rows.append((iso, cur, str(Decimal(str(rec[key]))), unit))
    return rows


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--from", dest="from_date", default=None,
                    help="Start YYYY-MM-DD (default: 7 days ago)")
    ap.add_argument("--to", dest="to_date", default=None,
                    help="End YYYY-MM-DD (default: today)")
    ap.add_argument("--archive-dir", default=str(DEFAULT_DIR),
                    help="Directory holding the long/wide/parquet files")
    ap.add_argument("--source", choices=["nse", "fbil"], default="nse",
                    help="nse: 4 majors via NSE JSON (default); "
                         "fbil: all six currencies via FBIL JSON "
                         "(same endpoint as the dataset repo's update.sh)")
    ap.add_argument("--only-currencies", default="",
                    help="Comma list to merge, e.g. AED,IDR (default: all "
                         "from the source)")
    ap.add_argument("--dry-run", action="store_true",
                    help="Fetch and report without writing")
    ap.add_argument("--debug", default="1",
                    help="0=quiet, 1=info, 2=verbose")
    args = ap.parse_args(argv)
    debug = int(args.debug)

    today = date.today()
    start = date.fromisoformat(args.from_date) if args.from_date else today - timedelta(days=7)
    end = date.fromisoformat(args.to_date) if args.to_date else today
    adir = Path(args.archive_dir)
    long_path = adir / LONG_NAME

    only = {c.strip().upper() for c in args.only_currencies.split(",")
            if c.strip()} or None
    converter = to_long_rows_fbil if args.source == "fbil" else to_long_rows
    fetcher = fetch_fbil_range if args.source == "fbil" else fetch_chunk
    fetched: dict[tuple[str, str], tuple[str, str]] = {}
    for cfrom, cto in month_chunks(start, end):
        log_info(f"chunk {cfrom}..{cto} ({args.source})", debug)
        for d, c, r, u in converter(fetcher(cfrom, cto)):
            if only is None or c.upper() in only:
                fetched[(d, c)] = (r, u)
        time.sleep(POLITENESS_SECONDS)
    log_info(f"fetched {len(fetched)} {args.source} rows for "
             f"{start}..{end}", debug)

    # Load archive, overlay fetched rows (NSE: four majors; FBIL: all six).
    header: list[str] = []
    archive: dict[tuple[str, str], list[str]] = {}
    with long_path.open() as f:
        for row in csv.DictReader(f):
            if not header:
                header = list(row.keys())
            archive[(row["date"], row["currency"])] = row
    new_keys = sum(1 for k in fetched if k not in archive)
    log_info(f"{new_keys} new (date,currency) keys, "
             f"{len(fetched) - new_keys} overwrites", debug)
    for (d, c), (r, u) in fetched.items():
        archive[(d, c)] = {"date": d, "currency": c, "rate": r, "unit": u}

    ordered = sorted(archive.values(),
                     key=lambda r: (r["date"], r["currency"]))
    if args.dry_run:
        for r in ordered[-8:]:
            print("[DRY-RUN]", ",".join(r.values()))
        print(f"[DRY-RUN] {len(ordered)} total rows, nothing written")
        return 0

    with long_path.open("w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["date", "currency", "rate", "unit"],
                           lineterminator="\n")
        w.writeheader()
        w.writerows(ordered)

    # Rebuild wide from long (currencies sorted for stable columns).
    wide_curs = sorted({r["currency"] for r in ordered})
    by_date: dict[str, dict[str, str]] = {}
    for r in ordered:
        by_date.setdefault(r["date"], {})[r["currency"]] = r["rate"]
    with (adir / WIDE_NAME).open("w", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(["date", *wide_curs])
        for d in sorted(by_date):
            w.writerow([d, *(by_date[d].get(c, "") for c in wide_curs)])

    try:
        import pandas as pd  # type: ignore
        pd.read_csv(long_path, dtype=str).to_parquet(adir / PARQUET_NAME,
                                                     index=False)
        log_info("parquet rewritten", debug)
    except ImportError:
        print("[WARN] pandas/pyarrow missing; parquet left stale. "
              "Install to refresh it.", file=sys.stderr)
    log_info(f"wrote {len(ordered)} long rows "
             f"({len(by_date)} dates x {len(wide_curs)} currencies)", debug)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
