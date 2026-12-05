using Cix.Domain.Exchange;
using Cix.Engine.Execution;
using Cix.Engine.Guard;
using Cix.Engine.Status;
using Microsoft.Extensions.Logging.Abstractions;

namespace Cix.Engine.Tests;

/// <summary>
/// The guard (ADR-0033): the owner trades BTC and ETH by hand, and the engine sells a coin once its bid falls the owner's
/// percentage below the highest bid since they last bought it. Andrei's brief after the sells of 4–5 December 2026, when a stop
/// from a 6 EUR engine buy sold his own coins and every new buy minutes later.
/// </summary>
public sealed class GuardTests
{
    private const string Btc = Rig.Btc;

    private sealed class GuardRig
    {
        public GuardRig(decimal btc = 0.001m, decimal drop = 0.10m, IEngineStateStore? store = null)
        {
            Rig = new Rig(eur: 200m, btc: btc, store: store);
            Options = new GuardOptions { Enabled = true, DropFraction = drop };
            Guard = NewGuard(Rig.Store);
            Protection = new ProtectionRig(Rig, stops: Guard.StopsAsync);
        }

        public Rig Rig { get; }
        public GuardOptions Options { get; }
        public GuardService Guard { get; }
        public ProtectionRig Protection { get; }

        public GuardService NewGuard(IEngineStateStore store) =>
            new(Options, store, Rig.State, Rig.Exchange.GetBalancesAsync, Rig.Time, NullLogger<GuardService>.Instance, Rig.Journal);

        /// <summary>A quote to the market state, the paper exchange and the guard, as the poller delivers one.</summary>
        public void Quote(decimal bid, decimal ask)
        {
            Rig.Quote(bid, ask);
            Guard.OnQuote(Rig.State.Quote(Btc)!);
        }

        /// <summary>One plan refresh of the protection, with the guard's stops, and any exit it starts run to its end.</summary>
        public async Task<int> RefreshAsync()
        {
            var started = await Protection.Service.RefreshAsync(CancellationToken.None);
            await Protection.Service.WhenIdleAsync();
            return started;
        }

        public IReadOnlyList<Journal.JournalEntry> GuardEntries(string? ev = null) =>
            Rig.Journal.Entries.Where(e => e.Kind == GuardService.JournalKind && (ev is null || e.Data?["event"] == ev)).ToList();
    }

    [Fact]
    public async Task AHeldCoin_IsArmedAtTheBid_WithItsStopTheDropBelow()
    {
        var g = new GuardRig(drop: 0.10m);

        var started = await g.RefreshAsync();

        Assert.Equal(0, started);
        Assert.Equal(54_000m, g.Protection.Trigger.StopFor(Btc)); // 10% under the 60,000 bid
        var coin = Assert.Single(g.Guard.Coins);
        Assert.Equal((Btc, 0.001m, 60_000m, 54_000m), (coin.Symbol, coin.Held, coin.Peak, coin.Stop));
        Assert.Equal(60_000m, g.Rig.Store.Current.Guard!.Coins![Btc].Peak); // saved, so a restart keeps it
        var armed = Assert.Single(g.GuardEntries("armed"));
        Assert.Equal((54_000m, 0.10m), (ProtectionRig.D(armed.Data!["stop"]), ProtectionRig.D(armed.Data["dropFraction"])));
    }

    [Fact]
    public async Task TheStopTrailsThePeak_AndAFallOfTheDropFromItSellsEverything()
    {
        var g = new GuardRig(drop: 0.10m);
        await g.RefreshAsync();

        g.Quote(70_000m, 70_010m); // a new high
        await g.RefreshAsync();
        Assert.Equal(63_000m, g.Protection.Trigger.StopFor(Btc));
        Assert.Equal(0.001m, await g.Protection.Held());

        g.Quote(62_900m, 62_910m); // 10.1% under the peak
        var started = await g.RefreshAsync();

        Assert.Equal(1, started);
        Assert.Equal(0m, await g.Protection.Held());
        var order = Assert.Single(g.Protection.Orders());
        Assert.Equal((63_000m, "placed"), (ProtectionRig.D(order.Data!["stop"]), order.Data["status"]));
    }

    [Fact]
    public async Task AFallShorterThanTheDrop_SellsNothing()
    {
        var g = new GuardRig(drop: 0.10m);
        await g.RefreshAsync();
        g.Quote(70_000m, 70_010m);
        await g.RefreshAsync();

        g.Quote(63_100m, 63_110m); // 9.9% under the peak

        Assert.Equal(0, await g.RefreshAsync());
        Assert.Equal(0.001m, await g.Protection.Held());
        Assert.Empty(g.Protection.Orders());
    }

    [Fact]
    public async Task ABuyAfterAFall_ReArmsAtItsOwnPrice_AndIsNotSoldForTheFallBeforeIt()
    {
        var g = new GuardRig(drop: 0.05m);
        await g.RefreshAsync();
        g.Quote(70_000m, 70_010m);
        await g.RefreshAsync(); // peak 70,000, stop 66,500

        g.Quote(67_000m, 67_010m); // down 4.3%: no sale
        await g.RefreshAsync();
        g.Rig.Exchange.ExtraBalances["BTC"] = 0.002m; // the owner buys more by hand
        await g.RefreshAsync();

        Assert.Equal(63_650m, g.Protection.Trigger.StopFor(Btc)); // re-armed: 5% under 67,000, not under the old 70,000 peak
        Assert.Single(g.GuardEntries("re-armed"));
        g.Quote(66_000m, 66_010m); // below the old stop, above the new one
        Assert.Equal(0, await g.RefreshAsync());
        Assert.Empty(g.Protection.Orders());
        Assert.Equal(0.003m, g.Guard.Coins.Single().Held);
    }

    [Fact]
    public async Task ASaleByTheOwner_KeepsThePeak()
    {
        var g = new GuardRig(btc: 0.002m, drop: 0.10m);
        await g.RefreshAsync();
        g.Quote(70_000m, 70_010m);
        await g.RefreshAsync();

        g.Rig.Exchange.ExtraBalances["BTC"] = -0.001m; // the owner sells half by hand
        await g.RefreshAsync();

        Assert.Equal(63_000m, g.Protection.Trigger.StopFor(Btc));
        Assert.Equal(0.001m, g.Guard.Coins.Single().Held);
        Assert.Empty(g.GuardEntries("re-armed"));
    }

    [Fact]
    public async Task OnceSold_TheCoinIsDisarmed_AndTheNextBuyIsArmedAfresh()
    {
        var g = new GuardRig(drop: 0.10m);
        await g.RefreshAsync();
        g.Quote(70_000m, 70_010m);
        await g.RefreshAsync();
        g.Quote(60_000m, 60_010m);
        await g.RefreshAsync(); // sold
        await g.RefreshAsync(); // nothing held now

        Assert.Empty(g.Guard.Coins);
        Assert.Null(g.Rig.Store.Current.Guard!.Coins);
        Assert.Single(g.GuardEntries("disarmed"));

        g.Rig.Exchange.ExtraBalances["BTC"] = 0.001m; // a new buy at 60,000
        await g.RefreshAsync();

        Assert.Equal(54_000m, g.Protection.Trigger.StopFor(Btc)); // 10% under 60,000, not under the old 70,000 peak
        Assert.Single(g.Protection.Orders()); // the one sale, nothing since
    }

    [Fact]
    public async Task APositionPlanFromAnOldBuy_IsIgnored_OnlyTheGuardsStopsApply()
    {
        var g = new GuardRig(drop: 0.10m);
        g.Protection.Plan(Btc, stop: 61_000m); // above the bid: the plans would sell at once

        Assert.Equal(0, await g.RefreshAsync());
        Assert.Equal(54_000m, g.Protection.Trigger.StopFor(Btc));
        Assert.Equal(0.001m, await g.Protection.Held());
        Assert.True(g.Protection.Service.ExternalStops);
    }

    [Fact]
    public async Task ARestart_KeepsThePeak()
    {
        var store = new InMemoryEngineStateStore();
        var g = new GuardRig(store: store);
        await g.RefreshAsync();
        g.Quote(70_000m, 70_010m);
        await g.RefreshAsync();

        var restarted = g.NewGuard(store); // same state, fresh memory
        var stops = await restarted.StopsAsync(CancellationToken.None);

        Assert.Equal(63_000m, stops![Btc]);
    }

    [Fact]
    public async Task DustIsNotGuarded()
    {
        var g = new GuardRig(btc: 0.00001m); // 0.60 EUR

        await g.RefreshAsync();

        Assert.Null(g.Protection.Trigger.StopFor(Btc));
        Assert.Empty(g.Guard.Coins);
    }

    [Fact]
    public async Task UnreadableBalances_KeepTheArmedStops()
    {
        var g = new GuardRig();
        await g.RefreshAsync();

        g.Rig.Exchange.FailBalances = true;
        var stops = await g.Guard.StopsAsync(CancellationToken.None);
        await g.RefreshAsync();

        Assert.Null(stops);
        Assert.Equal(54_000m, g.Protection.Trigger.StopFor(Btc));
    }

    [Fact]
    public async Task WithoutAFreshPrice_ANewHoldingIsNotArmedYet()
    {
        var g = new GuardRig();
        g.Rig.Time.Advance(TimeSpan.FromMinutes(5)); // the last quote is stale now

        var stops = await g.Guard.StopsAsync(CancellationToken.None);

        Assert.Empty(stops!);
        Assert.Empty(g.Guard.Coins);
    }

    [Fact]
    public async Task AnInvalidQuote_DoesNotMoveThePeak()
    {
        var g = new GuardRig();
        await g.RefreshAsync();

        g.Guard.OnQuote(new MarketQuote(Btc, 90_000m, 0.01m, 80_000m, 0.01m, g.Rig.Time.GetUtcNow())); // a crossed book
        await g.RefreshAsync();

        Assert.Equal(54_000m, g.Protection.Trigger.StopFor(Btc));
    }

    [Fact]
    public async Task AQuoteForAnotherCoin_DoesNotMoveThePeak()
    {
        var g = new GuardRig();
        await g.RefreshAsync();

        g.Guard.OnQuote(new MarketQuote("SOL-EUR", 90_000m, 0.01m, 90_010m, 0.01m, g.Rig.Time.GetUtcNow()));
        await g.RefreshAsync();

        Assert.Equal(54_000m, g.Protection.Trigger.StopFor(Btc));
    }

    [Fact]
    public async Task TheStatus_ShowsTheDrop_AndEachGuardedCoinWithItsPeakAndStop()
    {
        var g = new GuardRig(drop: 0.07m);
        await g.RefreshAsync();

        var status = new EngineStatusService(g.Rig.Execution, g.Rig.KillSwitch, g.Rig.State, Rig.Limits, new TradingContext(TradingMode.Live),
            new InMemoryEngineStatusStore(), new DependencyHealth(), g.Rig.Time, NullLogger<EngineStatusService>.Instance,
            tradable: g.Rig.Tradable, guard: g.Guard).Build().Guard!;

        Assert.Equal((0.07m, (string?)null, Rig.T0), (status.DropFraction, status.SetBy, status.RefreshedAt!.Value));
        Assert.Equal(["BTC-EUR", "ETH-EUR"], status.Symbols);
        var coin = Assert.Single(status.Coins);
        Assert.Equal((Btc, 60_000m, 55_800m), (coin.Symbol, coin.Peak, coin.Stop));
    }

    [Fact]
    public void WithoutTheGuard_TheStatusHasNoGuard()
    {
        var rig = new Rig();

        var status = new EngineStatusService(rig.Execution, rig.KillSwitch, rig.State, Rig.Limits, new TradingContext(TradingMode.Paper),
            new InMemoryEngineStatusStore(), new DependencyHealth(), rig.Time, NullLogger<EngineStatusService>.Instance, tradable: rig.Tradable).Build();

        Assert.Null(status.Guard);
    }

    [Theory]
    [InlineData(0.01)]
    [InlineData(0.25)]
    public void ADropOutsideTheAllowedRange_StopsStartup(double drop)
    {
        var options = new GuardOptions { Enabled = true, DropFraction = (decimal)drop };

        Assert.Throws<InvalidOperationException>(options.Validate);
    }

    [Fact]
    public void TheDefaultGuardedPairs_AreBtcAndEth()
    {
        Assert.Equal(["BTC-EUR", "ETH-EUR"], new GuardOptions().GuardedSymbols);
    }
}
