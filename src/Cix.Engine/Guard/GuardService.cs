using System.Globalization;
using Cix.Domain.Exchange;
using Cix.Engine.Execution;
using Cix.Engine.Journal;
using Cix.Engine.MarketData;

namespace Cix.Engine.Guard;

/// <summary>The guard (ADR-0033). Bound from the "Guard" section.</summary>
public sealed class GuardOptions
{
    public const string SectionName = "Guard";

    /// <summary>The least and most fall from the peak the owner may set: tighter sells on noise, looser protects little.</summary>
    public const decimal MinDropFraction = 0.02m;

    public const decimal MaxDropFraction = 0.20m;

    /// <summary>
    /// When true, the engine is a guard: it never buys (the risk gate refuses every buy), runs no strategy, scan or agents,
    /// and sells a guarded coin the account holds once its bid falls <see cref="DropFraction"/> below the highest bid since
    /// the owner last bought it.
    /// </summary>
    public bool Enabled { get; set; }

    /// <summary>The pairs guarded; empty means <see cref="DefaultSymbols"/>. Other coins the account holds are left alone.</summary>
    public string[]? Symbols { get; set; }

    /// <summary>The fall from the peak that sells, until the owner sets one from the dashboard.</summary>
    public decimal DropFraction { get; set; } = 0.10m;

    public static readonly IReadOnlyList<string> DefaultSymbols = ["BTC-EUR", "ETH-EUR"];

    /// <summary>The guarded pairs, normalised (<c>BTC-EUR</c>).</summary>
    public IReadOnlyList<string> GuardedSymbols =>
        (Symbols is { Length: > 0 } s ? s : DefaultSymbols).Select(MarketDataPoller.NormaliseSymbol).Distinct(StringComparer.Ordinal).ToList();

    public void Validate()
    {
        if (DropFraction is < MinDropFraction or > MaxDropFraction)
            throw new InvalidOperationException($"Guard:DropFraction must be between {MinDropFraction} and {MaxDropFraction}.");
        if (GuardedSymbols.Any(s => s.Split('-') is not [{ Length: > 0 }, { Length: > 0 }]))
            throw new InvalidOperationException("Guard:Symbols must be pairs like BTC-EUR.");
    }

    public static bool IsValidDrop(decimal fraction) => fraction is >= MinDropFraction and <= MaxDropFraction;
}

/// <summary>A guarded coin as the dashboard shows it: held, its peak, and the stop that trails it.</summary>
public sealed record GuardCoinView(string Symbol, decimal Held, decimal Peak, DateTimeOffset PeakAt, DateTimeOffset ArmedAt, decimal Stop);

/// <summary>
/// The guard's stops (ADR-0033): for each guarded coin the account holds, a stop <see cref="GuardOptions.DropFraction"/> below
/// the highest bid since the guard armed it. A coin is armed at the bid of the moment the guard first sees it held, and again
/// whenever its balance grows (the owner bought more), so a fresh buy is never sold at once for a fall that happened before
/// it. The <see cref="ProtectionService"/> takes these stops in place of the position plans and sells exactly as it sells a
/// stop-loss: on a fresh book, with immediate-or-cancel limits, through the risk gate, through a pause.
/// </summary>
/// <remarks>
/// Peaks follow every valid quote in memory and are saved with the engine state at each refresh where they changed, so a
/// restart keeps them (losing at most one refresh of a rising market, which only leaves the stop a little lower).
/// </remarks>
public sealed partial class GuardService : IQuoteListener
{
    public const string Actor = "guard";
    public const string JournalKind = "guard";

    /// <summary>Holdings worth less than this (in the quote currency) are dust: not guarded, and disarmed once sold.</summary>
    public const decimal DustQuote = 1m;

    /// <summary>How much a balance must grow to count as a new buy rather than rounding: 0.1%.</summary>
    public const decimal GrowthFraction = 0.001m;

    private readonly GuardOptions _options;
    private readonly IEngineStateStore _store;
    private readonly MarketState _market;
    private readonly Func<CancellationToken, Task<IReadOnlyList<Balance>>> _balances;
    private readonly IJournal? _journal;
    private readonly TimeProvider _time;
    private readonly ILogger<GuardService> _logger;
    private readonly TimeSpan _maxQuoteAge;
    private readonly HashSet<string> _symbols;
    private readonly Lock _gate = new();

    /// <summary>The highest bid seen per armed coin since the last refresh saved it; only ever rises.</summary>
    private readonly Dictionary<string, decimal> _livePeaks = new(StringComparer.Ordinal);

    private IReadOnlyList<GuardCoinView> _view = [];

    public GuardService(
        GuardOptions options,
        IEngineStateStore store,
        MarketState market,
        Func<CancellationToken, Task<IReadOnlyList<Balance>>> balances,
        TimeProvider time,
        ILogger<GuardService> logger,
        IJournal? journal = null,
        TimeSpan? maxQuoteAge = null)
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
        _symbols = options.GuardedSymbols.ToHashSet(StringComparer.Ordinal);
        foreach (var (symbol, coin) in store.Current.Guard?.Coins ?? new Dictionary<string, GuardCoin>())
            _livePeaks[symbol] = coin.Peak;
    }

    /// <summary>The guarded pairs.</summary>
    public IReadOnlyList<string> Symbols => _options.GuardedSymbols;

    /// <summary>The fall from the peak that sells now: the owner's setting, or the configured default.</summary>
    public decimal DropFraction => _store.Current.Guard?.DropFraction ?? _options.DropFraction;

    /// <summary>The guarded coins held at the last refresh, with their peaks and stops.</summary>
    public IReadOnlyList<GuardCoinView> Coins => Volatile.Read(ref _view);

    /// <summary>When the stops were last worked out.</summary>
    public DateTimeOffset? RefreshedAt { get; private set; }

    /// <summary>Follows the peak of every armed coin on each valid quote. Never sells: the protection's trigger does.</summary>
    public void OnQuote(MarketQuote quote)
    {
        ArgumentNullException.ThrowIfNull(quote);
        if (!quote.IsValid)
            return;
        var symbol = MarketDataPoller.NormaliseSymbol(quote.Symbol);
        if (!_symbols.Contains(symbol))
            return;
        lock (_gate)
        {
            if (_livePeaks.TryGetValue(symbol, out var peak) && quote.Bid > peak)
                _livePeaks[symbol] = quote.Bid;
        }
    }

    /// <summary>
    /// The stop for each guarded coin the account holds, by symbol, after updating each coin's holding and peak and saving
    /// them. Null when the balances can't be read, so the protection keeps the stops it has.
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

        var now = _time.GetUtcNow();
        var drop = DropFraction;
        var before = _store.Current.Guard ?? new GuardState();
        var coins = new Dictionary<string, GuardCoin>(before.Coins ?? new Dictionary<string, GuardCoin>(), StringComparer.Ordinal);
        var stops = new Dictionary<string, decimal>(StringComparer.Ordinal);
        var events = new List<(string Summary, Dictionary<string, string> Data)>();

        foreach (var symbol in _options.GuardedSymbols)
        {
            var currency = symbol.Split('-')[0];
            var held = balances.Where(b => string.Equals(b.Currency, currency, StringComparison.OrdinalIgnoreCase)).Sum(b => b.Total);
            var quote = _market.Quote(symbol) is { IsValid: true } q && now - q.AsOf <= _maxQuoteAge && q.AsOf <= now ? q : null;
            coins.TryGetValue(symbol, out var coin);

            // Nothing held, or dust: not a position to guard. Without a price, dust can't be told from a holding, so a coin
            // already armed stays armed (the protection sells only on a fresh book anyway).
            if (held <= 0 || (quote is not null && held * quote.Bid < DustQuote))
            {
                if (coin is not null)
                {
                    coins.Remove(symbol);
                    events.Add((Inv($"{symbol}: no longer held, the guard is off for it"), new Dictionary<string, string>(StringComparer.Ordinal)
                    {
                        ["symbol"] = symbol, ["event"] = "disarmed", ["held"] = Inv($"{held}"), ["peak"] = Inv($"{coin.Peak}"),
                    }));
                }

                lock (_gate)
                    _livePeaks.Remove(symbol);
                continue;
            }

            if (coin is null || held > coin.Held * (1 + GrowthFraction))
            {
                if (quote is null)
                {
                    if (coin is not null) // grew but can't be re-armed without a price: keep guarding it as it was
                        stops[symbol] = StopFor(coin.Peak, drop);
                    continue;
                }

                var armed = new GuardCoin(held, quote.Bid, now, now);
                events.Add((Inv($"{symbol}: {(coin is null ? "armed" : "re-armed after a buy")} at bid {quote.Bid}, stop {StopFor(quote.Bid, drop)} ({drop:P1} below)"),
                    new Dictionary<string, string>(StringComparer.Ordinal)
                    {
                        ["symbol"] = symbol, ["event"] = coin is null ? "armed" : "re-armed", ["held"] = Inv($"{held}"), ["heldBefore"] = Inv($"{coin?.Held ?? 0m}"),
                        ["peak"] = Inv($"{quote.Bid}"), ["stop"] = Inv($"{StopFor(quote.Bid, drop)}"), ["dropFraction"] = Inv($"{drop}"),
                    }));
                coin = armed;
                lock (_gate)
                    _livePeaks[symbol] = quote.Bid;
            }
            else
            {
                decimal live;
                lock (_gate)
                    live = _livePeaks.GetValueOrDefault(symbol);
                var peak = Math.Max(coin.Peak, Math.Max(live, quote?.Bid ?? 0m));
                coin = coin with { Held = held, Peak = peak, PeakAt = peak > coin.Peak ? now : coin.PeakAt };
                lock (_gate)
                    _livePeaks[symbol] = peak;
            }

            coins[symbol] = coin;
            stops[symbol] = StopFor(coin.Peak, drop);
        }

        var unchanged = coins.Count == (before.Coins?.Count ?? 0)
            && coins.All(c => before.Coins!.TryGetValue(c.Key, out var was) && was == c.Value);
        if (!unchanged)
        {
            try
            {
                _store.Update(s => s with { Guard = (s.Guard ?? new GuardState()) with { Coins = coins.Count == 0 ? null : coins } });
            }
            catch (IOException ex)
            {
                // The stops still hold in memory and are armed; the next refresh saves them again.
                LogSaveFailed(_logger, ex.Message);
            }
        }

        RefreshedAt = now;
        Volatile.Write(ref _view, coins.OrderBy(c => c.Key, StringComparer.Ordinal)
            .Select(c => new GuardCoinView(c.Key, c.Value.Held, c.Value.Peak, c.Value.PeakAt, c.Value.ArmedAt, StopFor(c.Value.Peak, drop))).ToList());
        foreach (var (summary, data) in events)
            await RecordAsync(summary, data).ConfigureAwait(false);
        return stops;
    }

    /// <summary>The stop <paramref name="drop"/> below <paramref name="peak"/>, rounded down to 8 decimals.</summary>
    public static decimal StopFor(decimal peak, decimal drop) => Math.Round(peak * (1 - drop), 8, MidpointRounding.ToZero);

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

    [LoggerMessage(Level = LogLevel.Warning, Message = "Guard: peaks not saved ({Detail}); tried again at the next refresh")]
    private static partial void LogSaveFailed(ILogger logger, string detail);

    [LoggerMessage(Level = LogLevel.Error, Message = "Guard journal entry not written: {Detail}")]
    private static partial void LogJournalFailed(ILogger logger, string detail);
}

public static class GuardRegistration
{
    /// <summary>
    /// Registers the guard (ADR-0033): <see cref="GuardService"/>, which follows the guarded coins' peaks on every quote and
    /// gives the protection its stops. Needs execution, market data and the engine state.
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
                sp.GetService<ProtectionOptions>()?.MaxQuoteAge);
        });
        services.AddSingleton<IQuoteListener>(sp => sp.GetRequiredService<GuardService>());
        return services;
    }
}
