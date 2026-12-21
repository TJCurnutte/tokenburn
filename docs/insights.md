# TokenBurn · Insights & subscriptions

Open the expanded dashboard (⌘D), then choose **Overview** for insights or **Budgets** for subscriptions. All features ship free under MIT. The app does not apply routing changes, stop agents, cancel plans or enforce limits.

![Overview with sample data](dashboard.png)

## What the dashboard measures

- **Month-end forecast.** UTC calendar-month API spend divided by elapsed days (including today) times days in the month, plus one month of enabled plans. A partial first day, missing history or a recently added plan can skew this estimate. Period comparisons use two adjacent equal-length groups of days.
- **Sustained activity.** The dashboard flags an application source after five consecutive samples above both 50 output tokens/s and four times its positive trailing baseline. Samples arrive at least five seconds apart. The baseline uses at least 12 samples aged 30–300 seconds. An idle period or data gap can prevent a diagnosis. This works alongside the existing spike notifications.
- **Model suggestions.** For the selected interval the dashboard compares observed positive spend per million tokens across models with at least 10,000 tokens. Benchmark the lower-cost candidate before switching. Quality, context, input mix and caching can differ.
- **Subscriptions.** Enable tracking in Preferences → Subscriptions & Budget. Select All services to add an entry. For a catalog plan choose Annual and enter the full yearly fee. Custom tools use monthly equivalents. Work-paid plans do not add personal spend. The dashboard ring measures monthly commitments plus API spend against the optional cap. Subscription charges are estimates based on your entries, not synchronized invoices.

## Optional configuration

Create the file `~/Library/Application Support/TokenBurn/insights.json` locally and restart TokenBurn. All sections are optional. Remove a section to turn it off, then restart. Use exact application source names from the dashboard and exact subscription names from Preferences. The following values are examples.

```json
{
  "projects": {"Factory Droid":"Desktop", "Codex":"Website"},
  "plans": {
    "Claude / Claude Code": {"source":"Claude Code", "equivalentPerMillion":4, "alternativeMonthlyUSD":10, "category":"Coding"},
    "ChatGPT / Codex": {"source":"Codex", "equivalentPerMillion":3, "category":"Coding"}
  },
  "reports": true
}
```

Project attribution assigns each source to one project across the selected period. Unmapped usage appears as Unassigned. Do not map a source used for multiple unrelated projects if you need request-level accounting.

Only map a subscription to a single, exclusively subscription-covered source. Unmetered sources can also represent free activity. A zero charge alone cannot prove plan coverage. Sources with a recorded positive charge or multiple plan mappings are excluded from individual ROI. The estimate uses month-to-date tokens multiplied by your USD per million assumption, compared with the fee prorated by elapsed UTC days. After seven calendar days, lower equivalent value and a cheaper configured alternative trigger a review suggestion. Common categories flag potential overlap. Neither is proof you should cancel. These estimates never increase actual spend.

## Additional LiteLLM gateways

Add a `gateways` array at the top level. For example:

```json
{"gateways":[{"name":"Research","url":"https://proxy.example.org","keyVariable":"TOKENBURN_GATEWAY_RESEARCH"}]}
```

Set that variable in the launching process environment with an authorized virtual key for that URL. Never put keys in the JSON or shared folder. Only use a trusted local configuration. Each extra gateway must have its own name and credentials. TokenBurn uses the existing authenticated GET /key/info pattern for up to 12 extra gateways when a primary proxy is configured. Only HTTPS and loopback 127.0.0.1 HTTP are supported. Redirects are refused. Results show key spend and any returned ceiling independently so overlapping gateway totals are not added twice. Extra gateways do not import request logs.

## Reports and multi-Mac teams

With reports enabled the app refreshes local JSON snapshots under `~/Library/Application Support/TokenBurn/Reports` approximately every five minutes while running. Daily files contain month-to-date values at the last refresh that day. Monthly files contain the latest snapshot for that month.

To synchronize summaries between Macs, use an existing access-controlled synced directory. In that directory create a `team.json` file with unique names and a shared USD budget:

```json
{"devices":["design","engineering"],"budgetUSD":500}
```

On each Mac add its own device name and the absolute local path to that directory in its private insights.json:

```json
{"device":"design","sharedFolder":"/Volumes/Shared/TokenBurn"}
```

This explicitly shares device name, UTC month, update timestamp, API spend, enabled subscription totals and token count. Everyone with folder access can read those figures. The folder service manages membership and permissions. Use separate spend scopes and enter a shared subscription on only one device. Identical device names overwrite each other. Team totals deduplicate device names, not overlapping gateway usage. Stale entries remain in totals and missing entries are marked. Use names of up to 40 letters, digits, underscores or hyphens and at most 64 entries. The team budget is advisory. Synchronization covers summaries only. Removing a device does not delete old snapshots.
