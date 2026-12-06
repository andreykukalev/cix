'use strict';
// Watchdog (ADR-0033): the live engine only sells BTC and ETH, half once the mid has stayed the owner's fall below the peak
// since their last buy, the rest at one and a half times that fall, never the share the owner keeps and never both stops at
// once (ADR-0034). This file builds the owner's settings (a guard-settings request the engine takes,
// src/Cix.Engine/Guard/GuardSettingsService.cs) and the Watchdog view the page shows: the engine status's guard part, the
// buy-back signal, and the guard's sales and events from the journal. Pure functions: tested on their own.

const { RequestError } = require('./requests');
const { engineTextRu } = require('./engineText');

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const REQUEST_TYPE = 'guard-settings';
const MIN_PERCENT = 2;
const MAX_PERCENT = 20;
const MAX_KEEP_PERCENT = 50;

/**
 * A number the engine wrote (as a string, CLAUDE.md rule 7), or null. Unlike the amounts summarize.js passes through as
 * strings, the Watchdog view's are numbers: the page works with them (the distance to a stop, a new fall's stops), and BTC and
 * ETH sizes and prices are well within a double's exact digits.
 */
function num(value) {
  if (value === null || value === undefined || value === '') return null;
  const n = Number(value);
  return Number.isFinite(n) ? n : null;
}

/** A percentage from the page as tenths of a percent, or a RequestError: within min to max, to one decimal place. */
function tenthsOf(value, name, min, max) {
  const text = typeof value === 'string' ? value.trim() : null;
  const percent = text === null ? value : text === '' ? NaN : Number(text);
  if (typeof percent !== 'number' || !Number.isFinite(percent)) throw new RequestError(`${name} must be a number.`);
  const tenths = Math.round(percent * 10);
  if (Math.abs(percent * 10 - tenths) > 1e-6) throw new RequestError(`${name} goes to one decimal place, like 7.5.`);
  if (tenths < min * 10 || tenths > max * 10) throw new RequestError(`${name} must be from ${min} to ${max}.`);
  return tenths;
}

const given = (value) => value !== undefined && value !== null && value !== '';

/**
 * The request document for new Watchdog settings, or a RequestError saying what is wrong.
 * @param {object} body id (a fresh UUID per dialog), dropPercent (2 to 20, to 0.1) and keepPercent (the share never sold, 0 to
 *   50, to 0.1; ADR-0034), either or both, and confirmLive.
 * @param {number} now Milliseconds since the epoch: the request's time is the server's.
 */
function guardRequestDocument(body, now) {
  if (!body || typeof body !== 'object' || Array.isArray(body)) throw new RequestError('The request must be a JSON object.');
  const { id } = body;
  if (typeof id !== 'string' || !UUID.test(id)) throw new RequestError('id must be a UUID.');
  if (body.confirmLive !== true) throw new RequestError('Confirm that this changes real-money selling.');
  if (!given(body.dropPercent) && !given(body.keepPercent)) throw new RequestError('Give dropPercent, keepPercent or both.');
  const at = new Date(now).toISOString();
  const doc = {
    id: id.toLowerCase(),
    day: at.slice(0, 10),
    createdAt: at,
    type: REQUEST_TYPE,
    requestedBy: 'owner', // a role, never the account's name or email
    tradingMode: 'live',
    status: 'new',
  };
  // Strings, as every number in the database: 7.5 -> "0.075".
  if (given(body.dropPercent)) doc.dropFraction = String(tenthsOf(body.dropPercent, 'dropPercent', MIN_PERCENT, MAX_PERCENT) / 1000);
  if (given(body.keepPercent)) doc.keepFraction = String(tenthsOf(body.keepPercent, 'keepPercent', 0, MAX_KEEP_PERCENT) / 1000);
  return doc;
}

/** A setting request as the page follows it. */
function guardRequestItem(doc) {
  const events = Array.isArray(doc.events) ? doc.events : [];
  const last = events[events.length - 1] ?? {};
  return {
    id: doc.id,
    day: doc.day ?? null,
    createdAt: doc.createdAt ?? null,
    dropFraction: num(doc.dropFraction),
    keepFraction: num(doc.keepFraction),
    status: doc.status ?? 'new',
    detail: last.detail ?? null,
    detailRu: engineTextRu(last.detail),
    updatedAt: doc.updatedAt ?? null,
  };
}

/** The guard's sales (each protective exit's end) and its own events (armed, re-armed, disarmed, the fall set), newest first. */
function guardEvents(entries) {
  const events = [];
  for (const e of entries) {
    const d = e.data ?? {};
    if (e.kind === 'protective-exit') {
      events.push({
        at: e.at, kind: 'sale', symbol: d.symbol ?? null, outcome: d.outcome ?? null,
        sold: num(d.soldSize), soldQuote: num(d.soldQuote), averagePrice: num(d.averagePrice), stop: num(d.stop),
        triggerPrice: num(d.triggerPrice), tries: num(d.tries),
      });
    } else if (e.kind === 'guard') {
      events.push({
        at: e.at, kind: d.event ?? 'guard', symbol: d.symbol ?? null, held: num(d.held), peak: num(d.peak),
        firstStop: num(d.firstStop), secondStop: num(d.secondStop), dropFraction: num(d.dropFraction), dropBefore: num(d.dropBefore),
        keepFraction: num(d.keepFraction), keepBefore: num(d.keepBefore), sold: num(d.sold), low: num(d.low), price: num(d.price),
        summary: e.summary ?? null,
      });
    }
  }
  return events.sort((a, b) => (Date.parse(b.at) || 0) - (Date.parse(a.at) || 0));
}

/**
 * The Watchdog view: the fall that sells and the share never sold, each guarded coin held (its mid, peak, both stops, which
 * half sells next, what is kept, and whether a stop is armed), the coins held without a price to guard them, exits under way
 * or blocked, the buy-back signal for coins the guard sold, and the guard's sales and events. Null when the engine status has
 * no guard part (an engine from before it, or none yet).
 */
function guardView(status, entries) {
  const g = status?.guard;
  if (!g) return null;
  const protection = status.protection ?? {};
  return {
    dropFraction: num(g.dropFraction),
    secondStopFactor: num(g.secondStopFactor) ?? 1.5,
    confirmForSeconds: num(g.confirmForSeconds) ?? 0,
    keepFraction: num(g.keepFraction) ?? 0, // an engine from before ADR-0034 keeps nothing
    stageGapSeconds: num(g.stageGapSeconds) ?? 0,
    rebuyCalmSeconds: num(g.rebuyCalmSeconds) ?? 0,
    rebuyRise: num(g.rebuyRise) ?? 0,
    setBy: g.setBy ?? null,
    setAt: g.setAt ?? null,
    refreshedAt: g.refreshedAt ?? null,
    symbols: Array.isArray(g.symbols) ? g.symbols : [],
    waiting: Array.isArray(g.waiting) ? g.waiting : [],
    coins: (Array.isArray(g.coins) ? g.coins : []).map((c) => ({
      symbol: c.symbol, held: num(c.held), mid: num(c.mid), peak: num(c.peak), peakAt: c.peakAt ?? null, armedAt: c.armedAt ?? null,
      stage: num(c.stage) ?? 0, stop: num(c.stop), firstStop: num(c.firstStop), secondStop: num(c.secondStop),
      belowSince: c.belowSince ?? null, armed: c.armed === true || c.armed === 'true', kept: num(c.kept) ?? 0,
      restNotBefore: c.restNotBefore ?? null,
    })),
    rebuy: (Array.isArray(g.rebuy) ? g.rebuy : []).map((r) => ({
      symbol: r.symbol, sold: num(r.sold), soldAt: r.soldAt ?? null, low: num(r.low), lowAt: r.lowAt ?? null,
      calmUntil: r.calmUntil ?? null, signalPrice: num(r.signalPrice), signal: r.signal === true || r.signal === 'true',
      signalAt: r.signalAt ?? null, mid: num(r.mid),
    })),
    exiting: Array.isArray(protection.exiting) ? protection.exiting : [],
    blocked: (protection.blocked ?? []).map((b) => ({ symbol: b.symbol, since: b.since ?? null, problem: b.problem ?? null })),
    events: guardEvents(entries).slice(0, 50),
  };
}

module.exports = { guardRequestDocument, guardRequestItem, guardView, REQUEST_TYPE };
