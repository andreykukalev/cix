namespace Cix.Engine.Guard;

/// <summary>
/// One guarded coin while the account holds it (ADR-0033): how much was held at the last check, and the highest bid since the
/// guard armed it, which its stop trails.
/// </summary>
/// <param name="Held">The coin's total balance (free and reserved) at the last check. A larger balance later means the owner
/// bought more, which re-arms the coin from the bid of that moment.</param>
/// <param name="Peak">The highest valid bid seen since <paramref name="ArmedAt"/>.</param>
/// <param name="PeakAt">When the bid last reached <paramref name="Peak"/>.</param>
/// <param name="ArmedAt">When the guard first saw this holding, or saw it grow.</param>
public sealed record GuardCoin(decimal Held, decimal Peak, DateTimeOffset PeakAt, DateTimeOffset ArmedAt);

/// <summary>
/// The guard's part of the engine state (ADR-0033), saved with it so a restart keeps each coin's peak.
/// </summary>
/// <param name="DropFraction">The fall from the peak that sells, as the owner last set it; null until they do, when the
/// configured default applies.</param>
/// <param name="SetBy">Who set <paramref name="DropFraction"/>.</param>
/// <param name="SetAt">When <paramref name="DropFraction"/> was set.</param>
/// <param name="Coins">The guarded coins the account holds now, by symbol (<c>BTC-EUR</c>).</param>
public sealed record GuardState(
    decimal? DropFraction = null,
    string? SetBy = null,
    DateTimeOffset? SetAt = null,
    IReadOnlyDictionary<string, GuardCoin>? Coins = null);
