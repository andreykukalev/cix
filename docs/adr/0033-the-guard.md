# 0033. The guard: the engine only sells, at a trailing stop under the owner's own buys

- Status: proposed
- Date: 2026-12-05

## Context

On 4–5 December 2026 the live engine, paused by the owner since 23 November, sold about 868 EUR of BTC and ETH in eight immediate-or-cancel limit sells, and sold each BTC buy the owner made by hand within minutes. The cause: on 15 November the trader bought 6 EUR of BTC, ETH, SOL, XRP and DOGE in a crash play (ADR-0031) with stops 25% below. For a held coin with no plan in the state, `PositionPlans.LoadAsync` takes the stop of the engine's latest buy in the last 30 days from the journal and applies it to the coin's whole balance, so the stop of a 6 EUR buy protected (and sold) the owner's own coins. A pause stops buys and agents, never stop-loss sells (ADR-0018, ADR-0020), and nothing told the owner a sale happened.

The owner then decided (thread "Превратить CIX в охранника BTC и ETH", 2026-12-05): CIX stops trading. The owner buys and sells BTC and ETH by hand in the sub-account, for example within a range for a month, and CIX only guards them: if a coin falls sharply, it sells early to cap the loss. The owner sets the fall that sells, about 5% when rumours make them nervous and 10% when the market is calm. No strategy, no analyst, no other coins.

## Decision

**The engine becomes a guard** when `Guard:Enabled` is true (in `appsettings.json` since this ADR, so every engine built from it is one):

- **No buys at all.** The risk gate is built with `buysAllowed: false` and refuses every buy (`sells-only`), whoever sends it: an agent, a dashboard request, anything added later.
- **No strategy run, scan or agents.** The scanner is registered for the code that reads it but never scans, so it sends no exits and raises no stops; agent runs are off, so the trader and analyst jobs are never queued; the Binance feed doesn't run.
- **The guard's stops are the only stops.** `ProtectionService` takes its stops from `GuardService` instead of the position plans, so no old buy in the journal or the state sets a stop again.

**The rule.** For each guarded pair (`Guard:Symbols`, BTC-EUR and ETH-EUR) the account holds, worth at least 1 EUR: sell all of it once a valid, fresh bid is `DropFraction` or more below the coin's peak, the highest valid bid since the guard armed it.

- A coin is **armed** at the bid of the moment the guard first sees it held, and **re-armed** at the bid of the moment its total balance (free and reserved) grows by more than 0.1%: the owner bought more. So a buy is never sold for a fall that happened before it. The price of re-arming: after a top-up, the stop for the coins already held moves down to the new peak's.
- A sale by the owner keeps the peak. Once nothing (or dust) is held, the coin is disarmed; the next buy arms it afresh.
- The peak follows every valid quote in memory (tickers every 2 seconds, books) and is saved with the engine state (`guard` in `engine-state-live`) at each 30-second refresh where it changed, so a restart keeps it. A quote that isn't valid (crossed, zero) never moves it.
- The sale is the protection's, unchanged (ADR-0020): confirmed on a fresh order book, immediate-or-cancel limits no lower than `MaxEmergencySlippageFraction` under the mid, through the risk gate, through a pause, retried until nothing is left. The live limits file is untouched: a protective sell isn't capped by `MaxOrderQuote`.
- `DropFraction` is between 2% and 20%, 10% until the owner sets one. Setting it from the dashboard, and the guard's status there, come in the next change; the engine status already carries `guard` (the drop, each coin's held size, peak and stop).
- Every arm, re-arm and disarm is journaled (kind `guard`); each sale as today (`order`, `fill`, `protective-exit`).

## Alternatives considered

- **A fixed stop under the buy price.** Simple, but it never follows a rise, so a coin that rose 30% and fell back gives everything back. The trailing peak gives the "fall from the top" the owner described.
- **A fall within a window (X% in 24 hours).** Catches crashes but misses a slow slide, and a sharp hourly wick inside the window sells as readily. It may be added beside the trailing stop if the owner wants it.
- **Keeping the strategy and making the plans size-aware** (a plan's stop sells only what the engine bought). It fixes the bug but not the owner's goal: they no longer want the engine to trade.
- **Deleting the strategy, scanner and agent code.** The switch keeps them dormant and the change small; deleting them is a later clean-up once the guard has run.
- **Stop orders held by the exchange** (Revolut X's `conditional` orders). They would work while the engine is down, but reserve the coins (the owner couldn't sell by hand without cancelling them) and haven't been confirmed by a spike; the trailing peak would also mean replacing the order on every rise.

## Consequences

- The engine reaches the exchange only to read and to sell guarded coins. The trader and analyst jobs in Azure stay deployed but idle; removing them is the owner's `provision.ps1` change.
- Reconciliation still notices the owner's trades and deposits and records them (the kill switch's "also" causes, ADR-0030's capital moves). With buys refused anyway, a halt changes nothing the guard does; the dashboard may still show it.
- Coins other than BTC and ETH are never sold by the engine, whatever the account holds.
- If the owner's own open sell order reserves the coins when the stop is hit, the guard sells only what is free and reports the exit blocked (`coins-reserved`) until the coins are free. Whether it should cancel the owner's order first is the owner's call, still open.
- No push notification yet: the journal and the dashboard show each sale.
- Docker Compose still starts the trader and analyst loops; with buys refused they can only sell. Compose isn't how the live engine runs.
