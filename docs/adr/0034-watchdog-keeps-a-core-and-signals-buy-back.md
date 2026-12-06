# 0034. Watchdog keeps a core, waits between its stops, and signals when to buy back

- Status: proposed
- Date: 2026-12-06

## Context

Watchdog (ADR-0033) sells half of a guarded coin once its mid has stayed the owner's fall (10% by default) below the peak since their last buy, and the rest at 1.5 times that fall. Both stops' confirmations run at the same time, so a crash through both sells the whole holding within minutes. After it sells, nothing helps the owner decide when to buy back.

The owner asked (thread "Подобрать ступенчатую продажу для Watchdog", 2026-12-06) for backtests of stepped selling, a core position never sold and staged re-entry, informed by past crashes. The study (Binance 15-minute BTC and ETH, 08.2017 to 12.2026, Revolut X costs, about 1300 rule combinations, 33 rolling yearly windows; scripts and tables in the project files under `watchdog-sell-rules-2026-12-06`) found:

- The halves at 10% and 15% are as good as any stepped rule; 25% every 5% sells 2.5 times as often and did much worse on BTC.
- What decides the result is buying back. Buying back once the low since the sale had held 14 days and the price was 5% above it matched holding on BTC (×10.3 against ×10.3) and beat it on ETH (×7.6 against ×4.7), with the largest drawdown halved (49% against 84%, 45% against 94%). Buying on the first bounce (+10% off the low), in thirds, or on further dips lost badly and protected nothing.
- A core of 50–70% never sold brings the drawdown back to 73–88%; 30% is the compromise (66–71%), halving how far a year can lag the market.
- Waiting an hour between the two stops' sales lost nothing and gained (BTC ×1.21 of holding instead of ×1.00).

The owner chose the buy-back signal and the core, and asked above all that Watchdog never sell the whole portfolio at once.

## Decision

- **A kept share (core).** `Guard:KeepFraction` (0 to 50%, 30% by default) of each position is never sold. It is counted from what was held when the coin was last armed (the owner's last buy) and shrinks in proportion with the owner's own sales, never with the guard's. The stops sell only the rest: with 30% kept, 35% at the first stop and 35% at the second. The owner sets it on the Watchdog panel with the fall, in the same `guard-settings` request (`keepFraction`), journaled as `keep-set`. A stop with nothing left to sell above the core is never armed.
- **A wait between the stops.** `Guard:StageGap` (one hour; 0 to 24 hours): the second stop sells no sooner than that after the first stop's exit ended, whatever the price did meanwhile, and only if the mid is still below it for the confirmation. So no fall, however fast, sells both parts at once.
- **A buy-back signal, advisory.** After a guard sale the engine follows the low since (the higher of two consecutive fresh mids, so a single wick doesn't count). Once that low has held `Guard:RebuyCalm` (14 days) and the confirmed mid is `Guard:RebuyRise` (5%) above it, the signal is on: the panel says so and the journal records `rebuy-signal` once per low. A new low restarts the wait. The owner's buy (the coin re-armed) ends it (`rebuy-done`). The low, the amount sold and the signal are saved with the engine state (`guard.rebuy`).
- **Watchdog still never buys.** The risk gate stays protective-only (ADR-0033). Buying back automatically would reverse that decision and is left for a later ADR, if the signal proves itself.
- The limits files are untouched.

## Alternatives considered

- **Stepped sells, 25% at every further 5%.** Sold 2.5 times as often for no gain; on BTC far worse.
- **A core of 50–70%.** Kept the owner in every rally but gave up most of the protection; the owner can still set up to 50%.
- **Automatic buy-back.** Would make the engine buy again; the advisory signal comes first.
- **Selling the rest only on a new confirmation, without a fixed wait.** Three more minutes do little in a crash; an hour separates the sales and tested better.

## Consequences

- In a crash Watchdog sells at most 35% of a position at once by default and keeps 30% whatever happens; a crash that recovers within the hour keeps 65%.
- A crash that keeps falling past the second stop sells the rest an hour later, lower: the price of never selling everything at once.
- The signal is a backtested rule, not advice about the future: in the worst tenth of years it lagged holding by 41% (BTC) and 67% (ETH).
- A state saved before this ADR has no position: the guard counts the core from the stage's base, or what is held. A coin saved at the first stage with more of its old half sold than the new half moves on to the second stop, and a coin saved at the second stage waits the gap from the restart.
- When nothing worth selling (under 1 euro) is left of the first half but more than that is held above the core (a partial first sale that recovered, then a larger core or the owner's own sale), the coin moves on to the second stop, after the gap, rather than keep no stop.
- A remainder above the core worth under 1 euro (rounding against the exchange's size step) arms no stop. An exit never sells more than the guard's quota, even when what stays held is below the exchange minimum.
- A buy re-arms the coin and counts the core afresh from what is then held: a small top-up after a crash makes the core 30% of the new holding, not of the one before the crash.
