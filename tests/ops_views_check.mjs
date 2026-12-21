/**
 * Operations dashboard views check (P2).
 *
 * Extracts the embedded dashboard <script> from ../main.swift, runs it under
 * Node with a minimal DOM stub, and exercises the six operations views plus
 * the pre-existing views as a regression guard.
 *
 * Run: node tests/ops_views_check.mjs
 */
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const src = readFileSync(join(ROOT, 'main.swift'), 'utf8');

const m = src.match(/<script>([\s\S]*?)<\/script>/);
if (!m) throw new Error('dashboard <script> block not found');
const js = m[1];

// --- DOM stubs -------------------------------------------------------------
const elems = {};
function el(id) {
  if (!elems[id]) {
    elems[id] = {
      id, innerHTML: '', textContent: '', style: {}, hidden: false,
      classList: { toggle() {}, add() {}, remove() {} },
      onclick: null, oninput: null, focus() {}, setSelectionRange() {},
    };
  }
  return elems[id];
}
const docListeners = [];
function makeNode(id) {
  return {
    id: id || '', tagName: 'div', className: '', innerHTML: '', textContent: '', hidden: false,
    style: {}, dataset: {}, children: [], firstChild: null,
    classList: { toggle() {}, add() {}, remove() {}, contains: () => false },
    appendChild(c) { this.children.push(c); return c; },
    append(...cs) { cs.forEach(c => this.children.push(c)); },
    prepend(c) { this.children.unshift(c); return c; },
    removeChild(c) { return c; },
    remove() {}, insertBefore(c) { return c; },
    setAttribute() {}, getAttribute: () => null, removeAttribute() {},
    addEventListener() {}, removeEventListener() {},
    closest: () => null, contains: () => false, querySelector: () => null, querySelectorAll: () => [],
    getBoundingClientRect: () => ({ top: 0, left: 0, right: 0, bottom: 0, width: 0, height: 0 }),
    focus() {}, setSelectionRange() {},
    onclick: null, oninput: null,
  };
}
let dynN = 0;
globalThis.document = {
  getElementById: el,
  createElement: tag => makeNode('dyn-' + tag + '-' + (++dynN)),
  querySelector: () => null,
  querySelectorAll: () => [],
  addEventListener: (type, fn) => docListeners.push([type, fn]),
  body: Object.assign(makeNode('body'), { addEventListener() {} }),
  documentElement: { getAttribute: () => null, setAttribute() {}, removeAttribute() {} },
  activeElement: null,
};
globalThis.window = { innerWidth: 1200, addEventListener() {} };
globalThis.location = { search: '' };
globalThis.fetch = () => Promise.resolve({ ok: true, text: () => Promise.resolve('{}') });
const realSetTimeout = setTimeout;
globalThis.setInterval = () => 0;

// Expose IIFE internals for testing by injecting an export hook just before
// the closing of the IIFE.
const closeIdx = js.lastIndexOf('})();');
if (closeIdx < 0) throw new Error('IIFE terminator not found');
const injected = js.slice(0, closeIdx) + `
      globalThis.__tb = {
        get data() { return data; },
        set: function (d) { data = d; render(); },
        go: function (v) { view = v; render(); },
        setPeriod: function (p) { period = p; render(); },
        current: function () { return view; },
        sorted: opsSorted,
        fresh: opsFresh
      };
` + js.slice(closeIdx);

const harness = new Function(
  'document', 'window', 'location', 'fetch', 'setInterval',
  injected
);
harness(globalThis.document, globalThis.window, globalThis.location, globalThis.fetch, globalThis.setInterval);

const tb = globalThis.__tb;
if (!tb) throw new Error('__tb exposure missing');

// --- Test data --------------------------------------------------------------
function dailyEntry(date, spend, tokens, proxy, local) {
  return { date, tokens, proxyTokens: proxy, localTokens: local, spend, requests: 4 };
}
const day = (spend, tokens, proxy, local) => dailyEntry('2025-12-1' + (spend % 10), spend, tokens, proxy, local);
function mkRange(over) {
  return Object.assign({
    tokens: 1000, proxyTokens: 800, localTokens: 200, completion: 400,
    spend: 4.0, requests: 8, directListPrice: 6.0, savings: 2.0, savingsPct: 33.3,
    coveragePct: 75, coveredSpend: 3.0, unpricedSpend: 1.0, dayCount: 4, unmatchedSpend: 0,
    pricingAssumptions: {
      outputRatioSource: 'measured_requests',
      cacheHitSource: 'measured_requests',
      measuredModelsCount: 2,
      pricedModelsCount: 2,
      unpricedModelsCount: 0,
      retailFloorApplied: false,
      savingsPctClamped: false,
    },
    apps: [{ name: 'Codex', tokens: 600, spend: 2.0, sharePct: 60 },
           { name: 'Claude', tokens: 400, spend: 2.0, sharePct: 40 }],
    models: [{ name: 'gpt-x', tokens: 600, spend: 3.0, billedSpend: 3.0, costSource:'billed', directEstimate: 4.5, savings: 1.5, sharePct: 60, rateSource: 'builtin', mixSource: 'measured', priced: true },
             { name: 'haiku-s', tokens: 400, spend: 1.0, billedSpend: 1.0, costSource:'billed', directEstimate: 1.5, savings: 0.5, sharePct: 40, rateSource: 'unsupported', mixSource: 'assumed', priced: false }],
    daily: [day(1.0, 250, 200, 50), day(1.0, 250, 200, 50), day(1.0, 250, 200, 50), day(1.0, 250, 200, 50)],
  }, over || {});
}
const baseData = () => ({
  iconRevision: 1, theme: 'litellm',
  live: { tokPerSec: 42, rpm: 3, tpm: 2400, perHour: 1.2, fivePerHour: 1.4, offline: false, proxyOffline: false, statusText: 'Connected' },
  liveApps: [{ name: 'Codex', tokens: 500, spend: 1.0, tokPerSec: 75 },
             { name: 'Claude', tokens: 300, spend: 0.5, tokPerSec: 25 }],
  openApps: [{ name: 'Codex', running: true, todayTokens: 500, tokPerSec: 75 }],
  ranges: {
    '1 Day': mkRange(), '1 Week': mkRange(), '1 Month': mkRange(),
    '1 Year': mkRange(), 'All Time': mkRange(),
  },
  keyBudget: { spend: 5, maxBudget: 10, budgetDuration: 'monthly', resetAtEpoch: 1767225600, rpmLimit: 500, tpmLimit: 200000, teamId: 'acme', teamSpend: 3, teamMaxBudget: 20 },
  subscriptions: { enabled: true, monthlySubsUSD: 20, mtdAPISpendUSD: 4, mtdTotalUSD: 24, monthlyCapUSD: 50 },
  insights: { forecast: 27, warnings: ['Codex running hot'], projects: {}, gateways: {}, team: {}, status: 'ok' },
  operations: {
    sessions: [
      { name: 'Build feature', tokens: 40000, spend: 2.5, requests: 2 },
      { name: 'Investigate CI', tokens: 20000, spend: 1.5, requests: 3 },
    ],
    models: [
      { name: 'gpt-x', tokens: 50000, spend: 3.0, requests: 40, avgLatency: 812.4, p95Latency: 2100, tokPerSec: 95, cachePct: 72 },
      { name: 'haiku-s', tokens: 30000, spend: 1.0, requests: 25, avgLatency: 420.5, p95Latency: 900, tokPerSec: 140, cachePct: 40 },
    ],
    lastSuccessEpoch: Math.floor(Date.now() / 1000) - 30,
  },
});

// --- Assertions -------------------------------------------------------------
let pass = 0, fail = 0;
function check(name, cond) {
  if (cond) { pass++; console.log('PASS ' + name); }
  else { fail++; console.log('FAIL ' + name); }
}
const body = () => el('viewbody').innerHTML;
const noBadTokens = (name) => {
  const h = body();
  check(name + ' free of NaN/undefined', !/\bNaN\b|\bundefined\b|\bInfinity\b/.test(h));
};

// 1. All views render with full data.
const routeData = baseData();
for (const [source, label] of [['subscription', 'Subscription'], ['local','Local record'], ['mixed','Mixed'], ['unknown','Unverified'], ['billed','LiteLLM']]) {
  for (const r of Object.values(routeData.ranges)) r.apps = [{name:'Test', tokens:120, costSource:source, route:source === 'billed' ? 'proxy' : source}];
  tb.set(routeData);
  tb.go('routing');
  check('route ' + source, body().includes('>' + label + '<') && (source === 'billed' || !body().includes('>LiteLLM<')));
}
tb.set(baseData());
for (const v of ['recon', 'opscost', 'fleet', 'modelcmp', 'routingrec', 'runway', 'overview', 'budgets', 'sessions', 'intelligence', 'gateways', 'routing', 'logos', 'prefs']) {
  let ok = true, err = null;
  try { tb.go(v); } catch (e) { ok = false; err = e; }
  check('view "' + v + '" renders', ok);
  if (err) console.log('   error: ' + (err && err.stack || err));
}
for (const v of ['recon', 'opscost', 'fleet', 'modelcmp', 'routingrec', 'runway']) {
  tb.go(v);
  check('view "' + v + '" produced body', body().length > 200);
  noBadTokens(v);
}
check('page title follows view', el('pagetitle').textContent === 'Runway');

// 2. Regression: pre-existing views still render.
tb.go('overview');
check('overview intact', body().indexOf('Tokens burned') !== -1);
check('overview: model provenance badges', body().indexOf('list rate · measured mix') !== -1 && body().indexOf('unpriced · assumed mix') !== -1);
check('overview: unpriced noted on billed KPI', body().indexOf('· $1.00 unpriced') !== -1);
check('overview: unpriced tag styled as estimate', body().indexOf('prov-tag prov-est') !== -1);

// 3. Reconciliation center.
const unmatched = mkRange({ unmatchedSpend: 1.23, coveragePct: 72 });
const withUnmatched = baseData();
withUnmatched.ranges['1 Week'] = unmatched;
tb.set(withUnmatched);
tb.go('recon');
check('recon: residual chart present', body().indexOf('Residual over time') !== -1);
check('recon: auto flags present', body().indexOf('Auto flags') !== -1);
check('recon: unmatched flag fired', body().indexOf('Unmatched spend $1.23') !== -1);
check('recon: app residual relabeled', body().indexOf('App residual (unmatched)') !== -1);
check('recon: quality shown', body().indexOf('Attribution quality') !== -1);
check('recon: attribution coverage from app residual', body().indexOf('69.3%') !== -1);
check('recon: pricing coverage KPI', body().indexOf('Pricing coverage') !== -1 && body().indexOf('72.0%') !== -1);
check('recon: unpriced KPI note', body().indexOf('$1.00 unpriced') !== -1);
check('recon: unpriced flag fired', body().indexOf('$1.00 on models without rates is excluded from savings') !== -1);
check('recon: estimate basis card', body().indexOf('Estimate basis') !== -1);
check('recon: estimate basis measured', body().indexOf('measured requests') !== -1);
check('recon: estimate basis no-clamp disclosure', body().indexOf('none applied — signed premiums preserved') !== -1);
check('recon: freshness shown', body().indexOf('Feed freshness') !== -1);
check('recon: freshness label', /\d+s ago/.test(body().slice(body().indexOf('Feed freshness'))));
check('recon: low coverage flagged', body().indexOf('Attribution coverage 69.3%') !== -1);
check('recon: app residual row', body().indexOf('App residual') !== -1);
check('recon: model residual row', body().indexOf('Model residual') !== -1);
check('recon: residual math (4.00 - 3.00 - 1.00 = 0)', body().indexOf('$1.00') !== -1);

// 3b. 1 Day reconciliation uses UTC hourly buckets and the unallocated residual.
const hourlyRange = mkRange({ unmatchedSpend: 0, coveragePct: 100, coveredSpend: 4.0, unpricedSpend: 0 });
hourlyRange.hourly = [];
for (let h = 0; h < 24; h++) {
  hourlyRange.hourly.push(dailyEntry(String(h).padStart(2, '0') + ':00', h % 3 === 0 ? 0.2 : 0, 40, 30, 10));
}
hourlyRange.hourlyUnallocated = {
  tokens: 1200, proxyTokens: 1000, localTokens: 200, spend: 0.3, requests: 1,
  allocatedTokens: 960, allocatedProxyTokens: 720, allocatedLocalTokens: 240,
  allocatedSpend: 3.7, allocatedRequests: 7, timezone: 'UTC', day: '2025-12-19',
};
const hourlyData = baseData();
hourlyData.ranges['1 Day'] = hourlyRange;
tb.set(hourlyData);
tb.setPeriod('1 Day');
tb.go('overview');
check('1d overview: hourly buckets drive the chart', body().indexOf('12:00') !== -1 && body().indexOf('16:00') !== -1 && body().indexOf('2025-12-') === -1);
check('1d overview: UTC label disclosed', body().indexOf('UTC hours') !== -1);
check('1d overview: unallocated residual chip', body().indexOf('unallocated $0.30 · 1.2k tok') !== -1);
check('1d overview: no Invalid Date', body().indexOf('Invalid Date') === -1);
tb.go('recon');
check('1d recon: UTC hours legend', body().indexOf('UTC hours') !== -1);
check('1d recon: unallocated note carried into recon', body().indexOf('unallocated $0.30 · 1.2k tok') !== -1);
tb.set(baseData());
tb.setPeriod('1 Week');
tb.go('recon');

// 4. Session cost.
tb.go('opscost');
check('opscost: per-request math', body().indexOf('$1.25') !== -1); // 2.5 / 2
check('opscost: session listed', body().indexOf('Build feature') !== -1);
check('opscost: share pct', body().indexOf('62.5%') !== -1);       // 2.5 / 4.0
const noOps = baseData();
delete noOps.operations;
tb.set(noOps);
tb.go('opscost');
check('opscost: graceful without feed', body().indexOf('Operations feed not connected yet') !== -1);
noBadTokens('opscost-noops');

// 5. Live fleet + runaway signals.
tb.set(baseData());
tb.go('fleet');
check('fleet: throughput KPI', body().indexOf('Fleet throughput') !== -1);
check('fleet: app listed', body().indexOf('Codex') !== -1);
tb.set(Object.assign(baseData(), {}));
const tpmOver = baseData();
tpmOver.keyBudget.tpmLimit = 100;
tpmOver.live.tpm = 5000;
tb.set(tpmOver);
tb.go('fleet');
check('fleet: tpm runaway signal', body().indexOf('exceeds the key TPM limit') !== -1);
check('fleet: tpm over KPI', body().indexOf('OVER key TPM limit') !== -1);
const spike = baseData();
spike.live.perHour = 1.0;
spike.live.fivePerHour = 3.5;
tb.set(spike);
tb.go('fleet');
check('fleet: spend spike signal', body().indexOf('Spend spiking') !== -1);
const dominated = baseData();
dominated.liveApps = [{ name: 'Codex', tokens: 100, spend: 0.2, tokPerSec: 90 },
                      { name: 'Claude', tokens: 10, spend: 0.01, tokPerSec: 10 }];
tb.set(dominated);
tb.go('fleet');
check('fleet: runaway share signal', body().indexOf('is driving 90% of live fleet throughput') !== -1);
const quiet = baseData();
quiet.live.offline = true;
tb.set(quiet);
tb.go('fleet');
check('fleet: quiet info signal', body().indexOf('Fleet quiet') !== -1);

// 6. Model comparison.
tb.set(baseData());
tb.go('modelcmp');
check('modelcmp: latency rendered', body().indexOf('812 ms') !== -1);
check('modelcmp: p95 rendered', body().indexOf('2,100 ms'.replace(',', '')) !== -1 || body().indexOf('2100 ms') !== -1);
check('modelcmp: cache pct rendered', body().indexOf('72%') !== -1);
check('modelcmp: cheapest identified', body().indexOf('haiku-s') !== -1);
check('modelcmp: per-1M math', body().indexOf('$60.00') !== -1); // 3.0 / 50000 * 1e6
const noLat = baseData();
delete noLat.operations;
tb.set(noLat);
tb.go('modelcmp');
check('modelcmp: falls back to period rollup', body().indexOf('period rollup') !== -1);
noBadTokens('modelcmp-nolat');

// 7. Routing advisor.
tb.set(baseData());
tb.go('routingrec');
check('routing: advisory banner', body().indexOf('Advisory only') !== -1);
check('routing: recommendation fired', body().indexOf('gpt-x') !== -1);
check('routing: floor alternative named', body().indexOf('haiku-s') !== -1);
check('routing: selected range only', body().includes('id="shift4"'));
for(const patch of [{costSource:'local'},{costSource:'estimated'},{isResidual:true},{billedSpend:null}]){
 const filtered=baseData();
 filtered.ranges['1 Week']=mkRange();
 Object.assign(filtered.ranges['1 Week'].models[0],patch);
 tb.set(filtered);tb.go('routingrec');
 check('routing excludes '+JSON.stringify(patch),!body().includes('id="shift4"'));
}
const single = baseData();
single.operations.models = [single.operations.models[0]];
single.ranges['1 Week'] = mkRange({ models: mkRange().models.slice(0, 1) });
tb.set(single);
tb.go('routingrec');
check('routing: single-model message', body().indexOf('need at least two') !== -1);
function money2(v) {
  if (!isFinite(v) || v <= 0) return '$0.00';
  if (v >= 1000) return '$' + v.toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
  return '$' + v.toFixed(2);
}

// 8. Runway.
tb.set(baseData());
tb.go('runway');
// burn = 4.00/4d = 1.00/day, remaining = 5.00 -> 5.0 days
check('runway: runway math', body().indexOf('5.0 days') !== -1);
check('runway: team budget shown', body().indexOf('Team budget') !== -1);
check('runway: team spend', body().indexOf('$3.00 / $20.00') !== -1);
check('runway: monthly outlook', body().indexOf('Monthly outlook') !== -1);
const over = baseData();
over.keyBudget.spend = 10; // == maxBudget -> 100%
tb.set(over);
tb.go('runway');
check('runway: exhausted flag color', body().indexOf('#fb7185') !== -1);
const noKb = baseData();
delete noKb.keyBudget;
tb.set(noKb);
tb.go('runway');
check('runway: empty state without budget', body().indexOf('No key or team budget configured') !== -1);

// 9. Escaping of untrusted names. (Entity needles built from char codes so the
// assertion source never contains the entity itself.)
const AMP = String.fromCharCode(38);
const xss = baseData();
xss.ranges['1 Week'].models[0].name = '<img src=x onerror=alert(1)>';
xss.operations.models[0].name = '<img src=x onerror=alert(1)>';
tb.set(xss);
tb.go('modelcmp');
check('xss escaped in modelcmp', body().indexOf('<img') === -1 && body().indexOf(AMP + 'lt;img') !== -1);
tb.go('recon');
check('xss escaped in recon', body().indexOf('<img src=x') === -1 && body().indexOf(AMP + 'lt;img src=x') !== -1);
const xss2 = baseData();
xss2.operations.sessions[0].name = '<script>alert(1)</script>';
tb.set(xss2);
tb.go('opscost');
check('xss escaped in opscost', body().indexOf('<script>') === -1 && body().indexOf(AMP + 'lt;script') !== -1);

// 10. Helpers.
const srt = tb.sorted([{ name: 'b', spend: 2 }, { name: 'a', spend: 3 }], { key: 'spend', desc: true });
check('opsSorted by spend desc', srt[0].name === 'a');
const srtName = tb.sorted([{ name: 'b' }, { name: 'a' }], { key: 'name', desc: false });
check('opsSorted by name asc', srtName[0].name === 'a');
const f1 = tb.fresh();
check('opsFresh fresh', f1.ok === true && /^\d+s ago$/.test(f1.label));
const stale = tb.fresh();
check('opsFresh reads live epoch', typeof stale.age === 'number');

// 11. Sort delegation via named operations click handler.
const named = baseData();
named.operations.sessions = [
  { name: 'gamma', tokens: 10, spend: 0.2, requests: 1 },
  { name: 'beta', tokens: 20, spend: 0.8, requests: 2 },
];
tb.set(named);
tb.go('opscost');
check('default sort by spend desc', body().indexOf('beta') < body().indexOf('gamma'));
const opsClick = docListeners.find(l => l[0] === 'click' && l[1].name === 'opsClickHandler');
check('opsClickHandler registered', !!opsClick);
if (opsClick) {
  const th = { hasAttribute: a => a === 'data-ocss', getAttribute: a => (a === 'data-ocss' ? 'name' : null) };
  const ev = { target: { closest: sel => (sel.indexOf('data-ocss') >= 0 || sel.indexOf('data-ocsm') >= 0 ? th : null) } };
  opsClick[1](ev);
  let rowsHtml = body().slice(body().indexOf('<tbody>'));
  check('sort by name desc applied', rowsHtml.indexOf('gamma') < rowsHtml.indexOf('beta'));
  opsClick[1](ev);
  rowsHtml = body().slice(body().indexOf('<tbody>'));
  check('sort toggled to asc', rowsHtml.indexOf('beta') < rowsHtml.indexOf('gamma'));
}

console.log('\n' + pass + ' passed, ' + fail + ' failed');
process.exit(fail ? 1 : 0);
