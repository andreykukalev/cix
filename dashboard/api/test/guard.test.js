'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { guardRequestDocument, guardRequestItem, guardView } = require('../src/guard');
const { RequestError } = require('../src/requests');

const ID = '0b6c2a8e-3f41-4c1d-9a7e-5d2f8b1c4e60';
const NOW = Date.parse('2026-12-05T10:00:00Z');

test('a Watchdog setting is a guard-settings request with the fall as a fraction in a string', () => {
  const doc = guardRequestDocument({ id: ID.toUpperCase(), dropPercent: 7.5, confirmLive: true }, NOW);
  assert.deepEqual(doc, {
    id: ID, day: '2026-12-05', createdAt: '2026-12-05T10:00:00.000Z', type: 'guard-settings', dropFraction: '0.075',
    requestedBy: 'owner', tradingMode: 'live', status: 'new',
  });
  assert.equal(guardRequestDocument({ id: ID, dropPercent: '5', confirmLive: true }, NOW).dropFraction, '0.05');
  assert.equal(guardRequestDocument({ id: ID, dropPercent: 20, confirmLive: true }, NOW).dropFraction, '0.2');
  assert.equal(guardRequestDocument({ id: ID, dropPercent: 2, confirmLive: true }, NOW).dropFraction, '0.02');
});

test('a Watchdog setting out of range, too precise, unconfirmed or malformed is refused', () => {
  const bad = [
    { id: ID, dropPercent: 1.9, confirmLive: true },
    { id: ID, dropPercent: 20.1, confirmLive: true },
    { id: ID, dropPercent: 7.55, confirmLive: true },
    { id: ID, dropPercent: 'ten', confirmLive: true },
    { id: ID, dropPercent: null, confirmLive: true },
    { id: ID, dropPercent: 5 },
    { id: 'nope', dropPercent: 5, confirmLive: true },
    [],
    null,
  ];
  for (const body of bad) assert.throws(() => guardRequestDocument(body, NOW), RequestError, JSON.stringify(body));
});

test('a setting request reads back with its outcome', () => {
  const item = guardRequestItem({
    id: ID, day: '2026-12-05', dropFraction: '0.05', status: 'accepted', events: [{ status: 'accepted', detail: 'Set.' }],
  });
  assert.equal(item.dropFraction, 0.05);
  assert.equal(item.status, 'accepted');
  assert.equal(item.detail, 'Set.');
});

test('the Watchdog view takes the status guard part and the guard sales from the journal', () => {
  const status = {
    guard: {
      dropFraction: '0.1', secondStopFactor: '1.5', confirmForSeconds: '180', setBy: 'owner', symbols: ['BTC-EUR', 'ETH-EUR'],
      waiting: ['ETH-EUR'],
      coins: [{ symbol: 'BTC-EUR', held: '0.002', mid: '58000', peak: '60000', stage: '0', stop: '54000', firstStop: '54000', secondStop: '51000', armed: false }],
    },
    protection: { exiting: ['BTC-EUR'], blocked: [{ symbol: 'BTC-EUR', since: '2026-12-05T09:00:00Z', problem: 'coins-reserved' }] },
  };
  const entries = [
    { at: '2026-12-05T09:00:00Z', kind: 'guard', summary: 'armed', data: { event: 'armed', symbol: 'BTC-EUR', peak: '60000', held: '0.002' } },
    { at: '2026-12-05T09:30:00Z', kind: 'protective-exit', data: { symbol: 'BTC-EUR', outcome: 'exited', soldSize: '0.001', soldQuote: '54', averagePrice: '54000' } },
    { at: '2026-12-05T09:40:00Z', kind: 'order', data: { symbol: 'BTC-EUR' } },
  ];

  const view = guardView(status, entries);

  assert.equal(view.dropFraction, 0.1);
  assert.equal(view.confirmForSeconds, 180);
  assert.deepEqual(view.waiting, ['ETH-EUR']);
  assert.deepEqual(view.coins[0], {
    symbol: 'BTC-EUR', held: 0.002, mid: 58000, peak: 60000, peakAt: null, armedAt: null, stage: 0, stop: 54000, firstStop: 54000,
    secondStop: 51000, belowSince: null, armed: false, kept: 0, restNotBefore: null,
  });
  assert.equal(view.keepFraction, 0); // an engine from before ADR-0034 keeps nothing
  assert.deepEqual(view.rebuy, []);
  assert.deepEqual(view.exiting, ['BTC-EUR']);
  assert.equal(view.blocked[0].problem, 'coins-reserved');
  assert.deepEqual(view.events.map((e) => e.kind), ['sale', 'armed']);
  assert.equal(view.events[0].sold, 0.001);
  assert.equal(guardView({}, entries), null);
  assert.equal(guardView(null, entries), null);
});

test('the engine\'s Watchdog setting outcomes have their Russian', () => {
  const { engineTextRu } = require('../src/engineText');
  assert.equal(engineTextRu('Set: half sells at a fall of 7.5% from the peak, the rest at 11.25% (was 10%).'),
    'Задано: половина продаётся при падении на 7.5% от пика, остальное при 11.25% (было 10%).');
  assert.equal(engineTextRu('A newer Watchdog setting replaced this one.'), 'Его заменила более новая настройка Watchdog.');
  assert.equal(engineTextRu('The request was more than 5 minutes old when the engine saw it; save the setting again.'),
    'Когда движок увидел запрос, ему было больше 5 минут; сохраните настройку ещё раз.');
});

test('a Watchdog setting can carry the share never sold, alone or with the fall', () => {
  const both = guardRequestDocument({ id: ID, dropPercent: 8, keepPercent: 30, confirmLive: true }, NOW);
  assert.equal(both.dropFraction, '0.08');
  assert.equal(both.keepFraction, '0.3');
  const keep = guardRequestDocument({ id: ID, keepPercent: '0', confirmLive: true }, NOW);
  assert.equal(keep.keepFraction, '0');
  assert.equal('dropFraction' in keep, false);
  for (const keepPercent of [-1, 50.1, 12.25, 'half', ' ']) {
    assert.throws(() => guardRequestDocument({ id: ID, dropPercent: 8, keepPercent, confirmLive: true }, NOW), RequestError, String(keepPercent));
  }
  assert.equal(guardRequestItem({ id: ID, keepFraction: '0.3' }).keepFraction, 0.3);
});

test('the Watchdog view shows what is kept, when the rest may sell, and the buy-back signal', () => {
  const status = {
    guard: {
      dropFraction: '0.1', keepFraction: '0.3', stageGapSeconds: '3600', rebuyCalmSeconds: '1209600', rebuyRise: '0.05', symbols: ['BTC-EUR'],
      coins: [{ symbol: 'BTC-EUR', held: '0.0013', stage: '1', kept: '0.0006', restNotBefore: '2026-12-05T11:00:00Z' }],
      rebuy: [{ symbol: 'BTC-EUR', sold: '0.0007', soldAt: '2026-12-05T10:00:00Z', low: '52000', lowAt: '2026-12-05T10:30:00Z',
        calmUntil: '2026-12-19T10:30:00Z', signalPrice: '54600', signal: false, mid: '53000' }],
    },
  };
  const entries = [
    { at: '2026-12-05T09:00:00Z', kind: 'guard', data: { event: 'keep-set', keepFraction: '0.3', keepBefore: '0' } },
    { at: '2026-12-19T11:00:00Z', kind: 'guard', data: { event: 'rebuy-signal', symbol: 'BTC-EUR', sold: '0.0007', low: '52000', price: '54700' } },
  ];

  const view = guardView(status, entries);

  assert.deepEqual([view.keepFraction, view.stageGapSeconds, view.rebuyCalmSeconds, view.rebuyRise], [0.3, 3600, 1209600, 0.05]);
  assert.deepEqual([view.coins[0].kept, view.coins[0].restNotBefore], [0.0006, '2026-12-05T11:00:00Z']);
  assert.deepEqual(view.rebuy[0], {
    symbol: 'BTC-EUR', sold: 0.0007, soldAt: '2026-12-05T10:00:00Z', low: 52000, lowAt: '2026-12-05T10:30:00Z',
    calmUntil: '2026-12-19T10:30:00Z', signalPrice: 54600, signal: false, signalAt: null, mid: 53000,
  });
  assert.deepEqual(view.events.map((e) => [e.kind, e.keepFraction ?? e.price]), [['rebuy-signal', 54700], ['keep-set', 0.3]]);
});

test('the engine\'s kept-share outcomes have their Russian', () => {
  const { engineTextRu } = require('../src/engineText');
  assert.equal(engineTextRu('Set: half sells at a fall of 8% from the peak, the rest at 12% (was 10%). Kept, never sold: 40% of each position (was 30%).'),
    'Задано: половина продаётся при падении на 8% от пика, остальное при 12% (было 10%). Не продаётся никогда: 40% каждой позиции (было 30%).');
  assert.equal(engineTextRu('Kept, never sold: 0% of each position (was 30%).'), 'Не продаётся никогда: 0% каждой позиции (было 30%).');
  assert.equal(engineTextRu('keepFraction must be a fraction from 0 to 0.50 (0% to 50%), to 0.01%.'), 'Неприкосновенная доля должна быть от 0% до 50%.');
});
