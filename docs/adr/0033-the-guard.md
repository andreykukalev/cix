# 0033. The guard: the engine only sells, at a trailing stop under the owner's own buys

- Status: proposed
- Date: 2026-12-05

## Context

On 4–5 December 2026 the live engine, paused by the owner since 23 November, sold about 868 EUR of BTC and ETH in eight immediate-or-cancel limit sells, and sold each BTC buy the owner made by hand within minutes. The cause: on 15 November the trader bought 6 EUR of BTC, ETH, SOL, XRP and DOGE in a crash play (ADR-0031) with stops 25% below. For a held coin with no plan in the state, `PositionPlans.LoadAsync` takes the stop of the engine's latest buy in the last 30 days from the journal and applies it to the coin's whole balance, so the stop of a 6 EUR buy protected (and sold) the owner's own coins. A pause stops buys and agents, never stop-loss sells (ADR-0018, ADR-0020), and nothing told the owner a sale happened.

The owner then decided (thread "Превратить CIX в охранника BTC и ETH", 2026-12-05): CIX stops trading. The owner buys and sells BTC and ETH by hand in the sub-account, for example within a range for a month, and CIX only guards them: if a coin falls sharply, it sells early to cap the loss. The owner sets the fall that sells, about 5% when rumours make them nervous and 10% when the market is calm. No strategy, no analyst, no other coins. On 5 December one sale took all their ETH at the bottom of a wick, so they asked that the guard sell by halves.

## Decision

**The engine becomes a guard**, called Watchdog on the dashboard (the owner's name for it), when `Guard:Enabled` is true (in `appsettings.json` since this ADR, so every engine built from it is one):

- **Only its own stop-loss sells.** The risk gate is built with `protectiveOnly: true` and refuses every order that isn't a protective exit (`guard-only`), whoever sends it: no buy and no other sell of the owner's coins, from an agent, a dashboard request or anything added later. These refusals never count toward the reject streak that engages the kill switch.
- **The owner's orders are the owner's.** The kill switch and the drawdown halt cancel only the orders the engine placed (`ExecutionService.OwnOrdersOnly`), and not those it placed for the owner's own dashboard requests. At its first refresh the guard cancels the engine's own orders left from its trading days, so none holds the owner's coins.
- **Real money runs only as the guard.** A live engine refuses to start without `Guard:Enabled`: the trading engine's stops would apply to whole balances again.
- **No strategy run, scan or agents.** The scanner is registered for the code that reads it but never scans, so it sends no exits and raises no stops; agent runs are off, so the trader and analyst jobs are never queued; the Binance feed doesn't run.
- **The guard's stops are the only stops.** `ProtectionService` takes its stops from `GuardService` instead of the position plans, so no old buy in the journal or the state sets a stop again.
- Startup fails if a guarded pair isn't one the limits file permits: the guard couldn't sell it.

**The rule.** For each guarded pair (`Guard:Symbols`, BTC-EUR and ETH-EUR) the account holds, worth at least 1 EUR, with X the owner's `DropFraction`:

- **The peak** is the highest confirmed mid price since the guard armed the coin. A fresh mid raises it only together with the one before it, to the lower of the two, so a single spike in a thin book can't lift the stops.
- **Two halves.** Half of what was held sells once the mid is X below the peak, the rest once it is 1.5×X below (15% for a 10% drop). A new peak after the first half sold starts again: half of what is left first.
- **Confirmation.** A stop sells only once the mid has stayed at or below it for `Guard:ConfirmFor` (3 minutes; 0 to 15): a wick shorter than that sells nothing. The mid, not the bid, is compared with the stop, here and on the fresh book the sale confirms on, so a thin book's bid wick doesn't sell either.
- A coin is **armed** at the confirmed mid (the lower of the last two fresh mids) of the moment the guard first sees it held, and **re-armed** at the confirmed mid of the moment its total balance (free and reserved) grows by more than 0.1%, as two reads in a row show: the owner bought more. So a buy is never sold for a fall that happened before it, and one wrong read can't move the stops. The price of re-arming: after a top-up, the stops for the coins already held move down to the new peak's. A coin held without two fresh mids has no stop until it has them; the status lists it under `waiting` and the engine logs it as critical.
- A sale by the owner keeps the peak. A lower balance, or none, is believed only when two reads in a row show it, so one wrong read neither loosens a stop nor disarms a coin. Once nothing (or dust) is held, the coin is disarmed; the next buy arms it afresh.
- Each exit sells at most its share: what is left of the first half, then what the guard counted held, asked at its first balance read and never more than the balance has fallen by since. While an exit runs the guard ignores balance reads; when it ends (sold, recovered, stopped or crashed) it takes off what was sold once. Coins the owner buys during an exit aren't sold with it, and for a minute after the guard's own sale a balance no higher than before it is taken for a read from before the sale, not a buy. An exit with no share sells nothing.
- The coins live in memory. The guard follows every valid quote and owns the protection trigger's stops: it arms a coin's stop once the confirmation is done and drops it as soon as the mid is back above. They are saved with the engine state (`guard` in the state document) at once after a sale or a stage change, and otherwise at each 30-second refresh where something changed, best-effort, so a restart keeps the peaks and stages; the confirmation starts again.
- The sale is the protection's, unchanged (ADR-0020): confirmed on a fresh order book, immediate-or-cancel limits no lower than `MaxEmergencySlippageFraction` under the mid, through the risk gate, through a pause, retried until its share is sold. The limits files are untouched: a protective sell isn't capped by `MaxOrderQuote`.
- `DropFraction` is between 2% and 20%, 10% until the owner sets one (a saved value out of range is ignored). The owner sets it in the Watchdog panel on the dashboard's Crypto tab: a `guard-settings` request, confirmed on the page, which the engine checks and applies from its next quote (journaled as `drop-set`). The panel shows the rule, each coin's price, peak, both stops, which half sells next and how long the mid has been below the stop, the coins held without a price, and the guard's sales and events from the journal; the strategy, coin, activity and agent views, and the strategy, pair, Pause and analyst requests, are gone from the page (the old page is kept on the release branch `release/trading-engine-2026-12`).
- Every arm, re-arm and disarm is journaled (kind `guard`); each sale as before (`order`, `fill`, `protective-exit`, the latter with `maxSell`).

## Alternatives considered

- **A fixed stop under the buy price.** Simple, but it never follows a rise, so a coin that rose 30% and fell back gives everything back. The trailing peak gives the "fall from the top" the owner described.
- **Selling everything at one stop, on the bid** (this ADR's first draft). Simple, but one wick sold all the owner's ETH at the bottom on 5 December. Halves, the mid and a confirmation keep half for a recovery.
- **A fall within a window (X% in 24 hours).** Catches crashes but misses a slow slide, and a sharp hourly wick inside the window sells as readily. It may be added beside the trailing stop if the owner wants it.
- **Keeping the strategy and making the plans size-aware** (a plan's stop sells only what the engine bought). It fixes the bug but not the owner's goal: they no longer want the engine to trade.
- **Deleting the strategy, scanner and agent code.** The switch keeps them dormant and the change small; deleting them is a later clean-up once the guard has run.
- **Stop orders held by the exchange** (Revolut X's `conditional` orders). They would work while the engine is down, but reserve the coins (the owner couldn't sell by hand without cancelling them) and haven't been confirmed by a spike; the trailing peak would also mean replacing the order on every rise.

## Consequences

- The engine reaches the exchange only to read, to sell guarded coins and to cancel its own orders. The trader and analyst jobs in Azure stay deployed but idle; removing them is a later change to the deploy and `provision.ps1`.
- Reconciliation still notices the owner's trades and deposits and records them (the kill switch's "also" causes, ADR-0030's capital moves). A halt changes nothing the guard does and cancels none of the owner's orders; the dashboard may still show it.
- Coins other than BTC and ETH are never sold by the engine, whatever the account holds.
- If the owner's own open sell order reserves the coins when a stop is hit, the guard sells only what is free and reports the exit blocked (`coins-reserved`) until the coins are free; it never cancels the owner's orders. Whether it should is the owner's call, still open.
- A holding worth less than about twice the exchange minimum can't be split: its first half is below the minimum, so the guard moves on to the second stop and sells it all there.
- In a crash the confirmation costs up to three minutes of further fall: the price of not selling at a wick's bottom.
- No push notification yet: the journal and the dashboard show each sale.
- Docker Compose still starts the trader and analyst loops; the gate refuses all their orders. Compose isn't how the live engine runs.
