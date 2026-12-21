#!/usr/bin/env python3
"""Offline UI & native money regression test for spend presentation and provenance.

Verifies:
1. Native Swift money(_:) and compactMoney(_:) subcent precision, sign handling, and non-finite safety.
2. Embedded dashboard HTML/CSS/JS behavior in a mock DOM under Node.js:
   - Subcent precision & non-zero floor (<$0.000001)
   - Hourly date labels (HH:00 and ISO timestamps) never render "Invalid Date"
   - Antigravity local-db never renders false "$0.00" (with or without backend costSource)
   - All 6 costSource values (billed/local/subscription/unknown/estimated/mixed) and fallback inference
   - Estimated vs billed separation and unknown vs zero separation
   - 1 Day charts use UTC hourly buckets with hourlyUnallocated residual disclosure
   - savingsMeta coverage derives from coveredSpend (pricing coverage), never from
     unmatchedSpend (which measures app-level attribution residual)
   - Per-model pricing provenance badges (rateSource x mixSource) with confidence
   - Detail drawers separate actual billed spend vs direct estimate per period,
     including optional coveragePct / unattributedTokens on periods
   - Savings coverage / coveredSpend partial comparison in Overview KPIs and savings drawer
   - Clickable model rows (data-dk="model") across Overview, savings drawer, and app drawer + kind=model rendering
   - Stale fetch guards for /api/detail (out-of-order + closed drawer) and /api/stats
"""

from pathlib import Path
import re
import shutil
import subprocess
from tempfile import TemporaryDirectory


SWIFT_FIXTURE = r'''
func check(_ cond: @autoclosure () -> Bool, _ msg: String) {
    guard cond() else {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
}

check(money(0) == "$0.00", "money(0) -> $0.00, got \(money(0))")
check(money(0.01) == "$0.01", "money(0.01) -> $0.01, got \(money(0.01))")
check(money(1.234) == "$1.23", "money(1.234) -> $1.23, got \(money(1.234))")
check(money(0.0085) == "$0.0085", "money(0.0085) subcent -> $0.0085, got \(money(0.0085))")
check(money(0.005) == "$0.0050", "money(0.005) subcent -> $0.0050, got \(money(0.005))")
check(money(0.0043) == "$0.0043", "money(0.0043) -> $0.0043, got \(money(0.0043))")
check(money(0.00012) == "$0.00012", "money(0.00012) -> $0.00012, got \(money(0.00012))")
check(money(0.000001) == "$0.000001", "money(0.000001) -> $0.000001, got \(money(0.000001))")
check(money(0.0000004) == "<$0.000001", "money(0.0000004) -> <$0.000001, got \(money(0.0000004))")
check(money(-1.25) == "-$1.25", "money(-1.25) -> -$1.25, got \(money(-1.25))")
check(money(-0.0042) == "-$0.0042", "money(-0.0042) -> -$0.0042, got \(money(-0.0042))")
check(money(.nan) == "—", "money(.nan) -> —, got \(money(.nan))")
check(money(.infinity) == "—", "money(.infinity) -> —, got \(money(.infinity))")

check(compactMoney(125_400) == "$125.4k", "compactMoney(125_400) -> $125.4k")
check(compactMoney(1_450_000) == "$1.45M", "compactMoney(1_450_000) -> $1.45M")
check(compactMoney(-12_500) == "-$12.5k", "compactMoney(-12_500) -> -$12.5k, got \(compactMoney(-12_500))")
check(compactMoney(0.0042) == "$0.0042", "compactMoney(0.0042) -> $0.0042, got \(compactMoney(0.0042))")
check(compactMoney(.nan) == "—", "compactMoney(.nan) -> —")

print("PASS: native Swift money/compactMoney subcent precision verified")
'''


NODE_HARNESS = r'''
const assert = require('assert');
const fs = require('fs');
const vm = require('vm');

const scriptSource = fs.readFileSync(process.argv[2], 'utf8');

function makeEl(id, tag = 'div') {
  const el = {
    id: id || '',
    tagName: tag.toUpperCase(),
    className: '',
    innerHTML: '',
    textContent: '',
    value: '',
    hidden: false,
    style: {},
    attrs: {},
    children: [],
    listeners: {},
    classList: {
      toggle() {},
      add() {},
      remove() {},
    },
    setAttribute(k, v) { this.attrs[k] = String(v); },
    getAttribute(k) { return this.attrs[k] !== undefined ? this.attrs[k] : null; },
    appendChild(c) { this.children.push(c); return c; },
    addEventListener(ev, fn) { (this.listeners[ev] = this.listeners[ev] || []).push(fn); },
    closest(sel) {
      if (sel === '[data-dk][data-dn]' && this.attrs['data-dk'] && this.attrs['data-dn']) return this;
      if (sel === 'button[data-v]' && this.attrs['data-v']) return this;
      if (sel === 'button[data-p]' && this.attrs['data-p']) return this;
      return null;
    },
    focus() {},
    setSelectionRange() {},
  };
  return el;
}

const byId = {};
[
  'gwlabel', 'sidenav', 'islandbtn', 'pillbtn', 'themeseg', 'pagetitle', 'pill',
  'periods', 'browserbtn', 'copysumbtn', 'exportjsonbtn', 'exportbtn',
  'openapps', 'viewbody', 'tooltip', 'runtime-theme'
].forEach((id) => { byId[id] = makeEl(id); });

const body = makeEl('body', 'body');
const docListeners = {};

let deferredFetches = [];
function nextFetch(url, opts) {
  return new Promise((resolve, reject) => {
    deferredFetches.push({ url, opts, resolve, reject });
  });
}

function flushMicrotasks() {
  return new Promise((r) => setImmediate(r));
}

const sandbox = {
  console,
  Math,
  Date,
  Number,
  String,
  Object,
  Array,
  JSON,
  RegExp,
  Error,
  Promise,
  URLSearchParams,
  encodeURIComponent,
  isFinite,
  isNaN,
  parseInt,
  setTimeout: () => 0,
  clearTimeout: () => {},
  setInterval: () => 0,
  clearInterval: () => {},
  AbortController,
  location: { search: '' },
  window: { innerWidth: 1200 },
  navigator: { clipboard: { writeText: () => Promise.resolve() } },
  fetch: nextFetch,
  document: {
    hidden: false,
    activeElement: null,
    documentElement: makeEl('html', 'html'),
    body,
    getElementById: (id) => (byId[id] || (byId[id] = makeEl(id))),
    createElement: (tag) => makeEl('', tag),
    querySelector: () => null,
    querySelectorAll: () => [],
    addEventListener: (ev, fn) => { (docListeners[ev] = docListeners[ev] || []).push(fn); },
  },
};

// Expose selected internals for direct unit assertions while keeping the IIFE intact
const instrumented = scriptSource.replace(
  /setInterval\(function \(\) \{ poll\(false\); \}, 3000\);/,
  'globalThis.__tb = { money, dayLabel, inferCostSource, fmtSpendHTML, fmtSpendPlain, savingsMeta, modelProvBadge, chartBuckets, hourlyUnallocNote, renderOverview, renderDetail, openDetail, closeDetail, fetchDetail, poll, setData: (d) => { data = d; }, setView: (v) => { view = v; }, setPeriod: (p) => { period = p; }, render }; setInterval(function () { poll(false); }, 3000);'
);

vm.runInNewContext(instrumented, sandbox);
const tb = sandbox.__tb;
assert(tb, 'Failed to instrument embedded dashboard script');

// Drawer element is the second child appended to document.body
const drawerEl = body.children[1];
assert(drawerEl && drawerEl.className === 'drawer', 'drawer element missing');

async function run() {
  // 1. Subcent precision in JS money()
  assert.strictEqual(tb.money(0), '$0.00');
  assert.strictEqual(tb.money(0.01), '$0.01');
  assert.strictEqual(tb.money(0.0085), '$0.0085');
  assert.strictEqual(tb.money(0.005), '$0.0050');
  assert.strictEqual(tb.money(0.0043), '$0.0043');
  assert.strictEqual(tb.money(0.000001), '$0.000001');
  assert.strictEqual(tb.money(0.0000003), '<$0.000001');
  assert.strictEqual(tb.money(-0.0042), '-$0.0042');
  assert.strictEqual(tb.money(1234.56), '$1,234.56');
  assert.strictEqual(tb.money(null), '—');
  assert.strictEqual(tb.money(NaN), '—');

  // 2. Hourly date labels never produce Invalid Date
  assert.strictEqual(tb.dayLabel('09:00'), '09:00');
  assert.strictEqual(tb.dayLabel('14:00'), '14:00');
  assert.strictEqual(tb.dayLabel('2026-12-20'), 'Dec 20');
  assert(!tb.dayLabel('2026-12-20T14:00:00Z').includes('Invalid Date'));
  assert(!tb.dayLabel('2026-12-20 14:00').includes('Invalid Date'));

  // 2b. Bucket helpers: 1 Day prefers UTC hourly buckets; unallocated chip only when nonzero.
  assert.strictEqual(tb.chartBuckets({ hourly: [{ date: '05:00' }], daily: [{ date: '2026-12-20' }] })[0].date, '05:00');
  assert.strictEqual(tb.chartBuckets({ daily: [{ date: '2026-12-20' }] })[0].date, '2026-12-20');
  assert.strictEqual(tb.chartBuckets(null).length, 0);
  assert.strictEqual(tb.hourlyUnallocNote({ hourly: [{}, {}], hourlyUnallocated: { spend: 0, tokens: 0 } }), '');
  assert(tb.hourlyUnallocNote({ hourly: [{}], hourlyUnallocated: { spend: 2, tokens: 10 } }).includes('unallocated $2.00 · 10 tok'));

  // 2c. savingsMeta: pricing coverage derives from coveredSpend; unmatchedSpend is the
  // app-level attribution residual and must not gate the savings comparison.
  const smCov = tb.savingsMeta({ spend: 10.0, coveredSpend: 4.0, unmatchedSpend: 9.0, directListPrice: 6.0 });
  assert.strictEqual(smCov.coveredSpend, 4.0);
  assert.strictEqual(smCov.coveragePct.toFixed(1), '40.0');
  assert.strictEqual(smCov.unpricedSpend, 6.0);
  assert.strictEqual(smCov.isPartial, true);
  const smFb = tb.savingsMeta({ spend: 3.0, directListPrice: 4.0, models: [
    { spend: 2.0, directEstimate: 3.0, costSource: 'billed' },
    { spend: 1.0, costSource: 'local' },
  ] });
  assert.strictEqual(smFb.coveredSpend, 2.0);
  assert.strictEqual(smFb.coveragePct.toFixed(1), '66.7');

  // 2d. Provenance badge labels are code-controlled constants; unknown values stay silent.
  assert.strictEqual(tb.modelProvBadge({ rateSource: 'not-a-source', mixSource: 'not-a-mix' }), '');
  assert(tb.modelProvBadge({ rateSource: 'builtin', mixSource: 'measured', priced: true }).includes('list rate · measured mix'));
  assert(tb.modelProvBadge({ rateSource: 'unsupported', mixSource: 'assumed', priced: false }).includes('prov-tag prov-est'));

  // 3. Overview: partial savings coverage + unmatchedSpend + subcent + clickable model rows + hourly chart
  const baseStats = {
    theme: 'litellm-light',
    live: { tokPerSec: 42, perHour: 0.0042, offline: false, localOnly: false, statusText: 'Connected' },
    openApps: [
      { name: 'Antigravity', running: true, streaming: false, todayTokens: 0, trackingMode: 'local-db' },
      { name: 'Factory', running: true, streaming: true, tokPerSec: 42, todayTokens: 120000, trackingMode: 'proxy' },
    ],
    liveApps: [{ name: 'Factory', tokPerSec: 42 }],
    insights: { forecast: 85.5, elapsed: 15, projects: {} },
    ranges: {
      '1 Day': {
        tokens: 500000, proxyTokens: 400000, localTokens: 100000, completion: 50000,
        spend: 10.0, unmatchedSpend: 1.0, coveredSpend: 4.0, unpricedSpend: 6.0,
        directListPrice: 6.0, savings: 2.0, savingsPct: 33.3, coveragePct: 40.0,
        pricingAssumptions: { outputRatioSource: 'measured_requests', cacheHitSource: 'measured_requests', measuredModelsCount: 1, pricedModelsCount: 1, unpricedModelsCount: 4 },
        apps: [
          { name: 'Antigravity', tokens: 2220000000, spend: 0 },
          { name: 'Factory', tokens: 400000, spend: 0.0042, costSource: 'billed' },
          { name: 'Claude Code', tokens: 100000, spend: 0, costSource: 'subscription' },
          { name: 'Ollama', tokens: 80000, spend: 0, costSource: 'local' },
          { name: 'EstApp', tokens: 50000, spend: 1.5, costSource: 'estimated' },
          { name: 'MixApp', tokens: 50000, spend: 2.5, costSource: 'mixed' },
        ],
        models: [
          { name: 'claude-sonnet-4', tokens: 400000, spend: 4.0, directEstimate: 6.0, savings: 2.0, costSource: 'billed', rateSource: 'builtin', mixSource: 'measured', priced: true },
          { name: 'qwen2.5:32b', tokens: 100000, spend: 0, directEstimate: 0.5, savings: 0, costSource: 'local', rateSource: 'unsupported', mixSource: 'assumed', priced: false },
          { name: 'mystery-cloud', tokens: 50000, spend: 0, directEstimate: 0.4, savings: 0, costSource: 'unknown', rateSource: 'unsupported', mixSource: 'assumed', priced: false },
          { name: 'sub-model', tokens: 30000, spend: 0, directEstimate: 0.2, savings: 0, costSource: 'subscription', rateSource: 'builtin', mixSource: 'measured', priced: true },
          { name: 'est-model', tokens: 20000, spend: 0.0085, directEstimate: 0.01, savings: 0, costSource: 'estimated', rateSource: 'builtin', mixSource: 'measured', priced: true },
        ],
        daily: [
          { date: '2026-12-19', tokens: 100000, proxyTokens: 100000, localTokens: 0, spend: 0.0042 },
          { date: '2026-12-20', tokens: 400000, proxyTokens: 300000, localTokens: 100000, spend: 9.9958 },
        ],
        hourly: [
          { date: '09:00', hour: 9, tokens: 100000, proxyTokens: 100000, localTokens: 0, spend: 0.0042, requests: 2 },
          { date: '14:00', hour: 14, tokens: 398800, proxyTokens: 298800, localTokens: 100000, spend: 8.4958, requests: 6 },
        ],
        hourlyUnallocated: {
          tokens: 1200, proxyTokens: 1200, localTokens: 0, spend: 1.5, requests: 1,
          allocatedTokens: 498800, allocatedProxyTokens: 398800, allocatedLocalTokens: 100000,
          allocatedSpend: 8.5, allocatedRequests: 8, timezone: 'UTC', day: '2026-12-20',
        },
      },
      '1 Week': {
        tokens: 2220000000, proxyTokens: 0, localTokens: 2220000000, completion: 0,
        spend: 0, directListPrice: 0, savings: 0, savingsPct: 0, apps: [{ name: 'Antigravity', tokens: 2220000000, spend: 0 }], models: [], daily: [],
      },
    },
  };

  // Resolve initial poll(true)
  assert.strictEqual(deferredFetches.length, 1);
  const initFetch = deferredFetches.shift();
  initFetch.resolve({ ok: true, text: () => Promise.resolve(JSON.stringify(baseStats)) });
  await flushMicrotasks();

  // Check 1 Week local-only overview: no false $0.00 on Billed spend / Est. savings
  assert(byId.viewbody.innerHTML.includes('No metered proxy spend'), 'Local-only range should explain no metered proxy spend');
  assert(byId.viewbody.innerHTML.includes('No comparable billed usage'), 'Local-only range should show no comparable billed usage');
  assert(!byId.viewbody.innerHTML.includes('0.0% below direct'), 'Local-only range must not claim 0.0% below direct');

  // Switch to 1 Day and render
  tb.setPeriod('1 Day');
  tb.render();
  const ov1d = byId.viewbody.innerHTML;
  assert(ov1d.includes('09:00') && ov1d.includes('14:00'), 'Hourly chart labels missing');
  assert(!ov1d.includes('Invalid Date'), 'Hourly chart rendered Invalid Date');
  assert(ov1d.includes('UTC hours'), '1 Day chart must disclose UTC hourly buckets');
  assert(ov1d.includes('unallocated $1.50 · 1.2k tok'), '1 Day chart must disclose the hourlyUnallocated residual');
  assert(!ov1d.includes('Dec 19'), '1 Day chart must use hourly buckets, not daily, when hourly exists');
  assert(ov1d.includes('Est. on 40% of billed spend'), 'Overview Direct API est. should disclose 40% coverage');
  assert(ov1d.includes('Est. on 40% of billed spend · $6.00 unpriced'), 'Direct API est. note must disclose unpriced spend');
  assert(ov1d.includes('40% covered'), 'Overview Est. savings should disclose 40% coverage');
  assert(ov1d.includes('· $6.00 unpriced'), 'Billed spend note must disclose unpriced spend');
  assert(ov1d.includes('~$6.00'), 'Direct API est. should have ~ estimated prefix');
  assert(ov1d.includes('~$2.00'), 'Est. savings should have ~ estimated prefix');
  assert(ov1d.includes('list rate · measured mix'), 'Top models must show pricing provenance');
  assert(ov1d.includes('unpriced · assumed mix'), 'Unpriced models must be labeled as such');
  assert(ov1d.includes('prov-tag prov-est'), 'Unpriced provenance badge should use estimate styling');
  assert(ov1d.includes('data-dk="model" data-dn="claude-sonnet-4"'), 'Top models rows must be clickable kind=model');
  assert(ov1d.includes('~$0.0085') && ov1d.includes('est.'), 'Estimated model spend must show ~ and est. tag');
  assert(ov1d.includes('>local<'), 'Local model must render local');
  assert(ov1d.includes('>plan<'), 'Subscription model must render plan');

  // 4. Applications view: Antigravity no false $0.00, all 6 costSource types honored
  tb.setView('sessions');
  tb.render();
  const sessHtml = byId.viewbody.innerHTML;
  assert(sessHtml.includes('$0.0042'), 'Billed app must render subcent $0.0042');
  assert(sessHtml.includes('~$1.50') && sessHtml.includes('est.'), 'Estimated app must show ~$1.50 est.');
  assert(sessHtml.includes('$2.50') && sessHtml.includes('partial'), 'Mixed app must show partial tag');
  assert(sessHtml.includes('>plan<'), 'Subscription app must show plan');
  assert(sessHtml.includes('>local<'), 'Local app must show local');
  assert(!/\$0\.00(?![0-9])/.test(sessHtml), 'Applications table with Antigravity/unbilled apps must not render false $0.00');

  // 5. Intelligence view: Month-end estimate has ~ prefix, Project with Antigravity no false $0.00
  tb.setPeriod('1 Week');
  tb.setView('intelligence');
  tb.render();
  const intelHtml = byId.viewbody.innerHTML;
  assert(intelHtml.includes('~$85.50'), 'Month-end forecast must carry ~ estimated prefix');
  assert(intelHtml.includes('unbilled') && !intelHtml.includes('$0.00'), 'Project with Antigravity must show unbilled, not $0.00');

  // 6. Antigravity local-db detail drawer: NO false $0.00 (both fallback and explicit costSource)
  for (const explicitCs of [undefined, 'unknown']) {
    tb.renderDetail({
      kind: 'app',
      name: 'Antigravity',
      costSource: explicitCs,
      live: { running: true, streaming: false, trackingMode: 'local-db', todayTokens: 0 },
      avgTtftSec: 0,
      cacheHitPct: 0,
      periods: [
        { label: '1 Day', tokens: 0, spend: 0, costSource: explicitCs },
        { label: '1 Week', tokens: 2.22e9, spend: 0, costSource: explicitCs },
        { label: '1 Month', tokens: 19.08e9, spend: 0, costSource: explicitCs },
        { label: 'All Time', tokens: 19.08e9, spend: 0, costSource: explicitCs },
      ],
      daily: [{ date: '2026-12-19', tokens: 1.2e9, spend: 0, costSource: explicitCs }],
      models: [],
      recent: [],
    });
    assert(!drawerEl.innerHTML.includes('$0.00'), `Antigravity local-db drawer (cs=${explicitCs}) must NEVER show $0.00`);
    assert(drawerEl.innerHTML.includes('Not reported (local-db)'), `Antigravity drawer (cs=${explicitCs}) should explain local-db cost is not reported`);
  }

  // 7. Savings detail drawer: pricing-coverage banner (coveredSpend, not unmatchedSpend),
  // covered vs total spend, provenance on model rows, clickable rows
  tb.renderDetail({
    kind: 'savings',
    name: 'Direct vs Proxy Savings (1 Day)',
    spend: 10.0,
    coveredSpend: 4.0,
    unpricedSpend: 6.0,
    unmatchedSpend: 1.0,
    coveragePct: 40.0,
    directListPrice: 6.0,
    savings: 2.0,
    savingsPct: 33.3,
    pricingAssumptions: { outputRatioSource: 'measured_requests', cacheHitSource: 'measured_requests', measuredModelsCount: 1, pricedModelsCount: 1, unpricedModelsCount: 1 },
    models: [
      { name: 'claude-sonnet-4', tokens: 400000, spend: 4.0, directEstimate: 6.0, savings: 2.0, costSource: 'billed', rateSource: 'builtin', mixSource: 'measured', priced: true },
      { name: 'qwen2.5:32b', tokens: 100000, spend: 0, directEstimate: 0.5, savings: 0, costSource: 'local', rateSource: 'unsupported', mixSource: 'assumed', priced: false },
    ],
  });
  assert(drawerEl.innerHTML.includes('Partial comparison:'), 'Savings drawer must show partial comparison banner');
  assert(drawerEl.innerHTML.includes('40.0%'), 'Savings drawer banner must show coverage %');
  assert(drawerEl.innerHTML.includes('$4.00 priced') && drawerEl.innerHTML.includes('$6.00 unpriced'), 'Savings drawer must disclose priced vs unpriced spend');
  assert(!drawerEl.innerHTML.includes('unmatched spend excluded'), 'Savings coverage must not derive from unmatchedSpend (app residual)');
  assert(drawerEl.innerHTML.includes('Covered billed spend') && drawerEl.innerHTML.includes('of $10.00 total billed'), 'Savings drawer KPI must distinguish covered vs total billed spend');
  assert(drawerEl.innerHTML.includes('unpriced · assumed mix'), 'Savings drawer model rows must show provenance');
  assert(drawerEl.innerHTML.includes('data-dk="model" data-dn="claude-sonnet-4"'), 'Savings drawer model rows must be clickable kind=model');

  // 8. Model detail drawer (kind=model): actual vs estimate separation per period
  tb.renderDetail({
    kind: 'model',
    name: 'claude-sonnet-4',
    provider: 'anthropic',
    costSource: 'billed',
    avgTtftSec: 0.65,
    cacheHitPct: 72.5,
    periods: [
      { label: '1 Day', tokens: 120000, spend: 0.0042, directEstimate: 0.0055, coveragePct: 76.4, unattributedTokens: 2400, costSource: 'billed' },
      { label: '1 Week', tokens: 840000, spend: 4.0, directEstimate: 5.5, coveragePct: 72.7, costSource: 'billed' },
    ],
    daily: [
      { date: '2026-12-19', tokens: 1200000, spend: 3.5, costSource: 'billed' },
      { date: '2026-12-20', tokens: 900000, spend: 0.5, costSource: 'billed' },
    ],
    apps: [{ name: 'Factory', tokens: 840000, spend: 4.0, costSource: 'billed' }],
    recent: [{ ts: 1795458640, source: 'Factory', model: 'claude-sonnet-4', tokens: 10000, ttftSec: 0.6, cachePct: 75, spend: 0.0012, costSource: 'billed' }],
  });
  assert(drawerEl.innerHTML.includes('24h tokens'), 'Model drawer should show 24h tokens KPI');
  assert(drawerEl.innerHTML.includes('$0.0042') && drawerEl.innerHTML.includes('$0.0012'), 'Model drawer should preserve subcent precision');
  assert(drawerEl.innerHTML.includes('~$0.0055 direct est.'), 'Period boxes must show direct estimate alongside actual spend');
  assert(drawerEl.innerHTML.includes('76% covered'), 'Period boxes must disclose coverage when partial');
  assert(drawerEl.innerHTML.includes('2.4k unattributed'), 'Period boxes must disclose unattributed token residual');
  assert(drawerEl.innerHTML.includes('~$5.50 direct est. (73% covered)'), '7-day KPI must separate actual from direct estimate');
  assert(drawerEl.innerHTML.includes('14-day trend — tokens & spend'), 'Detail trend must present spend, not only tokens');
  assert(drawerEl.innerHTML.includes('<polyline'), 'Detail trend must overlay the spend series');
  assert(drawerEl.innerHTML.includes('<th>Harness</th>'), 'Model drawer recent requests should show Harness column');
  assert(drawerEl.innerHTML.includes('data-dk="app" data-dn="Factory"'), 'Model drawer should render clickable app rows');

  // 9. Stale fetch guard for /api/detail (out-of-order + closed drawer)
  deferredFetches = [];
  tb.openDetail('app', 'AppA');
  tb.openDetail('model', 'ModelB');
  assert.strictEqual(deferredFetches.length, 2);
  const [fA, fB] = deferredFetches;
  assert(fA.url.includes('kind=app&name=AppA'));
  assert(fB.url.includes('kind=model&name=ModelB'));
  fB.resolve({ ok: true, json: () => Promise.resolve({ kind: 'model', name: 'ModelB', periods: [], recent: [] }) });
  await flushMicrotasks();
  assert(drawerEl.innerHTML.includes('ModelB'), 'Drawer should render ModelB');
  // Now resolve stale AppA response — must be ignored!
  fA.resolve({ ok: true, json: () => Promise.resolve({ kind: 'app', name: 'AppA', periods: [], recent: [] }) });
  await flushMicrotasks();
  assert(drawerEl.innerHTML.includes('ModelB') && !drawerEl.innerHTML.includes('AppA'), 'Stale AppA detail response overwrote ModelB!');

  // Closed drawer stale fetch guard
  deferredFetches = [];
  tb.openDetail('app', 'AppC');
  const fC = deferredFetches.shift();
  tb.closeDetail();
  fC.resolve({ ok: true, json: () => Promise.resolve({ kind: 'app', name: 'AppC', periods: [], recent: [] }) });
  await flushMicrotasks();
  assert.strictEqual(drawerEl.hidden, true, 'Drawer must remain hidden after closeDetail');
  assert(!drawerEl.innerHTML.includes('AppC') || drawerEl.innerHTML.includes('Loading details'), 'Closed drawer must not render stale AppC');

  // 10. Stale fetch guard for /api/stats (out-of-order)
  deferredFetches = [];
  tb.poll(true);
  tb.poll(true);
  assert.strictEqual(deferredFetches.length, 2);
  const [sOld, sNew] = deferredFetches;
  const statsNew = Object.assign({}, baseStats, { live: Object.assign({}, baseStats.live, { tokPerSec: 999 }) });
  const statsOld = Object.assign({}, baseStats, { live: Object.assign({}, baseStats.live, { tokPerSec: 111 }) });
  sNew.resolve({ ok: true, text: () => Promise.resolve(JSON.stringify(statsNew)) });
  await flushMicrotasks();
  assert(byId.pill.textContent.includes('999 tok/s'), 'Newer stats should render 999 tok/s');
  sOld.resolve({ ok: true, text: () => Promise.resolve(JSON.stringify(statsOld)) });
  await flushMicrotasks();
  assert(byId.pill.textContent.includes('999 tok/s'), 'Stale older /api/stats response overwrote newer stats!');

  console.log('PASS: dashboard spend presentation, provenance, savings coverage, model drilldown, hourly labels, and stale fetch guards verified');
}

run().catch((err) => {
  console.error('FAIL:', err);
  process.exit(1);
});
'''


def main():
    root = Path(__file__).resolve().parent.parent
    source = (root / "main.swift").read_text()

    # 1. Verify native Swift money(_:) & compactMoney(_:)
    declarations, marker, _ = source.partition("\n// --export-csv <path>:")
    if not marker:
        raise RuntimeError("Could not separate production declarations in main.swift")
    with TemporaryDirectory(prefix="tokenburn-spend-swift-") as tmp:
        swift_file = Path(tmp) / "main.swift"
        bin_file = Path(tmp) / "spend-check"
        swift_file.write_text(declarations + "\n" + SWIFT_FIXTURE)
        subprocess.run(
            ["swiftc", "-swift-version", "5", "-target", "arm64-apple-macos13.0", "-o", str(bin_file), str(swift_file)],
            check=True,
            timeout=60,
        )
        subprocess.run([str(bin_file)], check=True, timeout=15)

    # 2. Extract embedded dashboard <script> and run Node.js UI regression harness
    html_start = source.find('static let dashboardHTML: String = #"""')
    if html_start < 0:
        raise RuntimeError("dashboardHTML not found in main.swift")
    script_match = re.search(r"<script>\n(.*?)\n *</script>", source[html_start:], re.S)
    if not script_match:
        raise RuntimeError("dashboardHTML has no inline <script> block")
    node = shutil.which("node")
    if not node:
        raise RuntimeError("node is required for UI regression test")
    with TemporaryDirectory(prefix="tokenburn-spend-ui-") as tmp:
        js_path = Path(tmp) / "dashboard.js"
        harness_path = Path(tmp) / "harness.js"
        js_path.write_text(script_match.group(1))
        harness_path.write_text(NODE_HARNESS)
        subprocess.run([node, "--check", str(js_path)], check=True, timeout=15)
        subprocess.run([node, str(harness_path), str(js_path)], check=True, timeout=30)


if __name__ == "__main__":
    main()
