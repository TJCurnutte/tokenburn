#!/usr/bin/env python3
"""Run the real A/B CLI against known diagnostic text and paginated log rows."""

import io
import json
import unittest
from contextlib import redirect_stdout
from urllib.parse import parse_qs, urlparse
from unittest.mock import patch

import ab_check


END = 1_795_458_640.250125


class ABFixtureCheck(unittest.TestCase):
    def run_ab(self, live_out=18_000 / 120.25, window=None, extra_args=()):
        output = f"""requests tracked: 2  error: none
output (last 60s): 200 tok/s  new: 200  total: 200
  unknown key: 200 tok/s out (total 200)
  model unknown: 200 tok/s out (total 200)
models (last 60s): 1 distinct · top 200 tok/s
5 min: 60 tok/s out avg
spend (last 60s): 0.02 $/s  5-min: 0.006 $/s
live window: {window or f"end {END} span 120.25s"}
live output: {live_out} tok/s
live rows: 2
by source (last 60s):
  unknown key: 12.0k tok · $1.20
"""
        current = {
            "request_id": "overlap", "startTime": (END - 60) * 1000,
            "endTime": "2026-11-23T18:30:40.250125Z", "completionStartTime": END,
            "completion_tokens": 12_000, "spend": 1.2,
        }
        older = {
            "request_id": "old", "startTime": END - 115, "endTime": END - 85,
            "completion_tokens": 6000, "spend": 0.6,
        }
        pages = [
            [dict(current, endTime=END + 2, completion_tokens=90_000),
             dict(current, completion_tokens=6000)],
            [current, older],
        ]
        queries = []

        def urlopen(request, **kwargs):
            query = parse_qs(urlparse(request.full_url).query)
            queries.append(query)
            page = int(query["page"][0])
            return io.BytesIO(json.dumps({"total_pages": 2, "data": pages[page - 1]}).encode())

        with patch.object(ab_check, "load_key", return_value=("dummy", "fixture")), \
                patch.object(ab_check, "resolve_app", return_value="fixture"), \
                patch.object(ab_check, "run_app", return_value=(output, "", 0, 0)), \
                patch.object(ab_check.urllib.request, "urlopen", side_effect=urlopen), \
                redirect_stdout(io.StringIO()) as printed:
            code = ab_check.main(["--app", "fixture", "--gate", "all", *extra_args])
        return code, printed.getvalue(), queries

    def test_exact_anchor_and_span_cut_off_later_copies(self):
        code, report, queries = self.run_ab()
        self.assertEqual(code, 0, report)
        self.assertEqual(len(queries), 2)
        self.assertEqual(queries[0]["end_date"], ["2026-11-23 18:30:41"])
        self.assertIn("18:30:40.250125+00:00 (1 later rows excluded)", report)
        self.assertIn("Live-window rows: app 2, reference 2", report)
        self.assertIn("Summary: PASS -- all 6 compared diffs", report)
        self.assertIn("by source [last 60s]", report)

    def test_wrong_live_rate_fails_even_if_fixed_windows_pass(self):
        code, report, _ = self.run_ab(live_out=200)
        self.assertEqual(code, 1, report)
        self.assertIn("1 of 6 compared diffs exceed", report)

    def test_incomplete_reference_fails(self):
        code, report, queries = self.run_ab(extra_args=("--max-pages", "1"))
        self.assertEqual(code, 1, report)
        self.assertEqual(len(queries), 1)
        self.assertIn("reference fetch was truncated", report)

    def test_waiting_and_invalid_windows_do_not_fetch(self):
        for window in ("no recent logs", f"end {END} span 301s", "unparseable"):
            with self.subTest(window=window):
                code, report, queries = self.run_ab(window=window)
                self.assertEqual(code, 1, report)
                self.assertEqual(queries, [])


if __name__ == "__main__":
    unittest.main()
