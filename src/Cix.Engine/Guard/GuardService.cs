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
        if (GuardedSymbols.Any(s => s.Split('-') is not [{ Length: > 0 }, { Length: > 0 }]))
            throw new InvalidOperationException("Guard:Symbols must be pairs like BTC-EUR.");
    }

    public static bool IsValidDrop(decimal fraction) => fraction is >= MinDropFraction and <= MaxDropFraction;
}

/// <summary>A guarded coin as the dashboard shows it.</summary>
/// <param name="Stage">0: the next stop sells half; 1: it sells the rest.</param>
/// <param name="Stop">The stop that sells next: <paramref name="FirstStop"/> at stage 0, <paramref name="SecondStop"/> at 1.</param>
/// <param name="BelowSince">Since when the mid has been at or below <paramref name="Stop"/>, while it waits for confirmation.</param>
/// <param name="Armed">Whether the stop is confirmed and handed to the protection, which sells on a fresh book.</param>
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
    bool Armed);

/// <summary>
/// The guard's stops (ADR-0033). For each guarded coin the account holds, the peak is the highest confirmed mid since the
/// guard armed it; half is sold once the mid has stayed <see cref="DropFraction"/> or more below the peak for
/// <see cref="GuardOptions.ConfirmFor"/>, and the rest once it has stayed <see cref="GuardOptions.SecondStopFactor"/> times as
/// far below. A coin is armed at the price of the moment the guard first sees it held, and again whenever its balance grows
/// (the owner bought more), so a fresh buy is never sold for a fall that happened before it.
/// </summary>
/// <remarks>
/// The guard arms a coin's stop on the <see cref="ProtectionTrigger"/> only once it is confirmed, and drops it as soon as the
/// mid is back above, so the <see cref="ProtectionService"/> sells exactly as it sells a stop-loss: on a fresh book (its mid at
/// or below the stop), with immediate-or-cancel limits, through the risk gate, through a pause; at most
/// <see cref="MaxSell"/>. Coins live in memory and are saved with the engine state at each refresh where they changed, so a
/// restart keeps the peaks and stages (the confirmation starts again).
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
    /// How long after the guard's own sale a balance no lower than before it is taken for a read from before the sale, not a
    /// buy: the exchange may report the old balance for a moment.
    /// </summary>
    public static readonly TimeSpan AfterSaleGrace = TimeSpan.FromMinutes(1);

    /// <summary>Reads in a row a balance must stay lower (or empty) before the guard believes it: one bad read changes nothing.</summary>
    public const int LowReadsToBelieve = 2;

    private readonly GuardOptions _options;
    private readonly IEngineStateStore _store;
    private readonly MarketState _market;
    private readonly Func<CancellationToken, Task<IReadOnlyList<Balance>>> _balances;
    private readonly Func<CancellationToken, Task<int>>? _cancelOwnOrders;
    private readonly ProtectionTrigger? _trigger;
    private readonly IJournal? _journal;
    private readonly TimeProvider _time;
    private readonly ILogger<GuardService> _logger;
    private readonly TimeSpan _maxQuoteAge;
    private readonly HashSet<string> _symbols;
    private readonly Lock _gate = new();
    private readonly Dictionary<string, Tracked> _coins = new(StringComparer.Ordinal);
    private bool _leftoversCancelled;

    /// <summary>A coin in memory: what is saved, and what only matters while the engine runs.</summary>
    private sealed class Tracked(GuardCoin coin)
    {
        public GuardCoin Coin = coin;

        /// <summary>The last fresh mid seen since the coin was armed, for the next peak.</summary>
        public (decimal Mid, DateTimeOffset AsOf)? Last;

        /// <summary>Since when the mid has stayed at or below the first and second stops.</summary>
        public DateTimeOffset? FirstBelowSince, SecondBelowSince;

        /// <summary>Balance reads in a row lower than <see cref="GuardCoin.Held"/>.</summary>
        public int LowReads;

        /// <summary>The balance grew but there was no fresh price to re-arm it at: no stop until there is.</summary>
        public bool Unpriced;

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
        Func<CancellationToken, Task<int>>? cancelOwnOrders = null)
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
            if (_symbols.Contains(symbol) && coin.Held > 0 && coin.Peak > 0)
                _coins[symbol] = new Tracked(coin with { Stage = Math.Clamp(coin.Stage, 0, 1), StageBase = coin.StageBase > 0 ? coin.StageBase : coin.Held });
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

    /// <summary>The guarded coins held now, with their peaks and stops.</summary>
    public IReadOnlyList<GuardCoinView> Coins
    {
        get
        {
            var drop = DropFraction;
            var now = _time.GetUtcNow();
            lock (_gate)
            {
                return _coins.OrderBy(c => c.Key, StringComparer.Ordinal).Select(c =>
                {
                    var (stop, since) = NextStop(c.Value, drop);
                    return new GuardCoinView(c.Key, c.Value.Coin.Held, c.Value.Coin.Peak, c.Value.Coin.PeakAt, c.Value.Coin.ArmedAt, c.Value.Coin.Stage, stop,
                        FirstStop(c.Value.Coin.Peak, drop), SecondStop(c.Value.Coin.Peak, drop), since, ArmedStop(c.Value, drop, now) is not null);
                }).ToList();
            }
        }
    }

    /// <summary>When the balances were last read and the stops worked out.</summary>
    public DateTimeOffset? RefreshedAt { get; private set; }

    /// <summary>
    /// On each fresh, valid quote of an armed coin: raises the peak on two consecutive mids above it, follows how long the mid
    /// has stayed below each stop, and arms or drops the coin's stop on the trigger. Never sells: the protection does.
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
        lock (_gate)
        {
            if (!_coins.TryGetValue(symbol, out var t) || quote.AsOf < t.Coin.ArmedAt)
                return;
            if (t.Last is { } last && quote.AsOf <= last.AsOf)
                return; // an older or repeated quote: the newer one already counted

            var mid = quote.Mid;
            if (t.Last is { } previous && quote.AsOf - previous.AsOf <= _maxQuoteAge)
            {
                // Two fresh mids in a row above the peak: one spike alone never raises it.
                var confirmed = Math.Min(previous.Mid, mid);
                if (confirmed > t.Coin.Peak)
                {
                    t.Coin = t.Coin with { Peak = confirmed, PeakAt = quote.AsOf };
                    if (t.Coin.Stage != 0 || t.Coin.SoldInStage != 0)
                        t.Coin = t.Coin with { Stage = 0, StageBase = t.Coin.Held, SoldInStage = 0m }; // a new high: half first again
                }
            }

            t.Last = (mid, quote.AsOf);
            t.FirstBelowSince = mid <= FirstStop(t.Coin.Peak, drop) ? t.FirstBelowSince ?? quote.AsOf : null;
            t.SecondBelowSince = mid <= SecondStop(t.Coin.Peak, drop) ? t.SecondBelowSince ?? quote.AsOf : null;
            _trigger?.Set(symbol, ArmedStop(t, drop, now));
        }
    }

    /// <summary>
    /// The most the exit now starting on <paramref name="symbol"/> may sell: what is left of the first half at stage 0, and
    /// what the guard counted held at stage 1, so coins the owner buys during an exit aren't sold with it. Null when the
    /// guard doesn't hold the coin.
    /// </summary>
    public decimal? MaxSell(string symbol)
    {
        lock (_gate)
        {
            if (!_coins.TryGetValue(MarketDataPoller.NormaliseSymbol(symbol), out var t))
                return null;
            var c = t.Coin;
            return c.Stage == 0
                ? Math.Max(0m, Math.Min(c.StageBase, c.Held + c.SoldInStage) / 2 - c.SoldInStage)
                : c.Held;
        }
    }

    /// <summary>
    /// A protective exit ended: what it sold comes off the holding, and once a stage's exit is done the next stage applies
    /// (the second stop for the rest). An exit the book didn't confirm, or that recovered, leaves the stage as it is.
    /// </summary>
    public void OnExitEnded(string symbol, ExitOutcome outcome, decimal sold)
    {
        symbol = MarketDataPoller.NormaliseSymbol(symbol);
        var now = _time.GetUtcNow();
        var drop = DropFraction;
        string? summary = null;
        lock (_gate)
        {
            if (!_coins.TryGetValue(symbol, out var t))
                return;
            if (sold > 0)
            {
                t.Coin = t.Coin with { Held = Math.Max(0m, t.Coin.Held - sold), SoldInStage = t.Coin.SoldInStage + sold };
                t.LastSold = sold;
                t.LastSoldAt = now;
                t.LowReads = 0;
            }

            if (outcome == ExitOutcome.Exited && t.Coin.Stage == 0)
            {
                t.Coin = t.Coin with { Stage = 1, SoldInStage = 0m };
                summary = Inv($"{symbol}: first half sold ({sold}); the rest sells at {SecondStop(t.Coin.Peak, drop)}");
            }

            _trigger?.Set(symbol, ArmedStop(t, drop, now));
        }

        if (summary is not null)
            LogEvent(_logger, summary);
    }

    /// <summary>
    /// Reads the balances, arms, re-arms or disarms each guarded coin, saves them, and returns the confirmed stops by symbol
    /// (a stop still waiting for its confirmation isn't one). Null when the balances can't be read, so the protection keeps
    /// the stops it has. At the first refresh, cancels the orders the engine placed before it was the guard.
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
        var stops = new Dictionary<string, decimal>(StringComparer.Ordinal);
        var events = new List<(string Summary, Dictionary<string, string> Data)>();
        Dictionary<string, GuardCoin> coins;
        lock (_gate)
        {
            foreach (var symbol in _options.GuardedSymbols)
            {
                var currency = symbol.Split('-')[0];
                var held = balances.Where(b => string.Equals(b.Currency, currency, StringComparison.OrdinalIgnoreCase)).Sum(b => b.Total);
                var quote = _market.Quote(symbol) is { IsValid: true } q && now - q.AsOf <= _maxQuoteAge && q.AsOf <= now ? q : null;
                _coins.TryGetValue(symbol, out var t);

                // Nothing held, or dust: not a position to guard. Believed only when reads in a row say so; without a price,
                // dust can't be told from a holding, so a coin armed stays armed.
                var dust = held <= 0 || (quote is not null && held * quote.Mid < DustQuote);
                if (dust)
                {
                    if (t is not null && ++t.LowReads >= LowReadsToBelieve)
                    {
                        _coins.Remove(symbol);
                        _trigger?.Set(symbol, null);
                        events.Add((Inv($"{symbol}: no longer held, the guard is off for it"), Data(symbol, "disarmed", held, t.Coin.Peak, null, drop)));
                    }
                    else if (t is not null && ArmedStop(t, drop, now) is { } kept)
                        stops[symbol] = kept;
                    continue;
                }

                var grew = t is not null && held > t.Coin.Held * (1 + GrowthFraction);
                if (grew && t!.LastSoldAt is { } soldAt && now - soldAt <= AfterSaleGrace && held <= (t.Coin.Held + t.LastSold) * (1 + GrowthFraction))
                    grew = false; // a balance from before the guard's own sale, not a buy

                if (t is null || grew)
                {
                    if (quote is null)
                    {
                        if (t is not null)
                        {
                            t.Unpriced = true; // a buy without a price to arm it at: no stop until there is one
                            _trigger?.Set(symbol, null);
                        }

                        continue;
                    }

                    var armed = new Tracked(new GuardCoin(held, quote.Mid, now, now, 0, held, 0m));
                    events.Add((Inv($"{symbol}: {(t is null ? "armed" : "re-armed after a buy")} at {quote.Mid}, half sells at {FirstStop(quote.Mid, drop)} and the rest at {SecondStop(quote.Mid, drop)}"),
                        Data(symbol, t is null ? "armed" : "re-armed", held, quote.Mid, t?.Coin.Held ?? 0m, drop)));
                    _coins[symbol] = armed;
                    _trigger?.Set(symbol, null);
                    continue; // armed at the price of the moment: nothing to sell yet
                }

                t.Unpriced = false;
                if (held < t.Coin.Held)
                {
                    // The owner sold some by hand, or one read was wrong: believed only once reads in a row show it.
                    if (++t.LowReads >= LowReadsToBelieve)
                    {
                        t.Coin = t.Coin with { Held = held };
                        t.LowReads = 0;
                    }
                }
                else
                {
                    t.LowReads = 0;
                    if (held > t.Coin.Held && !(t.LastSoldAt is { } at && now - at <= AfterSaleGrace))
                        t.Coin = t.Coin with { Held = held }; // rounding, within the growth that counts as a buy
                }

                if (ArmedStop(t, drop, now) is { } stop)
                    stops[symbol] = stop;
            }

            coins = _coins.ToDictionary(c => c.Key, c => c.Value.Coin, StringComparer.Ordinal);
        }

        var before = _store.Current.Guard?.Coins;
        var unchanged = coins.Count == (before?.Count ?? 0) && coins.All(c => before!.TryGetValue(c.Key, out var was) && was == c.Value);
        if (!unchanged)
        {
            try
            {
                _store.Update(s => s with { Guard = (s.Guard ?? new GuardState()) with { Coins = coins.Count == 0 ? null : coins } });
            }
            catch (IOException ex)
            {
                // The coins stay in memory and the stops armed; the next refresh saves them again.
                LogSaveFailed(_logger, ex.Message);
            }
        }

        RefreshedAt = now;
        foreach (var (summary, data) in events)
            await RecordAsync(summary, data).ConfigureAwait(false);
        return stops;
    }

    /// <summary>The first stop, <paramref name="drop"/> below <paramref name="peak"/>, rounded down to 8 decimals.</summary>
    public static decimal FirstStop(decimal peak, decimal drop) => StopFor(peak, drop);

    /// <summary>The second stop, for the rest: <see cref="GuardOptions.SecondStopFactor"/> times the drop below the peak.</summary>
    public static decimal SecondStop(decimal peak, decimal drop) => StopFor(peak, drop * GuardOptions.SecondStopFactor);

    /// <summary>The price <paramref name="drop"/> below <paramref name="peak"/>, rounded down to 8 decimals.</summary>
    public static decimal StopFor(decimal peak, decimal drop) => Math.Round(peak * (1 - drop), 8, MidpointRounding.ToZero);

    /// <summary>The coin's next stop, and since when the mid has stayed at or below it.</summary>
    private static (decimal Stop, DateTimeOffset? Since) NextStop(Tracked t, decimal drop) =>
        t.Coin.Stage == 0 ? (FirstStop(t.Coin.Peak, drop), t.FirstBelowSince) : (SecondStop(t.Coin.Peak, drop), t.SecondBelowSince);

    /// <summary>The coin's next stop once the mid has stayed at or below it for the confirmation; null before.</summary>
    private decimal? ArmedStop(Tracked t, decimal drop, DateTimeOffset now)
    {
        if (t.Unpriced)
            return null;
        var (stop, since) = NextStop(t, drop);
        return since is { } s && now - s >= _options.ConfirmFor ? stop : null;
    }

    /// <summary>Once, at the first refresh that can: cancels the orders the engine placed before it was the guard.</summary>
    private async Task CancelLeftoversAsync(CancellationToken cancellationToken)
    {
        if (_leftoversCancelled || _cancelOwnOrders is null)
            return;
        try
        {
            var cancelled = await _cancelOwnOrders(cancellationToken).ConfigureAwait(false);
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

    private static string Inv(FormattableString text) => text.ToString(CultureInfo.InvariantCulture);

    [LoggerMessage(Level = LogLevel.Information, Message = "Guard: {Summary}")]
    private static partial void LogEvent(ILogger logger, string summary);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Guard: balances not read ({Error}); the stops armed stay as they are")]
    private static partial void LogBalancesFailed(ILogger logger, string error);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Guard: coins not saved ({Detail}); tried again at the next refresh")]
    private static partial void LogSaveFailed(ILogger logger, string detail);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Guard: the engine's old open orders not cancelled ({Error}); tried again at the next refresh")]
    private static partial void LogLeftoversFailed(ILogger logger, string error);

    [LoggerMessage(Level = LogLevel.Error, Message = "Guard journal entry not written: {Detail}")]
    private static partial void LogJournalFailed(ILogger logger, string detail);
}

public static class GuardRegistration
{
    /// <summary>
    /// Registers the guard (ADR-0033): <see cref="GuardService"/>, which follows the guarded coins' peaks on every quote, arms
    /// their stops on the protection's trigger once confirmed, and gives the protection its stops and how much to sell. Needs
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
        return services;
    }
}
