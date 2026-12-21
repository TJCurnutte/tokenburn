"""Read-only checks against a running local dashboard. Never print row identities."""

import json
import math
import sys
from urllib.parse import quote, urlencode
from urllib.request import urlopen


def get(path):
    with urlopen(f"http://127.0.0.1:{port}/api/{path}", timeout=20) as response:
        return json.load(response)


def equal(left, right, label):
    if not math.isclose(left, right, rel_tol=1e-12, abs_tol=1e-8):
        raise AssertionError(f"{label}: difference {left - right:.10f}")


def check():
    ranges = get("stats")["ranges"]
    for period, row in ranges.items():
        for group in ("apps", "models", "daily"):
            for key in ("spend", "tokens"):
                equal(math.fsum(item[key] for item in row[group]), row[key],
                      f"{period} {group} {key}")
        equal(row["directListPrice"] - row["coveredSpend"], row["savings"],
              period + " savings")
        print("PASS:", period, "daily, app, model and savings totals")

    today = ranges["1 Day"]
    assert len(today["hourly"]) == 24
    for key in ("spend", "tokens"):
        equal(math.fsum(h[key] for h in today["hourly"]) + today["hourlyUnallocated"][key],
              today[key], "hourly + unallocated " + key)
    print("PASS: UTC hours plus explicit residual")

    for group in ("apps", "models"):
        rows = ranges["1 Week"][group]
        for index, row in enumerate(rows):
            query = urlencode({"kind": group[:-1], "name": row["name"]}, quote_via=quote)
            detail = get("detail?" + query)
            week = next(p for p in detail["periods"] if p["label"] == "1 Week")
            # Polls can credit a live session between the two HTTP requests.
            if any(row[k] != week[k] for k in ("tokens", "spend")):
                current = get("stats")["ranges"]["1 Week"][group]
                fresh = next(a for a in current if a["name"] == row["name"])
                if any(fresh[k] != row[k] for k in ("tokens", "spend")):
                    row = fresh
                    detail = get("detail?" + query)
                    week = next(p for p in detail["periods"] if p["label"] == "1 Week")
            for key in ("tokens", "spend"):
                equal(row[key], week[key], f"{group} row {index} vs detail {key}")
        print(f"PASS: {len(rows)} weekly {group} match details")


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 48321
    check()
