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
public sealed record GuardCoin(
    decimal Held,
    decimal Peak,
    DateTimeOffset PeakAt,
    DateTimeOffset ArmedAt,
    int Stage = 0,
    decimal StageBase = 0m,
    decimal SoldInStage = 0m);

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
public sealed record GuardState(
    decimal? DropFraction = null,
    string? SetBy = null,
    DateTimeOffset? SetAt = null,
    IReadOnlyDictionary<string, GuardCoin>? Coins = null,
    DateTimeOffset? RequestedAt = null);
