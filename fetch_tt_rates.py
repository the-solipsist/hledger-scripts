#!/usr/bin/env python3
"""Fetch bank TT/card FX rates, compare with RBI/FBIL, and audit applied bank rates.

Downloads daily Telegraphic Transfer (TT) / FX Card rates from Indian Overseas
Bank (IOB), Punjab National Bank (PNB), State Bank of India (SBI), and YES Bank,
persists the fetched rates idempotently under ``data/``, compares today's
published TT Buy rates against the RBI/FBIL reference rate, and compares
historical/recent inward remittances in the ledger against both the RBI/FBIL
rate and the bank's published TT Buy rate.

Example:
    python3 fetch_tt_rates.py
    python3 fetch_tt_rates.py --dry-run
    python3 fetch_tt_rates.py --no-fetch --currency USD --limit 10
    python3 fetch_tt_rates.py --banks iob,pnb,sbi --no-compare

Requires ``requests``, ``beautifulsoup4`` and ``pypdf``.
``update_rbi_archive.py`` alongside this file is optional: when present it
refreshes the local RBI archive CSV before comparing; without it the
comparison uses a local archive CSV when present, else downloads the
long-format dataset from github.com/the-solipsist/rbi-forex-reference-rates
(override with ``--rbi-url`` / ``$RBI_ARCHIVE_URL``; ``--no-fetch`` or
``--no-rbi-update`` disables the download, and RBI rates are then reported
unavailable if no local archive exists). Paths derive from ``LEDGER_DIR``
(default ``~/accounts``): fetched rates persist under ``$LEDGER_DIR/data/``
and the ledger is read from ``$LEDGER_DIR/latest.journal``.
"""

from __future__ import annotations

import argparse
import csv
import datetime as dt
import io
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from decimal import ROUND_HALF_UP, Decimal, InvalidOperation
from pathlib import Path

import requests
from bs4 import BeautifulSoup
from pypdf import PdfReader

# Sibling update_rbi_archive.py (optional) is imported lazily in main().
sys.path.insert(0, str(Path(__file__).resolve().parent))

LEDGER_DIR = Path(os.environ.get("LEDGER_DIR", Path.home() / "accounts"))
DATA_DIR = LEDGER_DIR / "data"
JOURNALS_DIR = LEDGER_DIR / "journals"


def _hledger_run(args: list[str]) -> str:
    """Run ``hledger -f $LEDGER_DIR/latest.journal <args>``; raise on failure."""
    cmd = ["hledger", "-f", str(LEDGER_DIR / "latest.journal"), *args]
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise RuntimeError(f"hledger failed: {' '.join(cmd)}\n{proc.stderr}")
    return proc.stdout

USER_AGENT = (
    "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36"
)
REQUEST_TIMEOUT = 25

IOB_URL = "https://www.iob.bank.in/en/forex-rates"
PNB_PDF_URL = "https://pnb.bank.in/downloadprocess.aspx?fid=A+rrvZeJc+PIaxfEqVTIQQ=="
SBI_PDF_URL = "https://sbi.bank.in/documents/16012/1400784/FOREX_CARD_RATES.pdf"
YES_OCM_ITEMS_URL = "https://www.yes.bank.in/sites/web/content/published/api/v1.1/items"
YES_OCM_ASSET_URL = "https://www.yes.bank.in/sites/web/content/management/api/v1.1/assets"
YES_PDF_SPECS = (
    ("standard", "forexcardratesenglish_pdf.pdf"),
    ("nri_preferential", "preferential_rates_for_nri_pdf.pdf"),
)

IOB_CSV_PATH = DATA_DIR / "iob" / "card_rates.csv"
PNB_CSV_PATH = DATA_DIR / "pnb" / "card_rates.csv"
YES_CSV_PATH = DATA_DIR / "yes" / "card_rates.csv"
SBI_RATES_DIR = DATA_DIR / "tax" / "reference" / "sbi_tt_rates"
# Archive filename maintained by update_rbi_archive.py, if you keep one.
RBI_LONG_NAME = "rbi_forex_reference_rates_1998_2026_long.csv"
RBI_LONG_CSV = JOURNALS_DIR / "rates" / "prices" / "rbi" / RBI_LONG_NAME
# Online fallback dataset (same long format): used only when no local
# archive CSV exists. Override with $RBI_ARCHIVE_URL or --rbi-url.
RBI_ARCHIVE_URL = os.environ.get(
    "RBI_ARCHIVE_URL",
    "https://raw.githubusercontent.com/the-solipsist/rbi-forex-reference-rates"
    "/main/rbi_forex_reference_rates_long.csv",
)

IOB_COLUMNS = [
    "date",
    "updated_at",
    "currency",
    "unit",
    "tt_buying",
    "tt_selling",
    "bill_buying",
    "bill_selling",
    "source",
]
PNB_COLUMNS = [
    "date",
    "updated_at",
    "currency",
    "unit",
    "tt_buying",
    "tt_selling",
    "tc_buying",
    "tc_selling",
    "bill_buying",
    "bill_selling",
    "cpc",
    "cash_buying",
    "cash_selling",
    "wtcs",
    "source",
]
YES_COLUMNS = [
    "date",
    "updated_at",
    "tier",
    "currency",
    "unit",
    "tt_buying",
    "tt_selling",
    "bill_buying",
    "bill_selling",
    "cash_buying",
    "cash_selling",
    "source",
]
SBI_COLUMNS = [
    "date",
    "tt_buying",
    "tt_selling",
    "bill_buying",
    "bill_selling",
    "card_buying",
    "card_selling",
    "cn_buying",
    "cn_selling",
    "publication_only",
    "source_file",
]

Q4 = Decimal("0.0001")
Q2 = Decimal("0.01")


@dataclass(frozen=True)
class BankCardRate:
    """Normalized bank forex card rate entry."""

    bank: str
    tier: str
    rate_date: dt.date
    updated_at: str
    currency: str
    unit: int
    tt_buying: Decimal
    tt_selling: Decimal | None = None
    bill_buying: Decimal | None = None
    bill_selling: Decimal | None = None
    card_buying: Decimal | None = None
    card_selling: Decimal | None = None
    cn_buying: Decimal | None = None
    cn_selling: Decimal | None = None
    tc_buying: Decimal | None = None
    tc_selling: Decimal | None = None
    cpc: Decimal | None = None
    wtcs: Decimal | None = None
    publication_only: bool = False
    source: str = ""

    def tt_buy_per_unit(self) -> Decimal:
        """Return TT buying rate normalized to 1 unit of foreign currency."""
        return (self.tt_buying / Decimal(self.unit)).quantize(Q4, rounding=ROUND_HALF_UP)


@dataclass(frozen=True)
class LedgerRemittance:
    """Inward foreign-currency remittance extracted from the hledger journal."""

    txn_date: dt.date
    bank: str
    currency: str
    foreign_amount: Decimal
    gross_inr: Decimal
    net_bank_inr: Decimal
    applied_gross_rate: Decimal
    applied_net_rate: Decimal
    tagged_rate: Decimal | None = None
    tagged_website_rate: Decimal | None = None
    description: str = ""


def _parse_dec(raw: str | None) -> Decimal | None:
    if raw is None:
        return None
    cleaned = raw.strip().replace(",", "")
    if not cleaned or cleaned in ("-", "NA", "N/A"):
        return None
    try:
        return Decimal(cleaned)
    except InvalidOperation:
        return None


def _fmt_dec(val: Decimal | None) -> str:
    if val is None:
        return ""
    s = format(val.normalize(), "f")
    if "." in s:
        s = s.rstrip("0").rstrip(".")
    return s


def _extract_pdf_text(pdf_bytes: bytes, *, layout: bool = True) -> str:
    # YES Bank prepends \r\n\r\n before %PDF-, which triggers pypdf header warnings.
    idx = pdf_bytes.find(b"%PDF-")
    if idx < 0:
        raise ValueError("Downloaded payload is not a valid PDF (missing %PDF- header)")
    reader = PdfReader(io.BytesIO(pdf_bytes[idx:]))
    if layout:
        return "\n".join(page.extract_text(extraction_mode="layout") or "" for page in reader.pages)
    return "\n".join(page.extract_text(extraction_mode="plain") or "" for page in reader.pages)


def _extract_pdf_layout(pdf_bytes: bytes) -> str:
    return _extract_pdf_text(pdf_bytes, layout=True)


def _normalize_time_str(raw: str) -> str:
    cleaned = re.sub(r"\s+", " ", raw.strip()).replace(".", ":")
    cleaned = re.sub(r"(?i)\s*([AP]M)\b", r" \1", cleaned)
    for fmt in ("%I:%M %p", "%I:%M:%S %p", "%H:%M", "%H:%M:%S"):
        try:
            t = dt.datetime.strptime(cleaned.upper(), fmt)
            return t.strftime("%H:%M IST")
        except ValueError:
            continue
    return raw.strip()


def parse_iob_html(html: str, source: str = "IOB Treasury Central Office card rates") -> list[BankCardRate]:
    """Parse IOB's public forex card rates HTML page.

    Args:
        html: Raw HTML from IOB's forex-rates page.
        source: Source label to record with parsed rows.

    Returns:
        List of parsed ``BankCardRate`` entries.
    """
    soup = BeautifulSoup(html, "html.parser")
    text = soup.get_text(" ", strip=True)

    date_m = re.search(r"CARD RATES\s*-\s*(\d{2}\.\d{2}\.\d{4})", text, re.IGNORECASE)
    if not date_m:
        date_m = re.search(r"Last Updated:\s*(\d{2}\.\d{2}\.\d{4})", text, re.IGNORECASE)
    if not date_m:
        raise ValueError("Could not locate card rate date in IOB HTML")
    rate_date = dt.datetime.strptime(date_m.group(1), "%d.%m.%Y").date()

    time_m = re.search(r"updated\s+at\s+(\d{1,2}[.:]\d{2}\s*[AP]M)", text, re.IGNORECASE)
    updated_at = _normalize_time_str(time_m.group(1)) if time_m else ""

    target_table = None
    for table in soup.find_all("table"):
        hdr = table.get_text(" ", strip=True).upper()
        if "TT BUY" in hdr and "BILL BUY" in hdr and "CURRENCY" in hdr:
            target_table = table
            break
    if target_table is None:
        raise ValueError("Could not locate IOB card rates table in HTML")

    rates: list[BankCardRate] = []
    for tr in target_table.find_all("tr"):
        cells = [c.get_text(" ", strip=True) for c in tr.find_all(["td", "th"])]
        if len(cells) < 6:
            continue
        unit_dec = _parse_dec(cells[0])
        cur = cells[1].strip().upper()
        if unit_dec is None or not re.fullmatch(r"[A-Z]{3}", cur):
            continue
        tt_buy = _parse_dec(cells[2])
        if tt_buy is None or tt_buy <= 0:
            continue
        rates.append(
            BankCardRate(
                bank="IOB",
                tier="standard",
                rate_date=rate_date,
                updated_at=updated_at,
                currency=cur,
                unit=int(unit_dec),
                tt_buying=tt_buy,
                tt_selling=_parse_dec(cells[3]),
                bill_buying=_parse_dec(cells[4]),
                bill_selling=_parse_dec(cells[5]),
                source=source,
            )
        )
    if not rates:
        raise ValueError("Parsed zero currency rows from IOB card rates table")
    return rates


def parse_sbi_pdf_text(text: str, source: str = "") -> list[BankCardRate]:
    """Parse extracted layout text of SBI's daily ``FOREX_CARD_RATES.pdf``.

    Args:
        text: Layout-preserved text extracted from SBI's PDF.
        source: Source identifier stored in ``source_file``.

    Returns:
        List of parsed ``BankCardRate`` entries.
    """
    date_m = re.search(r"\bDate\s+(\d{2}-\d{2}-\d{4})", text)
    if not date_m:
        raise ValueError("Could not locate Date in SBI forex card rates PDF")
    rate_date = dt.datetime.strptime(date_m.group(1), "%d-%m-%Y").date()

    time_m = re.search(r"\bTime\s+(\d{1,2}:\d{2}\s*[AP]M)", text, re.IGNORECASE)
    updated_at = _normalize_time_str(time_m.group(1)) if time_m else ""
    tier = "10L-20L" if "10 LAKHS" in text.upper() else "standard"
    if not source:
        source = f"sbi.bank.in/FOREX_CARD_RATES.pdf@{rate_date.isoformat()}"

    row_re = re.compile(
        r"([A-Z]{3})/INR\s+([0-9]+(?:\.[0-9]+)?)\s+([0-9]+(?:\.[0-9]+)?)\s+"
        r"([0-9]+(?:\.[0-9]+)?)\s+([0-9]+(?:\.[0-9]+)?)\s+"
        r"([0-9]+(?:\.[0-9]+)?)\s+([0-9]+(?:\.[0-9]+)?)\s+"
        r"([0-9]+(?:\.[0-9]+)?)\s+([0-9]+(?:\.[0-9]+)?)"
    )
    unit_100 = {"JPY", "THB", "KRW"}
    pub_only = {"KRW", "TRY"}

    rates: list[BankCardRate] = []
    for m in row_re.finditer(text):
        cur = m.group(1).upper()
        tt_buy = _parse_dec(m.group(2))
        if tt_buy is None or tt_buy <= 0:
            continue
        rates.append(
            BankCardRate(
                bank="SBI",
                tier=tier,
                rate_date=rate_date,
                updated_at=updated_at,
                currency=cur,
                unit=100 if cur in unit_100 else 1,
                tt_buying=tt_buy,
                tt_selling=_parse_dec(m.group(3)),
                bill_buying=_parse_dec(m.group(4)),
                bill_selling=_parse_dec(m.group(5)),
                card_buying=_parse_dec(m.group(6)),
                card_selling=_parse_dec(m.group(7)),
                cn_buying=_parse_dec(m.group(8)),
                cn_selling=_parse_dec(m.group(9)),
                publication_only=cur in pub_only,
                source=source,
            )
        )
    if not rates:
        raise ValueError("Parsed zero currency rows from SBI forex card rates PDF")
    return rates


def parse_yes_pdf_text(text: str, tier: str, source: str = "") -> list[BankCardRate]:
    """Parse extracted layout text of YES Bank's daily or NRI forex PDF.

    Args:
        text: Layout-preserved text extracted from YES Bank's PDF.
        tier: Either ``"standard"`` or ``"nri_preferential"``.
        source: Source identifier string.

    Returns:
        List of parsed ``BankCardRate`` entries.
    """
    dt_m = re.search(
        r"(?:Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday)\s*,\s*"
        r"([A-Za-z]+\s+\d{1,2}\s*,\s*\d{4})\s+(\d{1,2}:\d{2}(?::\d{2})?\s*[AP]M)",
        text,
        re.IGNORECASE,
    )
    if not dt_m:
        raise ValueError("Could not locate date/time header in YES Bank PDF")
    date_clean = re.sub(r"\s*,\s*", ", ", re.sub(r"\s+", " ", dt_m.group(1).strip()))
    rate_date = dt.datetime.strptime(date_clean, "%B %d, %Y").date()
    updated_at = _normalize_time_str(dt_m.group(2))
    if not source:
        source = f"yes.bank.in/{tier}@{rate_date.isoformat()}"

    rates: list[BankCardRate] = []
    row_re = re.compile(r"\b([A-Z]{3})/INR\s+((?:[0-9]+(?:\.[0-9]+)?(?:\s+|$))+)")
    for line in text.splitlines():
        m = row_re.search(line)
        if not m:
            continue
        cur = m.group(1).upper()
        nums: list[Decimal] = []
        for tok in m.group(2).split():
            val = _parse_dec(tok)
            if val is not None:
                nums.append(val)
        if not nums or nums[0] <= 0:
            continue
        rates.append(
            BankCardRate(
                bank="YES",
                tier=tier,
                rate_date=rate_date,
                updated_at=updated_at,
                currency=cur,
                unit=1,
                tt_buying=nums[0],
                tt_selling=nums[1] if len(nums) > 1 else None,
                bill_buying=nums[2] if len(nums) > 2 else None,
                bill_selling=nums[3] if len(nums) > 3 else None,
                cn_buying=nums[4] if len(nums) > 4 else None,
                cn_selling=nums[5] if len(nums) > 5 else None,
                card_buying=nums[6] if len(nums) > 6 else None,
                card_selling=nums[7] if len(nums) > 7 else None,
                source=source,
            )
        )
    if not rates:
        raise ValueError(f"Parsed zero currency rows from YES Bank {tier} PDF")
    return rates


def parse_pnb_pdf_text(text: str, source: str = "") -> list[BankCardRate]:
    """Parse extracted text of Punjab National Bank's daily card rate PDF.

    Args:
        text: Text extracted from PNB's Card Rate PDF (``layout=False``).
        source: Source identifier string.

    Returns:
        List of parsed ``BankCardRate`` entries.
    """
    dt_m = re.search(
        r"Card\s+Rate\s+dated\s+(\d{2}[/.-]\d{2}[/.-]\d{4})(?:\s+(\d{1,2}[.:]\d{2}\s*(?:[AP]M)?))?",
        text,
        re.IGNORECASE,
    )
    if not dt_m:
        raise ValueError("Could not locate 'Card Rate dated' header in PNB PDF")
    date_raw = re.sub(r"[.-]", "/", dt_m.group(1))
    rate_date = dt.datetime.strptime(date_raw, "%d/%m/%Y").date()
    updated_at = _normalize_time_str(dt_m.group(2)) if dt_m.group(2) else ""
    if not source:
        source = f"pnb.bank.in/card-rates@{rate_date.isoformat()}"

    row_re = re.compile(
        r"^\s*\d+\s+([A-Z]{3})(?:\s*\((\d+)\))?\s+((?:(?:[0-9]+(?:\.[0-9]+)?|-|NA|N/A)(?:\s+|$))+)"
    )
    rates: list[BankCardRate] = []
    for line in text.splitlines():
        m = row_re.match(line)
        if not m:
            continue
        cur = m.group(1).upper()
        unit = int(m.group(2)) if m.group(2) else (100 if cur == "JPY" else 1)
        vals = [_parse_dec(tok) for tok in m.group(3).split()]
        tt_buy = vals[0] if vals else None
        if tt_buy is None or tt_buy <= 0:
            continue
        rates.append(
            BankCardRate(
                bank="PNB",
                tier="standard",
                rate_date=rate_date,
                updated_at=updated_at,
                currency=cur,
                unit=unit,
                tt_buying=tt_buy,
                tt_selling=vals[1] if len(vals) > 1 else None,
                tc_buying=vals[2] if len(vals) > 2 else None,
                tc_selling=vals[3] if len(vals) > 3 else None,
                bill_buying=vals[4] if len(vals) > 4 else None,
                bill_selling=vals[5] if len(vals) > 5 else None,
                cpc=vals[6] if len(vals) > 6 else None,
                cn_buying=vals[7] if len(vals) > 7 else None,
                cn_selling=vals[8] if len(vals) > 8 else None,
                wtcs=vals[9] if len(vals) > 9 else None,
                source=source,
            )
        )
    if not rates:
        raise ValueError("Parsed zero currency rows from PNB card rates PDF")
    return rates


def fetch_iob_rates(session: requests.Session) -> list[BankCardRate]:
    """Download and parse live IOB Treasury card rates."""
    resp = session.get(IOB_URL, timeout=REQUEST_TIMEOUT)
    resp.raise_for_status()
    return parse_iob_html(resp.text)


def fetch_pnb_rates(session: requests.Session) -> list[BankCardRate]:
    """Download and parse live PNB Treasury card rates PDF."""
    resp = session.get(PNB_PDF_URL, timeout=REQUEST_TIMEOUT)
    resp.raise_for_status()
    disp = resp.headers.get("Content-Disposition", "")
    fname_m = re.search(r'filename="?([^";\r\n]+)"?', disp, re.IGNORECASE)
    source = f"pnb.bank.in/{fname_m.group(1).strip()}" if fname_m else "pnb.bank.in/card-rates"
    # pypdf layout mode drops PNB's rate table rows; default extraction keeps every row intact.
    text = _extract_pdf_text(resp.content, layout=False)
    return parse_pnb_pdf_text(text, source=source)


def fetch_sbi_rates(session: requests.Session) -> list[BankCardRate]:
    """Download and parse live SBI Forex Card Rates PDF (10L-20L slab)."""
    resp = session.get(SBI_PDF_URL, timeout=REQUEST_TIMEOUT)
    resp.raise_for_status()
    text = _extract_pdf_layout(resp.content)
    return parse_sbi_pdf_text(text)


def fetch_yes_rates(session: requests.Session) -> list[BankCardRate]:
    """Download and parse live YES Bank standard and NRI preferential FX PDFs."""
    all_rates: list[BankCardRate] = []
    for tier, fname in YES_PDF_SPECS:
        resp = session.get(
            YES_OCM_ITEMS_URL,
            params={"q": f'(name eq "{fname}")', "siteId": "yesbank"},
            timeout=REQUEST_TIMEOUT,
        )
        resp.raise_for_status()
        items = resp.json().get("items", [])
        if not items:
            raise RuntimeError(f"YES Bank OCM returned no asset for {fname}")
        asset_id = items[0]["id"]
        pdf_resp = session.get(
            f"{YES_OCM_ASSET_URL}/{asset_id}/native/{fname}",
            timeout=REQUEST_TIMEOUT,
        )
        pdf_resp.raise_for_status()
        text = _extract_pdf_layout(pdf_resp.content)
        all_rates.extend(parse_yes_pdf_text(text, tier=tier, source=f"yes.bank.in/{fname}"))
    return all_rates


def _merge_csv(
    path: Path,
    columns: list[str],
    new_rows: list[dict[str, str]],
    key_cols: tuple[str, ...],
    sort_cols: tuple[str, ...],
    dry_run: bool,
) -> int:
    existing: dict[tuple[str, ...], dict[str, str]] = {}
    if path.exists():
        with path.open("r", encoding="utf-8", newline="") as fh:
            for row in csv.DictReader(fh):
                k = tuple(row.get(c, "") for c in key_cols)
                existing[k] = {c: row.get(c, "") for c in columns}
    added_or_updated = 0
    for row in new_rows:
        k = tuple(row.get(c, "") for c in key_cols)
        norm = {c: row.get(c, "") for c in columns}
        if existing.get(k) != norm:
            existing[k] = norm
            added_or_updated += 1

    ordered = sorted(existing.values(), key=lambda r: tuple(r.get(c, "") for c in sort_cols))
    if not dry_run and added_or_updated > 0:
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("w", encoding="utf-8", newline="") as fh:
            writer = csv.DictWriter(fh, fieldnames=columns, lineterminator="\n")
            writer.writeheader()
            writer.writerows(ordered)
    return added_or_updated


def save_iob_rates(rates: list[BankCardRate], path: Path = IOB_CSV_PATH, dry_run: bool = False) -> int:
    """Idempotently persist IOB card rates into ``data/iob/card_rates.csv``."""
    rows = [
        {
            "date": r.rate_date.isoformat(),
            "updated_at": r.updated_at,
            "currency": r.currency,
            "unit": str(r.unit),
            "tt_buying": _fmt_dec(r.tt_buying),
            "tt_selling": _fmt_dec(r.tt_selling),
            "bill_buying": _fmt_dec(r.bill_buying),
            "bill_selling": _fmt_dec(r.bill_selling),
            "source": r.source,
        }
        for r in rates
    ]
    return _merge_csv(
        path,
        IOB_COLUMNS,
        rows,
        key_cols=("date", "updated_at", "currency"),
        sort_cols=("date", "updated_at", "currency"),
        dry_run=dry_run,
    )


def save_pnb_rates(rates: list[BankCardRate], path: Path = PNB_CSV_PATH, dry_run: bool = False) -> int:
    """Idempotently persist PNB card rates into ``data/pnb/card_rates.csv``."""
    rows = [
        {
            "date": r.rate_date.isoformat(),
            "updated_at": r.updated_at,
            "currency": r.currency,
            "unit": str(r.unit),
            "tt_buying": _fmt_dec(r.tt_buying),
            "tt_selling": _fmt_dec(r.tt_selling),
            "tc_buying": _fmt_dec(r.tc_buying),
            "tc_selling": _fmt_dec(r.tc_selling),
            "bill_buying": _fmt_dec(r.bill_buying),
            "bill_selling": _fmt_dec(r.bill_selling),
            "cpc": _fmt_dec(r.cpc),
            "cash_buying": _fmt_dec(r.cn_buying),
            "cash_selling": _fmt_dec(r.cn_selling),
            "wtcs": _fmt_dec(r.wtcs),
            "source": r.source,
        }
        for r in rates
    ]
    return _merge_csv(
        path,
        PNB_COLUMNS,
        rows,
        key_cols=("date", "updated_at", "currency"),
        sort_cols=("date", "updated_at", "currency"),
        dry_run=dry_run,
    )


def save_yes_rates(rates: list[BankCardRate], path: Path = YES_CSV_PATH, dry_run: bool = False) -> int:
    """Idempotently persist YES Bank card rates into ``data/yes/card_rates.csv``."""
    rows = [
        {
            "date": r.rate_date.isoformat(),
            "updated_at": r.updated_at,
            "tier": r.tier,
            "currency": r.currency,
            "unit": str(r.unit),
            "tt_buying": _fmt_dec(r.tt_buying),
            "tt_selling": _fmt_dec(r.tt_selling),
            "bill_buying": _fmt_dec(r.bill_buying),
            "bill_selling": _fmt_dec(r.bill_selling),
            "cash_buying": _fmt_dec(r.cn_buying),
            "cash_selling": _fmt_dec(r.cn_selling),
            "source": r.source,
        }
        for r in rates
    ]
    return _merge_csv(
        path,
        YES_COLUMNS,
        rows,
        key_cols=("date", "updated_at", "tier", "currency"),
        sort_cols=("date", "tier", "updated_at", "currency"),
        dry_run=dry_run,
    )


def save_sbi_rates(
    rates: list[BankCardRate],
    rates_dir: Path = SBI_RATES_DIR,
    currencies: set[str] | None = None,
    dry_run: bool = False,
) -> int:
    """Idempotently persist SBI TT rates into existing ``sbi_tt_rates/<CUR>-INR/<YYYY>.csv``."""
    if currencies is None:
        currencies = {
            p.name.split("-", 1)[0]
            for p in rates_dir.iterdir()
            if p.is_dir() and p.name.endswith("-INR")
        } if rates_dir.exists() else {"USD", "EUR"}

    changed = 0
    grouped: dict[tuple[str, int], list[dict[str, str]]] = {}
    for r in rates:
        if r.currency not in currencies:
            continue
        grouped.setdefault((r.currency, r.rate_date.year), []).append(
            {
                "date": r.rate_date.isoformat(),
                "tt_buying": _fmt_dec(r.tt_buying),
                "tt_selling": _fmt_dec(r.tt_selling),
                "bill_buying": _fmt_dec(r.bill_buying),
                "bill_selling": _fmt_dec(r.bill_selling),
                "card_buying": _fmt_dec(r.card_buying),
                "card_selling": _fmt_dec(r.card_selling),
                "cn_buying": _fmt_dec(r.cn_buying),
                "cn_selling": _fmt_dec(r.cn_selling),
                "publication_only": "true" if r.publication_only else "false",
                "source_file": r.source,
            }
        )
    for (cur, yr), rows in grouped.items():
        csv_path = rates_dir / f"{cur}-INR" / f"{yr}.csv"
        changed += _merge_csv(
            csv_path,
            SBI_COLUMNS,
            rows,
            key_cols=("date",),
            sort_cols=("date",),
            dry_run=dry_run,
        )
    return changed


def load_rbi_rates(
    currency: str,
    csv_path: Path = RBI_LONG_CSV,
    url: str | None = None,
) -> dict[dt.date, Decimal]:
    """Load RBI/FBIL reference rates (per 1 foreign unit).

    Reads the local archive CSV when present; otherwise downloads the
    long-format CSV from ``url`` (the rbi-forex-reference-rates dataset)
    when given. Returns {} when neither is available.
    """
    rates: dict[dt.date, Decimal] = {}
    if csv_path.exists():
        text = csv_path.read_text(encoding="utf-8")
    elif url:
        try:
            resp = requests.get(url, timeout=REQUEST_TIMEOUT)
            resp.raise_for_status()
            text = resp.text
        except requests.RequestException:
            return rates
    else:
        return rates
    cur = currency.upper()
    for row in csv.DictReader(io.StringIO(text)):
        if row.get("currency", "").upper() != cur:
            continue
        d_str = row.get("date", "").strip()
        r_val = _parse_dec(row.get("rate"))
        u_val = _parse_dec(row.get("unit")) or Decimal(1)
        if not d_str or r_val is None or u_val <= 0:
            continue
        try:
            d = dt.date.fromisoformat(d_str)
        except ValueError:
            continue
        rates[d] = (r_val / u_val).quantize(Q4, rounding=ROUND_HALF_UP)
    return rates


def load_bank_tt_archive(
    currency: str,
    iob_path: Path = IOB_CSV_PATH,
    yes_path: Path = YES_CSV_PATH,
    sbi_dir: Path = SBI_RATES_DIR,
    pnb_path: Path = PNB_CSV_PATH,
) -> dict[tuple[str, dt.date], BankCardRate]:
    """Load saved bank TT Buy rates for a currency, keyed by ``(bank, date)``."""
    out: dict[tuple[str, dt.date], BankCardRate] = {}
    cur = currency.upper()

    for bank_code, csv_path in (("IOB", iob_path), ("PNB", pnb_path)):
        if not csv_path.exists():
            continue
        with csv_path.open("r", encoding="utf-8", newline="") as fh:
            for row in csv.DictReader(fh):
                if row.get("currency", "").upper() != cur:
                    continue
                d_str = row.get("date", "").strip()
                tt_buy = _parse_dec(row.get("tt_buying"))
                if not d_str or tt_buy is None:
                    continue
                d = dt.date.fromisoformat(d_str)
                out[(bank_code, d)] = BankCardRate(
                    bank=bank_code,
                    tier="standard",
                    rate_date=d,
                    updated_at=row.get("updated_at", ""),
                    currency=cur,
                    unit=int(_parse_dec(row.get("unit")) or Decimal(1)),
                    tt_buying=tt_buy,
                    tt_selling=_parse_dec(row.get("tt_selling")),
                    bill_buying=_parse_dec(row.get("bill_buying")),
                    bill_selling=_parse_dec(row.get("bill_selling")),
                    source=row.get("source", ""),
                )

    if yes_path.exists():
        # Prefer standard tier for generic comparison, also keep NRI tier if only NRI exists
        with yes_path.open("r", encoding="utf-8", newline="") as fh:
            for row in csv.DictReader(fh):
                if row.get("currency", "").upper() != cur:
                    continue
                d_str = row.get("date", "").strip()
                tt_buy = _parse_dec(row.get("tt_buying"))
                if not d_str or tt_buy is None:
                    continue
                d = dt.date.fromisoformat(d_str)
                tier = row.get("tier", "standard")
                key = ("YES", d)
                if key not in out or tier == "standard":
                    out[key] = BankCardRate(
                        bank="YES",
                        tier=tier,
                        rate_date=d,
                        updated_at=row.get("updated_at", ""),
                        currency=cur,
                        unit=int(_parse_dec(row.get("unit")) or Decimal(1)),
                        tt_buying=tt_buy,
                        tt_selling=_parse_dec(row.get("tt_selling")),
                        source=row.get("source", ""),
                    )

    pair_dir = sbi_dir / f"{cur}-INR"
    if pair_dir.exists():
        unit = 100 if cur in {"JPY", "THB", "KRW"} else 1
        for csv_path in sorted(pair_dir.glob("*.csv")):
            with csv_path.open("r", encoding="utf-8", newline="") as fh:
                for row in csv.DictReader(fh):
                    d_str = row.get("date", "").strip()
                    tt_buy = _parse_dec(row.get("tt_buying"))
                    if not d_str or tt_buy is None:
                        continue
                    d = dt.date.fromisoformat(d_str)
                    out[("SBI", d)] = BankCardRate(
                        bank="SBI",
                        tier="10L-20L",
                        rate_date=d,
                        updated_at="",
                        currency=cur,
                        unit=unit,
                        tt_buying=tt_buy,
                        tt_selling=_parse_dec(row.get("tt_selling")),
                        source=row.get("source_file", ""),
                    )
    return out


def _nearest_prior_rate(
    target: dt.date, rates: dict[dt.date, Decimal], max_lookback: int = 7
) -> tuple[dt.date, Decimal] | None:
    for offset in range(max_lookback + 1):
        d = target - dt.timedelta(days=offset)
        if d in rates:
            return d, rates[d]
    return None


def _qty_decimal(amount_obj: dict) -> Decimal:
    q = amount_obj.get("aquantity", {})
    mantissa = q.get("decimalMantissa")
    places = q.get("decimalPlaces")
    if mantissa is not None and places is not None:
        return Decimal(mantissa).scaleb(-int(places))
    fp = q.get("floatingPoint")
    if fp is not None:
        return Decimal(str(fp))
    raise ValueError(f"Unparseable hledger quantity: {q}")


def _detect_bank(account: str) -> str | None:
    if not account.startswith("Assets:Savings:"):
        return None
    part = account.split(":")[2].upper()
    for bank in ("IOB", "PNB", "SBI", "YES", "IDFC", "AXIS", "BOA"):
        if part.startswith(bank):
            return bank
    return part


def extract_inward_remittances(
    txns: list[dict], currency: str
) -> list[LedgerRemittance]:
    """Extract inward foreign-currency remittances from ``hledger print -O json`` data.

    An inward remittance is identified by a positive credit to ``Assets:Savings:<Bank>*``
    in ``₹`` paired with ``Equity:Trading:Currency:INR-<CUR>`` selling ``<CUR>``
    (positive ``<CUR>``, negative ``₹``), or a priced posting converting ``<CUR>``
    to ``₹``.

    Args:
        txns: Parsed JSON transaction dicts from ``hledger print -O json``.
        currency: Foreign currency code to inspect (e.g. ``"USD"``).

    Returns:
        Sorted list of ``LedgerRemittance`` records (oldest first).
    """
    cur = currency.upper()
    trad_cur_acct = f"Equity:Trading:Currency:INR-{cur}:{cur}"
    trad_inr_acct = f"Equity:Trading:Currency:INR-{cur}:INR"
    out: list[LedgerRemittance] = []

    for txn in txns:
        d_str = txn.get("tdate", "")
        if not d_str:
            continue
        txn_date = dt.date.fromisoformat(d_str)
        ttags = {k.lower(): v for k, v in txn.get("ttags", [])}

        bank_credits: dict[str, Decimal] = {}
        foreign_amt = Decimal(0)
        gross_inr = Decimal(0)
        tagged_rate: Decimal | None = _parse_dec(
            ttags.get("negotiated_rate") or ttags.get("rate")
        )
        tagged_web_rate: Decimal | None = _parse_dec(ttags.get("website_tt_buy_rate"))

        for post in txn.get("tpostings", []):
            acct = post.get("paccount", "")
            ptags = {k.lower(): v for k, v in post.get("ptags", [])}
            if tagged_rate is None:
                tagged_rate = _parse_dec(ptags.get("negotiated_rate") or ptags.get("rate"))
            if tagged_web_rate is None:
                tagged_web_rate = _parse_dec(ptags.get("website_tt_buy_rate"))

            bank = _detect_bank(acct)
            for amt in post.get("pamount", []):
                comm = amt.get("acommodity", "")
                qty = _qty_decimal(amt)
                if bank and comm == "₹" and qty > 0:
                    bank_credits[bank] = bank_credits.get(bank, Decimal(0)) + qty
                elif acct == trad_cur_acct and comm == cur:
                    foreign_amt += qty
                elif acct == trad_inr_acct and comm == "₹":
                    gross_inr += -qty

        if not bank_credits or foreign_amt <= 0 or gross_inr <= 0:
            continue

        primary_bank, net_bank_inr = max(bank_credits.items(), key=lambda kv: kv[1])
        gross_rate = (gross_inr / foreign_amt).quantize(Q4, rounding=ROUND_HALF_UP)
        net_rate = (net_bank_inr / foreign_amt).quantize(Q4, rounding=ROUND_HALF_UP)
        out.append(
            LedgerRemittance(
                txn_date=txn_date,
                bank=primary_bank,
                currency=cur,
                foreign_amount=foreign_amt,
                gross_inr=gross_inr,
                net_bank_inr=net_bank_inr,
                applied_gross_rate=gross_rate,
                applied_net_rate=net_rate,
                tagged_rate=tagged_rate,
                tagged_website_rate=tagged_web_rate,
                description=txn.get("tdescription", ""),
            )
        )

    out.sort(key=lambda r: r.txn_date)
    return out


def query_ledger_remittances(currency: str) -> list[LedgerRemittance]:
    """Query the default hledger journal for inward remittances in ``currency``."""
    raw = _hledger_run(
        [
            "print",
            f"cur:{currency.upper()}",
            "not:Equity:Opening-Balances",
            "not:Equity:Retained",
            "-O",
            "json",
        ]
    )
    txns = json.loads(raw) if raw.strip() else []
    return extract_inward_remittances(txns, currency)


def format_live_comparison(
    fetched: list[BankCardRate],
    rbi_rates: dict[dt.date, Decimal],
    currency: str,
) -> list[str]:
    """Format a comparison table of today's fetched bank TT Buy rates vs RBI/FBIL."""
    cur = currency.upper()
    rows = [r for r in fetched if r.currency == cur]
    if not rows:
        return [f"No fetched bank TT rates for {cur}."]

    latest_rbi = _nearest_prior_rate(max(r.rate_date for r in rows), rbi_rates)
    lines = [f"=== Published TT Buy Rates vs RBI/FBIL ({cur}/INR) ==="]
    if latest_rbi:
        rbi_date, rbi_val = latest_rbi
        lines.append(f"RBI/FBIL Reference ({rbi_date.isoformat()}): ₹{rbi_val}")
    else:
        lines.append("RBI/FBIL Reference: unavailable locally")
    lines.append(
        f"{'Bank':5} {'Tier':16} {'Date':10} {'Updated':10} {'TT Buy':>10} {'TT Sell':>10} {'vs RBI':>10} {'Spread':>8}"
    )
    for r in sorted(rows, key=lambda x: x.tt_buy_per_unit(), reverse=True):
        tt_buy = r.tt_buy_per_unit()
        tt_sell = (
            (r.tt_selling / Decimal(r.unit)).quantize(Q4, rounding=ROUND_HALF_UP)
            if r.tt_selling is not None
            else None
        )
        sell_s = f"{tt_sell:.2f}" if tt_sell is not None else "-"
        if latest_rbi:
            diff = (tt_buy - latest_rbi[1]).quantize(Q4, rounding=ROUND_HALF_UP)
            pct = ((diff / latest_rbi[1]) * Decimal(100)).quantize(Q2, rounding=ROUND_HALF_UP)
            diff_s = f"{diff:+.4f}"
            pct_s = f"{pct:+.2f}%"
        else:
            diff_s, pct_s = "-", "-"
        lines.append(
            f"{r.bank:5} {r.tier:16} {r.rate_date.isoformat():10} {r.updated_at or '-':10} "
            f"{tt_buy:>10.2f} {sell_s:>10} {diff_s:>10} {pct_s:>8}"
        )
    return lines


def format_applied_comparison(
    remittances: list[LedgerRemittance],
    rbi_rates: dict[dt.date, Decimal],
    bank_tt: dict[tuple[str, dt.date], BankCardRate],
) -> list[str]:
    """Format a table comparing bank-applied ledger rates vs RBI/FBIL and card TT rates."""
    if not remittances:
        return ["No inward remittances found matching the filter."]

    lines = [
        f"=== Bank-Applied Rates vs RBI/FBIL & Card TT Buy ({remittances[0].currency}/INR) ===",
        (
            f"{'Date':10} {'Bank':5} {'Amount':>10} {'Gross':>9} {'Net':>9} "
            f"{'RBI Ref':>9} {'vs RBI':>9} {'Card TT':>9} {'vs Card':>9} {'SBI TT':>9}"
        ),
    ]
    sbi_map = {d: r.tt_buy_per_unit() for (b, d), r in bank_tt.items() if b == "SBI"}

    for rem in remittances:
        rbi_hit = _nearest_prior_rate(rem.txn_date, rbi_rates)
        rbi_s = f"{rbi_hit[1]:.4f}" if rbi_hit else "-"
        vs_rbi_s = (
            f"{(rem.applied_gross_rate - rbi_hit[1]):+.4f}" if rbi_hit else "-"
        )

        card_rec = bank_tt.get((rem.bank, rem.txn_date))
        card_rate = card_rec.tt_buy_per_unit() if card_rec else rem.tagged_website_rate
        card_s = f"{card_rate:.2f}" if card_rate is not None else "-"
        vs_card_s = (
            f"{(rem.applied_gross_rate - card_rate):+.4f}" if card_rate is not None else "-"
        )

        sbi_hit = _nearest_prior_rate(rem.txn_date, sbi_map)
        sbi_s = f"{sbi_hit[1]:.2f}" if sbi_hit else "-"

        lines.append(
            f"{rem.txn_date.isoformat():10} {rem.bank:5} {rem.foreign_amount:>10.2f} "
            f"{rem.applied_gross_rate:>9.4f} {rem.applied_net_rate:>9.4f} "
            f"{rbi_s:>9} {vs_rbi_s:>9} {card_s:>9} {vs_card_s:>9} {sbi_s:>9}"
        )
    return lines


def build_parser() -> argparse.ArgumentParser:
    """Build the CLI argument parser."""
    parser = argparse.ArgumentParser(
        description=__doc__.splitlines()[0],
        epilog=(
            "Examples:\n"
            "  python3 fetch_tt_rates.py\n"
            "  python3 fetch_tt_rates.py --dry-run\n"
            "  python3 fetch_tt_rates.py --no-fetch --currency USD --limit 10\n"
            "  python3 fetch_tt_rates.py --banks iob,pnb,yes --no-compare\n"
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        "--banks",
        default="iob,pnb,sbi,yes",
        help="Comma-separated banks to fetch: iob,pnb,sbi,yes (default: iob,pnb,sbi,yes)",
    )
    parser.add_argument(
        "--currency",
        default="USD",
        help="Currency code to display in comparison tables (default: USD)",
    )
    parser.add_argument(
        "--no-fetch",
        action="store_true",
        help="Skip downloading live bank and RBI rates; use local archives only",
    )
    parser.add_argument(
        "--no-rbi-update",
        action="store_true",
        help="Skip refreshing recent RBI/FBIL reference rates from NSE "
        "and skip the online archive download",
    )
    parser.add_argument(
        "--rbi-url",
        default=RBI_ARCHIVE_URL,
        help="URL of the online RBI archive long CSV, used when no local "
        "archive exists (default: $RBI_ARCHIVE_URL or the "
        "rbi-forex-reference-rates dataset; empty string disables)",
    )
    parser.add_argument(
        "--no-compare",
        action="store_true",
        help="Skip comparing against ledger inward remittances",
    )
    parser.add_argument(
        "--since",
        default=None,
        help="Only show ledger remittances on or after YYYY-MM-DD",
    )
    parser.add_argument(
        "--limit",
        type=int,
        default=15,
        help="Max recent remittances to show (default: 15; 0 for all)",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Fetch and display comparisons without writing CSV files",
    )
    parser.add_argument(
        "--debug",
        type=int,
        default=1,
        help="Verbosity level: 0=quiet, 1=info, 2=verbose (default: 1)",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    """CLI entry point."""
    args = build_parser().parse_args(argv)
    cur = args.currency.upper()
    banks = {b.strip().lower() for b in args.banks.split(",") if b.strip()}

    fetched: list[BankCardRate] = []
    if not args.no_fetch:
        session = requests.Session()
        session.headers["User-Agent"] = USER_AGENT
        fetchers = {
            "iob": ("IOB", fetch_iob_rates, lambda rs: save_iob_rates(rs, dry_run=args.dry_run)),
            "pnb": ("PNB", fetch_pnb_rates, lambda rs: save_pnb_rates(rs, dry_run=args.dry_run)),
            "sbi": ("SBI", fetch_sbi_rates, lambda rs: save_sbi_rates(rs, dry_run=args.dry_run)),
            "yes": ("YES", fetch_yes_rates, lambda rs: save_yes_rates(rs, dry_run=args.dry_run)),
        }
        for key, (label, fn, saver) in fetchers.items():
            if key not in banks:
                continue
            try:
                rows = fn(session)
                fetched.extend(rows)
                changed = saver(rows)
                if args.debug >= 1:
                    verb = "would save" if args.dry_run else "saved/updated"
                    print(f"[INFO] {label}: fetched {len(rows)} rows ({verb} {changed})")
            except (requests.RequestException, ValueError, RuntimeError, OSError) as exc:
                print(f"[ERROR] {label} fetch failed: {exc}", file=sys.stderr)

    rbi_rates = load_rbi_rates(
        cur,
        url=None if (args.no_fetch or args.no_rbi_update) else (args.rbi_url or None),
    )
    if not args.no_fetch and not args.no_rbi_update:
        try:
            import update_rbi_archive
        except ImportError:
            if args.debug >= 1:
                print("[INFO] update_rbi_archive.py not found alongside; "
                      "skipping RBI archive refresh")
        else:
            try:
                today = dt.date.today()
                if args.dry_run:
                    recs = update_rbi_archive.fetch_chunk(today - dt.timedelta(days=7), today)
                    for d_str, c_str, r_str, u_str in update_rbi_archive.to_long_rows(recs):
                        if c_str.upper() == cur:
                            u_dec = Decimal(u_str)
                            rbi_rates[dt.date.fromisoformat(d_str)] = (
                                Decimal(r_str) / u_dec
                            ).quantize(Q4, rounding=ROUND_HALF_UP)
                else:
                    update_rbi_archive.main(["--source", "nse", "--debug", str(args.debug),
                                             "--archive-dir", str(JOURNALS_DIR / "rates" / "prices" / "rbi")])
                    rbi_rates = load_rbi_rates(cur)
            except (requests.RequestException, ValueError, RuntimeError, OSError) as exc:
                print(f"[ERROR] RBI/FBIL refresh failed: {exc}", file=sys.stderr)

    if fetched:
        print()
        for line in format_live_comparison(fetched, rbi_rates, cur):
            print(line)

    if not args.no_compare:
        bank_tt = load_bank_tt_archive(cur)
        for r in fetched:
            if r.currency == cur and (
                (r.bank, r.rate_date) not in bank_tt or r.tier == "standard"
            ):
                bank_tt[(r.bank, r.rate_date)] = r

        remittances = query_ledger_remittances(cur)
        if args.since:
            since_d = dt.date.fromisoformat(args.since)
            remittances = [r for r in remittances if r.txn_date >= since_d]
        if args.limit and args.limit > 0:
            remittances = remittances[-args.limit:]

        print()
        for line in format_applied_comparison(remittances, rbi_rates, bank_tt):
            print(line)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
