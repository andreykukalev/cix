'use strict';
// CIX dashboard: reads /api/dashboard and /api/journal for the crypto engine (the only one since ADR-0028) and renders them.
// Since ADR-0033 the engine is Watchdog: it only sells BTC and ETH at a fall from the peak since the owner's last buy, and the
// page shows its coins, stops and sales; its one write is the fall that sells (a guard-settings request, confirmed first).
// The whole site is the owner's (ADR-0014): the platform sends anyone else to sign in, and the API answers only the confirmed
// owner. Every value is written with textContent, never as HTML, so journal text can't inject markup. view.js holds the logic.
// Every word goes through i18n.js (t): the language switch re-renders the whole page in Russian or English at once.

const REFRESH_MS = 30_000;
const POLL_MS = 3_000;
const V = window.CixView;
const I = window.CixI18n;
const t = I.t;
const state = { mode: 'live', cryptoTab: 'overview', stocksTab: 'stocks', lang: 'ru', journal: null, viewer: { signedIn: false, name: null }, view: null, signedOut: false, timer: null, tab: 'overview' };
const SIGN_IN = '/.auth/login/aad?post_login_redirect_uri=/';

function el(tag, props = {}, ...children) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(props)) {
    if (value === undefined || value === null) continue;
    if (key === 'class') node.className = value;
    else if (key === 'text') node.textContent = value;
    else node.setAttribute(key, value);
  }
  for (const child of children.flat(Infinity)) { // nested lists too: a cell can hold a chip and an optional [' ', badge]
    if (child === null || child === undefined) continue;
    node.append(child instanceof Node ? child : document.createTextNode(String(child)));
  }
  return node;
}

function ms(iso) {
  const at = Date.parse(iso ?? '');
  return Number.isFinite(at) ? at : null;
}

/** How long since a time, without "ago": 5 min. */
function since(iso) {
  const at = ms(iso);
  if (at === null) return '–';
  const s = Math.max(0, Math.round((Date.now() - at) / 1000));
  if (s < 60) return t('{n}s', { n: s });
  if (s < 3600) return t('{n} min', { n: Math.round(s / 60) });
  if (s < 86400) return t('{n} h', { n: Math.round(s / 3600) });
  return t('{n} d', { n: Math.round(s / 86400) });
}

function ago(iso) {
  const at = ms(iso);
  if (at === null) return '–';
  if (at > Date.now()) return t('just now');
  return t('{time} ago', { time: since(iso) });
}

function timeOf(iso) {
  return new Date(iso).toLocaleTimeString(I.locale());
}

function when(iso) {
  const at = ms(iso);
  if (at === null) return el('span', { class: 'muted', text: '–' });
  const d = new Date(at);
  const sameDay = d.toDateString() === new Date().toDateString();
  const text = sameDay ? d.toLocaleTimeString(I.locale()) : d.toLocaleString(I.locale());
  return el('time', { datetime: d.toISOString(), title: `${d.toISOString()} (${ago(iso)})`, text });
}

/** A time as text, for inside a sentence: the time alone today, the date and time on another day. */
function whenText(iso) {
  const at = ms(iso);
  if (at === null) return '–';
  const d = new Date(at);
  const opts = { hour: '2-digit', minute: '2-digit' };
  return d.toDateString() === new Date().toDateString()
    ? d.toLocaleTimeString(I.locale(), opts)
    : d.toLocaleString(I.locale(), { day: 'numeric', month: 'short', ...opts });
}

function shortId(id) {
  if (!id) return el('span', { class: 'muted', text: '–' });
  const isGuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$|^[0-9a-f]{32}$/i.test(id); // readable ids show in full
  return el('span', { class: 'mono', title: id, text: isGuid ? `${id.slice(0, 8)}…` : id });
}

function amount(value, digits = 2) {
  if (value === null || value === undefined || value === '') return '–';
  const n = Number(value);
  if (!Number.isFinite(n)) return String(value);
  return n.toLocaleString(undefined, { minimumFractionDigits: digits, maximumFractionDigits: Math.max(digits, 8) });
}

/** A price or level as the engine wrote it, a long one shortened (view.js), the exact value a hover away. */
function price(value) {
  const p = V.price(value);
  return p.title ? el('span', { title: p.title, text: p.text }) : p.text;
}

/** An engine name in words (view.js), the name itself on hover. */
function named(n) {
  return el('span', { title: n.title, text: n.text });
}

function money(value, currency) {
  return value === null || value === undefined ? '–' : `${amount(value)} ${currency ?? ''}`.trim();
}

/** Fills a table's body. Each cell carries its column's heading (data-label), which small screens show on the card. */
function rows(tableId, items, render, emptyText) {
  const body = document.querySelector(`#${tableId} tbody`);
  const headings = [...document.querySelectorAll(`#${tableId} thead th`)].filter((th) => !th.hidden).map((th) => th.textContent.trim());
  const labelled = (cell, i) => {
    const node = cell instanceof Node && cell.tagName === 'TD' ? cell : el('td', {}, cell);
    if (headings[i]) node.dataset.label = headings[i];
    return node;
  };
  body.replaceChildren(...(items.length
    ? items.map((item) => el('tr', {}, render(item).map(labelled)))
    : [el('tr', { class: 'empty' }, el('td', { colspan: String(headings.length || 1), text: emptyText }))]));
}

function td(content, cls) {
  return el('td', { class: cls }, content);
}

/**
 * Text that comes in English and maybe Russian, in the content language (V.pick), as a span marked with its language.
 * Text the dashboard has no Russian for is shown in English. Shown in Russian, the English stays a hover away, so a
 * translation can always be checked against the original (the analyst writes both).
 */
function says(en, ru, cls) {
  const p = V.pick(en, ru, state.lang);
  return el('span', { class: cls, lang: p.lang, title: p.lang === 'ru' && en ? `EN: ${en}` : null, text: p.text ?? '' });
}

/** The engine's sentence in the page's language: its Russian from the API when it sent one, else the page's own (t). */
function engineSays(en, ru) {
  return state.lang === 'ru' && typeof ru === 'string' && ru.trim() ? ru : t(en);
}

function tile(id, tone, value, sub) {
  const node = document.getElementById(id);
  node.className = `tile ${tone ?? ''}`;
  node.querySelector('.value').textContent = value;
  node.querySelector('.sub').replaceChildren(...[sub].flat().filter(Boolean).map((s) => (s instanceof Node ? s : document.createTextNode(s))));
}

function figure(label, value, cls) {
  return el('div', { class: 'figure' }, el('span', { class: 'label', text: label }), el('span', { class: `amount ${cls ?? ''}`, text: value }));
}

function signed(value) {
  const n = Number(value);
  return Number.isFinite(n) && n !== 0 ? (n > 0 ? 'pos' : 'neg') : '';
}

function renderTiles(view) {
  const e = view.engine;
  const engineTone = { running: 'ok', stale: 'bad', unknown: 'warn' }[e.state];
  tile('tile-engine', engineTone, t({ running: 'Running', stale: 'Not responding', unknown: 'Unknown' }[e.state] ?? 'Unknown'),
    e.heartbeatAt ? t('heartbeat {ago}', { ago: ago(e.heartbeatAt) }) : t('no status record yet'));

  const quoteAge = ms(e.oldestQuoteAt) === null ? null : (Date.now() - ms(e.oldestQuoteAt)) / 1000;
  tile('tile-data', quoteAge === null ? 'warn' : quoteAge > 120 ? 'bad' : 'ok', quoteAge === null ? '–' : quoteAge > 120 ? t('Stale') : t('Fresh'),
    [e.oldestQuoteAt ? t('oldest price {ago}', { ago: ago(e.oldestQuoteAt) }) : t('no prices yet'), e.unquotedSymbols?.length ? ` · ${t('none for {coins}', { coins: e.unquotedSymbols.join(', ') })}` : '']);

  const s = view.sync;
  const syncAge = ms(s.exchange) === null ? null : (Date.now() - ms(s.exchange)) / 1000;
  tile('tile-sync', s.reconcileProblem ? 'bad' : syncAge === null ? 'warn' : syncAge > 600 ? 'warn' : 'ok',
    s.exchange ? ago(s.exchange) : '–',
    s.reconcileProblem ? says(s.reconcileProblem, s.reconcileProblemRu) : t('portfolio checked against the exchange'));

  const db = V.monitors(view, Date.now(), ago).database;
  tile('tile-database', db.tone, db.value, db.sub.map((line) => el('span', { class: 'line', text: line })));
}

function renderPortfolio(view) {
  const p = view.portfolio;
  document.getElementById('valued-at').textContent = p.valuedAt ? t('valued {ago}', { ago: ago(p.valuedAt) }) : t('not valued yet');
  document.getElementById('figures').replaceChildren(
    figure(t('Equity'), money(p.equity, p.currency)),
    figure(t('Cash'), money(p.cash, p.currency)),
    figure(t('In coins'), money(p.exposure, p.currency)),
    figure(t('P&L today'), money(p.pnlToday, p.currency), signed(p.pnlToday)),
  );
  rows('holdings', p.holdings ?? [], (h) => [h.symbol, td(money(h.valueQuote, p.currency), 'num')], t('Nothing held.'));
}

function renderTables(view) {
  rows('problems', view.problems, (p) => [when(p.at), t(p.source), t(p.kind), td(says(p.message, p.messageRu), 'why')], t('Nothing went wrong in the last 48 hours.'));
  if (!state.journal) renderActivity(view.activity, t('No journal entries in the last 48 hours.'));
  rows('state', view.stateDocuments, (s) => [el('span', { class: 'mono', text: s.id }), s.type ?? '–', when(s.updatedAt), td(s.about ? t(s.about) : '', 'why')],
    t('No state documents.'));
}
function renderActivity(entries, emptyText) {
  rows('activity', entries, (e) => [when(e.at), e.kind, e.actor, shortId(e.runId), td(e.summary, 'why'), shortId(e.id)], emptyText);
}

function banner(text, bad, link) {
  const node = document.getElementById('banner');
  node.hidden = !text;
  node.replaceChildren(...(text ? [text] : []), ...(link ? [' ', el('a', { href: link.href, text: link.text })] : []));
  node.className = `banner ${bad ? 'bad' : ''}`;
}

/** The sign-in has ended (the platform answers with a redirect to Microsoft's sign-in, which fetch doesn't follow). */
class SignedOut extends Error {
  constructor() { super(t('Your sign-in has ended.')); }
}

/** A call to the dashboard's own API. Redirects aren't followed: one means the session is over. */
async function api(url, options = {}) {
  const response = await fetch(url, { ...options, redirect: 'manual', credentials: 'same-origin', headers: { accept: 'application/json', ...options.headers } });
  if (response.type === 'opaqueredirect' || response.status === 401) throw new SignedOut();
  return response;
}

async function getJson(url) {
  const response = await api(url);
  const body = await response.json().catch(() => ({}));
  if (response.status === 403) throw new Error(body.error ? t(body.error) : t("This account isn't the dashboard's confirmed owner (run setup-dashboard-requests.ps1 again)."));
  if (!response.ok) throw new Error(body.error ? t(body.error) : t('The dashboard API answered {status}.', { status: response.status }));
  return body;
}

/** The session is over: stop reading, and take the figures off the screen rather than leave them up as if current. */
function signedOut() {
  state.signedOut = true;
  clearInterval(state.timer);
  document.getElementById('guard-dialog').close();
  for (const node of document.querySelectorAll('main > :not(#banner), .tabs')) node.hidden = true;
  // Back to the same tab after signing in: the hash is one of TABS or STOCKS_TABS, set by setTab.
  banner(t('Your sign-in has ended.'), true, { href: `${SIGN_IN}${encodeURIComponent(location.hash)}`, text: t('Sign in again') });
  document.getElementById('updated').textContent = t('Signed out');
}

async function refresh() {
  if (state.signedOut) return;
  // Stocks is a mode of its own (the switch's second button): it reads the stocks advice alone, none of the crypto engine's.
  if (state.tab === 'stocks') { await refreshStocks(); return; }
  try {
    const view = await getJson(`/api/dashboard?mode=${encodeURIComponent(state.mode)}`);
    if (view.mode !== state.mode) return; // the mode changed while this was loading
    state.view = view;
    state.loadError = null;
    if (state.tab !== 'stocks') renderDashboard(view); // Stocks opened while this loaded: leaving it renders it
  } catch (error) {
    if (error instanceof SignedOut) { signedOut(); return; }
    state.loadError = error.message;
    if (state.tab === 'stocks') return;
    banner(t("Couldn't load the dashboard: {error}", { error: error.message }), true);
    document.getElementById('updated').textContent = t('Update failed');
  }
}

/** Everything /api/dashboard feeds, in the page's language: after each refresh, and again when the language changes. */
function renderDashboard(view) {
  renderTiles(view);
  renderGuard(view);
  renderPortfolio(view);
  renderTables(view);
  const readErrors = view.problems.filter((p) => p.kind === 'read');
  banner(view.engine.state === 'stale'
    ? t("The engine hasn't reported for {time}: it may be stopped, or unable to reach the database.", { time: since(view.engine.heartbeatAt) })
    : readErrors.length ? readErrors.map((p) => V.pick(p.message, p.messageRu, state.lang).text).join(' ') : null, view.engine.state === 'stale');
  document.getElementById('updated').textContent = t('Updated {time}', { time: timeOf(view.generatedAt) });
}

// --- Who is signed in, and where the owner's requests stand --------------------------------------------------------------------

async function loadViewer() {
  try {
    const response = await fetch('/.auth/me', { headers: { accept: 'application/json' }, redirect: 'manual' });
    state.viewer = V.viewer(response.ok ? await response.json() : null);
  } catch {
    state.viewer = V.viewer(null);
  }
  renderViewer();
}

function renderViewer() {
  document.getElementById('who').textContent = state.viewer.signedIn ? state.viewer.name ?? t('Signed in') : '';
}


// The line under the header that follows a request. Its close button hides it until the line says something new.
let dismissedStatus = null;

function requestStatus(text, tone, english) {
  const node = document.getElementById('request-status');
  node.hidden = !text || text === dismissedStatus;
  if (text !== dismissedStatus) dismissedStatus = null;
  node.querySelector('.request-status-text').textContent = text ?? '';
  if (english) node.title = `EN: ${english}`; else node.removeAttribute('title');
  node.className = `request-status ${tone ?? ''}`;
}

document.getElementById('request-status-close').addEventListener('click', () => {
  const node = document.getElementById('request-status');
  dismissedStatus = node.querySelector('.request-status-text').textContent;
  node.hidden = true;
});

// --- Watchdog (ADR-0033): the guarded coins, their stops and sales, and the owner's fall that sells -------------------------

/** A fraction as a percentage: 0.075 -> "7.5%". */
function fallPercent(fraction, digits = 1) {
  return fraction === null || fraction === undefined || !Number.isFinite(fraction) ? '–' : `${Number((fraction * 100).toFixed(digits))}%`;
}

const GUARD_EVENTS = {
  sale: 'Sale', armed: 'Armed', 're-armed': 'Re-armed after a buy', disarmed: 'No longer held', 'drop-set': 'Fall changed',
  'leftovers-cancelled': 'Old orders cancelled', 'keep-set': 'Kept share changed', 'rebuy-signal': 'Buy-back signal', 'rebuy-done': 'Bought back',
};
const SALE_OUTCOMES = {
  exited: 'done', recovered: 'the price came back above the stop', notconfirmed: 'not confirmed: the price was back above the stop',
  stopped: 'stopped with the engine', leaselost: 'stopped: another engine took over', nostop: 'nothing to sell',
};

/** One coin's state in words: selling, blocked, below the stop (and for how long), or how far above it. */
function coinState(c, g) {
  if (g.exiting.includes(c.symbol)) return el('span', { class: 'badge bad', text: t('Selling now') });
  const blocked = g.blocked.find((b) => b.symbol === c.symbol);
  if (blocked) return el('span', { class: 'badge bad', text: t('Sale blocked: {problem}', { problem: blocked.problem ?? '–' }) });
  if (c.stop === null || c.mid === null) return el('span', { class: 'muted', text: t('Waiting for a price') });
  if (c.armed) return el('span', { class: 'badge bad', text: t('Stop reached: sells at the next order book check') });
  if (c.stage === 1 && c.restNotBefore && (ms(c.restNotBefore) ?? 0) > Date.now()) {
    return el('span', { class: 'badge warn', text: t('Half sold; the rest may sell from {time}, if the price is still below its stop', { time: whenText(c.restNotBefore) }) });
  }
  if (c.belowSince && g.confirmForSeconds > 0) {
    return el('span', { class: 'badge warn', text: t('Below the stop for {time}; sells once that reaches {confirm} min', { time: since(c.belowSince), confirm: Math.round(g.confirmForSeconds / 60) }) });
  }
  return el('span', { class: 'muted', text: t('{distance} above the stop', { distance: fallPercent((c.mid - c.stop) / c.mid) }) });
}

/** What a sale or a guard event did, in words. */
function guardEventText(e) {
  if (e.kind === 'sale') {
    const outcome = t(SALE_OUTCOMES[e.outcome] ?? e.outcome ?? '–');
    return e.sold > 0
      ? t('{sold} sold at {price} on average; {outcome}', { sold: amount(e.sold, 0), price: amount(e.averagePrice), outcome })
      : outcome;
  }
  if (e.kind === 'drop-set') return t('from {before} to {after}', { before: fallPercent(e.dropBefore), after: fallPercent(e.dropFraction) });
  if (e.kind === 'keep-set') return t('from {before} to {after}', { before: fallPercent(e.keepBefore), after: fallPercent(e.keepFraction) });
  if (e.kind === 'rebuy-signal') {
    return t('the low {low} held and the price is {price}: buying back the {sold} sold is the backtested move', { low: amount(e.low), price: amount(e.price), sold: amount(e.sold, 0) });
  }
  if (e.kind === 'rebuy-done') return t('you bought at {price} after Watchdog sold {sold}', { price: amount(e.price), sold: amount(e.sold, 0) });
  if (e.kind === 'armed' || e.kind === 're-armed') {
    return t('peak {peak}; half sells at {first}, the rest at {second}', { peak: amount(e.peak), first: amount(e.firstStop), second: amount(e.secondStop) });
  }
  return e.summary ?? '';
}

/** Where a coin's buy-back signal stands: on, waiting for the low to hold, or waiting for the price (ADR-0034). */
function rebuyState(r, g) {
  if (r.signal) {
    return el('span', { class: 'badge ok', text: t('Signal: the low has held {days} days and the price is {rise} above it; buying back what was sold is the backtested move', {
      days: Math.round(g.rebuyCalmSeconds / 86400), rise: fallPercent(g.rebuyRise, 0) }) });
  }
  if ((ms(r.calmUntil) ?? 0) > Date.now()) {
    return el('span', { class: 'muted', text: t('Waiting: the low set {low} must hold until {until}; then a signal at {price} or higher', {
      low: whenText(r.lowAt), until: whenText(r.calmUntil), price: amount(r.signalPrice) }) });
  }
  return el('span', { class: 'muted', text: t('The low has held; a signal once the price reaches {price}', { price: amount(r.signalPrice) }) });
}

function renderGuard(view) {
  const g = view.guard;
  const alert = document.getElementById('guard-alert');
  const form = document.getElementById('guard-form');
  if (!g) {
    document.getElementById('guard-rule').textContent = t("The engine doesn't report Watchdog: it may be stopped, or an older version.");
    document.getElementById('guard-meta').textContent = '';
    alert.hidden = true;
    form.hidden = true;
    rows('guard-coins', [], () => [], t('Nothing to show.'));
    rows('guard-rebuy', [], () => [], t('Nothing to show.'));
    rows('guard-events', [], () => [], t('Nothing to show.'));
    return;
  }
  const confirm = Math.round(g.confirmForSeconds / 60);
  const gap = Math.round(g.stageGapSeconds / 60);
  document.getElementById('guard-rule').textContent = t(
    'Never sells {keep} of each coin. Of the rest, half sells once the price has stayed {drop} below the highest price since your last buy for {confirm} min, and the other half at {second}, no sooner than {gap} min after the first. It never buys and never touches your orders.',
    { keep: fallPercent(g.keepFraction), drop: fallPercent(g.dropFraction), second: fallPercent(g.dropFraction * g.secondStopFactor), confirm, gap });
  document.getElementById('guard-meta').textContent = [
    g.setAt ? t('settings changed {ago}', { ago: ago(g.setAt) }) : t('settings as configured'),
    g.refreshedAt ? t('balances checked {ago}', { ago: ago(g.refreshedAt) }) : null,
  ].filter(Boolean).join(' · ');
  const problems = [
    g.waiting.length ? t('Not guarded now, no fresh price: {coins}.', { coins: g.waiting.join(', ') }) : null,
    view.engine.state === 'stale' ? t("The engine isn't reporting: nothing is guarded while it is stopped.") : null,
  ].filter(Boolean);
  alert.hidden = problems.length === 0;
  alert.textContent = problems.join(' ');
  form.hidden = !state.viewer.signedIn;
  // An applied fall shows at once: the engine's status, written once a minute, catches up with it.
  if (state.guardApplied && (ms(g.setAt) ?? 0) >= state.guardApplied.at) state.guardApplied = null;
  const shown = state.guardApplied?.dropFraction ?? g.dropFraction;
  const kept = state.guardApplied?.keepFraction ?? g.keepFraction;
  if (state.guardApplied) {
    document.getElementById('guard-rule').textContent = t('Applied: half sells at a fall of {drop}, the rest at {second}, and {keep} is never sold. This panel shows it within a minute.',
      { drop: fallPercent(shown), second: fallPercent(shown * g.secondStopFactor), keep: fallPercent(kept) });
  }
  const input = document.getElementById('guard-drop');
  const keepInput = document.getElementById('guard-keep');
  const typing = [input, keepInput].includes(document.activeElement) || state.guardPending || state.guardEdited;
  if (!typing) {
    input.value = String(Number((shown * 100).toFixed(1)));
    keepInput.value = String(Number((kept * 100).toFixed(1)));
  }
  document.getElementById('guard-save').disabled = !!state.guardPending;

  rows('guard-coins', g.coins, (c) => [
    el('span', { class: 'chip', text: c.symbol }), td(amount(c.held, 0), 'num'), td(amount(c.mid), 'num'), td(amount(c.peak), 'num'),
    td(amount(c.firstStop), 'num'), td(amount(c.secondStop), 'num'), td(amount(c.kept, 0), 'num'), c.stage === 0 ? t('Half') : t('The rest'),
    td(coinState(c, g), 'why'),
  ], t('No BTC or ETH held: nothing to guard.'));
  rows('guard-rebuy', g.rebuy, (r) => [
    el('span', { class: 'chip', text: r.symbol }), td(amount(r.sold, 0), 'num'), td(amount(r.low), 'num'), td(amount(r.signalPrice), 'num'),
    td(rebuyState(r, g), 'why'),
  ], t('Nothing sold since your last buy: nothing to buy back.'));
  rows('guard-events', g.events, (e) => [
    when(e.at), e.symbol ?? '–',
    el('span', { class: `badge ${e.kind === 'sale' && e.sold > 0 ? 'bad' : e.kind === 'rebuy-signal' ? 'ok' : ''}`, text: t(e.kind === 'sale' && !(e.sold > 0) ? 'No sale' : GUARD_EVENTS[e.kind] ?? e.kind) }),
    td(guardEventText(e), 'why'),
  ], t('No sales or changes in the last 48 hours.'));
}

let guardChoice = null;

/** The dialog that confirms a new fall: what it means, and whether a coin is already below the new first stop. */
function openGuard() {
  const g = state.view?.guard;
  if (!g || state.guardPending) return;
  const value = Number(String(document.getElementById('guard-drop').value).replace(',', '.'));
  const keep = Number(String(document.getElementById('guard-keep').value).replace(',', '.'));
  const form = document.getElementById('guard-dialog-form');
  form.reset();
  for (const input of form.querySelectorAll('input')) input.disabled = false;
  guardChoice = { id: crypto.randomUUID(), dropPercent: value, keepPercent: keep };
  const tenths = (x) => Math.abs(x * 10 - Math.round(x * 10)) < 1e-6;
  const valid = Number.isFinite(value) && value >= 2 && value <= 20 && tenths(value) && Number.isFinite(keep) && keep >= 0 && keep <= 50 && tenths(keep);
  const confirm = Math.round(g.confirmForSeconds / 60);
  const gap = Math.round(g.stageGapSeconds / 60);
  document.getElementById('guard-summary').textContent = valid
    ? t('{keep} of each coin is never sold. Of the rest, half sells once the price has stayed {drop} below the peak for {confirm} min, the other half at {second}, no sooner than {gap} min later. Now: {now}, {nowKeep} kept.',
      { keep: fallPercent(keep / 100), drop: fallPercent(value / 100), second: fallPercent((value / 100) * g.secondStopFactor), confirm, gap,
        now: fallPercent(g.dropFraction), nowKeep: fallPercent(g.keepFraction) })
    : t('The fall must be from 2% to 20% and the kept share from 0% to 50%, to one decimal place.');
  // A smaller fall can put a coin below its new stops at once: half of what may be sold goes after the confirmation, the
  // rest no sooner than the gap after it when the price is below the second stop too.
  const under = (c, f) => valid && c.mid !== null && c.peak !== null && c.mid <= c.peak * (1 - (value / 100) * f);
  const all = g.coins.filter((c) => under(c, g.secondStopFactor)).map((c) => c.symbol);
  const half = g.coins.filter((c) => c.stage === 0 && under(c, 1) && !all.includes(c.symbol)).map((c) => c.symbol);
  const warning = document.getElementById('guard-warning');
  warning.hidden = all.length + half.length === 0;
  warning.textContent = [
    all.length ? t('{coins}: already below both new stops: half of what may be sold goes in about {confirm} min and the rest no sooner than {gap} min after it, unless the price recovers.', { coins: all.join(', '), confirm, gap }) : null,
    half.length ? t('{coins}: already below the new stop, so half of what may be sold goes in {confirm} min unless the price recovers.', { coins: half.join(', '), confirm }) : null,
  ].filter(Boolean).join(' ');
  document.getElementById('guard-error').hidden = true;
  document.getElementById('guard-send').disabled = !valid;
  document.getElementById('guard-dialog').showModal();
}

async function sendGuard(event) {
  event.preventDefault();
  const form = document.getElementById('guard-dialog-form');
  const error = document.getElementById('guard-error');
  if (!form.elements.confirmLive.checked) {
    error.textContent = t('Tick the box first: this changes when your real coins are sold.');
    error.hidden = false;
    return;
  }
  const body = { id: guardChoice.id, dropPercent: guardChoice.dropPercent, keepPercent: guardChoice.keepPercent, confirmLive: form.elements.confirmLive.checked };
  const send = document.getElementById('guard-send');
  const label = send.textContent;
  send.disabled = true;
  for (const input of form.querySelectorAll('input')) input.disabled = true; // from the first send on, a retry sends the same request
  send.textContent = t('Sending…');
  try {
    const response = await api('/api/owner/guard-requests', {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-cix-request': '1' },
      body: JSON.stringify(body),
    });
    const answer = await response.json().catch(() => ({}));
    if (!response.ok) throw new Error(answer.error ? t(answer.error) : t('The dashboard answered {status}.', { status: response.status }));
    document.getElementById('guard-dialog').close();
    state.guardEdited = false;
    trackGuard(answer.request);
  } catch (e) {
    if (e instanceof SignedOut) { signedOut(); return; }
    error.textContent = t('Not confirmed: {error} Send again to retry: it stays the same, single request.', { error: e.message });
    error.hidden = false;
    send.disabled = false;
  } finally {
    send.textContent = label;
  }
}

/** Follows a new fall until the engine has applied or refused it (it checks these requests every 10 seconds). */
function trackGuard(item) {
  state.guardPending = true;
  if (state.view) renderGuard(state.view);
  const started = Date.now();
  const label = t('Watchdog');
  requestStatus(t('{label}: sent, waiting for the engine…', { label }), 'pending');
  const timer = setInterval(async () => {
    const stop = (text, tone) => {
      clearInterval(timer);
      state.guardPending = false;
      requestStatus(text, tone);
      refresh(); // the Watchdog panel shows the new fall
    };
    if (Date.now() - started > 5 * 60_000) { stop(t('{label}: no answer after 5 minutes; the request has expired. Check the Watchdog panel and save again if needed.', { label }), 'warn'); return; }
    try {
      const response = await api(`/api/owner/guard-requests/${encodeURIComponent(item.createdAt.slice(0, 10))}/${encodeURIComponent(item.id)}?mode=${encodeURIComponent(state.mode)}`);
      if (!response.ok) return; // not readable yet, or offline for a moment
      const it = await response.json();
      if (it.status === 'new') return;
      if (it.status === 'accepted' && (it.dropFraction !== null || it.keepFraction !== null)) {
        state.guardApplied = { dropFraction: it.dropFraction ?? undefined, keepFraction: it.keepFraction ?? undefined, at: ms(it.updatedAt) ?? Date.now() };
      }
      stop(`${label}: ${t(it.status)}. ${it.detail ? engineSays(it.detail, it.detailRu) : ''}`.trim(), it.status === 'accepted' ? 'ok' : 'bad');
    } catch (error) {
      if (error instanceof SignedOut) { clearInterval(timer); signedOut(); }
    }
  }, POLL_MS);
}
async function showJournalDay(day, kind) {
  const { mode } = state;
  try {
    const entries = await getJson(`/api/journal?day=${encodeURIComponent(day)}&kind=${encodeURIComponent(kind)}&limit=200&mode=${encodeURIComponent(mode)}`);
    if (state.mode !== mode) return; // the mode changed while this was loading
    state.journal = { day, kind, entries };
    renderJournal();
  } catch (error) {
    if (error instanceof SignedOut) { signedOut(); return; }
    if (state.mode !== mode) return; // the other mode's failure
    banner(t("Couldn't load the journal: {error}", { error: error.message }), true);
  }
}

function renderJournal() {
  const { day, kind, entries } = state.journal;
  renderActivity(entries, kind ? t('No {kind} entries on {day}.', { kind, day }) : t('No entries on {day}.', { day }));
}
// --- Tabs ---------------------------------------------------------------------------------------------------------------------

// 'stocks' is the mode switch's second button (Crypto | Stocks): its panel has tabs of its own (#stocks-tabs: stocks,
// stocks-portfolio, …, STOCKS_TABS in stocks.js), and the crypto tabs hide while it shows. state.tab is 'stocks' on any of
// them, state.stocksTab says which. Crypto is the live engine, the only one since paper trading was dropped (ADR-0028).
const TABS = ['overview', 'journal'];

/** The mode switch: Stocks pressed while its panel shows, else Crypto. The crypto badges and tabs hide with Stocks. */
function renderModeSwitch() {
  const stocksShown = state.tab === 'stocks';
  const pressed = stocksShown ? 'stocks' : 'crypto';
  for (const button of document.querySelectorAll('[data-mode]')) button.setAttribute('aria-pressed', String(button.dataset.mode === pressed));
  if (!state.signedOut) {
    document.getElementById('crypto-tabs').hidden = stocksShown;
    document.getElementById('stocks-tabs').hidden = !stocksShown;
  }
  document.getElementById('mode-badge').hidden = stocksShown;
}

/** A press on the mode switch: Stocks opens its panel; Crypto goes back to the crypto tab last open. */
function pressMode(mode) {
  if (state.signedOut) return; // the sign-in banner stays: nothing loads until the owner signs in again
  if (mode === 'stocks') {
    if (state.tab !== 'stocks') { setTab(state.stocksTab); window.scrollTo({ top: 0 }); } // the Stocks tab last open
    return;
  }
  if (state.tab === 'stocks') setTab(state.cryptoTab); // loads the crypto view, which wasn't refreshed while Stocks showed
}

/** Shows one tab's panel. The tab is kept in the address (#journal, #stocks-trades), so a reload or a bookmark opens the same one. */
function setTab(tab, { focus = false } = {}) {
  // A Stocks tab (stocks.js) opens the Stocks panel; an unknown one, or Stocks' while stocks.js failed, the Overview.
  const stocksTab = typeof STOCKS_TABS !== 'undefined' && STOCKS_TABS.includes(tab) ? tab : null;
  const name = stocksTab ? 'stocks' : TABS.includes(tab) ? tab : 'overview';
  const shown = stocksTab ?? name; // the tab button and the address
  if (stocksTab) state.stocksTab = stocksTab;
  else state.cryptoTab = name;
  for (const button of document.querySelectorAll('[role="tab"]')) {
    const selected = button.dataset.tab === shown;
    button.setAttribute('aria-selected', String(selected));
    button.tabIndex = selected ? 0 : -1;
    if (selected && focus) button.focus();
  }
  if (!state.signedOut) for (const panel of document.querySelectorAll('.tab-panel')) panel.hidden = panel.id !== `panel-${name}`;
  if (location.hash !== `#${shown}`) history.replaceState(null, '', `#${shown}`);
  const changed = state.tab !== name;
  const leftStocks = changed && state.tab === 'stocks';
  state.tab = name;
  renderModeSwitch();
  if (changed && name === 'stocks' && !state.signedOut) banner(null); // the crypto engine's banner doesn't belong to stocks
  if (leftStocks) refresh(); // the crypto view wasn't refreshed while Stocks showed
  if (stocksTab) showStocksTab(stocksTab); // stocks.js: its own tabs' parts
  if (changed && name === 'stocks') refreshStocks(); // stocks.js: the stocks advisor's advice, read only (ADR-0023)
}

function setupTabs() {
  for (const list of document.querySelectorAll('[role="tablist"]')) setupTabList([...list.querySelectorAll('[role="tab"]')]);
  window.addEventListener('hashchange', () => setTab(location.hash.slice(1)));
  setTab(location.hash.slice(1));
}

/** One tab list: a click opens a tab, and the arrow keys move along the list's own tabs. */
function setupTabList(buttons) {
  for (const button of buttons) {
    button.addEventListener('click', () => { setTab(button.dataset.tab); window.scrollTo({ top: 0 }); });
    button.addEventListener('keydown', (event) => { // arrow keys move between tabs, as for any tab list
      const step = { ArrowRight: 1, ArrowLeft: -1, Home: -Infinity, End: Infinity }[event.key];
      if (step === undefined) return;
      event.preventDefault();
      const i = buttons.indexOf(button);
      const next = Number.isFinite(step) ? (i + step + buttons.length) % buttons.length : step < 0 ? 0 : buttons.length - 1;
      setTab(buttons[next].dataset.tab, { focus: true });
    });
  }
}

// --- Language ------------------------------------------------------------------------------------------------------------

/** The page's own words (index.html): each text node and title, aria-label or placeholder that has a translation, with its English. */
const statics = [];

function collectStatics() {
  const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    const key = node.nodeValue.replace(/\s+/g, ' ').trim(); // the HTML's line breaks aren't part of the words
    if (key && I.has(key)) statics.push({ node, key, lead: /^\s*/.exec(node.nodeValue)[0], trail: /\s*$/.exec(node.nodeValue)[0] });
  }
  for (const node of document.querySelectorAll('[title], [aria-label], [placeholder]')) {
    for (const attr of ['title', 'aria-label', 'placeholder']) {
      const key = node.getAttribute(attr);
      if (key && I.has(key)) statics.push({ node, attr, key });
    }
  }
  statics.push({ title: true, key: document.title });
}

function translateStatics() {
  for (const s of statics) {
    if (s.title) document.title = t(s.key);
    else if (s.attr) s.node.setAttribute(s.attr, t(s.key));
    else s.node.nodeValue = `${s.lead}${t(s.key)}${s.trail}`; // a node a render has since replaced is detached: no harm
  }
}

/**
 * The whole page in Russian or English at once: its own words, everything rendered from the last answers, and the content
 * that comes in both (summaries, news, explanations). Coin tickers, figures and the engine's technical text stay as they are.
 */
function setLang(lang) {
  state.lang = V.contentLang(lang);
  I.setLang(state.lang);
  document.documentElement.lang = state.lang;
  try { localStorage.setItem('cix-lang', state.lang); } catch { /* storage may be unavailable */ }
  for (const button of document.querySelectorAll('[data-lang]')) button.setAttribute('aria-pressed', String(button.dataset.lang === state.lang));
  translateStatics();
  renderModeBadge();
  renderViewer();
  const crypto = state.tab !== 'stocks'; // Stocks shows none of the crypto engine's banner or update time
  if (state.view && crypto) renderDashboard(state.view);
  else if (!state.signedOut && !(state.loadError && crypto)) document.getElementById('updated').textContent = t('Loading…');
  if (state.journal) renderJournal();
  if (typeof renderStocks === 'function' && (stocks.answer || stocks.error)) renderStocks(); // stocks.js failing mustn't stop the page
  if (state.signedOut) signedOut();
  else if (state.loadError && crypto) {
    banner(t("Couldn't load the dashboard: {error}", { error: state.loadError }), true);
    document.getElementById('updated').textContent = t('Update failed');
  }
}

function renderModeBadge() {
  const badge = document.getElementById('mode-badge');
  badge.textContent = t('live');
  badge.className = 'badge live';
}

document.addEventListener('DOMContentLoaded', async () => {
  try { localStorage.removeItem('cix-mode'); } catch { /* the Paper | Live choice of older versions: nothing to choose now */ }
  for (const button of document.querySelectorAll('[data-mode]')) button.addEventListener('click', () => pressMode(button.dataset.mode));
  let lang = null;
  try { lang = localStorage.getItem('cix-lang'); } catch { /* default */ }
  collectStatics(); // before anything renders: only the page's own English words
  for (const button of document.querySelectorAll('[data-lang]')) button.addEventListener('click', () => setLang(button.dataset.lang));
  setLang(lang);
  document.getElementById('refresh').addEventListener('click', refresh);
  const dayInput = document.getElementById('journal-day');
  dayInput.value = new Date().toISOString().slice(0, 10);
  document.getElementById('journal-filter').addEventListener('submit', (event) => {
    event.preventDefault();
    showJournalDay(dayInput.value, document.getElementById('journal-kind').value);
  });
  document.getElementById('journal-recent').addEventListener('click', () => {
    state.journal = null;
    refresh();
  });
  setupTabs();
  document.getElementById('guard-form').addEventListener('submit', (event) => { event.preventDefault(); openGuard(); });
  for (const id of ['guard-drop', 'guard-keep']) document.getElementById(id).addEventListener('input', () => { state.guardEdited = true; }); // a refresh keeps what the owner typed
  document.getElementById('guard-dialog-form').addEventListener('submit', sendGuard);
  document.getElementById('guard-cancel').addEventListener('click', () => document.getElementById('guard-dialog').close());
  await loadViewer();
  renderModeSwitch();
  renderModeBadge();
  if (state.tab !== 'stocks') refresh(); // Stocks has read its own already; leaving it loads the crypto view
  state.timer = setInterval(() => { if (!document.hidden) refresh(); }, REFRESH_MS);
});
