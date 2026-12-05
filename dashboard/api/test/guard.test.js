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
    secondStop: 51000, belowSince: null, armed: false,
  });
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
