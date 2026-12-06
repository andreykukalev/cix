using System.Globalization;
using Cix.Domain.Exchange;
using Cix.Engine.Execution;
using Cix.Engine.Journal;
using Cix.Engine.MarketData;

namespace Cix.Engine.Guard;

/// <summary>The guard, called Watchdog on the dashboard (ADR-0033). Bound from the "Guard" section.</summary>
public sealed class GuardOptions
{
    public const string SectionName = "Guard";

    /// <summary>The least and most fall from the peak the owner may set: tighter sells on noise, looser protects little.</summary>
    public const decimal MinDropFraction = 0.02m;

    public const decimal MaxDropFraction = 0.20m;

    /// <summary>The second stop, for the rest, is this many times the drop below the peak: 15% for a 10% drop.</summary>
    public const decimal SecondStopFactor = 1.5m;

    /// <summary>The longest confirmation the owner may set: a stop that waits longer protects little in a crash.</summary>
    public static readonly TimeSpan MaxConfirmFor = TimeSpan.FromMinutes(15);

    /// <summary>The most of a position the owner may keep from the guard (ADR-0034): more leaves little to protect.</summary>
    public const decimal MaxKeepFraction = 0.50m;

    /// <summary>The longest wait between the two stops' sales: a longer one protects little in a crash.</summary>
    public static readonly TimeSpan MaxStageGap = TimeSpan.FromHours(24);

    /// <summary>
    /// When true, the engine is the guard: it places no order but its stop-loss sells (the risk gate refuses everything else),
    /// runs no strategy, scan or agents, and sells a guarded coin the account holds in two halves as its price falls from
    /// the highest price since the owner last bought it.
    /// </summary>
    public bool Enabled { get; set; }

    /// <summary>The pairs guarded; empty means <see cref="DefaultSymbols"/>. Other coins the account holds are left alone.</summary>
    public string[]? Symbols { get; set; }

    /// <summary>The fall from the peak that sells the first half, until the owner sets one from the dashboard.</summary>
    public decimal DropFraction { get; set; } = 0.10m;

    /// <summary>
    /// How long the mid must stay at or below a stop before it sells: a wick shorter than this sells nothing. Zero sells at
    /// the first quote at or below it.
    /// </summary>
    public TimeSpan ConfirmFor { get; set; } = TimeSpan.FromMinutes(3);

    /// <summary>
    /// The share of each position the guard never sells (ADR-0034), until the owner sets one from the dashboard: counted from
    /// what was held at the owner's last buy. With 0.3 the first stop sells 35% and the second 35%, and 30% stays.
    /// </summary>
    public decimal KeepFraction { get; set; } = 0.30m;

    /// <summary>
    /// How long after the first stop's sale the second may sell at the earliest (ADR-0034), so a fall through both stops never
    /// sells both at once. In the 2017–2026 backtest an hour lost nothing and gained against selling at once.
    /// </summary>
    public TimeSpan StageGap { get; set; } = TimeSpan.FromHours(1);

    /// <summary>
    /// The buy-back signal (ADR-0034) waits this long without a new low after the guard's sale. 10–14 days held up in the
    /// backtest; 7 or 21 did much worse on BTC.
    /// </summary>
    public TimeSpan RebuyCalm { get; set; } = TimeSpan.FromDays(14);

    /// <summary>And the price must be this much above that low.</summary>
    public decimal RebuyRise { get; set; } = 0.05m;

    public static readonly IReadOnlyList<string> DefaultSymbols = ["BTC-EUR", "ETH-EUR"];

    /// <summary>The guarded pairs, normalised (<c>BTC-EUR</c>).</summary>
    public IReadOnlyList<string> GuardedSymbols =>
        (Symbols is { Length: > 0 } s ? s : DefaultSymbols).Select(MarketDataPoller.NormaliseSymbol).Distinct(StringComparer.Ordinal).ToList();

    public void Validate()
    {
        if (!IsValidDrop(DropFraction))
            throw new InvalidOperationException($"Guard:DropFraction must be between {MinDropFraction} and {MaxDropFraction}.");
        if (ConfirmFor < TimeSpan.Zero || ConfirmFor > MaxConfirmFor)
            throw new InvalidOperationException($"Guard:ConfirmFor must be between 0 and {MaxConfirmFor}.");
        if (!IsValidKeep(KeepFraction))
            throw new InvalidOperationException($"Guard:KeepFraction must be between 0 and {MaxKeepFraction}.");
        if (StageGap < TimeSpan.Zero || StageGap > MaxStageGap)
            throw new InvalidOperationException($"Guard:StageGap must be between 0 and {MaxStageGap}.");
        if (RebuyCalm < TimeSpan.Zero || RebuyCalm > TimeSpan.FromDays(60))
            throw new InvalidOperationException("Guard:RebuyCalm must be between 0 and 60 days.");
        if (RebuyRise is < 0m or > 0.5m)
            throw new InvalidOperationException("Guard:RebuyRise must be between 0 and 0.5.");
        if (GuardedSymbols.Any(s => s.Split('-') is not [{ Length: > 0 }, { Length: > 0 }]))
            throw new InvalidOperationException("Guard:Symbols must be pairs like BTC-EUR.");
    }

    public static bool IsValidDrop(decimal fraction) => fraction is >= MinDropFraction and <= MaxDropFraction;

    public static bool IsValidKeep(decimal fraction) => fraction is >= 0m and <= MaxKeepFraction;
}

/// <summary>A guarded coin as the dashboard shows it.</summary>
/// <param name="Stage">0: the next stop sells half; 1: it sells the rest.</param>
/// <param name="Stop">The stop that sells next: <paramref name="FirstStop"/> at stage 0, <paramref name="SecondStop"/> at 1.</param>
/// <param name="BelowSince">Since when the mid has been at or below <paramref name="Stop"/>, while it waits for confirmation.</param>
/// <param name="Armed">Whether the stop is confirmed and handed to the protection, which sells on a fresh book.</param>
/// <param name="Mid">The last fresh mid the guard saw, if any.</param>
/// <param name="Kept">What the guard never sells of this coin: the owner's kept share of their position (ADR-0034).</param>
/// <param name="RestNotBefore">At stage 1, the earliest the rest may sell: <see cref="GuardOptions.StageGap"/> after the first
/// stop's sale.</param>
public sealed record GuardCoinView(
    string Symbol,
    decimal Held,
    decimal Peak,
    DateTimeOffset PeakAt,
    DateTimeOffset ArmedAt,
    int Stage,
    decimal Stop,
    decimal FirstStop,
    decimal SecondStop,
    DateTimeOffset? BelowSince,
    bool Armed,
    decimal? Mid = null,
    decimal Kept = 0m,
    DateTimeOffset? RestNotBefore = null);

/// <summary>
/// A coin the guard sold some of since the owner last bought it, as the dashboard shows it (ADR-0034): the low since the
/// sale, and when buying back is the backtested move.
/// </summary>
/// <param name="CalmUntil">When the low will have held for <see cref="GuardOptions.RebuyCalm"/>, if no new one comes.</param>
/// <param name="SignalPrice">The price at or above which the signal fires once <paramref name="CalmUntil"/> has passed.</param>
/// <param name="Signal">Whether the signal is on: the low has held, and the price is at or above <paramref name="SignalPrice"/>.</param>
public sealed record GuardRebuyView(
    string Symbol,
    decimal Sold,
    DateTimeOffset SoldAt,
    decimal Low,
    DateTimeOffset LowAt,
    DateTimeOffset CalmUntil,
    decimal SignalPrice,
    bool Signal,
    DateTimeOffset? SignalAt,
    decimal? Mid);

/// <summary>
/// The guard's stops (ADR-0033). For each guarded coin the account holds, the peak is the highest confirmed mid since the
/// guard armed it; half is sold once the mid has stayed <see cref="DropFraction"/> or more below the peak for
/// <see cref="GuardOptions.ConfirmFor"/>, and the rest once it has stayed <see cref="GuardOptions.SecondStopFactor"/> times as
/// far below. A coin is armed at the confirmed price of the moment the guard first sees it held, and again whenever its
/// balance grows (the owner bought more), so a fresh buy is never sold for a fall that happened before it.
/// </summary>
/// <remarks>
/// The guard owns the stops on the <see cref="ProtectionTrigger"/>: it arms a coin's stop there once confirmed and drops it
/// as soon as the mid is back above, so the <see cref="ProtectionService"/> sells exactly as it sells a stop-loss: on a
/// fresh book (its mid at or below the stop), with immediate-or-cancel limits, through the risk gate, through a pause; at
/// most <see cref="MaxSell"/>. A confirmed price is the lower of two consecutive fresh mids, so a single spike neither arms a
/// coin too high nor raises its peak. Balance reads that would loosen or end the protection (a lower, empty or higher
/// balance) are believed only when two in a row agree, and none applies while an exit runs on the coin. Coins live in
/// memory and are saved with the engine state at each change of stage and each refresh where they changed, so a restart
/// keeps the peaks and stages (the confirmation starts again).
/// </remarks>
public sealed partial class GuardService : IQuoteListener
{
    public const string Actor = "guard";
    public const string JournalKind = "guard";

    /// <summary>Holdings worth less than this (in the quote currency) are dust: not guarded, and disarmed once sold.</summary>
    public const decimal DustQuote = 1m;

    /// <summary>How much a balance must grow to count as a new buy rather than rounding: 0.1%.</summary>
    public const decimal GrowthFraction = 0.001m;

    /// <summary>
    /// How long after the guard's own sale a balance no higher than before it is taken for a read from before the sale, not
    /// a buy: the exchange may report the old balance for a moment.
    /// </summary>
    public static readonly TimeSpan AfterSaleGrace = TimeSpan.FromMinutes(1);

    /// <summary>Reads in a row that must agree before the guard believes a lower, empty or grown balance.</summary>
    public const int ReadsToBelieve = 2;

    private readonly GuardOptions _options;
    private readonly IEngineStateStore _store;
    private readonly MarketState _market;
    private readonly Func<CancellationToken, Task<IReadOnlyList<Balance>>> _balances;
    private readonly Func<CancellationToken, Task<int?>>? _cancelOwnOrders;
    private readonly ProtectionTrigger? _trigger;
    private readonly IJournal? _journal;
    private readonly TimeProvider _time;
    private readonly ILogger<GuardService> _logger;
    private readonly TimeSpan _maxQuoteAge;
    private readonly HashSet<string> _symbols;
    private readonly Lock _gate = new();
    private readonly Lock _saveGate = new();
    private long _snapshots; // under _gate
    private long _savedVersion; // under _saveGate
    private readonly Dictionary<string, Tracked> _coins = new(StringComparer.Ordinal);

    /// <summary>The coins the guard sold some of since the owner last bought them, with the low since (ADR-0034).</summary>
    private readonly Dictionary<string, GuardRebuy> _rebuy = new(StringComparer.Ordinal);

    /// <summary>The last two fresh mids of each guarded pair, armed or not, for the price a coin is armed at.</summary>
    private readonly Dictionary<string, (Mid? Previous, Mid Last)> _recent = new(StringComparer.Ordinal);

    private IReadOnlyList<string> _waiting = [];
    private bool _leftoversCancelled;

    private readonly record struct Mid(decimal Value, DateTimeOffset AsOf);

    /// <summary>What is saved: the coins and the buy-back lows, numbered so an older snapshot is never saved over a newer one.</summary>
    private sealed record Snap(Dictionary<string, GuardCoin> Coins, Dictionary<string, GuardRebuy> Rebuy, long Version);

    /// <summary>A coin in memory: what is saved, and what only matters while the engine runs.</summary>
    private sealed class Tracked(GuardCoin coin)
    {
        public GuardCoin Coin = coin;

        /// <summary>The last fresh mid seen since the coin was armed.</summary>
        public Mid? Last;

        /// <summary>Since when the mid has stayed at or below the first and second stops.</summary>
        public DateTimeOffset? FirstBelowSince, SecondBelowSince;

        /// <summary>Balance reads in a row that were lower than <see cref="GuardCoin.Held"/>, empty, or grown.</summary>
        public int LowReads, EmptyReads, GrowReads;

        /// <summary>The balance grew but there was no confirmed price to re-arm it at: no stop until there is.</summary>
        public bool Unpriced;

        /// <summary>An exit is selling this coin: balance reads change nothing until it ends.</summary>
        public bool Exiting;

        /// <summary>The guard's last sale, so a balance read from before it isn't taken for a buy.</summary>
        public decimal LastSold;

        public DateTimeOffset? LastSoldAt;
    }

    public GuardService(
        GuardOptions options,
        IEngineStateStore store,
        MarketState market,
        Func<CancellationToken, Task<IReadOnlyList<Balance>>> balances,
        TimeProvider time,
        ILogger<GuardService> logger,
        IJournal? journal = null,
        TimeSpan? maxQuoteAge = null,
        ProtectionTrigger? trigger = null,
        Func<CancellationToken, Task<int?>>? cancelOwnOrders = null)
    {
        ArgumentNullException.ThrowIfNull(options);
        options.Validate();
        _options = options;
        _store = store;
        _market = market;
        _balances = balances;
        _time = time;
        _logger = logger;
        _journal = journal;
        _maxQuoteAge = maxQuoteAge ?? TimeSpan.FromSeconds(60);
        _trigger = trigger;
        _cancelOwnOrders = cancelOwnOrders;
        _symbols = options.GuardedSymbols.ToHashSet(StringComparer.Ordinal);
        foreach (var (symbol, coin) in store.Current.Guard?.Coins ?? new Dictionary<string, GuardCoin>())
        {
            if (_symbols.Contains(symbol) && coin.Held >= 0 && coin.Peak > 0)
            {
                var stageBase = coin.StageBase > 0 ? coin.StageBase : coin.Held;
                var stage = Math.Clamp(coin.Stage, 0, 1);
                _coins[symbol] = new Tracked(coin with
                {
                    Stage = stage,
                    StageBase = stageBase,
                    Position = coin.Position > 0 ? coin.Position : Math.Max(stageBase, coin.Held), // saved before ADR-0034
                    StageAt = stage == 1 ? coin.StageAt ?? time.GetUtcNow() : coin.StageAt, // saved before ADR-0034: the gap runs from now
                });
            }
        }

        foreach (var (symbol, rebuy) in store.Current.Guard?.Rebuy ?? new Dictionary<string, GuardRebuy>())
        {
            if (_symbols.Contains(symbol) && rebuy.Sold > 0 && rebuy.Low > 0)
                _rebuy[symbol] = rebuy;
        }
    }

    /// <summary>The guarded pairs.</summary>
    public IReadOnlyList<string> Symbols => _options.GuardedSymbols;

    /// <summary>How long the mid must stay at or below a stop before it sells.</summary>
    public TimeSpan ConfirmFor => _options.ConfirmFor;

    /// <summary>
    /// The fall from the peak that sells the first half now: the owner's setting, or the configured default when there is
    /// none or the saved one is out of range.
    /// </summary>
    public decimal DropFraction => _store.Current.Guard?.DropFraction is { } set && GuardOptions.IsValidDrop(set) ? set : _options.DropFraction;

    /// <summary>
    /// The share of each position the guard never sells now (ADR-0034): the owner's setting, or the configured default when
    /// there is none or the saved one is out of range.
    /// </summary>
    public decimal KeepFraction => _store.Current.Guard?.KeepFraction is { } set && GuardOptions.IsValidKeep(set) ? set : _options.KeepFraction;

    /// <summary>How long after the first stop's sale the rest may sell at the earliest.</summary>
    public TimeSpan StageGap => _options.StageGap;

    /// <summary>How long the low must hold after a sale before the buy-back signal.</summary>
    public TimeSpan RebuyCalm => _options.RebuyCalm;

    /// <summary>How far above the low the price must be for the buy-back signal.</summary>
    public decimal RebuyRise => _options.RebuyRise;

    /// <summary>The coins the guard sold some of since the owner last bought them, with the buy-back signal's state.</summary>
    public IReadOnlyList<GuardRebuyView> Rebuy
    {
        get
        {
            var now = _time.GetUtcNow();
            lock (_gate)
            {
                return _rebuy.OrderBy(r => r.Key, StringComparer.Ordinal).Select(r =>
                {
                    var (calmUntil, price) = (r.Value.LowAt + _options.RebuyCalm, SignalPrice(r.Value.Low));
                    var mid = ConfirmedMid(r.Key, now);
                    return new GuardRebuyView(r.Key, r.Value.Sold, r.Value.SoldAt, r.Value.Low, r.Value.LowAt, calmUntil, price,
                        r.Value.SignalAt is not null || (now >= calmUntil && mid >= price), r.Value.SignalAt, mid);
                }).ToList();
            }
        }
    }

    /// <summary>When the dashboard request behind the fall now in force was made; null when none set it.</summary>
    public DateTimeOffset? DropRequestedAt => _store.Current.Guard?.RequestedAt;

    /// <summary>The guarded coins held now, with their peaks and stops.</summary>
    public IReadOnlyList<GuardCoinView> Coins
    {
        get
        {
            var drop = DropFraction;
            var keep = KeepFraction;
            var now = _time.GetUtcNow();
            lock (_gate)
            {
                return _coins.OrderBy(c => c.Key, StringComparer.Ordinal).Select(c =>
                {
                    var (stop, since) = NextStop(c.Value, drop);
                    return new GuardCoinView(c.Key, c.Value.Coin.Held, c.Value.Coin.Peak, c.Value.Coin.PeakAt, c.Value.Coin.ArmedAt, c.Value.Coin.Stage, stop,
                        FirstStop(c.Value.Coin.Peak, drop), SecondStop(c.Value.Coin.Peak, drop), since, ArmedStop(c.Value, drop, keep, now) is not null,
                        c.Value.Last?.Value, Kept(c.Value.Coin, keep), RestNotBefore(c.Value.Coin));
                }).ToList();
            }
        }
    }

    /// <summary>
    /// Guarded pairs the account holds that the guard can't arm or re-arm for want of a confirmed price (no fresh quotes:
    /// the pair isn't watched, or the market data is down). Until they are priced, they have no stop.
    /// </summary>
    public IReadOnlyList<string> Waiting => Volatile.Read(ref _waiting);

    /// <summary>When the balances were last read and the stops worked out.</summary>
    public DateTimeOffset? RefreshedAt { get; private set; }

    /// <summary>
    /// On each fresh, valid quote of a guarded pair: keeps its last two mids, and for an armed coin raises the peak on two
    /// consecutive mids above it, follows how long the mid has stayed below each stop, and arms or drops the coin's stop on
    /// the trigger. Never sells: the protection does.
    /// </summary>
    public void OnQuote(MarketQuote quote)
    {
        ArgumentNullException.ThrowIfNull(quote);
        if (!quote.IsValid)
            return;
        var symbol = MarketDataPoller.NormaliseSymbol(quote.Symbol);
        if (!_symbols.Contains(symbol))
            return;
        var now = _time.GetUtcNow();
        if (quote.AsOf > now || now - quote.AsOf > _maxQuoteAge)
            return;

        var drop = DropFraction;
        var keep = KeepFraction;
        var mid = new Mid(quote.Mid, quote.AsOf);
        lock (_gate)
        {
            if (!_recent.TryGetValue(symbol, out var recent))
            {
                _recent[symbol] = (null, mid);
            }
            else if (mid.AsOf > recent.Last.AsOf)
            {
                _recent[symbol] = (recent.Last, mid);
                // After a sale, the low since: two fresh mids in a row below it, at the higher of them, so one wick doesn't
                // count. A new low restarts the wait for the buy-back signal.
                if (_rebuy.TryGetValue(symbol, out var rebuy) && mid.AsOf - recent.Last.AsOf <= _maxQuoteAge
                    && Math.Max(recent.Last.Value, mid.Value) is var low && low < rebuy.Low)
                {
                    _rebuy[symbol] = rebuy with { Low = low, LowAt = mid.AsOf, SignalAt = null };
                }
            }

            if (!_coins.TryGetValue(symbol, out var t) || quote.AsOf < t.Coin.ArmedAt)
                return;
            if (t.Last is { } last && quote.AsOf <= last.AsOf)
                return; // an older or repeated quote: the newer one already counted

            var previous = t.Last;
            var contiguous = previous is { } p && quote.AsOf - p.AsOf <= _maxQuoteAge;
            if (contiguous)
            {
                // Two fresh mids in a row above the peak: one spike alone never raises it.
                var confirmed = Math.Min(previous!.Value.Value, mid.Value);
                if (confirmed > t.Coin.Peak)
                {
                    t.Coin = t.Coin with { Peak = confirmed, PeakAt = quote.AsOf };
                    if (!t.Exiting && (t.Coin.Stage != 0 || t.Coin.SoldInStage != 0))
                        t.Coin = t.Coin with { Stage = 0, StageBase = t.Coin.Held, SoldInStage = 0m, StageAt = null }; // a new high: half first again
                }
            }

            t.Last = mid;
            t.FirstBelowSince = Follow(t.FirstBelowSince, mid, contiguous ? previous : null, FirstStop(t.Coin.Peak, drop));
            t.SecondBelowSince = Follow(t.SecondBelowSince, mid, contiguous ? previous : null, SecondStop(t.Coin.Peak, drop));
            Settle(t, keep, now);
            _trigger?.Set(symbol, ArmedStop(t, drop, keep, now));
        }
    }

    /// <summary>
    /// Since when the mid has stayed at or below <paramref name="stop"/>: kept through one quote above it (a choppy book
    /// doesn't put off a sale), ended by two in a row above it, and started again after a gap in the quotes.
    /// </summary>
    private static DateTimeOffset? Follow(DateTimeOffset? since, Mid mid, Mid? previous, decimal stop)
    {
        if (previous is null)
            return mid.Value <= stop ? mid.AsOf : null; // the first quote, or the first after a gap
        if (mid.Value <= stop)
            return since ?? mid.AsOf;
        return previous.Value.Value > stop ? null : since;
    }

    /// <summary>
    /// The most the exit now selling <paramref name="symbol"/> may sell, given <paramref name="heldNow"/> (all of the coin
    /// the exchange shows held): what is left of the first half at stage 0, and what the guard counted held at stage 1, so
    /// coins the owner buys during an exit aren't sold with it; never more than what either the guard or the exchange
    /// counts. Null when the guard doesn't hold the coin, or <paramref name="stop"/> (the stop the exit is selling at) isn't
    /// the coin's armed stop now (it was re-armed after a buy, its stage or the drop changed, or the mid is back above): the
    /// exit then sells nothing. From here until <see cref="OnExitEnded"/>, balance reads change nothing for the coin: the
    /// exit's own sales come off it when it ends.
    /// </summary>
    public decimal? MaxSell(string symbol, decimal heldNow, decimal stop)
    {
        var drop = DropFraction;
        var keep = KeepFraction;
        var now = _time.GetUtcNow();
        lock (_gate)
        {
            if (!_coins.TryGetValue(MarketDataPoller.NormaliseSymbol(symbol), out var t) || ArmedStop(t, drop, keep, now) != stop)
                return null;
            t.Exiting = true;
            return Quota(t.Coin, Math.Max(0m, heldNow), keep);
        }
    }

    /// <summary>What an exit of <paramref name="symbol"/> could sell now, given <paramref name="heldNow"/>; null when not held.</summary>
    public decimal? Share(string symbol, decimal heldNow)
    {
        var keep = KeepFraction;
        lock (_gate)
            return _coins.TryGetValue(MarketDataPoller.NormaliseSymbol(symbol), out var t) ? Quota(t.Coin, Math.Max(0m, heldNow), keep) : null;
    }

    /// <summary>What the guard never sells of a coin: <paramref name="keep"/> of the owner's position (ADR-0034).</summary>
    private static decimal Kept(GuardCoin c, decimal keep) => Math.Round(c.Position * keep, 8, MidpointRounding.AwayFromZero);

    /// <summary>At stage 1, the earliest the rest may sell; null at stage 0, or when the stage's start isn't known.</summary>
    private DateTimeOffset? RestNotBefore(GuardCoin c) => c.Stage == 1 && c.StageAt is { } at ? at + _options.StageGap : null;

    /// <summary>
    /// What the next exit may sell, never the kept share (ADR-0034): at stage 0 what is left of half of what may be sold, at
    /// stage 1 all that may be sold.
    /// </summary>
    private static decimal Quota(GuardCoin c, decimal heldNow, decimal keep)
    {
        var held = Math.Min(c.Held, heldNow);
        var kept = Kept(c, keep);
        var sellable = Math.Max(0m, held - kept);
        if (c.Stage != 0)
            return sellable;
        var half = Math.Max(0m, Math.Min(c.StageBase, held + c.SoldInStage) - kept) / 2;
        return Math.Max(0m, Math.Min(half - c.SoldInStage, sellable));
    }

    /// <summary>
    /// A protective exit ended: what it sold comes off the holding, and once a stage's exit is done (its share sold, or
    /// nothing left) the next stage applies: the second stop for the rest. An exit the book didn't confirm, that recovered or
    /// that stopped leaves the stage as it is. A change of stage is saved at once.
    /// </summary>
    public void OnExitEnded(string symbol, ExitOutcome outcome, decimal sold)
    {
        symbol = MarketDataPoller.NormaliseSymbol(symbol);
        var now = _time.GetUtcNow();
        var drop = DropFraction;
        var keep = KeepFraction;
        string? summary = null;
        Snap? save = null;
        lock (_gate)
        {
            if (!_coins.TryGetValue(symbol, out var t))
                return;
            t.Exiting = false;
            t.LowReads = t.EmptyReads = t.GrowReads = 0; // reads taken during the exit are from before its sales
            if (sold > 0)
            {
                t.Coin = t.Coin with { Held = Math.Max(0m, t.Coin.Held - sold), SoldInStage = t.Coin.SoldInStage + sold };
                // Every sale within the grace counts: a read from before two quick sales isn't a buy either.
                t.LastSold = (t.LastSoldAt is { } before && now - before <= AfterSaleGrace ? t.LastSold : 0m) + sold;
                t.LastSoldAt = now;

                // The buy-back signal follows the low since the latest sale: a later sale adds to what was sold since the owner's
                // buy and starts the wait again from its own price, so the signal never stands just after the guard sold.
                var price = t.Last?.Value ?? t.Coin.Peak;
                _rebuy[symbol] = _rebuy.TryGetValue(symbol, out var was)
                    ? was with { Sold = was.Sold + sold, Low = price, LowAt = now, SignalAt = null }
                    : new GuardRebuy(sold, now, price, now);
            }

            // The first half is done once its exit is (its share sold, or nothing left), or nothing worth selling of the share is
            // left. The rest waits the stage gap from here, so a fall through both stops never sells both at once.
            var stage = t.Coin.Stage;
            if (stage == 0 && outcome == ExitOutcome.Exited)
                t.Coin = t.Coin with { Stage = 1, SoldInStage = 0m, StageAt = now };
            Settle(t, keep, now);
            if (stage == 0 && t.Coin.Stage == 1)
                summary = Inv($"{symbol}: the first stop's exit is done (sold {sold}); the rest sells at {SecondStop(t.Coin.Peak, drop)}, not before {now + _options.StageGap:u}");

            _trigger?.Set(symbol, ArmedStop(t, drop, keep, now));
            if (sold > 0 || summary is not null)
                save = Snapshot();
        }

        if (save is { } snapshot)
            Save(snapshot);
        if (summary is not null)
            LogEvent(_logger, summary);
    }

    /// <summary>
    /// Reads the balances, arms, re-arms or disarms each guarded coin, sets its stop on the trigger, saves the coins, and
    /// returns the confirmed stops by symbol (a stop still waiting for its confirmation isn't one). Null when the balances
    /// can't be read: the stops stay as they are. At the first refresh, cancels the orders the engine placed before it was
    /// the guard.
    /// </summary>
    public async Task<IReadOnlyDictionary<string, decimal>?> StopsAsync(CancellationToken cancellationToken)
    {
        IReadOnlyList<Balance> balances;
        try
        {
            balances = await _balances(cancellationToken).ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is not OperationCanceledException || !cancellationToken.IsCancellationRequested)
        {
            LogBalancesFailed(_logger, ex.GetType().Name);
            return null;
        }

        await CancelLeftoversAsync(cancellationToken).ConfigureAwait(false);

        var now = _time.GetUtcNow();
        var drop = DropFraction;
        var keep = KeepFraction;
        var stops = new Dictionary<string, decimal>(StringComparer.Ordinal);
        var waiting = new List<string>();
        var events = new List<(string Summary, Dictionary<string, string> Data)>();
        Snap snapshot;
        lock (_gate)
        {
            foreach (var symbol in _options.GuardedSymbols)
            {
                var currency = symbol.Split('-')[0];
                var held = balances.Where(b => string.Equals(b.Currency, currency, StringComparison.OrdinalIgnoreCase)).Sum(b => b.Total);
                var price = _market.Quote(symbol) is { IsValid: true } q && now - q.AsOf <= _maxQuoteAge && q.AsOf <= now ? q.Mid : (decimal?)null;
                var confirmed = ConfirmedMid(symbol, now);
                _coins.TryGetValue(symbol, out var t);

                if (t is { Exiting: true })
                {
                    Keep(symbol, t); // the exit owns the balance until it ends
                    continue;
                }

                // Nothing held, or dust: not a position to guard. Without a price, dust can't be told from a holding.
                if (held <= 0 || (price is { } value && held * value < DustQuote))
                {
                    if (t is null)
                    {
                        _trigger?.Set(symbol, null);
                    }
                    else if (++t.EmptyReads >= ReadsToBelieve)
                    {
                        _coins.Remove(symbol);
                        _trigger?.Set(symbol, null);
                        events.Add((Inv($"{symbol}: no longer held, the guard is off for it"), Data(symbol, "disarmed", held, t.Coin.Peak, null, drop)));
                    }
                    else
                    {
                        t.LowReads = t.GrowReads = 0;
                        Keep(symbol, t);
                    }

                    continue;
                }

                if (t is null)
                {
                    if (confirmed is { } at)
                        Arm(symbol, held, at, null);
                    else
                        waiting.Add(symbol);
                    continue;
                }

                t.EmptyReads = 0;
                var grew = held > t.Coin.Held * (1 + GrowthFraction)
                    && !(t.LastSoldAt is { } soldAt && now - soldAt <= AfterSaleGrace && held <= (t.Coin.Held + t.LastSold) * (1 + GrowthFraction));
                if (grew)
                {
                    t.LowReads = 0;
                    if (++t.GrowReads < ReadsToBelieve)
                    {
                        Keep(symbol, t); // one read could be wrong; the exit's share keeps a real buy out of a sale meanwhile
                        continue;
                    }

                    if (confirmed is { } at)
                    {
                        Arm(symbol, held, at, t);
                    }
                    else
                    {
                        t.Unpriced = true; // a buy without a price to arm it at: the old stop would sell it at once
                        waiting.Add(symbol);
                        _trigger?.Set(symbol, null);
                    }

                    continue;
                }

                t.GrowReads = 0;
                t.Unpriced = false;
                if (held < t.Coin.Held)
                {
                    // The owner sold some by hand, or one read was wrong: believed only once reads in a row show it.
                    if (++t.LowReads >= ReadsToBelieve)
                    {
                        // The owner's own sale shrinks the position the kept share is counted from, in proportion.
                        var position = t.Coin.Held > 0 ? Math.Round(t.Coin.Position * held / t.Coin.Held, 8, MidpointRounding.AwayFromZero) : held;
                        t.Coin = t.Coin with { Held = held, Position = position };
                        t.LowReads = 0;
                    }
                }
                else
                {
                    t.LowReads = 0;
                    if (held > t.Coin.Held && !(t.LastSoldAt is { } at && now - at <= AfterSaleGrace))
                        t.Coin = t.Coin with { Held = held }; // rounding, within the growth that counts as a buy
                }

                Keep(symbol, t);
            }

            // The buy-back signal: the low since the guard's sale has held for the calm, and the price is the rise above it.
            foreach (var (symbol, rebuy) in _rebuy.ToList())
            {
                if (rebuy.SignalAt is not null || now - rebuy.LowAt < _options.RebuyCalm || ConfirmedMid(symbol, now) is not { } at || at < SignalPrice(rebuy.Low))
                    continue;
                _rebuy[symbol] = rebuy with { SignalAt = now };
                events.Add((Inv($"{symbol}: the low {rebuy.Low} has held since {rebuy.LowAt:u} and the price is {at}: buying back the {rebuy.Sold} sold is the backtested move (the guard never buys)"),
                    new Dictionary<string, string>(StringComparer.Ordinal)
                    {
                        ["symbol"] = symbol, ["event"] = "rebuy-signal", ["sold"] = Inv($"{rebuy.Sold}"), ["low"] = Inv($"{rebuy.Low}"),
                        ["lowAt"] = rebuy.LowAt.ToString("O", CultureInfo.InvariantCulture), ["price"] = Inv($"{at}"),
                        ["signalPrice"] = Inv($"{SignalPrice(rebuy.Low)}"),
                    }));
            }

            snapshot = Snapshot();
        }

        var before = _store.Current.Guard;
        if (!(Same(snapshot.Coins, before?.Coins) && Same(snapshot.Rebuy, before?.Rebuy)))
            Save(snapshot);

        RefreshedAt = now;
        Volatile.Write(ref _waiting, waiting);
        if (waiting.Count > 0)
            LogWaiting(_logger, string.Join(", ", waiting));
        foreach (var (summary, data) in events)
            await RecordAsync(summary, data).ConfigureAwait(false);
        return stops;

        void Keep(string symbol, Tracked t)
        {
            Settle(t, keep, now);
            var stop = ArmedStop(t, drop, keep, now);
            _trigger?.Set(symbol, stop);
            if (stop is { } s)
                stops[symbol] = s;
        }

        void Arm(string symbol, decimal held, decimal at, Tracked? was)
        {
            _coins[symbol] = new Tracked(new GuardCoin(held, at, now, now, 0, held, 0m, Position: held));
            _trigger?.Set(symbol, null); // armed at the price of the moment: nothing to sell yet
            if (_rebuy.Remove(symbol, out var rebuy))
            {
                events.Add((Inv($"{symbol}: bought at {at} after the guard sold {rebuy.Sold}; the buy-back signal is done"),
                    new Dictionary<string, string>(StringComparer.Ordinal)
                    {
                        ["symbol"] = symbol, ["event"] = "rebuy-done", ["sold"] = Inv($"{rebuy.Sold}"), ["low"] = Inv($"{rebuy.Low}"), ["price"] = Inv($"{at}"),
                    }));
            }
            events.Add((Inv($"{symbol}: {(was is null ? "armed" : "re-armed after a buy")} at {at}, half sells at {FirstStop(at, drop)} and the rest at {SecondStop(at, drop)}"),
                Data(symbol, was is null ? "armed" : "re-armed", held, at, was?.Coin.Held, drop)));
        }
    }

    /// <summary>The first stop, <paramref name="drop"/> below <paramref name="peak"/>, rounded down to 8 decimals.</summary>
    public static decimal FirstStop(decimal peak, decimal drop) => StopFor(peak, drop);

    /// <summary>The second stop, for the rest: <see cref="GuardOptions.SecondStopFactor"/> times the drop below the peak.</summary>
    public static decimal SecondStop(decimal peak, decimal drop) => StopFor(peak, drop * GuardOptions.SecondStopFactor);

    /// <summary>The price <paramref name="drop"/> below <paramref name="peak"/>, rounded down to 8 decimals.</summary>
    public static decimal StopFor(decimal peak, decimal drop) => Math.Round(peak * (1 - drop), 8, MidpointRounding.ToZero);

    /// <summary>The lower of the pair's last two mids, when both are fresh and came one after the other; else null.</summary>
    private decimal? ConfirmedMid(string symbol, DateTimeOffset now) =>
        _recent.TryGetValue(symbol, out var r) && r.Previous is { } previous
            && now - r.Last.AsOf <= _maxQuoteAge && r.Last.AsOf <= now && r.Last.AsOf - previous.AsOf <= _maxQuoteAge
            ? Math.Min(previous.Value, r.Last.Value)
            : null;

    /// <summary>The coin's next stop, and since when the mid has stayed at or below it.</summary>
    private static (decimal Stop, DateTimeOffset? Since) NextStop(Tracked t, decimal drop) =>
        t.Coin.Stage == 0 ? (FirstStop(t.Coin.Peak, drop), t.FirstBelowSince) : (SecondStop(t.Coin.Peak, drop), t.SecondBelowSince);

    /// <summary>
    /// The coin's next stop once the mid has stayed at or below it for the confirmation and still is; null before, when
    /// nothing but the kept share is left to sell, and at stage 1 until the stage gap has passed since the first sale.
    /// </summary>
    private decimal? ArmedStop(Tracked t, decimal drop, decimal keep, DateTimeOffset now)
    {
        if (t.Unpriced || t.Coin.Held <= 0 || t.Last is not { } last || Quota(t.Coin, t.Coin.Held, keep) * last.Value < DustQuote)
            return null; // nothing worth selling (a remainder of rounding above the kept share), or no price to sell it at
        if (RestNotBefore(t.Coin) is { } notBefore && now < notBefore)
            return null; // the rest never sells at once with the first half
        var (stop, since) = NextStop(t, drop);
        return since is { } s && now - s >= _options.ConfirmFor && last.Value <= stop ? stop : null;
    }

    /// <summary>
    /// At stage 0, once nothing worth selling is left of the first half but coins above the kept share are (a partial first
    /// sale that recovered, then the owner raised the kept share or sold some by hand), moves the coin to stage 1, so the
    /// second stop guards the rest after the stage gap instead of no stop at all. Called under the gate.
    /// </summary>
    private static void Settle(Tracked t, decimal keep, DateTimeOffset now)
    {
        if (t.Coin.Stage != 0 || t.Exiting)
            return;
        var price = t.Last?.Value ?? t.Coin.Peak;
        if (Quota(t.Coin, t.Coin.Held, keep) * price < DustQuote && (t.Coin.Held - Kept(t.Coin, keep)) * price >= DustQuote)
            t.Coin = t.Coin with { Stage = 1, SoldInStage = 0m, StageAt = now };
    }

    /// <summary>The price that, once the low has held, fires the buy-back signal: <see cref="RebuyRise"/> above the low.</summary>
    private decimal SignalPrice(decimal low) => Math.Round(low * (1 + _options.RebuyRise), 8, MidpointRounding.AwayFromZero);

    private static bool Same<T>(Dictionary<string, T> now, IReadOnlyDictionary<string, T>? saved) where T : class =>
        now.Count == (saved?.Count ?? 0) && now.All(c => saved!.TryGetValue(c.Key, out var was) && Equals(was, c.Value));

    /// <summary>The coins and buy-back lows now. Called under the gate.</summary>
    private Snap Snapshot() =>
        new(_coins.ToDictionary(c => c.Key, c => c.Value.Coin, StringComparer.Ordinal), new Dictionary<string, GuardRebuy>(_rebuy, StringComparer.Ordinal), ++_snapshots);

    /// <summary>
    /// Saves the coins with the engine state, best-effort: they stay in memory, and the next refresh saves them again. A
    /// snapshot older than one already saved is dropped: a refresh's must not undo a sale's.
    /// </summary>
    private void Save(Snap snapshot)
    {
        var (coins, rebuy) = (snapshot.Coins, snapshot.Rebuy);
        try
        {
            lock (_saveGate)
            {
                if (snapshot.Version <= _savedVersion)
                    return;
                _store.Update(s => s with { Guard = (s.Guard ?? new GuardState()) with { Coins = coins.Count == 0 ? null : coins, Rebuy = rebuy.Count == 0 ? null : rebuy } });
                _savedVersion = snapshot.Version;
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidOperationException)
        {
            LogSaveFailed(_logger, ex.Message);
        }
    }

    /// <summary>Once, at the first refresh that can: cancels the orders the engine placed before it was the guard.</summary>
    private async Task CancelLeftoversAsync(CancellationToken cancellationToken)
    {
        if (_leftoversCancelled || _cancelOwnOrders is null)
            return;
        try
        {
            if (await _cancelOwnOrders(cancellationToken).ConfigureAwait(false) is not { } cancelled)
                return; // this engine doesn't hold the lease: tried again at the next refresh
            _leftoversCancelled = true;
            if (cancelled > 0)
            {
                await RecordAsync(Inv($"cancelled {cancelled} open orders the engine placed before it was the guard"), new Dictionary<string, string>(StringComparer.Ordinal)
                {
                    ["event"] = "leftovers-cancelled", ["cancelled"] = Inv($"{cancelled}"),
                }).ConfigureAwait(false);
            }
        }
        catch (Exception ex) when (ex is not OperationCanceledException || !cancellationToken.IsCancellationRequested)
        {
            LogLeftoversFailed(_logger, ex.GetType().Name); // tried again at the next refresh
        }
    }

    private static Dictionary<string, string> Data(string symbol, string ev, decimal held, decimal peak, decimal? heldBefore, decimal drop)
    {
        var data = new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["symbol"] = symbol,
            ["event"] = ev,
            ["held"] = Inv($"{held}"),
            ["peak"] = Inv($"{peak}"),
            ["firstStop"] = Inv($"{FirstStop(peak, drop)}"),
            ["secondStop"] = Inv($"{SecondStop(peak, drop)}"),
            ["dropFraction"] = Inv($"{drop}"),
        };
        if (heldBefore is { } b)
            data["heldBefore"] = Inv($"{b}");
        return data;
    }

    private async Task RecordAsync(string summary, IReadOnlyDictionary<string, string> data)
    {
        LogEvent(_logger, summary);
        if (_journal is null)
            return;
        try
        {
            var now = _time.GetUtcNow();
            await _journal.AppendAsync(new JournalEntry(JournalIds.New(now, JournalKind), now, JournalKind, Actor, null, null, summary, data), CancellationToken.None)
                .ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            LogJournalFailed(_logger, ex.Message); // never stops the guard
        }
    }

    /// <summary>
    /// Sets the fall that sells the first half, as the owner asked from the dashboard: saved with the engine state, journaled
    /// (<c>drop-set</c>), and applied from the next quote. Returns the fall it replaced.
    /// </summary>
    /// <exception cref="ArgumentOutOfRangeException">The fall is outside <see cref="GuardOptions.MinDropFraction"/> to
    /// <see cref="GuardOptions.MaxDropFraction"/>.</exception>
    /// <exception cref="IOException">The engine state couldn't be saved; nothing changed.</exception>
    public async Task<decimal> SetDropAsync(decimal fraction, string by, DateTimeOffset? requestedAt = null) =>
        (await SetAsync(fraction, null, by, requestedAt).ConfigureAwait(false)).DropBefore;

    /// <summary>
    /// Sets the fall that sells the first half and the share of each position the guard never sells (ADR-0034), either or
    /// both, as the owner asked from the dashboard: saved with the engine state at once, journaled (<c>drop-set</c>,
    /// <c>keep-set</c>), applied from the next quote. Returns the values they replaced.
    /// </summary>
    /// <exception cref="ArgumentOutOfRangeException">A value is out of range, or neither is given.</exception>
    /// <exception cref="IOException">The engine state couldn't be saved; nothing changed.</exception>
    public async Task<(decimal DropBefore, decimal KeepBefore)> SetAsync(decimal? drop, decimal? keep, string by, DateTimeOffset? requestedAt = null)
    {
        if (drop is null && keep is null)
            throw new ArgumentOutOfRangeException(nameof(drop), "Nothing to set.");
        if (drop is { } d && !GuardOptions.IsValidDrop(d))
            throw new ArgumentOutOfRangeException(nameof(drop), drop, "The fall must be between 2% and 20%.");
        if (keep is { } k && !GuardOptions.IsValidKeep(k))
            throw new ArgumentOutOfRangeException(nameof(keep), keep, "The kept share must be between 0% and 50%.");
        var (dropBefore, keepBefore) = (DropFraction, KeepFraction);
        var now = _time.GetUtcNow();
        lock (_saveGate)
        {
            _store.Update(s =>
            {
                var g = s.Guard ?? new GuardState();
                return s with { Guard = g with { DropFraction = drop ?? g.DropFraction, KeepFraction = keep ?? g.KeepFraction, SetBy = by, SetAt = now, RequestedAt = requestedAt } };
            });
        }

        // New stops: the time below the old ones doesn't count toward them, so each confirmation starts again from the next
        // quote, and no stop stays armed at its old level meanwhile. A new kept share changes only how much an exit sells.
        if (drop is not null)
        {
            lock (_gate)
            {
                foreach (var (symbol, t) in _coins)
                {
                    t.FirstBelowSince = t.SecondBelowSince = null;
                    _trigger?.Set(symbol, null);
                }
            }

            await RecordAsync(Inv($"the fall that sells set to {Percent(drop.Value)} (was {Percent(dropBefore)}) by {by}; the rest sells at {Percent(drop.Value * GuardOptions.SecondStopFactor)}"),
                new Dictionary<string, string>(StringComparer.Ordinal)
                {
                    ["event"] = "drop-set", ["dropFraction"] = Inv($"{drop.Value}"), ["dropBefore"] = Inv($"{dropBefore}"), ["setBy"] = by,
                }).ConfigureAwait(false);
        }

        if (keep is not null)
        {
            var settledAt = _time.GetUtcNow();
            lock (_gate)
            {
                foreach (var (symbol, t) in _coins)
                {
                    Settle(t, keep.Value, settledAt);
                    _trigger?.Set(symbol, ArmedStop(t, DropFraction, keep.Value, settledAt));
                }
            }

            await RecordAsync(Inv($"the share never sold set to {Percent(keep.Value)} (was {Percent(keepBefore)}) by {by}"),
                new Dictionary<string, string>(StringComparer.Ordinal)
                {
                    ["event"] = "keep-set", ["keepFraction"] = Inv($"{keep.Value}"), ["keepBefore"] = Inv($"{keepBefore}"), ["setBy"] = by,
                }).ConfigureAwait(false);
        }

        return (dropBefore, keepBefore);
    }

    private static string Inv(FormattableString text) => text.ToString(CultureInfo.InvariantCulture);

    /// <summary>A fraction as a percentage for people: 0.075 is "7.5%".</summary>
    internal static string Percent(decimal fraction) => Inv($"{fraction * 100:0.##}%");

    [LoggerMessage(Level = LogLevel.Information, Message = "Guard: {Summary}")]
    private static partial void LogEvent(ILogger logger, string summary);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Guard: balances not read ({Error}); the stops armed stay as they are")]
    private static partial void LogBalancesFailed(ILogger logger, string error);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Guard: coins not saved ({Detail}); tried again at the next refresh")]
    private static partial void LogSaveFailed(ILogger logger, string detail);

    [LoggerMessage(Level = LogLevel.Critical, Message = "Guard: held but without a fresh price, so not guarded: {Symbols}")]
    private static partial void LogWaiting(ILogger logger, string symbols);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Guard: the engine's old open orders not cancelled ({Error}); tried again at the next refresh")]
    private static partial void LogLeftoversFailed(ILogger logger, string error);

    [LoggerMessage(Level = LogLevel.Error, Message = "Guard journal entry not written: {Detail}")]
    private static partial void LogJournalFailed(ILogger logger, string detail);
}

public static class GuardRegistration
{
    /// <summary>
    /// Registers the guard (ADR-0033): <see cref="GuardService"/>, which follows the guarded coins' peaks on every quote, sets
    /// their stops on the protection's trigger once confirmed, and tells the protection how much each exit may sell. Needs
    /// execution, market data, the engine state and the protection (<see cref="ExecutionRegistration.AddCixProtection"/> with
    /// its guard switch on). Register it before the protection, so it sees each quote before the trigger.
    /// </summary>
    public static IServiceCollection AddCixGuard(this IServiceCollection services, GuardOptions options)
    {
        ArgumentNullException.ThrowIfNull(services);
        ArgumentNullException.ThrowIfNull(options);
        options.Validate();
        services.AddSingleton(options);
        services.AddSingleton(sp =>
        {
            var execution = sp.GetRequiredService<ExecutionService>();
            return new GuardService(
                options,
                sp.GetRequiredService<IEngineStateStore>(),
                sp.GetRequiredService<MarketState>(),
                execution.GetBalancesAsync,
                sp.GetRequiredService<TimeProvider>(),
                sp.GetRequiredService<ILogger<GuardService>>(),
                sp.GetService<IJournal>(),
                sp.GetService<ProtectionOptions>()?.MaxQuoteAge,
                sp.GetRequiredService<ProtectionTrigger>(),
                execution.CancelAllOwnOrdersAsync);
        });
        services.AddSingleton<IQuoteListener>(sp => sp.GetRequiredService<GuardService>());

        // The Watchdog field on the dashboard: guard-settings requests in the requests container (AddCixManualRequests).
        services.AddSingleton<GuardSettingsService>();
        services.AddHostedService(sp => sp.GetRequiredService<GuardSettingsService>());
        return services;
    }
}
