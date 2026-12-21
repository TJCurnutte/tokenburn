# TokenBurn — LiteLLM integration asks

Agenda for the next sync with the LiteLLM project. Four asks, ordered by impact, each grounded in how TokenBurn consumes the proxy today. TokenBurn is a free, MIT-licensed macOS menu bar app that shows live token usage from LiteLLM proxies and local harnesses. It sends zero telemetry.

## Current integration contract

What TokenBurn relies on today (client side, no server changes assumed):

- `GET /spend/logs/ui` — paginated via `page` / `page_size` with `start_date`, `end_date`, and optional `user_id`; Bearer virtual key auth. Rows are read for `request_id`, `model`, `model_group`, `prompt_tokens`, `completion_tokens`, `spend`, `startTime` / `endTime` / `completionStartTime`, `status`, `user`, `request_tags` (User-Agent), `metadata.user_api_key_alias`, and `metadata.usage_object`. Naïve timestamps are treated as UTC.
- `GET /key/info` — key budget (`max_budget`, `budget_duration`, `budget_reset_at`), team and per-model budgets, `user_id`, and RPM/TPM headroom.
- Cadence: a 1s freshness poll during active burns, assuming logs land a few seconds after a request ends. HTTP 429 is honored via `Retry-After`; 401/403 invalidate the cached key.

## Ask 1 — Spend-log scope

**Today:** A first-class "Mine only" scope resolves `user_id` from `/key/info` and passes it to `/spend/logs/ui`. When the key has no `user_id`, TokenBurn degrades to client-side filtering on the key alias — after pulling all accessible pages. Responses do not state which scope was applied.

**Asks:**

1. Honor first-class scope filters (`user_id`, key alias, team) on `/spend/logs/ui` and every spend/log route, with identical semantics across pagination.
2. Return an explicit scope indicator (e.g., `filter_applied` or `scope`) in each response so clients can distinguish "mine" from "all accessible".
3. Document isolation guarantees: does a `get_spend_routes` key always see other keys' logs? Is per-key isolation available server-side?

**Why:** Privacy-first scoping without wasted bandwidth, and no silent degradation to the weaker client-side path.

## Ask 2 — Session attribution

**Today:** Rows carry `request_id` only. App attribution is heuristic (User-Agent from `request_tags` / `metadata`), and multi-request agent runs cannot be grouped into sessions; "Live sessions" stitches requests by time and User-Agent.

**Asks:**

1. A stable `session_id` on every spend-log row, propagated from request metadata (e.g., harness-provided session identifiers) so client-side grouping is exact rather than heuristic.
2. A query option to group or filter spend logs by that session identifier.
3. Documented precedence (header vs metadata) and length limits for the field.

**Why:** Correct per-session and per-agent spend, and a foundation for per-session budgets.

## Ask 3 — Historical reconciliation

**Today:** History is rebuilt by paging `/spend/logs/ui` backward. There is no bulk aggregate to reconcile against, page size is fixed, and retention gaps can never be closed once rows age out.

**Asks:**

1. Aggregation endpoints (per UTC day / model / key / team totals) whose sums match row-level logs exactly.
2. One documented timezone and timestamp semantic across aggregation and row endpoints (explicit UTC fields rather than naïve local time).
3. A monotonic watermark or `up_to` value so clients can reconcile local ledgers incrementally, plus a documented retention window.

**Why:** Cheap, provable reconciliation between TokenBurn's local ledger and proxy history.

## Ask 4 — SSE (push instead of 1s polling)

**Today:** TokenBurn polls every second during active burns on a dedicated fast session and assumes a ~5s log lag; polling burns proxy DB capacity under load and still lags.

**Asks:**

1. An authenticated Server-Sent Events stream (e.g., `GET /spend/logs/stream` and/or budget events) emitting each final usage row once per request, including post-stream usage.
2. Heartbeats, `Last-Event-ID` resume, and the same Bearer auth plus 401/403/429 semantics as REST; 429 on connect should carry `Retry-After`.
3. Per-scope filtering on the stream (per Ask 1) and documented connection limits (e.g., one connection per key).

**Why:** Sub-second freshness at a fraction of the request count; polling remains as fallback.

## Constraints

- All four asks are additive; no existing field or timestamp semantic needs to change.
- TokenBurn adapts to the server: no contract change should require coordinated client releases.
- No request logs, identifiers, or spend data leave the machine; none of this requires third-party services.
