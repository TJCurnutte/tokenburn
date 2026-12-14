#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
replay_check.py -- offline replay validation for TokenBurn (main.swift).

Fetches ONE snapshot of /spend/logs/ui (2 hour window, Bearer auth), caches it
to /tmp/tokenburn_replay.json (timestamped; reused if < 30 min old unless
--refresh), then replays the app's exact math against the cached rows:

  * ingest      -- port of LiteLLMSource.ingest(_:)
  * totals      -- port of LiteLLMSource.totals(from:to:by:)
  * window      -- newest completed log and 60–300s span, or waiting
  * output      -- raw completion / span, before headline smoothing

It replays raw output over the last 20 minutes at 30s steps, assuming each
completed row was available by its endTime. A single snapshot cannot
recreate when older logs arrived, the app's poll coverage, or sleep/wake.

Batch-2 extensions (pure-Python replicas of the new pure functions, with
NaN/Inf guards; validated on synthetic vectors and on recorded rows where
available):
  * windowSpan() stretch under lag   -- already ported as window_span(); the
    self-check suite pins its behavior with parity vectors (fallback when
    stale/absent, graceLag, stretch to the 300s cap).
  * chart caption math               -- port of HistoryStore.chart()'s
    min/avg/max /day caption: each bucket's daily value divides by its exact
    day-width (s = ceil(i*span/count), e = min(ceil((i+1)*span/count)-1,
    span-1), w = max(1, e-s+1)); caption = min(lo) · avg(rangeTok/span) ·
    max(hi) /day. Includes the bucket-index and bars ports.
  * per-model spend fold             -- port of HistoryStore.accrueModels:
    f = overlap/duration spread, UTC day buckets built minute-segment by
    minute segment, fold window ending at now - (logLag + 7)s.

Offline modes:
  --check          run the self-check suite (parity vectors, plus
                   recorded-data replay when records or the cache exist).
  --records PATH   load recorded rows from a JSON file (cache format or a
                   bare row array) instead of fetching; fully offline, no
                   API key needed.

Python 3.9+ stdlib only. Never prints the API key.
"""

import argparse
import json
import math
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone

UTC = timezone.utc

# --- Constants mirrored from Config in main.swift -----------------------------
BASE_URL = os.environ.get("LITELLM_BASE_URL") or "http://localhost:4000"
ENV_FILE = os.path.join(os.path.expanduser("~"), ".hermes", ".env")
CACHE_PATH = "/tmp/tokenburn_replay.json"
FETCH_WINDOW_S = 7200.0      # replay fetch window (task spec: last 2 hours)
FORWARD_BUFFER_S = 300.0     # Swift pollers query end_date = now + 300
PAGE_SIZE = 100
PAGE_CAP = 60                # Config.pageCap
RATE_WINDOW_S = 60.0         # Config.rateWindow
LOG_LAG_S = 5.0              # Config.logLag
GRACE_LAG_S = 15.0           # Config.graceLag
MAX_SPAN_S = 300.0           # windowSpan span cap
RETAIN_S = 3600.0            # Config.retain
CACHE_TTL_S = 1800.0         # reuse cache when younger than 30 min
TIMELINE_SPAN_S = 1200.0     # last 20 minutes
TIMELINE_STEP_S = 30.0
SPARK = "▁▂▃▄▅▆▇█"

QUERY_FMT = "%Y-%m-%d %H:%M:%S"   # Swift `query` DateFormatter (UTC)
DISP_FMT = "%Y-%m-%d %H:%M:%S"


def ts(dt):
    return dt.timestamp()


def utc_str(when, fmt=DISP_FMT):
    if isinstance(when, datetime):
        return when.strftime(fmt)
    return datetime.fromtimestamp(when, UTC).strftime(fmt)


# --- Formatting (ports of fmt / bigFmt) ---------------------------------------
def big_fmt(n):
    """Port of bigFmt(_:)."""
    if n >= 999_995_000_000_000:
        return "%.2fP" % (n / 1_000_000_000_000_000)
    if n >= 999_995_000_000:
        return "%.2fT" % (n / 1_000_000_000_000)
    if n >= 950_000_000:
        return "%.2fB" % (n / 1_000_000_000)
    if n >= 999_950:
        return "%.1fM" % (n / 1_000_000)
    if n >= 999.5:
        return "%.1fk" % (n / 1_000)
    return "%.0f" % n


def fmt(n):
    """Port of fmt(_:)."""
    if n >= 999_950_000:
        return "%.2fB" % (n / 1_000_000_000)
    if n >= 995_000:
        return "%.1fM" % (n / 1_000_000)
    if n >= 9_950:
        return "%.0fk" % (n / 1000)
    if n >= 995:
        return "%.1fk" % (n / 1000)
    if n >= 9.95:
        return "%.0f" % n
    if n >= 0.1:
        return "%.1f" % n
    if n >= 0.05:
        return "%.2f" % n
    return "0"


def money(v):
    """Port of money(_:): adaptive $ formatting."""
    if not (v > 0):
        return "$0.00"
    if v >= 0.005:
        return "$%.2f" % v
    d = max(3, min(6, int(math.ceil(-math.log10(v))) + 1))
    return "$%.*f" % (d, v)


def swift_round(v):
    """Swift .rounded() rounds half away from zero; Python round() is banker's."""
    return math.floor(v + 0.5) if v >= 0 else math.ceil(v - 0.5)


# --- Ports of LiteLLMSource date/num helpers ----------------------------------
_ISO_FALLBACK = re.compile(
    r"^(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2}):(\d{2})"
    r"(?:\.(\d{1,9}))?(Z|z|[+-]\d{2}:?\d{2})?$"
)


def parse_dt(any_v):
    """Epoch seconds/milliseconds or ISO-8601. Naive timestamps are UTC."""
    if isinstance(any_v, bool):
        return None
    if isinstance(any_v, (int, float)):
        try:
            epoch = float(any_v)
            return datetime.fromtimestamp(epoch / 1000 if abs(epoch) > 1e11 else epoch, UTC)
        except (OverflowError, ValueError, OSError):
            return None
    if not isinstance(any_v, str):
        return None
    s = any_v.strip()
    iso = (s[:-1] + "+00:00") if s[-1:] in ("Z", "z") else s
    try:
        dt = datetime.fromisoformat(iso)
    except ValueError:
        dt = None
    if dt is None:
        m = _ISO_FALLBACK.match(s)
        if m:
            frac = m.group(7)
            has_frac = frac is not None
            frac6 = (frac[:6] if frac else "").ljust(6, "0")
            text = "%s-%s-%s %s:%s:%s" % m.groups()[:6] + ("." + frac6 if has_frac else "")
            try:
                dt = datetime.strptime(text, "%Y-%m-%d %H:%M:%S.%f" if has_frac else "%Y-%m-%d %H:%M:%S")
            except ValueError:
                dt = None
    if dt is None:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=UTC)
    return dt


def num(any_v):
    """Port of LiteLLMSource.num(_:): finite numbers only."""
    if isinstance(any_v, bool):
        return 0.0
    try:
        value = float(any_v)
    except (TypeError, ValueError, OverflowError):
        return 0.0
    return value if math.isfinite(value) else 0.0


def to_int(any_v, default):
    """Port of the total_pages cast: Int, or Int(String), else default."""
    if isinstance(any_v, bool):
        return default
    if isinstance(any_v, int):
        return any_v
    if isinstance(any_v, float) and any_v.is_integer():
        return int(any_v)
    if isinstance(any_v, str):
        try:
            return int(any_v)
        except ValueError:
            return default
    return default


# --- Ports of Config.sourceLabel / uaProduct / userAgent ----------------------
def ua_product(ua):
    s = ua[len("User-Agent: "):] if ua.startswith("User-Agent: ") else ua
    cut = s.find("/")
    if cut == -1:
        cut = s.find(" ")
    return s[:cut] if cut != -1 else s


def source_label(alias, ua):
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


# --- Model (port of Req / Totals / ingest / totals) ---------------------------
class Req(object):
    __slots__ = ("start", "end", "gen_start", "prompt", "completion",
                 "cached", "spend", "source", "model")

    def __init__(self, start, end, gen_start, prompt, completion, cached,
                 spend, source, model):
        self.start = start
        self.end = end
        self.gen_start = gen_start
        self.prompt = prompt
        self.completion = completion
        self.cached = cached
        self.spend = spend
        self.source = source
        self.model = model

    @property
    def total(self):
        return self.prompt + self.completion

    @property
    def fresh(self):
        return max(self.prompt - self.cached, 0.0) + self.completion


class Totals(object):
    __slots__ = ("tokens", "fresh", "completion", "cached", "spend", "requests")

    def __init__(self):
        self.tokens = 0.0
        self.fresh = 0.0
        self.completion = 0.0
        self.cached = 0.0
        self.spend = 0.0
        self.requests = 0.0

    def finite(self):
        return all(math.isfinite(getattr(self, s))
                   for s in self.__slots__)


def ingest(rows, completed_by=None):
    """Normalize request phases and dedupe like LiteLLMSource."""
    reqs = {}
    skipped = []
    newest_end = None
    for row in rows:
        if not isinstance(row, dict):
            skipped.append(("non-object row", ""))
            continue
        rid = row.get("request_id")
        if not isinstance(rid, str) or not rid:
            skipped.append(("missing/empty request_id", ""))
            continue
        start = parse_dt(row.get("startTime"))
        if start is None:
            skipped.append(("unparseable startTime", rid))
            continue
        end_parsed = parse_dt(row.get("endTime"))
        end = end_parsed if end_parsed is not None and end_parsed > start else start + timedelta(seconds=0.5)
        if completed_by is not None and end > completed_by:
            skipped.append(("future completion", rid))
            continue
        gen_start = parse_dt(row.get("completionStartTime"))
        if gen_start is None or not start <= gen_start < end:
            gen_start = start
        meta = row.get("metadata")
        meta = meta if isinstance(meta, dict) else {}
        usage = meta.get("usage_object")
        usage = usage if isinstance(usage, dict) else {}
        details = usage.get("prompt_tokens_details")
        details = details if isinstance(details, dict) else {}
        alias = meta.get("user_api_key_alias")
        alias = alias if isinstance(alias, str) else ""
        group = row.get("model_group")
        if not isinstance(group, str) or not group:
            model = row.get("model")
            model = model if isinstance(model, str) and model else "unknown"
        else:
            model = group
        req = Req(
            start=start, end=end, gen_start=gen_start,
            prompt=max(0.0, num(row.get("prompt_tokens"))),
            completion=max(0.0, num(row.get("completion_tokens"))),
            cached=max(0.0, num(details.get("cached_tokens"))),
            spend=num(row.get("spend")),
            source=source_label(alias, user_agent(row)),
            model=model)
        if row.get("status") == "failure" and req.total == 0 and req.spend == 0:
            continue
        old = reqs.get(rid)
        if old is None or old.end < req.end or old.total < req.total:
            reqs[rid] = req
    newest_end = max((r.end for r in reqs.values()), default=None)
    return reqs, skipped, newest_end


def fractions(r, from_dt, to_dt):
    upper = min(r.end, to_dt)
    overlap = (upper - max(r.start, from_dt)).total_seconds()
    if overlap <= 0:
        return None
    f = overlap / (r.end - r.start).total_seconds()
    gen_overlap = max(0.0, (upper - max(r.gen_start, from_dt)).total_seconds())
    return f, gen_overlap / (r.end - r.gen_start).total_seconds()


def totals(reqs, from_dt, to_dt):
    """Port of LiteLLMSource.totals(from:to:by:).

    Tokens/cached/spend/requests spread evenly across each request's full
    duration; completion (and the output part of fresh) spread across the
    generation phase only.
    """
    t = Totals()
    for r in reqs:
        overlap = fractions(r, from_dt, to_dt)
        if overlap is None:
            continue
        f, fo = overlap
        t.tokens += r.total * f
        t.cached += r.cached * f
        t.completion += r.completion * fo
        t.fresh += max(r.prompt - r.cached, 0.0) * f + r.completion * fo
        t.spend += r.spend * f
        t.requests += f
    return t


def window_span(now, newest_asof):
    """Select the log-anchored window, or None if no recent log is eligible."""
    if newest_asof is None or not 0 <= (now - newest_asof).total_seconds() < 600:
        return None
    end = newest_asof
    lag = (now - end).total_seconds()
    span = min(RATE_WINDOW_S + max(0.0, lag - GRACE_LAG_S), MAX_SPAN_S)
    return (end, span)


# --- Batch-2 replicas: chart caption / per-model fold -------------------------

def bucket_index(off, span, count):
    """Port of the chart bucketizer: idx = min(off * count / span, count - 1)
    with Swift integer division on non-negative ints (== Python floordiv)."""
    return min(off * count // span, count - 1)


def chart_caption(day_tok, span):
    """Port of HistoryStore.chart()'s caption math (batch 2).

    day_tok: per-bucket token sums; len(day_tok) must equal
    count = min(30, max(1, span)). Each bucket's daily value divides by its
    exact day-width:
        s = (i*span + count - 1) // count                    (ceil first day)
        e = min(((i + 1) * span + count - 1) // count - 1, span - 1)
        w = max(1, e - s + 1)
    caption = "min <fmt(lo)> · avg <fmt(rangeTok/span)> · max <fmt(hi)> /day",
    where avg stays per-day over the whole span (gaps count as 0).
    Returns a dict(lo, avg, hi, caption, widths, range_tok, flags).
    """
    count = len(day_tok)
    flags = []
    if count != min(30, max(1, span)):
        flags.append("FLAG: chart_caption called with count %d, expected %d"
                     % (count, min(30, max(1, span))))
    lo = float("inf")
    hi = 0.0
    widths = []
    safe = list(day_tok)
    for i in range(count):
        s = (i * span + count - 1) // count
        e = min(((i + 1) * span + count - 1) // count - 1, span - 1)
        w = max(1, e - s + 1)
        widths.append((s, e, w))
        if not math.isfinite(safe[i]):
            flags.append("FLAG: non-finite bucket tokens at bucket %d "
                         "(treated as 0 for the caption)" % i)
            safe[i] = 0.0
        d = safe[i] / w
        lo = min(lo, d)
        hi = max(hi, d)
    range_tok = sum(safe)
    avg = range_tok / float(span) if span > 0 else 0.0
    caption = "min %s · avg %s · max %s /day" % (fmt(lo), fmt(avg), fmt(hi))
    return {"lo": lo, "avg": avg, "hi": hi, "caption": caption, "widths": widths,
            "range_tok": range_tok, "flags": flags}


def chart_bars(day_tok):
    """Port of the chart bars: level = min(8, max(1, round-half-away(v/max*8)));
    '·' when the bucket or the whole range is zero; '?' for non-finite input."""
    max_v = max((v for v in day_tok if math.isfinite(v)), default=0.0)
    levels = "▁▂▃▄▅▆▇█"
    out = []
    for v in day_tok:
        if not math.isfinite(v):
            out.append("?")
            continue
        if max_v <= 0 or v <= 0:
            out.append("·")
            continue
        out.append(levels[min(8, max(1, swift_round(v / max_v * 8))) - 1])
    return "".join(out)


def totals_by(reqs, from_dt, to_dt, attr):
    """Grouped tokens and spend, weighted by request overlap."""
    if isinstance(reqs, dict):
        reqs = reqs.values()
    groups = {}
    for r in reqs:
        overlap = fractions(r, from_dt, to_dt)
        if overlap is None:
            continue
        f, _ = overlap
        g = groups.setdefault(getattr(r, attr), {"tokens": 0.0, "spend": 0.0})
        g["tokens"] += r.total * f
        g["spend"] += r.spend * f
    return groups


def accrue_models(reqs, now_ts, last_fold_ts=None):
    """Port of HistoryStore.accrueModels(from:) (batch 2).

    Folds per-model tokens+spend from `reqs` into UTC day buckets, minute
    segment by minute segment (disjoint [cursor, upto] windows), with the fold
    ending at now - (logLag + 7)s so LiteLLM's ~5s log lag has landed. When
    `last_fold_ts` is None the cursor floors to the current UTC minute (a
    relaunch resumes there; never re-folds pre-relaunch time). Returns
    (days, flags) where days maps "yyyy-MM-dd" -> {model: {spend, tokens}}.
    """
    now = datetime.fromtimestamp(now_ts, UTC)
    upto = now - timedelta(seconds=LOG_LAG_S + 7)
    if last_fold_ts is None:
        cursor = upto.replace(second=0, microsecond=0)
    else:
        cursor = datetime.fromtimestamp(last_fold_ts, UTC)
    flags = []
    days = {}
    if (upto - cursor).total_seconds() < 45:
        return days, flags   # mirrors the Swift guard: nothing new to fold yet
    seg_start = cursor
    while seg_start < upto:
        day_start = seg_start.replace(hour=0, minute=0, second=0, microsecond=0)
        seg_end = min(day_start + timedelta(days=1), upto)
        if not seg_end > seg_start:
            break
        groups = totals_by(reqs, seg_start, seg_end, "model")
        if groups:
            key = seg_start.strftime("%Y-%m-%d")
            rec = days.setdefault(key, {})
            for name, g in groups.items():
                label = name if name else "unknown"
                cur = rec.setdefault(label, {"spend": 0.0, "tokens": 0.0})
                cur["spend"] += g["spend"]
                cur["tokens"] += g["tokens"]
        seg_start = seg_end
    for key, rec in days.items():
        for _name, v in rec.items():
            if not (math.isfinite(v["spend"]) and math.isfinite(v["tokens"])):
                flags.append("FLAG: non-finite per-model fold in day %s (model withheld)"
                             % key)
    return days, flags


# --- HTTP ----------------------------------------------------------------------
def http_get_json(url, key, timeout=60.0):
    # Swift uses 30s; this endpoint measures ~20s+ per trivial call, so the
    # replay tool allows 60s per request.
    req = urllib.request.Request(url, headers={"Authorization": "Bearer " + key})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            status = resp.status if hasattr(resp, "status") else resp.getcode()
            if status != 200:
                raise RuntimeError("HTTP %s" % status)
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        raise RuntimeError("HTTP %d" % e.code)
    except urllib.error.URLError as e:
        raise RuntimeError("connection failed: %s" % (e.reason,))


def query_url(path, params):
    return BASE_URL.rstrip("/") + path + "?" + urllib.parse.urlencode(params)


def fetch_logs(key, anchor):
    """One fetch of /spend/logs/ui: page 1, then remaining pages concurrently
    (mirrors LiteLLMSource.fetchPages)."""
    fmt_q = lambda t: utc_str(t, QUERY_FMT)
    base_params = {
        "start_date": fmt_q(anchor - FETCH_WINDOW_S),
        "end_date": fmt_q(anchor + FORWARD_BUFFER_S),
        "page_size": PAGE_SIZE,
    }
    first = http_get_json(query_url("/spend/logs/ui", dict(base_params, page=1)), key)
    rows = list(first.get("data") or [])
    total_pages = to_int(first.get("total_pages"), 1)
    cap = min(total_pages, PAGE_CAP)
    truncated = cap < total_pages
    errors = []

    def fetch_page(p):
        try:
            obj = http_get_json(query_url("/spend/logs/ui", dict(base_params, page=p)), key)
            return obj.get("data") or []
        except Exception as e:  # noqa: BLE001 -- collect per-page errors
            return e

    if cap > 1:
        with ThreadPoolExecutor(max_workers=6) as ex:
            for res in ex.map(fetch_page, range(2, cap + 1)):
                if isinstance(res, Exception):
                    errors.append(res)
                else:
                    rows.extend(res)
    return rows, total_pages, cap, truncated, errors


def fetch_daily(key, anchor):
    """Port of HistoryStore.fetch(): /user/daily/activity, UTC day keys."""
    day = "%Y-%m-%d"
    params = {
        "start_date": utc_str(anchor - 800 * 86400, day),
        "end_date": utc_str(anchor + 86400, day),
    }
    obj = http_get_json(query_url("/user/daily/activity", params), key)
    results = obj.get("results") or []
    out = {}
    for res in results:
        if not isinstance(res, dict):
            continue
        ds = res.get("date")
        m = res.get("metrics")
        m = m if isinstance(m, dict) else {}
        out[ds] = {
            "tokens": num(m.get("total_tokens")),
            "completion": num(m.get("completion_tokens")),
            "spend": num(m.get("spend")),
            "requests": num(m.get("api_requests")),
        }
    return out


# --- Cache ---------------------------------------------------------------------
def load_cache():
    try:
        with open(CACHE_PATH, "r", encoding="utf-8") as f:
            obj = json.load(f)
        rows = obj.get("rows")
        cached_at = num(obj.get("cached_at_epoch"))
        if not isinstance(rows, list) or cached_at <= 0:
            return None
        return obj
    except (OSError, ValueError):
        return None


def load_records(path):
    """Load recorded rows for offline replay: cache-format dict or bare list.
    Returns (rows, anchor_epoch) or None."""
    try:
        with open(path, "r", encoding="utf-8") as f:
            obj = json.load(f)
    except (OSError, ValueError):
        return None
    if isinstance(obj, dict) and isinstance(obj.get("rows"), list):
        anchor = num(obj.get("cached_at_epoch"))
        if anchor <= 0:
            anchor = time.time()
        return obj["rows"], anchor
    if isinstance(obj, list):
        return obj, time.time()
    return None


def save_cache(rows, anchor, total_pages, pages_fetched, truncated):
    obj = {
        "cached_at_epoch": anchor,
        "cached_at_utc": utc_str(anchor),
        "base_url": BASE_URL,
        "window_start_utc": utc_str(anchor - FETCH_WINDOW_S, QUERY_FMT),
        "window_end_utc": utc_str(anchor + FORWARD_BUFFER_S, QUERY_FMT),
        "total_pages": total_pages,
        "pages_fetched": pages_fetched,
        "truncated": truncated,
        "rows": rows,
    }
    tmp = CACHE_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=True, separators=(",", ":"))
    os.replace(tmp, CACHE_PATH)


# --- Sanity / flags -------------------------------------------------------------
def flag_line(value, context):
    if math.isfinite(value):
        return None
    kind = "NaN" if math.isnan(value) else "Infinity"
    return "FLAG: non-finite (%s) in %s (divide-by-zero class error)" % (kind, context)


# --- Batch-2 self-check suite ---------------------------------------------------

def _mk_req(start_off, dur, gen_off, total, spend, model, base):
    """Synthetic Req for parity vectors: [start, start+dur] with generation
    starting gen_off seconds in; completion is 30% of total."""
    start = base + timedelta(seconds=start_off)
    end = start + timedelta(seconds=dur)
    gen = start + timedelta(seconds=gen_off)
    completion = total * 0.3
    return Req(start=start, end=end, gen_start=gen, prompt=total - completion,
               completion=completion, cached=0.0, spend=spend, source="s", model=model)


def check_window_span():
    """Parity vectors for the windowSpan() stretch-under-lag port."""
    now = datetime(2026, 11, 18, 12, 0, 0, tzinfo=UTC)
    failures = []
    for lag in (None, -5.0, 600.0, 1000.0):
        newest = None if lag is None else now - timedelta(seconds=lag)
        if window_span(now, newest) is not None:
            failures.append("window_span(lag=%s): expected no eligible window" % lag)
    cases = [
        # (newest log age, expected anchor age, expected span)
        (1.0,    1.0,        RATE_WINDOW_S),          # preserve recent completed logs
        (2.0,    2.0,        RATE_WINDOW_S),
        (10.0,   10.0,       RATE_WINDOW_S),          # lag <= graceLag -> no stretch
        (15.0,   15.0,       RATE_WINDOW_S),          # exactly graceLag
        (20.0,   20.0,       RATE_WINDOW_S + 5.0),    # stretch begins past graceLag
        (40.0,   40.0,       RATE_WINDOW_S + 25.0),
        (100.0,  100.0,      RATE_WINDOW_S + 85.0),
        (254.5,  254.5,      299.5),
        (255.0,  255.0,      MAX_SPAN_S),             # span cap
        (599.5,  599.5,      MAX_SPAN_S),
    ]
    for lag, exp_end_lag, exp_span in cases:
        newest = None if lag is None else now - timedelta(seconds=lag)
        end, span = window_span(now, newest)
        exp_end = now - timedelta(seconds=exp_end_lag)
        if end != exp_end or abs(span - exp_span) > 1e-9:
            failures.append("window_span(lag=%s): got end lag %.0fs span %.0fs, "
                            "expected end lag %.0fs span %.0fs"
                            % (lag, (now - end).total_seconds(), span,
                               exp_end_lag, exp_span))
    return failures


def check_request_windows():
    """Known output for equal end/first-token and short-duration log phases."""
    epoch = 1_795_458_640
    anchor = datetime.fromtimestamp(epoch, UTC)
    rows = [
        {"request_id": "equal", "startTime": (epoch - 60) * 1000, "endTime": epoch * 1000,
         "completionStartTime": epoch * 1000, "completion_tokens": 12_000},
        {"request_id": "micro", "startTime": "2026-11-23T18:30:39Z",
         "completionStartTime": "2026-11-23T13:30:39.000125-05:00",
         "endTime": "2026-11-23 18:30:39.000625", "completion_tokens": 120},
        {"request_id": "equal", "startTime": epoch - 60, "endTime": epoch + 1,
         "completion_tokens": 90_000},
    ]
    reqs, _, end = ingest(rows, completed_by=anchor)
    if len(reqs) != 2 or end != anchor:
        return ["incorrect completion cutoff or epoch conversion"]
    t = totals(reqs.values(), anchor - timedelta(seconds=60), anchor)
    if t.completion != 12_120:
        return ["expected 12,120 tokens including the equal-timestamp row"]
    cut = anchor - timedelta(seconds=0.999625)
    if totals([reqs["micro"]], cut, anchor).completion != 60:
        return ["expected half of the microsecond generation phase"]
    return []


def check_chart_caption():
    """Parity vectors for the chart caption (min/avg/max /day, bucket widths)."""
    failures = []
    # widths must partition the span, contiguously, for every span/count
    for span in list(range(1, 121)) + [200, 365, 1000]:
        count = min(30, max(1, span))
        c = chart_caption([0.0] * count, span)
        total_w = sum(w for _s, _e, w in c["widths"])
        if total_w != span:
            failures.append("span=%d: bucket widths sum to %d (expected %d)"
                            % (span, total_w, span))
        for i in range(1, count):
            s_prev, e_prev, _ = c["widths"][i - 1]
            s_cur, e_cur, _ = c["widths"][i]
            if s_cur != e_prev + 1 or e_cur < s_cur:
                failures.append("span=%d: buckets not contiguous at index %d" % (span, i))
                break
    # known values: span=7 -> one day per bucket; min 0, avg 3, max 5
    c = chart_caption([3.0, 1.0, 2.0, 0.0, 5.0, 5.0, 5.0], 7)
    if c["lo"] != 0.0 or c["hi"] != 5.0 or abs(c["avg"] - 3.0) > 1e-9:
        failures.append("known-case lo/avg/hi wrong: %r" % c)
    if c["caption"] != "min 0 · avg 3.0 · max 5.0 /day":
        failures.append("known-case caption string wrong: %r" % c["caption"])
    # uniform traffic: lo == avg == hi
    c = chart_caption([10.0] * 30, 30)
    if not (abs(c["lo"] - 10.0) < 1e-9 and abs(c["avg"] - 10.0) < 1e-9
            and abs(c["hi"] - 10.0) < 1e-9):
        failures.append("uniform-case wrong: %r" % c)
    # span=90, count=30: every width exactly 3
    c = chart_caption([float(i * 3) for i in range(30)], 90)
    if any(w != 3 for _s, _e, w in c["widths"]):
        failures.append("span=90 widths not all 3: %r" % c["widths"])
    if abs(c["hi"] - 29.0) > 1e-9:
        failures.append("span=90 hi wrong: %r" % c["hi"])
    if abs(c["avg"] - (sum(range(0, 90, 3)) / 90.0)) > 1e-9:
        failures.append("span=90 avg wrong: %r" % c["avg"])
    # span=100, count=30: ragged widths in {3,4}, daily values divided by exact width
    c = chart_caption([float(i + 1) for i in range(30)], 100)
    if not all(w in (3, 4) for _s, _e, w in c["widths"]):
        failures.append("span=100 widths not in {3,4}: %r" % c["widths"])
    for i, (s, e, w) in enumerate(c["widths"]):
        if abs(c["widths"][i][2] - (e - s + 1)) > 0:
            failures.append("span=100 width mismatch at %d" % i)
    # bucket_index endpoints and middle
    if bucket_index(0, 90, 30) != 0 or bucket_index(89, 90, 30) != 29:
        failures.append("bucket_index endpoints wrong")
    if bucket_index(45, 90, 30) != 15:
        failures.append("bucket_index(45, 90, 30) != 15")
    # bars
    if chart_bars([0.0, 0.0]) != "··":
        failures.append("bars zero-case wrong: %r" % chart_bars([0.0, 0.0]))
    if chart_bars([1.0, 2.0, 4.0, 8.0]) != "▁▂▄█":
        failures.append("bars levels wrong: %r" % chart_bars([1.0, 2.0, 4.0, 8.0]))
    if chart_bars([float("nan"), 1.0]) != "?█":
        failures.append("bars non-finite guard wrong: %r" % chart_bars([float("nan"), 1.0]))
    # caption NaN guard
    c = chart_caption([float("nan"), 1.0], 2)
    if not c["flags"]:
        failures.append("caption NaN guard did not flag")
    if not (math.isfinite(c["lo"]) and math.isfinite(c["hi"]) and math.isfinite(c["avg"])):
        failures.append("caption produced non-finite values despite guard")
    return failures


def check_accrue_models():
    """Parity vectors for the per-model fold (accrueModels overlap math)."""
    failures = []
    # now past the 45s guard so the fold engages; cursor floors to 12:00:00
    now = datetime(2026, 11, 18, 12, 1, 5, tzinfo=UTC)
    upto = now - timedelta(seconds=LOG_LAG_S + 7)   # 12:00:53
    reqs = [
        # fully inside the fold window: f = 1
        _mk_req(-50, 30, 10, total=300.0, spend=0.003, model="m1", base=now),
        # starts after the cutoff: excluded this cycle
        _mk_req(-10, 30, 5, total=90.0, spend=0.001, model="m2", base=now),
        # straddles the cutoff: contributes only its overlap up to upto (f = 30/60)
        _mk_req(-42, 60, 0, total=120.0, spend=0.002, model="m3", base=now),
        # empty model label lands in the shared "unknown" bucket
        _mk_req(-30, 10, 2, total=20.0, spend=0.0005, model="", base=now),
    ]
    days, flags = accrue_models(reqs, now.timestamp())
    if flags:
        failures.extend(flags)
    key = "2026-11-18"
    rec = days.get(key, {})
    m1 = rec.get("m1", {})
    m2 = rec.get("m2", {})
    m3 = rec.get("m3", {})
    unk = rec.get("unknown", {})
    if abs(m1.get("tokens", -1.0) - 300.0) > 1e-9 or abs(m1.get("spend", -1.0) - 0.003) > 1e-12:
        failures.append("m1 fold wrong: %r" % (m1,))
    if m2:
        failures.append("m2 (logged after the cutoff) must not fold: %r" % (m2,))
    if abs(m3.get("tokens", -1.0) - 60.0) > 1e-9 or abs(m3.get("spend", -1.0) - 0.001) > 1e-12:
        failures.append("m3 partial-overlap fold wrong: %r" % (m3,))
    if abs(unk.get("tokens", -1.0) - 20.0) > 1e-9 or abs(unk.get("spend", -1.0) - 0.0005) > 1e-12:
        failures.append("unknown-bucket fold wrong: %r" % (unk,))
    # additivity: minute-segment folds must equal one totals_by over the window
    whole = totals_by(reqs, now - timedelta(seconds=60), upto, "model")
    for name, w in whole.items():
        # the empty model label lands in the shared "unknown" bucket
        a = rec.get(name if name else "unknown", {})
        if abs(a.get("tokens", 0.0) - w["tokens"]) > 1e-6 * max(1.0, abs(w["tokens"])):
            failures.append("fold/whole mismatch for %r" % name)
    # midnight crossing: one request spanning UTC midnight splits across two days
    now2 = datetime(2026, 11, 18, 0, 1, 5, tzinfo=UTC)
    reqs2 = [_mk_req(-90, 60, 30, total=60.0, spend=0.001, model="mx", base=now2)]
    days2, flags2 = accrue_models(reqs2, now2.timestamp(),
                                  last_fold_ts=(now2 - timedelta(seconds=300)).timestamp())
    if flags2:
        failures.extend(flags2)
    d1 = days2.get("2026-11-17", {}).get("mx", {}).get("tokens", -1.0)
    d2 = days2.get("2026-11-18", {}).get("mx", {}).get("tokens", -1.0)
    if abs(d1 - 25.0) > 1e-9 or abs(d2 - 35.0) > 1e-9:
        failures.append("midnight split wrong: day1=%r day2=%r (expected 25/35)" % (d1, d2))
    # < 45s window: nothing folds
    days3, _ = accrue_models(reqs, now.timestamp(),
                             last_fold_ts=(now - timedelta(seconds=10)).timestamp())
    if days3:
        failures.append("sub-45s fold window must be a no-op: %r" % (days3,))
    return failures


def check_on_records(reqs, anchor_epoch):
    """Validate the batch-2 replicas against recorded rows (cache/--records)."""
    failures = []
    if isinstance(reqs, dict):
        reqs = list(reqs.values())
    else:
        reqs = list(reqs)
    now = datetime.fromtimestamp(anchor_epoch, UTC)
    cursor = now - timedelta(seconds=1800)
    days, flags = accrue_models(reqs, anchor_epoch, last_fold_ts=cursor.timestamp())
    if flags:
        failures.extend(flags)
    # additivity: per-model fold sums == one totals_by over the whole window
    upto = now - timedelta(seconds=LOG_LAG_S + 7)
    whole = totals_by(reqs, cursor, upto, "model")
    acc = {}
    for _key, rec in days.items():
        for name, v in rec.items():
            a = acc.setdefault(name, {"tokens": 0.0, "spend": 0.0})
            a["tokens"] += v["tokens"]
            a["spend"] += v["spend"]
    for name, w in whole.items():
        a = acc.get(name, {"tokens": 0.0, "spend": 0.0})
        if abs(a["tokens"] - w["tokens"]) > 1e-6 * max(1.0, abs(w["tokens"])):
            failures.append("recorded fold additivity mismatch for model %r" % name)
        if abs(a["spend"] - w["spend"]) > 1e-6 * max(1e-9, abs(w["spend"])):
            failures.append("recorded fold spend additivity mismatch for model %r" % name)
    for key, rec in days.items():
        for _name, v in rec.items():
            if v["tokens"] < 0 or not (math.isfinite(v["tokens"]) and math.isfinite(v["spend"])):
                failures.append("recorded fold produced invalid bucket in day %s" % key)
    # caption replay on per-day token buckets derived from the records
    span = 7
    day_tok = []
    for i in range(span):
        day_start = (now - timedelta(days=i)).replace(hour=0, minute=0, second=0,
                                                      microsecond=0)
        day_tok.append(totals(reqs, day_start,
                              min(day_start + timedelta(days=1), now)).tokens)
    c = chart_caption(day_tok, span)
    if abs(c["avg"] - (sum(day_tok) / span)) > 1e-9 * max(1.0, abs(sum(day_tok) / span)):
        failures.append("caption avg mismatch on recorded day buckets")
    if not (c["lo"] <= c["avg"] + 1e-9 and c["avg"] <= c["hi"] + 1e-9):
        failures.append("caption lo<=avg<=hi violated on recorded buckets")
    if not (math.isfinite(c["lo"]) and math.isfinite(c["avg"]) and math.isfinite(c["hi"])):
        failures.append("caption produced non-finite values on recorded buckets")
    return failures


def run_self_checks(reqs, anchor_epoch):
    print()
    print("== TokenBurn replay self-checks ==")
    ok = True

    def report(name, failures):
        nonlocal ok
        if failures:
            ok = False
            print("  %-28s FAIL" % name)
            for f in failures[:10]:
                print("    %s" % f)
        else:
            print("  %-28s PASS" % name)

    report("windowSpan parity vectors", check_window_span())
    report("request phase vectors", check_request_windows())
    report("chart caption vectors", check_chart_caption())
    report("accrueModels vectors", check_accrue_models())
    if reqs is not None:
        report("recorded-data replay", check_on_records(reqs, anchor_epoch))
    else:
        print("  %-28s SKIP (no records available)" % "recorded-data replay")
    return ok


# --- Main -------------------------------------------------------------------------
def main(argv=None):
    ap = argparse.ArgumentParser(
        description="TokenBurn offline replay validation (mirrors main.swift math).")
    ap.add_argument("--refresh", action="store_true",
                    help="force refetch even if the cache is <30 min old")
    ap.add_argument("--check", action="store_true",
                    help="run the batch-2 self-check suite (windowSpan / chart-caption / "
                         "accrueModels parity vectors, plus recorded-data replay when "
                         "records or the cache exist); with no records available the "
                         "synthetic vectors still run fully offline")
    ap.add_argument("--records", metavar="PATH",
                    help="offline mode: replay rows from this JSON (the %s cache format, "
                         "or a bare row array) instead of fetching; no API key needed "
                         % CACHE_PATH)
    args = ap.parse_args(argv)

    anchor = time.time()
    source_desc = None
    rows = None
    key = None

    if args.records:
        loaded = load_records(args.records)
        if loaded is None:
            print("error: --records file unreadable or not a row JSON: %s" % args.records)
            return 2
        rows, anchor = loaded
        source_desc = "records %s (offline)" % args.records
    elif args.check:
        cache = load_cache()
        if cache is not None:
            anchor = num(cache["cached_at_epoch"])
            rows = cache["rows"]
            source_desc = "cache %s (offline, fetched %s)" % (
                CACHE_PATH, cache.get("cached_at_utc"))
        else:
            print("== TokenBurn replay check (self-check only) ==")
            print("note: no cached records at %s -- synthetic parity vectors only"
                  % CACHE_PATH)
            return 0 if run_self_checks(None, None) else 1
    else:
        key = read_api_key()
        if key is None:
            print("error: no LITELLM_API_KEY found in %s (or env)" % ENV_FILE)
            return 2

        cache = None if args.refresh else load_cache()

        if cache is not None and (anchor - num(cache["cached_at_epoch"])) < CACHE_TTL_S:
            anchor = num(cache["cached_at_epoch"])
            rows = cache["rows"]
            total_pages = to_int(cache.get("total_pages"), 1)
            pages_fetched = to_int(cache.get("pages_fetched"), 1)
            truncated = bool(cache.get("truncated", False))
            source_desc = "cache %s (age %.0fs, fetched %s)" % (
                CACHE_PATH, time.time() - anchor, cache.get("cached_at_utc"))
        else:
            try:
                rows, total_pages, pages_fetched, truncated, errors = fetch_logs(key, anchor)
                save_cache(rows, anchor, total_pages, pages_fetched, truncated)
                source_desc = "fresh fetch (%d pages, truncated=%s)" % (pages_fetched, truncated)
                for e in errors:
                    print("warn: page fetch error: %s" % e)
            except Exception as e:  # noqa: BLE001
                if cache is not None:
                    print("warn: refetch failed (%s); falling back to stale cache" % e)
                    anchor = num(cache["cached_at_epoch"])
                    rows = cache["rows"]
                    total_pages = to_int(cache.get("total_pages"), 1)
                    pages_fetched = to_int(cache.get("pages_fetched"), 1)
                    truncated = bool(cache.get("truncated", False))
                    source_desc = "STALE cache %s (fetched %s)" % (CACHE_PATH, cache.get("cached_at_utc"))
                else:
                    print("error: fetch failed: %s" % e)
                    return 2

    print("== TokenBurn replay check ==")
    print("base: %s" % BASE_URL)
    print("source: %s" % source_desc)

    anchor_dt = datetime.fromtimestamp(anchor, UTC)
    reqs, skipped, newest_end = ingest(rows, completed_by=anchor_dt)
    raw_count = sum(1 for r in rows if isinstance(r, dict))
    print("rows: %d raw, %d deduped by request_id (%d rejected for id or timestamps)"
          % (raw_count, len(reqs), len(skipped)))
    if newest_end is not None:
        print("newest log end: %s UTC (lag %.0fs)" % (utc_str(ts(newest_end)), anchor - ts(newest_end)))

    # --- Semantic sanity checks (NaN/Infinity / divide-by-zero exposure) -------
    flags = []
    win_from_dt = anchor_dt - timedelta(seconds=FETCH_WINDOW_S)
    for r in reqs.values():
        if not r.start <= r.gen_start < r.end:
            flags.append("FLAG: invalid normalized request phase")
            continue
        overlap = fractions(r, win_from_dt, anchor_dt)
        if overlap is None:
            continue
        if not all(0 <= f <= 1 for f in overlap):
            flags.append("FLAG: request overlap fraction outside [0, 1]")
    flags = flags[:10]
    if flags:
        for fl in flags:
            print(fl)
    else:
        print("sanity: all per-record fractions finite (0 NaN, 0 Infinity)")

    # --- Sliding display simulation --------------------------------------------
    print()
    print("Raw output replay (last %d min, %ds steps; completed logs, 60–300s window):"
          % (TIMELINE_SPAN_S // 60, TIMELINE_STEP_S))
    points = []
    t0 = datetime.fromtimestamp(anchor, UTC) - timedelta(seconds=TIMELINE_SPAN_S)
    n_steps = int(TIMELINE_SPAN_S / TIMELINE_STEP_S)
    for i in range(n_steps + 1):
        T = t0 + timedelta(seconds=i * TIMELINE_STEP_S)
        eligible = [r for r in reqs.values() if r.end <= T]
        window = window_span(T, max((r.end for r in eligible), default=None))
        if window is None:
            points.append((T, None, 0.0, None))
        else:
            end, span = window
            rate = totals(eligible, end - timedelta(seconds=span), end).completion / span
            points.append((T, end, rate, span))
    peak = max(points, key=lambda p: (p[2], p[1] is not None))
    rates = [p[2] for p in points]
    avg_rate = sum(rates) / len(rates)
    nonfinite = [p for p in points if not math.isfinite(p[2])]
    max_rate = max(rates) if rates else 0.0
    bars = []
    for (_, end, rate, _) in points[:-1]:
        if end is None:
            bars.append(" ")
        elif not math.isfinite(rate):
            bars.append("?")
        elif max_rate > 0 and rate > 0:
            bars.append(SPARK[min(8, max(1, swift_round(rate / max_rate * 8))) - 1])
        else:
            bars.append("·")
    print("  [%s]  %.0fs spans" % ("".join(bars), TIMELINE_STEP_S))
    for label, (T, end, rate, span) in (("first", points[0]), ("peak", peak), ("last", points[-1])):
        detail = ("windowEnd=%s span=%.3gs out=%s tok/s" % (utc_str(end, "%H:%M:%S"), span, fmt(rate))
                  if end is not None else "waiting for recent logs")
        print("  %-5s: T=%s %s" % (label, utc_str(T, "%H:%M:%S"), detail))
    print("  avg over replay (waiting steps count as zero): %s tok/s   min: %s tok/s   zero-rate steps: %d/%d"
          % (fmt(avg_rate), fmt(min(rates)), sum(1 for r in rates if r <= 0), len(rates)))
    if nonfinite:
        for p in nonfinite[:10]:
            print("  FLAG: non-finite rate at T=%s (NaN/Infinity: divide-by-zero when endTime==startTime?)"
                  % utc_str(p[0], "%H:%M:%S"))
    else:
        print("  sanity: 0 NaN, 0 Infinity across %d simulated steps"
              % len(points))

    # --- Full-window totals ------------------------------------------------------
    print()
    anchor_dt = datetime.fromtimestamp(anchor, UTC)
    win_from = anchor_dt - timedelta(seconds=FETCH_WINDOW_S)
    t_all = totals(reqs.values(), win_from, anchor_dt)
    print("Full window totals (%s -> %s UTC, %.1fh):"
          % (utc_str(win_from, QUERY_FMT), utc_str(anchor_dt, QUERY_FMT), FETCH_WINDOW_S / 3600.0))
    print("  tokens: %s   uncached (fresh): %s   output: %s   spend: $%.2f   requests: %.1f"
          % (big_fmt(t_all.tokens), big_fmt(t_all.fresh), big_fmt(t_all.completion),
             t_all.spend, t_all.requests))
    t_hour = totals(reqs.values(), anchor_dt - timedelta(seconds=RETAIN_S), anchor_dt)
    print("Last %ds (app retention window): tokens %s  uncached %s  output %s  spend $%.2f"
          % (RETAIN_S, big_fmt(t_hour.tokens), big_fmt(t_hour.fresh),
             big_fmt(t_hour.completion), t_hour.spend))
    for msg in [flag_line(t_all.tokens, "full-window tokens"),
                flag_line(t_all.fresh, "full-window fresh"),
                flag_line(t_all.completion, "full-window completion"),
                flag_line(t_all.spend, "full-window spend")]:
        if msg:
            print(msg)

    # --- Daily activity comparison -----------------------------------------------
    print()
    today = utc_str(anchor, "%Y-%m-%d")
    if key is None:
        print("Daily activity: skipped (offline mode -- no fetch, no key needed)")
        daily = {}
    else:
        try:
            daily = fetch_daily(key, anchor)
        except Exception as e:  # noqa: BLE001
            print("Daily activity: fetch failed (%s) -- skipping comparison" % e)
            daily = {}
    rec = daily.get(today)
    if rec is None:
        if key is not None:
            print("Daily activity: no metrics row for UTC %s yet" % today)
    else:
        print("Daily activity for UTC %s (from /user/daily/activity):" % today)
        print("  tokens: %s   output: %s   spend: $%.2f   requests: %s"
              % (big_fmt(rec["tokens"]), big_fmt(rec["completion"]), rec["spend"],
                 ("%.0f" % rec["requests"]) if rec["requests"] else "0"))
        day_start = parse_dt(today + "T00:00:00+00:00")
        day_elapsed = max(1.0, anchor - ts(day_start))
        cover = min(1.0, FETCH_WINDOW_S / day_elapsed) if day_elapsed > 0 else 1.0
        ratio = (t_all.tokens / rec["tokens"]) if rec["tokens"] > 0 else 0.0
        print("  replay covers %.0f%% of the elapsed UTC day; replay tokens are %.1f%% of daily"
              " (roughly matches modulo retention/boundary spreading)" % (cover * 100.0, ratio * 100.0))
        delta = rec["tokens"] - t_all.tokens
        print("  daily - replay token delta: %s (tokens logged before the replay window"
              " or outside the 2h fetch)" % big_fmt(delta))
    print()
    ok = run_self_checks(reqs, anchor) if args.check else True
    return 0 if ok and not flags and not nonfinite and t_all.finite() else 1


def read_api_key():
    """Port of Config.apiKey(): env file first, then process env."""
    try:
        with open(ENV_FILE, "r", encoding="utf-8", errors="replace") as f:
            for line in f.read().split("\n"):
                if line.startswith("LITELLM_API_KEY="):
                    v = line[len("LITELLM_API_KEY="):].strip(" \"'\r")
                    if v:
                        return v
    except OSError:
        pass
    return os.environ.get("LITELLM_API_KEY") or os.environ.get("OPENAI_API_KEY")


if __name__ == "__main__":
    sys.exit(main())
