namespace Cix.Engine.Guard;

/// <summary>
/// One guarded coin while the account holds it (ADR-0033): how much is held, the peak its stops trail, and which half the
/// guard sells next.
/// </summary>
/// <param name="Held">The coin's total balance (free and reserved) as the guard last counted it. A larger balance later means
/// the owner bought more, which re-arms the coin from the price of that moment.</param>
/// <param name="Peak">The highest confirmed mid price since <paramref name="ArmedAt"/>: the lower of two consecutive fresh
/// mids, so a single spike can't raise it.</param>
/// <param name="PeakAt">When the mid last reached <paramref name="Peak"/>.</param>
/// <param name="ArmedAt">When the guard first saw this holding, or saw it grow.</param>
/// <param name="Stage">0: the first stop sells half; 1: the second, lower stop sells the rest. Back to 0 at a new peak.</param>
/// <param name="StageBase">What was held when <paramref name="Stage"/> 0 began: the first half is half of it.</param>
/// <param name="SoldInStage">What the guard has sold in the current stage so far.</param>
/// <param name="Position">The owner's position the kept share is counted from: what was held when the coin was last armed,
/// scaled down with the owner's own sales and never by the guard's. Zero in a state saved before ADR-0034: then
/// <paramref name="StageBase"/>, or <paramref name="Held"/>, stands in for it.</param>
/// <param name="StageAt">When the first stop's exit ended and stage 1 began: the rest sells no sooner than
/// <see cref="GuardOptions.StageGap"/> after it. Null at stage 0, or in a state saved before ADR-0034.</param>
public sealed record GuardCoin(
    decimal Held,
    decimal Peak,
    DateTimeOffset PeakAt,
    DateTimeOffset ArmedAt,
    int Stage = 0,
    decimal StageBase = 0m,
    decimal SoldInStage = 0m,
    decimal Position = 0m,
    DateTimeOffset? StageAt = null);

/// <summary>
/// After the guard sold some of a coin (ADR-0034): the lowest price since, for the buy-back signal. The guard never buys; the
/// signal tells the owner the backtested moment to buy back what it sold. Cleared once the owner buys (the coin is re-armed).
/// </summary>
/// <param name="Sold">What the guard has sold of the coin since the owner last bought it.</param>
/// <param name="SoldAt">When the first of those sales ended.</param>
/// <param name="Low">The lowest confirmed mid since the sale: the higher of two consecutive fresh mids, so one wick doesn't
/// count.</param>
/// <param name="LowAt">When the mid last set <paramref name="Low"/>; the signal waits <see cref="GuardOptions.RebuyCalm"/>
/// from it.</param>
/// <param name="SignalAt">When the signal fired for this low; null until it does, and again after a new low.</param>
public sealed record GuardRebuy(
    decimal Sold,
    DateTimeOffset SoldAt,
    decimal Low,
    DateTimeOffset LowAt,
    DateTimeOffset? SignalAt = null);

/// <summary>
/// The guard's part of the engine state (ADR-0033), saved with it so a restart keeps each coin's peak and stage.
/// </summary>
/// <param name="DropFraction">The fall from the peak that sells the first half, as the owner last set it; null until they do,
/// when the configured default applies.</param>
/// <param name="SetBy">Who set <paramref name="DropFraction"/>.</param>
/// <param name="SetAt">When <paramref name="DropFraction"/> was set.</param>
/// <param name="Coins">The guarded coins the account holds now, by symbol (<c>BTC-EUR</c>).</param>
/// <param name="RequestedAt">When the owner's request that set <paramref name="DropFraction"/> was made on the dashboard, so an
/// older request still waiting is never applied after it, even after a restart.</param>
/// <param name="KeepFraction">The share of each position the guard never sells, as the owner last set it (ADR-0034); null
/// until they do, when the configured default applies.</param>
/// <param name="Rebuy">The coins the guard sold some of since the owner last bought them, with the low since, by symbol.</param>
public sealed record GuardState(
    decimal? DropFraction = null,
    string? SetBy = null,
    DateTimeOffset? SetAt = null,
    IReadOnlyDictionary<string, GuardCoin>? Coins = null,
    DateTimeOffset? RequestedAt = null,
    decimal? KeepFraction = null,
    IReadOnlyDictionary<string, GuardRebuy>? Rebuy = null);
