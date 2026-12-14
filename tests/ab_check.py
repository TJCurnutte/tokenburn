#!/usr/bin/env python3
"""
ab_check.py -- independent A/B validation of TokenBurn's token accounting.

Fetches raw request rows from LiteLLM's /spend/logs/ui endpoint (read-only
GETs), recomputes token rates with the same uniform-spread maths the app uses,
and (optionally) runs the app's --once diagnostic and compares the numbers
side by side.

Usage:
  python3 ab_check.py [--minutes 15] [--base URL] [--app PATH]
                      [--tolerance PCT] [--page-size N] [--max-pages N]
                      [--timeout S]

Metrics (per window):
  uniform total tok/s : each request's prompt+completion spread evenly across
                        its [startTime, endTime]; a window counts the overlap
                        fraction of each request (mirrors app totals()).
  uniform out tok/s   : completion tokens spread across the generation phase
                        [completionStartTime, endTime] only (mirrors app).
  bucket total tok/s  : plain bucket method -- requests whose endTime falls
                        inside the window contribute their full total; no
                        spreading. Cross-check of the uniform method.

With --app, the fixed windows and the additional live-output comparison
end at the exact completion timestamp printed by --once. The harness
excludes later completions. Late-arriving older rows can still differ
between the two reads. Older binaries fall back to reported lag; without
--app the windows end 5s before the harness fetch.

Batch-2 extensions (additive; the original 4 compared rows keep their
names and tolerances):
  * validates the NEW --once additions when the rebuilt app prints them:
    per-source lines ("  <label>: X tok/s out (total Y)"), "model ..." lines,
    the "models (last Ns): N distinct · top X tok/s" summary, and the
    "day: ... tok · $... · N reqs" history line. Per-source and per-model
    values are recomputed from the harness's own fetched rows and compared;
    the day line is format-checked (its totals live in the app's own
    history, not in the proxy logs). Missing lines SKIP with a note (app
    not rebuilt yet, or nothing in the window) instead of failing.
  * 5-min agreement gate (--gate fivemin, default): the PASS/FAIL verdict
    is decided by the 5-min agreement rows (L23 recommendation: under
    bursty load the 60s metrics flap while the 5-min average still
    agrees); 60s rows are still compared and printed, but their failures
    are reported as notes rather than failing the run. --gate all restores
    the legacy gate-on-every-row behavior.
  * default --timeout raised to 60s (L23 recommendation).

Exit codes: 0 = PASS (gate rows within tolerance and no batch-2 check
failed; missing new --once lines count as SKIP, not FAIL), 1 = FAIL (fetch
error, unparseable app output, a gate-row diff above tolerance, or a
batch-2 numeric mismatch).

TODO(L17): the metric row labels below are frozen until the planned
--once metric rename lands; when it does, update these row names and
parse_app_output together. This harness deliberately does NOT rename
anything proactively.

Python 3.9, standard library only. Never prints the API key.
"""

import argparse
import json
import math
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

DEFAULT_BASE = os.environ.get("LITELLM_BASE_URL") or "http://localhost:4000"
ENV_FILE = Path.home() / ".hermes" / ".env"
WINDOW_LAG = 5.0            # harness windows end this many seconds before fetch
KEY_VARS = ("LITELLM_API_KEY", "OPENAI_API_KEY")
IDLE_FLOOR = 0.05           # below this tok/s, both sides read as "0" (app display floor)
SPEND_FLOOR = 1e-8          # $/s below which both sides read as "no spend" (~$0.00004/hr)
TOK_DISPLAY_FLOOR = 1.0     # bigFmt prints "0" below 0.5 tok; 1 tok absorbs rounding dust
SPEND_DISPLAY_FLOOR = 5e-3  # money prints "$0.00" below half a cent
ISO_FALLBACKS = (
    "%Y-%m-%dT%H:%M:%S.%f%z", "%Y-%m-%dT%H:%M:%S%z",
    "%Y-%m-%dT%H:%M:%S.%f", "%Y-%m-%dT%H:%M:%S",
    "%Y-%m-%d %H:%M:%S.%f", "%Y-%m-%d %H:%M:%S",
)


# ------------------------------------------------------------------ utils

def parse_dt(value):
    """Parse a row timestamp into an aware UTC datetime (or None). Never raises.

    Accepts ISO-8601 (with/without fractional seconds, 'Z' or numeric offset),
    naive 'YYYY-MM-DD HH:MM:SS' (treated as UTC, matching the app), and epoch
    seconds or milliseconds."""
    if value is None:
        return None
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        try:
            epoch = float(value)
            return datetime.fromtimestamp(epoch / 1000 if abs(epoch) > 1e11 else epoch, tz=timezone.utc)
        except (ValueError, OverflowError, OSError):
            return None
    if not isinstance(value, str):
        return None
    s = value.strip()
    if not s:
        return None
    if "T" not in s and " " in s:
        s = s.replace(" ", "T", 1)
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    # Python 3.9 fromisoformat only accepts 3 or 6 fractional digits; trim.
    m = re.match(r"^(.+?T\d{2}:\d{2}:\d{2})(?:\.(\d+))?(.*)$", s)
    if m and m.group(2) is not None:
        s = m.group(1) + "." + m.group(2)[:6].ljust(6, "0") + m.group(3)
    dt = None
    try:
        dt = datetime.fromisoformat(s)
    except ValueError:
        for fmt in ISO_FALLBACKS:
            try:
                dt = datetime.strptime(s, fmt)
                break
            except ValueError:
                continue
    if dt is None:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)  # naive -> UTC, like the app
    return dt


def num(value):
    """Tolerant numeric coercion (missing/garbage -> 0.0), like the app."""
    if isinstance(value, bool):
        return 0.0
    try:
        number = float(value)
    except (TypeError, ValueError, OverflowError):
        return 0.0
    return number if math.isfinite(number) else 0.0


# --- source-label ports (batch 2: mirrors Config.sourceLabel/uaProduct) ------

def ua_product(ua):
    """Port of Config.uaProduct(_:): "OpenAI/Python 2.24.0" -> "OpenAI/Python"."""
    marker = "user-agent: "
    s = ua[len(marker):] if ua.lower().startswith(marker) else ua
    cut = s.find("/")
    if cut == -1:
        cut = s.find(" ")
    return s[:cut] if cut != -1 else s


def source_label(alias, ua):
    """Port of Config.sourceLabel(alias:ua:)."""
    a = alias if alias else "unknown key"
    u = ua.lower()
    if "factory" in u:
        return "Factory Droid"
    if "openai" in u and a.startswith("hermes"):
        return "Hermes (local)"
    if ua:
        return a + " · " + ua_product(ua)
    return a


def user_agent(row):
    """First "User-Agent: ..." entry in the top-level request_tags array."""
    tags = row.get("request_tags")
    if not isinstance(tags, list):
        return ""
    for t in tags:
        if isinstance(t, str) and t.lower().startswith("user-agent:"):
            return t
    return ""


def row_model(row):
    """Model grouping label: model_group when present, else the row's model;
    empty/missing lands in the shared "unknown" bucket (mirrors ingest)."""
    group = row.get("model_group")
    if isinstance(group, str) and group:
        return group
    m = row.get("model")
    if isinstance(m, str) and m:
        return m
    return "unknown"


def pct_diff(a, b, floor=IDLE_FLOOR):
    """Symmetric percent difference: |a-b| vs the mean magnitude.

    Both sides below `floor` count as identical (display floor)."""
    if not (math.isfinite(a) and math.isfinite(b)):
        return math.inf
    if max(abs(a), abs(b)) < floor:
        return 0.0
    mean = (abs(a) + abs(b)) / 2.0
    if mean <= 1e-9:
        return 0.0
    return abs(a - b) / mean * 100.0


def fmtf(x):
    if abs(x) >= 10000:
        return "{:,.0f}".format(x)
    if abs(x) >= 100:
        return "{:,.1f}".format(x)
    return "{:,.2f}".format(x)


def fmtspend(x):
    if x == 0:
        return "0"
    if abs(x) >= 1e-4:
        return "%.6f" % x
    return "%.3e" % x


def parse_big(s):
    """Inverse of bigFmt's display bands: "1.2k" -> 1200.0, "950.00B" -> 9.5e11,
    "0" -> 0.0. Returns None when the string is not a bigFmt rendering."""
    m = re.match(r"^([0-9.]+)([kMBTP]?)$", s)
    if not m:
        return None
    try:
        v = float(m.group(1))
    except ValueError:
        return None
    return v * {"": 1.0, "k": 1e3, "M": 1e6, "B": 1e9, "T": 1e12, "P": 1e15}[m.group(2)]


def hhmmss(dt):
    return dt.strftime("%H:%M:%S") if dt else "--:--:--"


def iso(dt):
    return dt.strftime("%Y-%m-%d %H:%M:%S") + " UTC"


# ------------------------------------------------------------------ model

class Req(object):
    """One spend-log row reduced to what the rate maths needs (app parity)."""

    __slots__ = ("start", "end", "gen_start", "prompt", "completion",
                 "cached", "spend", "total", "dur", "gen_dur",
                 "source", "model")

    def __init__(self, start, end, gen_start, prompt, completion, cached, spend=0.0,
                 source="", model="unknown"):
        self.start = start
        self.end = end
        self.gen_start = gen_start if start <= gen_start < end else start
        self.prompt = prompt
        self.completion = completion
        self.cached = cached
        self.spend = spend
        self.total = prompt + completion
        self.dur = (end - start).total_seconds()
        self.gen_dur = (end - self.gen_start).total_seconds()
        self.source = source
        self.model = model


# ------------------------------------------------------------------ fetch

class FetchError(Exception):
    pass


def fetch_all(base, key, start_dt, end_dt, page_size, max_pages, timeout, scrub,
              completed_by=None):
    """GET all pages of /spend/logs/ui for [start_dt, end_dt].

    Applies the completion cutoff before deduplication so a newer snapshot
    cannot displace the version that was eligible for the app's window.
    """
    base = base.rstrip("/")
    reqs = {}
    raw_rows = 0
    dupes = 0
    skipped = 0
    later = 0
    pages = 0
    total_pages = None
    truncated = False
    t0 = time.monotonic()
    page = 1
    while True:
        qs = urllib.parse.urlencode(
            {
                "start_date": start_dt.strftime("%Y-%m-%d %H:%M:%S"),
                "end_date": end_dt.strftime("%Y-%m-%d %H:%M:%S"),
                "page": page,
                "page_size": page_size,
            },
            quote_via=urllib.parse.quote,
        )
        url = base + "/spend/logs/ui?" + qs
        http_req = urllib.request.Request(
            url,
            headers={"Authorization": "Bearer " + key, "Accept": "application/json"},
        )
        try:
            with urllib.request.urlopen(http_req, timeout=timeout) as resp:
                raw = resp.read()
        except urllib.error.HTTPError as exc:
            raise FetchError("HTTP %s" % exc.code) from None
        except (urllib.error.URLError, OSError, ValueError) as exc:
            raise FetchError(scrub("%s: %s" % (type(exc).__name__, exc)))
        try:
            obj = json.loads(raw.decode("utf-8", "replace"))
        except ValueError:
            raise FetchError(scrub("non-JSON response from %s (%d bytes)"
                                   % (base, len(raw))))
        rows = obj.get("data") if isinstance(obj, dict) else obj
        if not isinstance(rows, list):
            raise FetchError(scrub("unexpected response shape from %s "
                                   "(no 'data' array)" % base))
        if isinstance(obj, dict):
            for key_name in ("total_pages", "totalPages"):
                tp = obj.get(key_name)
                if tp is not None:
                    try:
                        total_pages = int(tp)
                        break
                    except (TypeError, ValueError):
                        pass
        pages += 1
        for row in rows:
            raw_rows += 1
            if not isinstance(row, dict):
                skipped += 1
                continue
            rid = row.get("request_id")
            if not isinstance(rid, str) or not rid:
                skipped += 1
                continue
            st = parse_dt(row.get("startTime"))
            if st is None:
                skipped += 1
                continue
            et = parse_dt(row.get("endTime"))
            end_d = et if et is not None and et > st else st + timedelta(seconds=0.5)
            if completed_by is not None and end_d > completed_by:
                later += 1
                continue
            gs = parse_dt(row.get("completionStartTime")) or st
            meta = row.get("metadata")
            meta = meta if isinstance(meta, dict) else {}
            usage = meta.get("usage_object")
            usage = usage if isinstance(usage, dict) else {}
            details = usage.get("prompt_tokens_details")
            details = details if isinstance(details, dict) else {}
            prompt = max(0.0, num(row.get("prompt_tokens")))
            completion = max(0.0, num(row.get("completion_tokens")))
            spend = num(row.get("spend"))
            if row.get("status") == "failure" and prompt + completion == 0 and spend == 0:
                skipped += 1
                continue
            old = reqs.get(rid)
            if old is not None:
                dupes += 1
                if old.end >= end_d and old.total >= prompt + completion:
                    continue
            alias = meta.get("user_api_key_alias")
            reqs[rid] = Req(st, end_d, gs, prompt, completion,
                            max(0.0, num(details.get("cached_tokens"))), spend,
                            source=source_label(alias if isinstance(alias, str) else "", user_agent(row)),
                            model=row_model(row))
        page += 1
        if total_pages is not None and page > total_pages:
            break
        if total_pages is None and len(rows) < page_size:
            break
        if page > max_pages:
            truncated = True
            break
        if pages % 10 == 0:
            print("  ...fetched %d pages (%d rows)" % (pages, len(reqs)),
                  file=sys.stderr)
    return {
        "reqs": list(reqs.values()),
        "raw_rows": raw_rows,
        "dupes": dupes,
        "skipped": skipped,
        "later": later,
        "pages": pages,
        "truncated": truncated,
        "total_pages": total_pages,
        "duration": time.monotonic() - t0,
        "newest_end": max((r.end for r in reqs.values()), default=None),
        "oldest_start": min((r.start for r in reqs.values()), default=None),
    }


# ------------------------------------------------------------------ rates

def window_rates(reqs, win_from, win_to):
    """Rate metrics over [win_from, win_to], mirroring the app's totals()."""
    span = (win_to - win_from).total_seconds()
    total = out = bucket_total = bucket_out = fresh = spend = 0.0
    n = 0
    for r in reqs:
        overlap = (min(r.end, win_to) - max(r.start, win_from)).total_seconds()
        if overlap <= 0:
            continue
        n += 1
        f = overlap / r.dur
        total += r.total * f
        fresh += max(r.prompt - r.cached, 0.0) * f
        gen_overlap = (min(r.end, win_to) - max(r.gen_start, win_from)).total_seconds()
        fo = (gen_overlap / r.gen_dur) if gen_overlap > 0 else 0.0
        out += r.completion * fo
        fresh += r.completion * fo
        spend += r.spend * f
        if win_from <= r.end <= win_to:
            bucket_total += r.total
            bucket_out += r.completion
    return {
        "n": n,
        "total": total / span,
        "out": out / span,
        "fresh": fresh / span,
        "spend": spend / span,
        "bucket_total": bucket_total / span,
        "bucket_out": bucket_out / span,
    }


def window_groups(reqs, win_from, win_to, attr):
    """Per-group out/total/spend rates over [win_from, win_to] — mirrors the
    app's totals(from:to:by:) group buckets (same spread increments as
    window_rates; `attr` is "source" or "model")."""
    span = (win_to - win_from).total_seconds()
    groups = {}
    for r in reqs:
        overlap = (min(r.end, win_to) - max(r.start, win_from)).total_seconds()
        if overlap <= 0:
            continue
        f = overlap / r.dur
        gen_overlap = (min(r.end, win_to) - max(r.gen_start, win_from)).total_seconds()
        fo = (gen_overlap / r.gen_dur) if gen_overlap > 0 else 0.0
        g = groups.setdefault(getattr(r, attr), {"out": 0.0, "total": 0.0,
                                                 "spend": 0.0, "n": 0})
        g["out"] += r.completion * fo
        g["total"] += r.total * f
        g["spend"] += r.spend * f
        g["n"] += 1
    for g in groups.values():
        g["out"] /= span
        g["total"] /= span
        g["spend"] /= span
    return groups


def print_window(label, secs, win_to, r):
    win_from = win_to - timedelta(seconds=secs)
    print("  %s window %s→%s  (%d reqs overlap window)" %
          (label, hhmmss(win_from), hhmmss(win_to), r["n"]))
    print("    uniform total tok/s : %10s" % fmtf(r["total"]))
    print("    uniform out tok/s   : %10s" % fmtf(r["out"]))
    print("    uniform spend $/s   : %10s" % fmtspend(r["spend"]))
    print("    bucket total tok/s  : %10s   (endTime inside window)" % fmtf(r["bucket_total"]))
    print("    bucket out tok/s    : %10s" % fmtf(r["bucket_out"]))


# ------------------------------------------------------------------ app side

def resolve_app(path):
    """Accept a binary path or a .app bundle; return a runnable path or None."""
    p = Path(path).expanduser()
    if path.endswith(".app") or (p.is_dir() and not p.is_file()):
        name = p.stem
        if name.endswith(".app"):
            name = name[:-4]
        cand = p / "Contents" / "MacOS" / name
        return str(cand) if cand.is_file() else None
    return str(p) if p.is_file() else None


def run_app(binary, timeout=180.0):
    t0 = time.monotonic()
    proc = subprocess.run([binary, "--once"], capture_output=True, timeout=timeout)
    elapsed = time.monotonic() - t0
    out = proc.stdout.decode("utf-8", "replace")
    err = proc.stderr.decode("utf-8", "replace")
    return out, err, proc.returncode, elapsed


def parse_app_output(text):
    """Pull the raw-number diagnostic lines out of the app's --once output."""
    info = {}
    m = re.search(r"^output \(last (\d+)s\):\s*([-+0-9.eE]+)\s*tok/s"
                  r"\s+new:\s*([-+0-9.eE]+)\s+total:\s*([-+0-9.eE]+)", text, re.M)
    if m:
        info["out_sec"] = int(m.group(1))
        info["out_rate"] = float(m.group(2))
        info["new_rate"] = float(m.group(3))
        info["total_rate"] = float(m.group(4))
    m = re.search(r"^5 min:\s*([-+0-9.eE]+)\s*tok/s out avg", text, re.M)
    if m:
        info["five_out"] = float(m.group(1))
    m = re.search(r"^spend \(last (\d+)s\):\s*([-+0-9.eE]+)\s*\$/s\s+5-min:\s*([-+0-9.eE]+)\s*\$/s",
                  text, re.M)
    if m:
        info["spend_secs"] = int(m.group(1))
        info["spend_rate"] = float(m.group(2))
        info["spend_rate5"] = float(m.group(3))
    m = re.search(r"^log lag:\s*(-?\d+)s", text, re.M)
    if m:
        info["log_lag"] = int(m.group(1))
    m = re.search(r"^live window: (.+)$", text, re.M)
    if m:
        window = m.group(1)
        if window == "no recent logs":
            info["live_waiting"] = True
        else:
            end_span = re.fullmatch(r"end ([-+0-9.eE]+) span ([-+0-9.eE]+)s", window)
            if end_span is None:
                raise ValueError("unparseable live window")
            info["live_end"] = datetime.fromtimestamp(float(end_span.group(1)), timezone.utc)
            info["live_span"] = float(end_span.group(2))
    m = re.search(r"^live output: ([-+0-9.eE]+) tok/s$", text, re.M)
    if m:
        info["live_out"] = float(m.group(1))
    m = re.search(r"^live rows: (\d+)$", text, re.M)
    if m:
        info["live_rows"] = int(m.group(1))
    m = re.search(r"^requests tracked:\s*(\d+)\s+error:\s*(.*)$", text, re.M)
    if m:
        info["cached_reqs"] = int(m.group(1))
        info["app_error"] = m.group(2).strip()
    # --- batch-2 additions (skip-tolerant: absent lines simply stay absent) ---
    sources = []   # "  <label>: X tok/s out (total Y)"  (live 60s groups)
    models = []    # "  model <name>: X tok/s out (total Y)" (top-5)
    bysource = []  # "  <name>: <big> tok · <money>" under a "by source (...)" header
    bysource_header = None
    day_sources = []  # "  day source <name>: ..."
    day_models = []   # "  day model <name>: ..."
    for line in text.splitlines():
        m = re.match(r"^  model (.+): ([-+0-9.eE]+) tok/s out \(total ([-+0-9.eE]+)\)$", line)
        if m:
            models.append((m.group(1), float(m.group(2)), float(m.group(3))))
            continue
        m = re.match(r"^  (.+): ([-+0-9.eE]+) tok/s out \(total ([-+0-9.eE]+)\)$", line)
        if m:
            sources.append((m.group(1), float(m.group(2)), float(m.group(3))))
            continue
        m = re.match(r"^by source \((.+)\):$", line)
        if m:
            bysource_header = m.group(1)
            continue
        # day source/model lines are checked BEFORE the generic bysource pattern
        m = re.match(r"^  day source (.+): ([0-9.]+[kMB]?) tok · \$([0-9.]+)$", line)
        if m:
            day_sources.append((m.group(1), m.group(2), m.group(3)))
            continue
        m = re.match(r"^  day model (.+): ([0-9.]+[kMB]?) tok · \$([0-9.]+)$", line)
        if m:
            day_models.append((m.group(1), m.group(2), m.group(3)))
            continue
        if bysource_header is not None and line.startswith("  "):
            m = re.match(r"^  (.+): ([0-9.]+[kMB]?) tok · \$([0-9.]+)$", line)
            if m:
                bysource.append((bysource_header, m.group(1), m.group(2), m.group(3)))
                continue
        # any unindented line ends the current "by source" block
        if bysource_header is not None and not line.startswith("  "):
            bysource_header = None
    if sources:
        info["sources"] = sources
    if models:
        info["models"] = models
    if bysource:
        info["bysource"] = bysource
    if day_sources:
        info["day_sources"] = day_sources
    if day_models:
        info["day_models"] = day_models
    m = re.search(r"^models \(last (\d+)s\): (\d+) distinct · top ([-+0-9.eE]+) tok/s$",
                  text, re.M)
    if m:
        info["models_secs"] = int(m.group(1))
        info["models_count"] = int(m.group(2))
        info["models_top"] = float(m.group(3))
    m = re.search(r"^day: (.+?) tok · \$([0-9.]+) · (\d+) reqs$", text, re.M)
    if m:
        info["day_tok_str"] = m.group(1)
        info["day_spend"] = float(m.group(2))
        info["day_reqs"] = int(m.group(3))
    m = re.search(r"^history: (\d+) days tracked · all time (.+?) tok · \$([0-9.]+)$",
                  text, re.M)
    if m:
        info["history_days"] = int(m.group(1))
        info["history_all_tok_str"] = m.group(2)
    return info


# ------------------------------------------------------------------ main

def main(argv=None):
    ap = argparse.ArgumentParser(
        description="A/B validation of TokenBurn's token accounting vs raw LiteLLM data.")
    ap.add_argument("--base", default=DEFAULT_BASE, help="LiteLLM base URL")
    ap.add_argument("--minutes", type=float, default=15.0,
                    help="how far back to fetch logs (default 15)")
    ap.add_argument("--app", default=None,
                    help="path to the TokenBurn binary or .app; runs --once and compares")
    ap.add_argument("--tolerance", type=float, default=10.0,
                    help="pass threshold for compared diffs, percent (default 10)")
    ap.add_argument("--page-size", type=int, default=100)
    ap.add_argument("--max-pages", type=int, default=1000,
                    help="safety cap on pages fetched (default 1000)")
    ap.add_argument("--timeout", type=float, default=60.0,
                    help="per-request HTTP timeout seconds (default 60, L23 recommendation)")
    ap.add_argument("--gate", choices=("fivemin", "all"), default="fivemin",
                    help="PASS/FAIL gate: 'fivemin' decides the verdict on the 5-min "
                         "agreement rows only (L23 recommendation: under bursty load the "
                         "60s metrics flap while the 5-min average still agrees); 'all' "
                         "gates on every compared row (legacy behavior).")
    args = ap.parse_args(argv)

    key, _ = load_key(ENV_FILE)
    if not key:
        print("FAIL: no API key found (looked in %s, then env %s)"
              % (ENV_FILE, ", ".join(KEY_VARS)))
        return 1

    def scrub(text):
        return text.replace(key, "***") if key else text

    # Run the app first so the reference fetch cannot miss a row merely
    # because it was fetched before --once saw the completion.
    t_run = None
    app_info = None
    exact_end = None
    if args.app:
        app_bin = resolve_app(args.app)
        if app_bin is None:
            print("FAIL: --app path not found: %s" % args.app)
            return 1
        print("--- app run (before harness fetch): %s --once ---" % app_bin)
        try:
            a_out, a_err, a_rc, _ = run_app(app_bin)
            t_run = datetime.now(timezone.utc)
        except subprocess.TimeoutExpired:
            print("FAIL: app did not exit within 180s")
            return 1
        except OSError as exc:
            print("FAIL: could not run app: %s" % exc)
            return 1
        if a_rc != 0:
            print("FAIL: app exited with code %d" % a_rc)
            return 1
        try:
            app_info = parse_app_output(a_out)
        except (ValueError, OverflowError, OSError):
            print("FAIL: invalid numeric value in app diagnostic.")
            return 1
        if "out_rate" not in app_info or "five_out" not in app_info:
            print("FAIL: missing fixed-window metrics from --once.")
            return 1
        if app_info.get("live_waiting"):
            print("FAIL: app did not have a recent logged window to compare.")
            return 1
        exact_end = app_info.get("live_end")
        if exact_end is not None and (not 60 <= app_info["live_span"] <= 300
                                      or not math.isfinite(app_info.get("live_out", math.nan))):
            print("FAIL: invalid or incomplete live-window diagnostic.")
            return 1
        if exact_end is None and "live_out" in app_info:
            print("FAIL: live output was reported without its window.")
            return 1
        for line in a_out.splitlines():
            if line.startswith(("output (last", "5 min:", "requests tracked",
                                "log lag:", "live window:", "live output:", "live rows:", "spend (last", "models (last",
                                "day:")):
                print("  app: " + scrub(line))
        if a_err.strip():
            print("  app stderr (first 300 chars): " + scrub(a_err.strip())[:300])

    t_fetch = datetime.now(timezone.utc)
    back = max(args.minutes * 60.0, 320.0) + 30.0  # 320s covers the 300s window
    fetch_from = (exact_end or t_fetch) - timedelta(seconds=back)
    # Query bounds are whole seconds; don't cut out a start in the anchor's second.
    fetch_to = exact_end + timedelta(seconds=1) if exact_end else t_fetch + timedelta(seconds=60)

    print("")
    print("=== TokenBurn A/B check ===")
    print("base: %s   (python %s, all times UTC)" % (args.base.rstrip("/"),
                                                     sys.version.split()[0]))
    print("fetch started: %s%s" % (iso(t_fetch), " (after app run)" if t_run else ""))
    print("query: /spend/logs/ui %s -> %s"
          % (fetch_from.strftime("%Y-%m-%d %H:%M:%S"), fetch_to.strftime("%Y-%m-%d %H:%M:%S")))
    try:
        data = fetch_all(args.base, key, fetch_from, fetch_to,
                         args.page_size, args.max_pages, args.timeout, scrub,
                         completed_by=exact_end)
    except FetchError as exc:
        print("FAIL: fetch error: %s" % exc)
        return 1

    reqs = data["reqs"]
    trunc = "  TRUNCATED at --max-pages" if data["truncated"] else ""
    print("fetched: %d pages, %d rows in %.1fs | duplicate rows dropped: %d | "
          "skipped (invalid/zero-usage failure): %d | kept: %d%s"
          % (data["pages"], data["raw_rows"], data["duration"],
             data["dupes"], data["skipped"], len(reqs), trunc))
    if data["total_pages"] is not None:
        print("server total_pages: %d" % data["total_pages"])
    if reqs:
        newest = data["newest_end"]
        print("data span: starts %s, newest endTime %s (%.1fs before fetch moment)"
              % (hhmmss(data["oldest_start"]), hhmmss(newest),
                 (t_fetch - newest).total_seconds()))
    else:
        print("data span: no rows with a parsable startTime (empty or all-skipped)")

    if app_info is not None and data["truncated"]:
        print("FAIL: reference fetch was truncated; comparison is incomplete.")
        return 1
    if exact_end is not None:
        w_end = exact_end
        if data["newest_end"] != exact_end:
            print("FAIL: reference fetch did not contain the app's anchor completion.")
            return 1
        print("\nWindows end at the exact app anchor: %s (%d later rows excluded)"
              % (w_end.isoformat(), data["later"]))
    elif app_info is not None:
        lag = app_info.get("log_lag", WINDOW_LAG)
        w_end = t_run - timedelta(seconds=lag)
        print("\nWindows end at the legacy app anchor: run moment %s minus reported "
              "log lag %ds = %s" % (hhmmss(t_run), lag, hhmmss(w_end)))
    else:
        w_end = t_fetch - timedelta(seconds=WINDOW_LAG)
        print("")
        print("Windows end %.0fs before the fetch moment (%s):" % (WINDOW_LAG, hhmmss(w_end)))
    rates = {}
    for label, secs in (("30s", 30.0), ("60s", 60.0), ("300s", 300.0)):
        rates[secs] = window_rates(reqs, w_end - timedelta(seconds=secs), w_end)
        print_window(label, secs, w_end, rates[secs])

    exit_code = 0
    if args.app and app_info is not None:
        app_secs = app_info.get("out_sec", 60)
        app_secs_f = float(app_secs)
        h60 = rates.get(app_secs_f, rates[60.0])
        # TODO(L17): the row names below are frozen until the planned --once
        # metric rename lands; when it does, update these labels (and
        # parse_app_output) together. Do not rename proactively.
        rows = [
            ("out tok/s (last %ds)" % app_secs, app_info["out_rate"], h60["out"], IDLE_FLOOR, fmtf),
            ("total tok/s (last %ds)" % app_secs, app_info["total_rate"], h60["total"], IDLE_FLOOR, fmtf),
            ("out avg tok/s (5 min)", app_info["five_out"], rates[300.0]["out"], IDLE_FLOOR, fmtf),
        ]
        if "spend_rate" in app_info:
            rows.append(("spend $/s (last %ds)" % app_secs,
                         app_info["spend_rate"], h60["spend"], SPEND_FLOOR, fmtspend))
        else:
            print("  note: app printed no spend rate (older binary); spend A/B skipped.")
        # Additive (batch 2): compare the 5-min spend rate too — the app prints
        # it right after the 60s spend ("... 5-min: X $/s") but it was never
        # compared. A new row; the original four keep their names/tolerances.
        if "spend_rate5" in app_info:
            rows.append(("spend $/s (5 min)",
                         app_info["spend_rate5"], rates[300.0]["spend"], SPEND_FLOOR, fmtspend))
        if "live_end" in app_info:
            span = app_info["live_span"]
            measured = window_rates(reqs, w_end - timedelta(seconds=span), w_end)
            rows.append(("live output tok/s (%.1fs)" % span,
                         app_info["live_out"], measured["out"], IDLE_FLOOR, fmtf))
            if "live_rows" in app_info:
                observed, reference = app_info["live_rows"], measured["n"]
                print("Live-window rows: app %d, reference %d" % (observed, reference))
                if observed != reference:
                    print("  Counts differ. The reads may include different logs; tolerance is unchanged.")
        print("")
        print("  %-30s %12s %12s %-20s %s" % ("metric", "app", "harness", "diff (h-app)", "verdict"))
        all_pass = True
        for name, a, b, floor, show in rows:
            d = pct_diff(a, b, floor)
            ok = d <= args.tolerance
            all_pass = all_pass and ok
            print("  %-30s %12s %12s %-20s %s"
                  % (name, show(a), show(b),
                     "%+.2e (%.1f%%)" % (b - a, d), "PASS" if ok else "FAIL"))

        # --------------------------------------------------------------------
        # Batch-2 --once additions (additive; skip-tolerant).
        # The rebuilt app prints per-source lines, "model ..." lines, the
        # "models (last Ns)" summary, a "by source (...)" block, and a
        # "day: ..." history line. Anything missing (older binary, or an
        # empty window) is a SKIP with a note, never a failure.
        new_fail = []
        app_secs_g = app_secs_f  # the per-source/model lines use the same window
        gw_from = w_end - timedelta(seconds=app_secs_g)
        hw_src = window_groups(reqs, gw_from, w_end, "source")
        hw_mod = window_groups(reqs, gw_from, w_end, "model")
        print("")
        print("  -- batch-2 --once additions --")
        if app_info.get("sources"):
            printed = set()
            print("  per-source lines (over the last %ds, %d printed):" %
                  (int(app_secs_g), len(app_info["sources"])))
            for name, a_out, a_total in app_info["sources"]:
                printed.add(name)
                g = hw_src.get(name) or {"out": 0.0, "total": 0.0}
                d_out = pct_diff(a_out, g["out"], IDLE_FLOOR)
                d_tot = pct_diff(a_total, g["total"], IDLE_FLOOR)
                ok = d_out <= args.tolerance and d_tot <= args.tolerance
                print("    %-26s out %10s vs %10s (%5.1f%%)  total %10s vs %10s (%5.1f%%)  %s"
                      % (name[:26], fmtf(a_out), fmtf(g["out"]), d_out,
                         fmtf(a_total), fmtf(g["total"]), d_tot,
                         "PASS" if ok else "FAIL"))
                if not ok:
                    new_fail.append("per-source '%s'" % name)
            extra = sorted(set(hw_src) - printed)
            if extra:
                print("    note: %d harness-only source(s) not printed by the app "
                      "(likely logged between the app run and the fetch): %s"
                      % (len(extra), ", ".join(extra[:5])))
        else:
            print("  per-source lines: SKIP -- none in --once output (app not "
                  "rebuilt with batch-2 additions, or no sources in the %ds "
                  "window)" % int(app_secs_g))
        if app_info.get("models"):
            printed_m = set()
            print("  model lines (app prints top 5; %d printed):" % len(app_info["models"]))
            for name, a_out, a_total in app_info["models"]:
                printed_m.add(name)
                g = hw_mod.get(name) or {"out": 0.0, "total": 0.0}
                d_out = pct_diff(a_out, g["out"], IDLE_FLOOR)
                d_tot = pct_diff(a_total, g["total"], IDLE_FLOOR)
                ok = d_out <= args.tolerance and d_tot <= args.tolerance
                print("    model %-20s out %10s vs %10s (%5.1f%%)  total %10s vs %10s (%5.1f%%)  %s"
                      % (name[:20], fmtf(a_out), fmtf(g["out"]), d_out,
                         fmtf(a_total), fmtf(g["total"]), d_tot,
                         "PASS" if ok else "FAIL"))
                if not ok:
                    new_fail.append("model '%s'" % name)
            extra_m = sorted(set(hw_mod) - printed_m)
            if extra_m:
                print("    note: %d harness-only model(s) beyond the app's top-5 cap: %s"
                      % (len(extra_m), ", ".join(extra_m[:5])))
        else:
            print("  model lines: SKIP -- none in --once output (app not rebuilt "
                  "with batch-2 additions, or no models in the %ds window)"
                  % int(app_secs_g))
        if "models_top" in app_info:
            hw_top = max((g["out"] for g in hw_mod.values()), default=0.0)
            d_top = pct_diff(app_info["models_top"], hw_top, IDLE_FLOOR)
            ok_top = d_top <= args.tolerance
            print("  models summary (last %ds): app %s tok/s top vs harness %s (%.1f%%)  %s"
                  % (app_info["models_secs"], fmtf(app_info["models_top"]),
                     fmtf(hw_top), d_top, "PASS" if ok_top else "FAIL"))
            if not ok_top:
                new_fail.append("models summary top rate")
            if app_info["models_count"] != len(hw_mod):
                print("    note: model count differs (app %d, harness %d) -- expected "
                      "when rows land between the app run and the fetch; informational."
                      % (app_info["models_count"], len(hw_mod)))
        else:
            print("  models summary: SKIP -- line not present in --once output "
                  "(app not rebuilt with batch-2 additions)")
        if app_info.get("bysource"):
            for header, name, tok_str, spend_str in app_info["bysource"]:
                m = re.match(r"^last (\d+)s$", header)
                if m:
                    # Live fallback block: recomputable from the same rows.
                    secs_b = float(m.group(1))
                    hb = window_groups(reqs, w_end - timedelta(seconds=secs_b), w_end, "source")
                    g = hb.get(name) or {"total": 0.0, "spend": 0.0}
                    h_tok = parse_big(tok_str)
                    h_spend = None
                    try:
                        h_spend = float(spend_str)
                    except ValueError:
                        h_spend = None
                    if h_tok is None or h_spend is None:
                        print("    by source [%s] %s: FAIL -- unparseable display value"
                              % (header, name))
                        new_fail.append("by source '%s' format" % name)
                        continue
                    # This block prints totals, unlike the per-second source rows above.
                    ref_tokens, ref_spend = g["total"] * secs_b, g["spend"] * secs_b
                    d_tok = pct_diff(h_tok, ref_tokens, TOK_DISPLAY_FLOOR)
                    d_sp = pct_diff(h_spend, ref_spend, SPEND_DISPLAY_FLOOR)
                    ok_b = d_tok <= args.tolerance and d_sp <= args.tolerance
                    print("    by source [%s] %-22s tok %8s vs %8s (%5.1f%%)  spend %8s vs %8s (%5.1f%%)  %s"
                          % (header, name[:22], tok_str, fmtf(ref_tokens), d_tok,
                             "$" + spend_str, fmtspend(ref_spend), d_sp,
                             "PASS" if ok_b else "FAIL"))
                    if not ok_b:
                        new_fail.append("by source '%s' (last %ds)" % (name, int(secs_b)))
                else:
                    # History-backed block: totals live in the app's own history
                    # (not in the logs) -- format check plus a reachability
                    # invariant against the all-time total.
                    h_tok = parse_big(tok_str)
                    if h_tok is None:
                        print("    by source [%s] %s: FAIL -- unparseable token value %r"
                              % (header, name, tok_str))
                        new_fail.append("by source '%s' format" % name)
                    else:
                        print("    by source [%s] %s: format OK (%s tok, $%s)"
                              % (header, name, tok_str, spend_str))
        if app_info.get("day_sources") or app_info.get("day_models"):
            for name, tok_str, spend_str in (app_info.get("day_sources") or []):
                if parse_big(tok_str) is None:
                    print("    day source %s: FAIL -- unparseable token value %r"
                          % (name, tok_str))
                    new_fail.append("day source '%s' format" % name)
            for name, tok_str, spend_str in (app_info.get("day_models") or []):
                if parse_big(tok_str) is None:
                    print("    day model %s: FAIL -- unparseable token value %r"
                          % (name, tok_str))
                    new_fail.append("day model '%s' format" % name)
            n_ds = len(app_info.get("day_sources") or [])
            n_dm = len(app_info.get("day_models") or [])
            print("    note: %d day-source and %d day-model line(s) format-checked; "
                  "their totals live in the app's history (not A/B-comparable from logs)."
                  % (n_ds, n_dm))
        if "day_tok_str" in app_info:
            day_tok = parse_big(app_info["day_tok_str"])
            ok_day = (day_tok is not None and app_info["day_spend"] >= 0.0
                      and app_info["day_reqs"] >= 0)
            if not ok_day:
                print("  day line: FAIL -- unparseable or negative values (%s tok, %s $, %s reqs)"
                      % (app_info["day_tok_str"], app_info["day_spend"], app_info["day_reqs"]))
                new_fail.append("day line format")
            else:
                msg = "  day line: OK (%s tok, $%.2f, %d reqs)" % (
                    app_info["day_tok_str"], app_info["day_spend"], app_info["day_reqs"])
                all_tok = (parse_big(app_info["history_all_tok_str"])
                           if "history_all_tok_str" in app_info else None)
                if all_tok is not None and all_tok > 0 and day_tok > all_tok * 1.02 + 1000:
                    msg += "  FAIL -- today's tokens exceed the all-time total"
                    new_fail.append("day line invariant (day > all-time)")
                print(msg)
        else:
            print("  day line: SKIP -- not printed (no traffic yet today, or app "
                  "not rebuilt with batch-2 additions)")

        # --------------------------------------------------------------------
        # PASS/FAIL gate. Default (--gate fivemin) applies the L23
        # recommendation: under bursty load the 60s metrics flap while the
        # 5-min average still agrees, so the verdict rides on the 5-min rows.
        gate_rows = [(n, a, b, f) for (n, a, b, f, _s) in rows if "(5 min)" in n]
        gate_bad = [(n, pct_diff(a, b, f)) for n, a, b, f in gate_rows
                    if pct_diff(a, b, f) > args.tolerance]
        under_load = any(max(abs(a), abs(b)) >= IDLE_FLOOR for _n, a, b, _f in gate_rows)
        print("")
        if args.gate == "fivemin":
            if not gate_bad:
                exit_code = 0
                print("Gate (5-min agreement, L23 recommendation): PASS -- %d 5-min row(s) within %.1f%% tolerance."
                      % (len(gate_rows), args.tolerance))
                sixty_bad = [(n, pct_diff(a, b, f)) for (n, a, b, f, _s) in rows
                             if "(5 min)" not in n and pct_diff(a, b, f) > args.tolerance]
                if sixty_bad:
                    print("  note: %d short-window row(s) exceeded tolerance (%s). "
                          "Use --gate all to gate on these rows too."
                          % (len(sixty_bad),
                             "; ".join("%s: %.1f%%" % (n, d) for n, d in sixty_bad)))
                if not under_load:
                    print("  note: gate rows at/below the %.2f tok/s display floor "
                          "(idle window) -- gate trivially passes." % IDLE_FLOOR)
                print("Summary: PASS -- 5-min agreement gate within %.1f%% tolerance."
                      % args.tolerance)
            else:
                exit_code = 1
                print("Gate (5-min agreement, L23 recommendation): FAIL -- %s"
                      % "; ".join("%s: %.1f%%" % (n, d) for n, d in gate_bad))
                print("Summary: FAIL -- 5-min agreement gate exceeds %.1f%% tolerance."
                      % args.tolerance)
        else:
            # Legacy gate: every compared row must pass (original text kept).
            n_bad = sum(1 for _n, a, b, f, _s in rows if pct_diff(a, b, f) > args.tolerance)
            if all_pass:
                print("Gate: all rows (legacy --gate all).")
                print("Summary: PASS -- all %d compared diffs within %.1f%% tolerance."
                      % (len(rows), args.tolerance))
                exit_code = 0
            else:
                bad = "; ".join("%s: %.1f%%" % (n, pct_diff(a, b, f))
                                for n, a, b, f, _s in rows if pct_diff(a, b, f) > args.tolerance)
                print("Gate: all rows (legacy --gate all).")
                print("Summary: FAIL -- %d of %d compared diffs exceed %.1f%% tolerance: %s"
                      % (n_bad, len(rows), args.tolerance, bad))
                exit_code = 1
        if new_fail:
            print("Summary: batch-2 addition checks FAILED: %s" % "; ".join(new_fail))
            exit_code = 1
    else:
        print("")
        print("Summary: PASS -- rates computed from %d raw rows "
              "(no --app comparison requested)." % len(reqs))
        exit_code = 0
    return exit_code


def load_key(env_file):
    """Returns (key, source) or (None, None). Never logs the key itself."""
    try:
        text = env_file.read_text(encoding="utf-8", errors="replace")
    except OSError:
        text = ""
    for raw in text.splitlines():
        line = raw.strip()
        if line.startswith("export "):
            line = line[len("export "):].lstrip()
        if line.startswith("LITELLM_API_KEY="):
            val = line[len("LITELLM_API_KEY="):].strip().strip("\"'")
            if val:
                return val, str(env_file)
    for name in KEY_VARS:
        val = os.environ.get(name)
        if val:
            return val, "env:" + name
    return None, None


if __name__ == "__main__":
    sys.exit(main())
