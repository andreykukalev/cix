using Cix.Domain;
using Cix.Domain.Exchange;
using Cix.Domain.Risk;
using Cix.Engine.Execution;
using Cix.Engine.Guard;
using Cix.Engine.Status;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Logging.Abstractions;

namespace Cix.Engine.Tests;

/// <summary>
/// The guard, Watchdog on the dashboard (ADR-0033): the owner trades BTC and ETH by hand, and the engine sells half of a coin
/// once its mid has stayed the owner's percentage below the highest mid since they last bought it for three minutes, and the
/// rest at one and a half times that fall. Andrei's brief after the sells of 4–5 December 2026, when a stop from a 6 EUR engine
/// buy sold his own coins, and his ask that the guard sell by halves after it sold all his ETH at a wick's bottom.
/// </summary>
public sealed class GuardTests
{
    private const string Btc = Rig.Btc;

    private sealed class GuardRig
    {
        /// <summary>
        /// A guard on <paramref name="btc"/> BTC. The rules of ADR-0033 alone unless asked: nothing kept and no wait between the
        /// stops; <see cref="Defaults"/> is the guard as configured since ADR-0034.
        /// </summary>
        public GuardRig(decimal btc = 0.002m, decimal drop = 0.10m, TimeSpan? confirm = null, IEngineStateStore? store = null, GuardOptions? options = null)
        {
            Rig = new Rig(eur: 200m, btc: btc, store: store, protectiveOnly: true);
            Options = options ?? new GuardOptions { Enabled = true, DropFraction = drop, ConfirmFor = confirm ?? TimeSpan.Zero, KeepFraction = 0m, StageGap = TimeSpan.Zero };
            Trigger = new ProtectionTrigger(Rig.Time, onMid: true);
            Guard = NewGuard(Rig.Store);
            Protection = new ProtectionRig(Rig, stops: Guard.StopsAsync, trigger: Trigger, maxSell: Guard.MaxSell, exitEnded: Guard.OnExitEnded)
            {
                OnFresh = Guard.OnQuote, // the exit's fresh books reach the guard, as the poller hands them to it
            };
            Mid(60_000m);
            Mid(60_000m); // two fresh mids: a price the guard arms at
        }

        public Rig Rig { get; }
        public GuardOptions Options { get; }
        public ProtectionTrigger Trigger { get; }
        public GuardService Guard { get; }
        public ProtectionRig Protection { get; }

        public GuardService NewGuard(IEngineStateStore store) =>
            new(Options, store, Rig.State, Rig.Exchange.GetBalancesAsync, Rig.Time, NullLogger<GuardService>.Instance, Rig.Journal,
                trigger: Trigger, cancelOwnOrders: Rig.Execution.CancelAllOwnOrdersAsync);

        /// <summary>
        /// <paramref name="after"/> (2 seconds) on, a quote with this mid, to the market state, the exchange, the guard and the
        /// trigger, in the poller's order.
        /// </summary>
        public void Mid(decimal mid, TimeSpan? after = null)
        {
            Rig.Time.Advance(after ?? TimeSpan.FromSeconds(2));
            Rig.Quote(mid - 5m, mid + 5m);
            var quote = Rig.State.Quote(Btc)!;
            Guard.OnQuote(quote);
            Trigger.OnQuote(quote);
        }

        /// <summary>A mid that holds: a quote now, then every 30 seconds for <paramref name="for"/>.</summary>
        public void Hold(decimal mid, TimeSpan @for)
        {
            Mid(mid);
            for (var t = TimeSpan.FromSeconds(30); t <= @for; t += TimeSpan.FromSeconds(30))
                Mid(mid, TimeSpan.FromSeconds(30));
        }

        /// <summary>One plan refresh of the protection, with the guard's stops, and any exit it starts run to its end.</summary>
        public async Task<int> RefreshAsync()
        {
            var started = await Protection.Service.RefreshAsync(CancellationToken.None);
            await Protection.Service.WhenIdleAsync();
            return started;
        }

        public GuardCoinView Coin => Assert.Single(Guard.Coins);

        /// <summary>The guard as appsettings.json configures it: 30% kept, an hour between the stops, 3 minutes' confirmation.</summary>
        public static GuardRig Defaults(decimal btc = 0.002m, IEngineStateStore? store = null) =>
            new(btc, store: store, options: new GuardOptions { Enabled = true });

        public IReadOnlyList<Journal.JournalEntry> GuardEntries(string? ev = null) =>
            Rig.Journal.Entries.Where(e => e.Kind == GuardService.JournalKind && (ev is null || e.Data?["event"] == ev)).ToList();
    }

    [Fact]
    public async Task AHeldCoin_IsArmedAtTheMid_WithHalfToSellAtTheDropAndTheRestAtOneAndAHalfTimesIt()
    {
        var g = new GuardRig(drop: 0.10m);

        var started = await g.RefreshAsync();

        Assert.Equal(0, started);
        Assert.Null(g.Trigger.StopFor(Btc)); // nothing to sell at the price it was armed at
        var coin = g.Coin;
        Assert.Equal((Btc, 0.002m, 60_000m, 0, 54_000m, 51_000m, 54_000m), (coin.Symbol, coin.Held, coin.Peak, coin.Stage, coin.FirstStop, coin.SecondStop, coin.Stop));
        Assert.Equal(60_000m, g.Rig.Store.Current.Guard!.Coins![Btc].Peak); // saved, so a restart keeps it
        var armed = Assert.Single(g.GuardEntries("armed"));
        Assert.Equal((54_000m, 51_000m, 0.10m), (ProtectionRig.D(armed.Data!["firstStop"]), ProtectionRig.D(armed.Data["secondStop"]), ProtectionRig.D(armed.Data["dropFraction"])));
    }

    [Fact]
    public async Task ThePeak_RisesOnTwoMidsInARow_NeverOnOneSpike()
    {
        var g = new GuardRig();
        await g.RefreshAsync();

        g.Mid(60_000m);
        g.Mid(90_000m); // one spike
        g.Mid(60_000m);
        Assert.Equal(60_000m, g.Coin.Peak);

        g.Mid(70_000m);
        g.Mid(70_100m);
        Assert.Equal((70_000m, 63_000m), (g.Coin.Peak, g.Coin.FirstStop)); // the lower of the two
    }

    [Fact]
    public async Task AFallOfTheDrop_SellsHalf_ThenAFallOfOneAndAHalfTimesItSellsTheRest()
    {
        var g = new GuardRig(drop: 0.10m);
        await g.RefreshAsync();
        g.Mid(70_000m);
        g.Mid(70_000m); // peak 70,000: half at 63,000, the rest at 59,500

        g.Mid(62_990m);
        Assert.Equal(1, await g.RefreshAsync());

        Assert.Equal(0.001m, await g.Protection.Held());
        var first = Assert.Single(g.Protection.Orders());
        Assert.Equal((63_000m, 0.001m), (ProtectionRig.D(first.Data!["stop"]), ProtectionRig.D(first.Data["requestedSize"])));
        Assert.Equal((1, 0.001m, 59_500m), (g.Coin.Stage, g.Coin.Held, g.Coin.Stop));

        g.Mid(61_000m); // between the stops: nothing more
        Assert.Equal(0, await g.RefreshAsync());
        g.Mid(59_490m);
        Assert.Equal(1, await g.RefreshAsync());

        Assert.Equal(0m, await g.Protection.Held());
        Assert.Equal(2, g.Protection.Orders().Count);
        Assert.Equal(59_500m, ProtectionRig.D(g.Protection.Orders()[1].Data!["stop"]));
    }

    [Fact]
    public async Task AFallShorterThanTheDrop_SellsNothing()
    {
        var g = new GuardRig(drop: 0.10m);
        await g.RefreshAsync();
        g.Mid(70_000m);
        g.Mid(70_000m);

        g.Mid(63_010m); // 9.99% under the peak

        Assert.Equal(0, await g.RefreshAsync());
        Assert.Equal(0.002m, await g.Protection.Held());
        Assert.Empty(g.Protection.Orders());
    }

    [Fact]
    public async Task AWickShorterThanTheConfirmation_SellsNothing_AndTheWaitStartsAgainAfterIt()
    {
        var g = new GuardRig(confirm: TimeSpan.FromMinutes(3));
        await g.RefreshAsync(); // peak 60,000, half at 54,000

        g.Hold(53_000m, TimeSpan.FromMinutes(2)); // two minutes below
        Assert.Null(g.Trigger.StopFor(Btc));
        Assert.Equal(0, await g.RefreshAsync());
        Assert.NotNull(g.Coin.BelowSince);

        g.Mid(55_000m);
        Assert.NotNull(g.Coin.BelowSince); // one quote above could be a choppy book
        g.Mid(55_000m); // two in a row: the wick is over
        Assert.Null(g.Coin.BelowSince);
        g.Hold(53_000m, TimeSpan.FromMinutes(2));

        Assert.Equal(0, await g.RefreshAsync());
        Assert.Empty(g.Protection.Orders());
        Assert.Equal(0.002m, await g.Protection.Held());
    }

    [Fact]
    public async Task AFallThatHoldsForTheConfirmation_SellsHalf()
    {
        var g = new GuardRig(confirm: TimeSpan.FromMinutes(3));
        await g.RefreshAsync();

        g.Hold(53_000m, TimeSpan.FromMinutes(3));

        Assert.Equal(54_000m, g.Trigger.StopFor(Btc));
        Assert.True(g.Coin.Armed);
        Assert.Equal(1, await g.RefreshAsync());
        Assert.Equal(0.001m, await g.Protection.Held());
    }

    [Fact]
    public async Task ACrashThroughBothStops_SellsHalfThenTheRest()
    {
        var g = new GuardRig(confirm: TimeSpan.FromMinutes(3));
        await g.RefreshAsync(); // half at 54,000, the rest at 51,000

        g.Hold(50_000m, TimeSpan.FromMinutes(3));
        Assert.Equal(1, await g.RefreshAsync()); // the first half

        Assert.Equal((1, 51_000m), (g.Coin.Stage, g.Trigger.StopFor(Btc))); // below the second stop for as long: armed already
        Assert.Equal(1, await g.RefreshAsync());
        Assert.Equal(0m, await g.Protection.Held());
    }

    [Fact]
    public async Task ANewHigh_AfterTheFirstHalfWasSold_SellsHalfOfWhatIsLeftFirst()
    {
        var g = new GuardRig(btc: 0.004m);
        await g.RefreshAsync();
        g.Mid(53_000m);
        await g.RefreshAsync(); // half sold: 0.002 left

        g.Mid(75_000m);
        g.Mid(75_000m); // a new high
        Assert.Equal((0, 75_000m, 0.002m), (g.Coin.Stage, g.Coin.Peak, g.Coin.Held));

        g.Mid(67_000m);
        Assert.Equal(1, await g.RefreshAsync());

        Assert.Equal(0.001m, await g.Protection.Held());
        Assert.Equal(0.001m, ProtectionRig.D(g.Protection.Orders()[1].Data!["requestedSize"]));
    }

    [Fact]
    public async Task ABuyAfterAFall_ReArmsAtItsOwnPrice_AndIsNotSoldForTheFallBeforeIt()
    {
        var g = new GuardRig(drop: 0.05m);
        await g.RefreshAsync();
        g.Mid(70_000m);
        g.Mid(70_000m); // peak 70,000: half at 66,500

        g.Mid(67_000m); // down 4.3%: no sale
        await g.RefreshAsync();
        g.Rig.Exchange.ExtraBalances["BTC"] = 0.002m; // the owner buys more by hand
        await g.RefreshAsync();
        Assert.Equal(70_000m, g.Coin.Peak); // one read could be wrong
        g.Mid(67_000m);
        await g.RefreshAsync();

        Assert.Equal((67_000m, 63_650m), (g.Coin.Peak, g.Coin.FirstStop)); // re-armed: 5% under 67,000, not under the old peak
        Assert.Single(g.GuardEntries("re-armed"));
        g.Mid(66_000m); // below the old stop, above the new one
        Assert.Equal(0, await g.RefreshAsync());
        Assert.Empty(g.Protection.Orders());
        Assert.Equal(0.004m, g.Coin.Held);
    }

    [Fact]
    public async Task ASaleByTheOwner_KeepsThePeak_OnceTwoReadsInARowShowIt()
    {
        var g = new GuardRig(btc: 0.002m);
        await g.RefreshAsync();
        g.Mid(70_000m);
        g.Mid(70_000m);

        g.Rig.Exchange.ExtraBalances["BTC"] = -0.001m; // the owner sells half by hand
        await g.RefreshAsync();
        Assert.Equal(0.002m, g.Coin.Held); // one read could be wrong
        await g.RefreshAsync();

        Assert.Equal((0.001m, 70_000m), (g.Coin.Held, g.Coin.Peak));
        Assert.Empty(g.GuardEntries("re-armed"));
    }

    [Fact]
    public async Task OneWrongRead_ChangesNothing()
    {
        var g = new GuardRig();
        await g.RefreshAsync();
        g.Mid(70_000m);
        g.Mid(70_000m);

        g.Rig.Exchange.ExtraBalances["BTC"] = -0.002m; // one read shows nothing held
        await g.RefreshAsync();
        g.Rig.Exchange.ExtraBalances.Clear(); // and the next the coins again
        await g.RefreshAsync();

        Assert.Equal((0.002m, 70_000m), (g.Coin.Held, g.Coin.Peak)); // neither disarmed nor re-armed at a lower price
        Assert.Empty(g.GuardEntries("disarmed"));
        Assert.Empty(g.GuardEntries("re-armed"));
    }

    [Fact]
    public async Task OnceSold_TheCoinIsDisarmed_AndTheNextBuyIsArmedAfresh()
    {
        var g = new GuardRig();
        await g.RefreshAsync();
        g.Mid(70_000m);
        g.Mid(70_000m);
        g.Mid(59_000m);
        await g.RefreshAsync(); // half
        await g.RefreshAsync(); // the rest
        g.Rig.Time.Advance(GuardService.AfterSaleGrace);
        await g.RefreshAsync(); // nothing held now
        await g.RefreshAsync();

        Assert.Empty(g.Guard.Coins);
        Assert.Null(g.Rig.Store.Current.Guard!.Coins);
        Assert.Single(g.GuardEntries("disarmed"));

        g.Mid(59_000m);
        g.Mid(59_000m);
        g.Rig.Exchange.ExtraBalances["BTC"] = 0.002m; // a new buy at 59,000
        await g.RefreshAsync();

        Assert.Equal((59_000m, 53_100m), (g.Coin.Peak, g.Coin.FirstStop)); // not under the old 70,000 peak
        Assert.Equal(2, g.Protection.Orders().Count); // the two sales, nothing since
    }

    [Fact]
    public async Task ABuyRightAfterTheGuardSoldEverything_IsArmedAfresh_NotSold()
    {
        var g = new GuardRig();
        await g.RefreshAsync();
        g.Mid(50_000m);
        await g.RefreshAsync(); // half
        await g.RefreshAsync(); // the rest: nothing held, still in memory until the reads say so
        Assert.Equal(0m, g.Coin.Held);

        g.Rig.Exchange.ExtraBalances["BTC"] = 0.003m; // the owner buys back at once, before the next refresh
        g.Mid(50_000m);
        await g.RefreshAsync();
        g.Mid(50_000m);
        await g.RefreshAsync(); // the second read that shows it

        Assert.Equal((50_000m, 0, 0.003m), (g.Coin.Peak, g.Coin.Stage, g.Coin.Held));
        Assert.Single(g.GuardEntries("re-armed"));
        Assert.Null(g.Trigger.StopFor(Btc));
        Assert.Equal(2, g.Protection.Orders().Count);
    }

    [Fact]
    public async Task ABuyDuringTheExit_IsNotSoldWithIt()
    {
        var g = new GuardRig(btc: 0.002m);
        await g.RefreshAsync();
        g.Mid(50_000m);
        await g.RefreshAsync(); // half: 0.001 left, the rest's stop armed
        g.Protection.Book = (_, _) =>
        {
            g.Rig.Exchange.ExtraBalances["BTC"] = 0.005m; // the owner buys while the guard sells
            return null;
        };

        Assert.Equal(1, await g.RefreshAsync());

        Assert.Equal(0.001m, ProtectionRig.D(g.Protection.Orders()[1].Data!["requestedSize"]));
        Assert.Equal(0m, await g.Protection.Held()); // the paper account: the guard sold what it held, no more
        Assert.Equal(0.005m, (await g.Rig.Exchange.GetBalancesAsync(CancellationToken.None)).Single(b => b.Currency == "BTC").Total);
    }

    [Fact]
    public async Task ACoinIsNeverArmedAtOneSpike()
    {
        var g = new GuardRig();
        g.Mid(60_000m);
        g.Mid(80_000m); // a thin ask lifts one mid

        await g.RefreshAsync();

        Assert.Equal((60_000m, 54_000m), (g.Coin.Peak, g.Coin.FirstStop)); // the lower of the last two
    }

    [Fact]
    public async Task OneHigherRead_DoesNotReArm()
    {
        var g = new GuardRig();
        await g.RefreshAsync();
        g.Mid(70_000m);
        g.Mid(70_000m);
        g.Mid(65_000m);

        g.Rig.Exchange.ExtraBalances["BTC"] = 0.002m; // one read shows twice the coins
        await g.RefreshAsync();
        g.Rig.Exchange.ExtraBalances.Clear();
        await g.RefreshAsync();

        Assert.Equal((70_000m, 0.002m), (g.Coin.Peak, g.Coin.Held)); // the stops stay under the old peak
        Assert.Empty(g.GuardEntries("re-armed"));
    }

    [Fact]
    public async Task WhileAnExitRuns_BalanceReadsChangeNothing_AndItsSalesComeOffOnce()
    {
        var g = new GuardRig(btc: 0.004m);
        await g.RefreshAsync();
        g.Rig.Time.Advance(TimeSpan.FromSeconds(2));
        g.Guard.OnQuote(new MarketQuote(Btc, 52_995m, 1m, 53_005m, 1m, g.Rig.Time.GetUtcNow())); // the guard alone sees the fall
        Assert.Null(g.Guard.MaxSell(Btc, 0.004m, 51_000m)); // not the stop it armed: nothing
        Assert.Equal(0.002m, g.Guard.MaxSell(Btc, 0.004m, 54_000m)); // an exit starts: half

        g.Rig.Exchange.ExtraBalances["BTC"] = -0.001m; // its first fill, as two reads show it
        await g.RefreshAsync();
        await g.RefreshAsync();
        Assert.Equal(0.004m, g.Coin.Held);

        g.Guard.OnExitEnded(Btc, ExitOutcome.Recovered, 0.001m);
        g.Rig.Time.Advance(GuardService.AfterSaleGrace + TimeSpan.FromSeconds(1));
        g.Mid(60_000m);
        await g.RefreshAsync();

        Assert.Equal((0.003m, 0, 60_000m), (g.Coin.Held, g.Coin.Stage, g.Coin.Peak)); // not re-armed "after a buy"
        Assert.Empty(g.GuardEntries("re-armed"));
        Assert.Equal(0.001m, g.Guard.Share(Btc, 0.003m)); // what is left of the first half
    }

    [Fact]
    public async Task AfterTheFirstHalf_TheRestWaitsForItsOwnStopAndConfirmation()
    {
        var g = new GuardRig(confirm: TimeSpan.FromMinutes(3));
        await g.RefreshAsync(); // half at 54,000, the rest at 51,000

        g.Hold(53_000m, TimeSpan.FromMinutes(3));
        Assert.Equal(1, await g.RefreshAsync());

        Assert.Equal((1, 0.001m), (g.Rig.Store.Current.Guard!.Coins![Btc].Stage, g.Rig.Store.Current.Guard.Coins[Btc].Held)); // saved at once
        Assert.Null(g.Trigger.StopFor(Btc));
        Assert.Equal(0, await g.RefreshAsync());
        g.Mid(53_000m);
        Assert.Equal(0, await g.RefreshAsync());
        Assert.Equal(0.001m, await g.Protection.Held());
    }

    [Fact]
    public async Task APartOfTheFirstHalfSold_ThenARecovery_LeavesTheRestOfTheHalfAtTheFirstStop()
    {
        var g = new GuardRig(btc: 0.004m);
        await g.RefreshAsync();
        g.Protection.Book = (_, n) => n == 1
            ? new MarketQuote(Btc, 52_995m, 0.0005m, 53_005m, 0.01m, g.Rig.Time.GetUtcNow()) // only 0.0005 bid
            : new MarketQuote(Btc, 59_995m, 0.01m, 60_005m, 0.01m, g.Rig.Time.GetUtcNow()); // back up
        g.Mid(53_000m);

        Assert.Equal(1, await g.RefreshAsync());

        Assert.Equal(0.0035m, await g.Protection.Held());
        Assert.Equal((0, 0.0035m), (g.Coin.Stage, g.Coin.Held));
        Assert.Equal(0.0015m, g.Guard.Share(Btc, 0.0035m)); // the rest of the half, at the first stop
    }

    [Fact]
    public async Task OneEmptyReadInAnExit_SellsNothing_AndKeepsTheFirstHalfForTheFirstStop()
    {
        var g = new GuardRig(btc: 0.004m);
        await g.RefreshAsync();
        g.Rig.Exchange.ExtraBalances["BTC"] = -0.004m; // a read without the coin
        g.Mid(53_000m);

        Assert.Equal(1, await g.RefreshAsync());
        Assert.Equal((0, 0.004m), (g.Coin.Stage, g.Coin.Held));

        g.Rig.Exchange.ExtraBalances.Clear();
        g.Mid(53_000m);
        Assert.Equal(1, await g.RefreshAsync());
        Assert.Equal(0.002m, await g.Protection.Held()); // half, at the first stop
    }

    [Fact]
    public async Task AnExitAsTheGuard_LeavesTheOwnersDashboardOrdersAlone()
    {
        var plain = new Rig(btc: 0.004m); // before the guard: an order of the owner's dashboard request, and one of the engine's
        Assert.Equal(ExecutionStatus.Placed, (await plain.Execution.PlaceAsync(new OrderIntent(Btc, OrderSide.Sell, 0.001m, 60_500m, "c-owner"),
            postOnly: false, CancellationToken.None, context: new OrderContext("manual-direct"))).Status);
        Assert.Equal(ExecutionStatus.Placed, (await plain.Execution.PlaceAsync(new OrderIntent(Btc, OrderSide.Sell, 0.001m, 60_400m, "c-target"),
            postOnly: false, CancellationToken.None)).Status);
        var guarded = new Rig(store: plain.Store, paper: plain.Paper, time: plain.Time, protectiveOnly: true);

        Assert.Equal(1, await guarded.Execution.CancelOwnOrdersOnAsync(Btc, CancellationToken.None));

        var open = await plain.Paper.GetOpenOrdersAsync(null, CancellationToken.None);
        Assert.Equal(["c-owner"], open.Where(o => o.IsOpen).Select(o => o.ClientOrderId));
    }

    [Fact]
    public async Task ANewFall_MovesTheStops_AndStartsTheConfirmationAgain()
    {
        var g = new GuardRig(drop: 0.05m, confirm: TimeSpan.FromMinutes(3));
        await g.RefreshAsync(); // peak 60,000: half at 57,000 (5%)
        g.Hold(56_000m, TimeSpan.FromMinutes(2)); // two minutes below it

        await g.Guard.SetDropAsync(0.06m, "owner"); // half at 56,400: the mid is below that too

        Assert.Equal((56_400m, 54_600m), (g.Coin.FirstStop, g.Coin.SecondStop));
        g.Hold(56_000m, TimeSpan.FromMinutes(2));
        Assert.Null(g.Trigger.StopFor(Btc)); // the time below the old stop doesn't count
        Assert.Equal(0, await g.RefreshAsync());
        g.Hold(56_000m, TimeSpan.FromMinutes(1));
        Assert.Equal(56_400m, g.Trigger.StopFor(Btc)); // three minutes below the new one: armed
    }

    [Fact]
    public async Task WithoutAQuota_TheExitSellsNothing()
    {
        var rig = new Rig(btc: 0.002m, protectiveOnly: true);
        var trigger = new ProtectionTrigger(rig.Time, onMid: true);
        var protection = new ProtectionRig(rig, stops: _ => Task.FromResult<IReadOnlyDictionary<string, decimal>?>(new Dictionary<string, decimal>()),
            trigger: trigger, maxSell: (_, _, _) => null);
        trigger.Set(Btc, 61_000m);

        Assert.Equal(1, await protection.Service.RefreshAsync(CancellationToken.None));
        await protection.Service.WhenIdleAsync();

        Assert.Equal(0.002m, await protection.Held());
        Assert.Empty(protection.Orders());
    }

    [Fact]
    public async Task APositionPlanFromAnOldBuy_IsIgnored_OnlyTheGuardsStopsApply()
    {
        var g = new GuardRig();
        g.Protection.Plan(Btc, stop: 61_000m); // above the price: the plans would sell at once

        Assert.Equal(0, await g.RefreshAsync());
        Assert.Null(g.Trigger.StopFor(Btc));
        Assert.Equal(0.002m, await g.Protection.Held());
        Assert.True(g.Protection.Service.ExternalStops);
    }

    [Fact]
    public async Task ARestart_KeepsThePeakAndTheStage()
    {
        var store = new InMemoryEngineStateStore();
        var g = new GuardRig(btc: 0.004m, store: store);
        await g.RefreshAsync();
        g.Mid(70_000m);
        g.Mid(70_000m);
        g.Mid(62_000m);
        await g.RefreshAsync(); // half sold
        await g.RefreshAsync(); // saved
        g.Mid(64_000m); // the price moves on before the restart

        var restarted = g.NewGuard(store); // same state, fresh memory
        await restarted.StopsAsync(CancellationToken.None);

        var coin = Assert.Single(restarted.Coins);
        Assert.Equal((70_000m, 1, 0.002m, 59_500m), (coin.Peak, coin.Stage, coin.Held, coin.Stop));
        Assert.Equal(0.002m, restarted.Share(Btc, 0.002m)); // the rest, not half of it
    }

    [Fact]
    public void TheSavedCoins_SurviveTheDatabasesJson()
    {
        var state = new InMemoryEngineStateStore().Current with { Guard = new GuardState(0.07m, "owner", Rig.T0, new Dictionary<string, GuardCoin>
        {
            [Btc] = new(0.002m, 70_000.12345678m, Rig.T0, Rig.T0.AddDays(-1), 1, 0.004m, 0.001m, 0.004m, Rig.T0.AddMinutes(5)),
        }, KeepFraction: 0.25m, Rebuy: new Dictionary<string, GuardRebuy> { [Btc] = new(0.001m, Rig.T0, 52_000.5m, Rig.T0.AddDays(1), Rig.T0.AddDays(15)) }) };
        var options = Persistence.CosmosDb.Json;

        var back = System.Text.Json.JsonSerializer.Deserialize<EngineState>(System.Text.Json.JsonSerializer.Serialize(state, options), options)!;

        Assert.Equal(state.Guard!.Coins![Btc], back.Guard!.Coins![Btc]);
        Assert.Equal((0.07m, "owner", 0.25m), (back.Guard.DropFraction, back.Guard.SetBy, back.Guard.KeepFraction));
        Assert.Equal(state.Guard.Rebuy![Btc], back.Guard.Rebuy![Btc]);
    }

    [Fact]
    public async Task DustIsNotGuarded()
    {
        var g = new GuardRig(btc: 0.00001m); // 0.60 EUR

        await g.RefreshAsync();

        Assert.Null(g.Trigger.StopFor(Btc));
        Assert.Empty(g.Guard.Coins);
    }

    [Fact]
    public async Task UnreadableBalances_KeepTheArmedStops()
    {
        var g = new GuardRig(confirm: TimeSpan.FromMinutes(3));
        await g.RefreshAsync();
        g.Hold(55_000m, TimeSpan.FromMinutes(1));
        g.Hold(53_000m, TimeSpan.FromMinutes(3));
        Assert.Equal(54_000m, g.Trigger.StopFor(Btc));

        g.Rig.Exchange.FailBalances = true;
        var stops = await g.Guard.StopsAsync(CancellationToken.None);

        Assert.Null(stops);
        Assert.Equal(54_000m, g.Trigger.StopFor(Btc));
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
    public async Task ABuyWithoutAFreshPrice_LeavesTheCoinWithoutAStop_UntilThereIsOne()
    {
        var g = new GuardRig();
        await g.RefreshAsync();
        g.Mid(50_000m); // under the first stop: armed
        Assert.Equal(54_000m, g.Trigger.StopFor(Btc));

        g.Rig.Time.Advance(TimeSpan.FromMinutes(5)); // no fresh price
        g.Rig.Exchange.ExtraBalances["BTC"] = 0.002m; // the owner buys
        await g.Guard.StopsAsync(CancellationToken.None);
        var stops = await g.Guard.StopsAsync(CancellationToken.None); // the second read that shows it

        Assert.Empty(stops!);
        Assert.Null(g.Trigger.StopFor(Btc)); // the old stop would sell the new buy at once
        Assert.Equal([Btc], g.Guard.Waiting);
        g.Mid(50_000m);
        g.Mid(50_000m);
        await g.Guard.StopsAsync(CancellationToken.None);
        Assert.Empty(g.Guard.Waiting);
        Assert.Equal((50_000m, 0.004m), (g.Coin.Peak, g.Coin.Held));
    }

    [Fact]
    public async Task AnInvalidOrForeignQuote_DoesNotMoveThePeak()
    {
        var g = new GuardRig();
        await g.RefreshAsync();
        g.Rig.Time.Advance(TimeSpan.FromSeconds(10));
        var now = g.Rig.Time.GetUtcNow();

        g.Guard.OnQuote(new MarketQuote(Btc, 90_000m, 0.01m, 80_000m, 0.01m, now.AddSeconds(-4))); // a crossed book
        g.Guard.OnQuote(new MarketQuote(Btc, 90_000m, 0.01m, 80_000m, 0.01m, now.AddSeconds(-3)));
        g.Guard.OnQuote(new MarketQuote("SOL-EUR", 90_000m, 0.01m, 90_010m, 0.01m, now.AddSeconds(-2)));
        g.Guard.OnQuote(new MarketQuote("SOL-EUR", 90_000m, 0.01m, 90_010m, 0.01m, now.AddSeconds(-1)));

        Assert.Equal(60_000m, g.Coin.Peak);
    }

    [Fact]
    public async Task AStaleQuote_DoesNotMoveThePeak()
    {
        var g = new GuardRig();
        await g.RefreshAsync();
        g.Rig.Time.Advance(TimeSpan.FromMinutes(5));
        var old = g.Rig.Time.GetUtcNow().AddMinutes(-3);

        g.Guard.OnQuote(new MarketQuote(Btc, 89_995m, 0.01m, 90_005m, 0.01m, old));
        g.Guard.OnQuote(new MarketQuote(Btc, 89_995m, 0.01m, 90_005m, 0.01m, old.AddSeconds(2)));

        Assert.Equal(60_000m, g.Coin.Peak);
    }

    [Fact]
    public async Task ADropSavedOutOfRange_FallsBackToTheConfiguredOne()
    {
        var g = new GuardRig(drop: 0.10m);
        g.Rig.Store.Update(s => s with { Guard = new GuardState(DropFraction: 0.90m) });

        await g.RefreshAsync();

        Assert.Equal(0.10m, g.Guard.DropFraction);
        Assert.Equal(54_000m, g.Coin.FirstStop);
    }

    [Fact]
    public async Task AtItsFirstRefresh_TheGuardCancelsTheEnginesOldOrders_NotTheOwners()
    {
        var plain = new Rig(btc: 0.002m); // the engine before it was the guard: a resting sell
        var sent = await plain.Execution.PlaceAsync(new OrderIntent(Btc, OrderSide.Sell, 0.001m, 60_400m, "c-target"), postOnly: false, CancellationToken.None);
        Assert.Equal(ExecutionStatus.Placed, sent.Status);
        await plain.Paper.PlaceLimitOrderAsync(new OrderIntent(Btc, OrderSide.Sell, 0.0005m, 60_500m, "owner-1").Approved(), false, CancellationToken.None);
        var options = new GuardOptions { Enabled = true };
        var guard = new GuardService(options, plain.Store, plain.State, plain.Exchange.GetBalancesAsync, plain.Time, NullLogger<GuardService>.Instance,
            plain.Journal, cancelOwnOrders: plain.Execution.CancelAllOwnOrdersAsync);

        await guard.StopsAsync(CancellationToken.None);
        await guard.StopsAsync(CancellationToken.None);

        var open = await plain.Paper.GetOpenOrdersAsync(null, CancellationToken.None);
        Assert.Equal(["owner-1"], open.Where(o => o.IsOpen).Select(o => o.ClientOrderId));
        Assert.Single(plain.Journal.Entries, e => e.Kind == GuardService.JournalKind && e.Data?["event"] == "leftovers-cancelled");
    }

    [Fact]
    public async Task AsTheGuard_TheKillSwitchCancelsOnlyTheEnginesOrders()
    {
        var rig = new Rig(btc: 0.002m, protectiveOnly: true);
        await rig.Paper.PlaceLimitOrderAsync(new OrderIntent(Btc, OrderSide.Buy, 0.001m, 59_500m, "owner-buy").Approved(), false, CancellationToken.None);
        await rig.Paper.PlaceLimitOrderAsync(new OrderIntent(Btc, OrderSide.Sell, 0.001m, 60_500m, "owner-sell").Approved(), false, CancellationToken.None);

        var result = await rig.Execution.EngageKillSwitchAsync("test", "owner", CancellationToken.None);
        var buys = await rig.Execution.CancelOpenBuysAsync(CancellationToken.None);

        Assert.True(rig.Execution.OwnOrdersOnly);
        Assert.Equal((0, 0), (result.Cancelled, buys));
        Assert.Equal(2, (await rig.Paper.GetOpenOrdersAsync(null, CancellationToken.None)).Count(o => o.IsOpen));
    }

    [Fact]
    public async Task AsTheGuard_RefusedOrdersNeverEngageTheKillSwitch()
    {
        var rig = new Rig(btc: 0.002m, protectiveOnly: true);

        for (var i = 0; i < rig.Safety.MaxConsecutiveRejects + 2; i++)
        {
            var result = await rig.Execution.PlaceAsync(new OrderIntent(Btc, OrderSide.Sell, 0.0001m, 60_000m, $"c-{i}"), postOnly: false, CancellationToken.None);
            Assert.Equal((ExecutionStatus.Rejected, RiskGate.GuardOnlyRule), (result.Status, result.Rule));
        }

        Assert.False(rig.KillSwitch.IsEngaged);
    }

    [Fact]
    public async Task TheStatus_ShowsTheDrop_TheConfirmation_AndEachGuardedCoinWithItsStops()
    {
        var g = new GuardRig(drop: 0.07m, confirm: TimeSpan.FromMinutes(3));
        await g.RefreshAsync();

        var status = new EngineStatusService(g.Rig.Execution, g.Rig.KillSwitch, g.Rig.State, Rig.Limits, new TradingContext(TradingMode.Live),
            new InMemoryEngineStatusStore(), new DependencyHealth(), g.Rig.Time, NullLogger<EngineStatusService>.Instance,
            tradable: g.Rig.Tradable, guard: g.Guard).Build().Guard!;

        Assert.Equal((0.07m, (string?)null, Rig.T0, 180, 1.5m), (status.DropFraction, status.SetBy, status.RefreshedAt!.Value - TimeSpan.FromSeconds(4), status.ConfirmForSeconds, status.SecondStopFactor));
        Assert.Equal(["BTC-EUR", "ETH-EUR"], status.Symbols);
        var coin = Assert.Single(status.Coins);
        Assert.Equal((Btc, 60_000m, 55_800m, 53_700m, false), (coin.Symbol, coin.Peak, coin.FirstStop, coin.SecondStop, coin.Armed));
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
    [InlineData(0.01, 3)]
    [InlineData(0.25, 3)]
    [InlineData(0.10, 16)]
    [InlineData(0.10, -1)]
    public void ADropOrConfirmationOutsideTheAllowedRange_StopsStartup(double drop, int minutes)
    {
        var options = new GuardOptions { Enabled = true, DropFraction = (decimal)drop, ConfirmFor = TimeSpan.FromMinutes(minutes) };

        Assert.Throws<InvalidOperationException>(options.Validate);
    }

    [Fact]
    public void TheDefaults_GuardBtcAndEth_AndConfirmForThreeMinutes()
    {
        var options = new GuardOptions();

        Assert.Equal(["BTC-EUR", "ETH-EUR"], options.GuardedSymbols);
        Assert.Equal(TimeSpan.FromMinutes(3), options.ConfirmFor);
    }

    [Fact]
    public void TheShippedSettings_MakeTheEngineTheGuard()
    {
        var root = new DirectoryInfo(AppContext.BaseDirectory);
        while (!File.Exists(Path.Combine(root.FullName, "Cix.slnx")))
            root = root.Parent ?? throw new InvalidOperationException("Repository root not found.");
        var config = new ConfigurationBuilder().AddJsonFile(Path.Combine(root.FullName, "src", "Cix.Engine", "appsettings.json")).Build();
        var options = new GuardOptions();
        config.GetSection(GuardOptions.SectionName).Bind(options);

        Assert.True(options.Enabled);
        Assert.Equal(["BTC-EUR", "ETH-EUR"], options.GuardedSymbols);
        Assert.Equal((0.10m, TimeSpan.FromMinutes(3)), (options.DropFraction, options.ConfirmFor));
        Assert.True(config.GetValue("Protection:Enabled", false));
    }

    // --- ADR-0034: a kept share, a wait between the stops, and the buy-back signal ---------------------------------------------

    [Fact]
    public void TheDefaults_KeepThirtyPercent_WaitAnHourBetweenTheStops_AndSignalAfterFourteenQuietDays()
    {
        var o = new GuardOptions();

        Assert.Equal((0.30m, TimeSpan.FromHours(1), TimeSpan.FromDays(14), 0.05m), (o.KeepFraction, o.StageGap, o.RebuyCalm, o.RebuyRise));
    }

    [Fact]
    public async Task ACrashThroughBothStops_NeverSellsEverything_AndTheRestWaitsAnHourAfterTheFirstSale()
    {
        var g = GuardRig.Defaults(btc: 0.002m); // 0.0006 kept: 0.0007 at each stop
        await g.RefreshAsync(); // half of what may be sold at 54,000, the rest at 51,000

        g.Hold(45_000m, TimeSpan.FromMinutes(3)); // through both stops at once
        Assert.Equal(1, await g.RefreshAsync());
        Assert.Equal(0.0013m, await g.Protection.Held());
        Assert.Equal((1, 0.0006m), (g.Coin.Stage, g.Coin.Kept));
        Assert.Equal(g.Rig.Time.GetUtcNow() + TimeSpan.FromHours(1), g.Coin.RestNotBefore);

        g.Hold(45_000m, TimeSpan.FromMinutes(59)); // still below the second stop, but not an hour since the first sale
        Assert.Equal(0, await g.RefreshAsync());
        Assert.Null(g.Trigger.StopFor(Btc));
        Assert.Equal(0.0013m, await g.Protection.Held());

        g.Hold(45_000m, TimeSpan.FromMinutes(2));
        Assert.Equal(1, await g.RefreshAsync());
        Assert.Equal(0.0006m, await g.Protection.Held()); // the kept share stays

        g.Hold(30_000m, TimeSpan.FromHours(2)); // however far it falls
        Assert.Equal(0, await g.RefreshAsync());
        Assert.Null(g.Trigger.StopFor(Btc));
        Assert.Equal(0.0006m, await g.Protection.Held());
        Assert.Equal(2, g.Protection.Orders().Count);
    }

    [Fact]
    public async Task TheKeptShare_SetFromTheDashboard_ChangesWhatAnExitSells()
    {
        var g = GuardRig.Defaults(btc: 0.002m);
        await g.RefreshAsync();

        var (_, keepBefore) = await g.Guard.SetAsync(null, 0.5m, "owner");

        Assert.Equal((0.30m, 0.5m, 0.10m), (keepBefore, g.Guard.KeepFraction, g.Guard.DropFraction)); // the fall stays
        Assert.Equal(0.5m, g.Rig.Store.Current.Guard!.KeepFraction);
        var entry = Assert.Single(g.GuardEntries("keep-set"));
        Assert.Equal(("0.5", "0.30"), (entry.Data!["keepFraction"], entry.Data["keepBefore"]));
        Assert.Empty(g.GuardEntries("drop-set"));

        g.Hold(53_000m, TimeSpan.FromMinutes(3));
        Assert.Equal(1, await g.RefreshAsync());
        Assert.Equal(0.0015m, await g.Protection.Held()); // a quarter: half of the half that may be sold
        await Assert.ThrowsAsync<ArgumentOutOfRangeException>(() => g.Guard.SetAsync(null, 0.6m, "owner"));
    }

    [Fact]
    public async Task TheOwnersOwnSale_ShrinksTheKeptShareInProportion_TheGuardsDoesNot()
    {
        var g = GuardRig.Defaults(btc: 0.004m);
        await g.RefreshAsync();
        Assert.Equal(0.0012m, g.Coin.Kept);

        g.Rig.Exchange.ExtraBalances["BTC"] = -0.002m; // the owner sells half by hand
        await g.RefreshAsync();
        await g.RefreshAsync();
        Assert.Equal((0.002m, 0.0006m), (g.Coin.Held, g.Coin.Kept));

        g.Hold(53_000m, TimeSpan.FromMinutes(3));
        await g.RefreshAsync();
        Assert.Equal((0.0013m, 0.0006m), (g.Coin.Held, g.Coin.Kept));
    }

    [Fact]
    public async Task TheBuyBackSignal_WaitsFourteenDaysWithoutANewLow_AndFivePercentAboveIt()
    {
        var g = GuardRig.Defaults(btc: 0.002m);
        await g.RefreshAsync();
        g.Hold(53_000m, TimeSpan.FromMinutes(3));
        await g.RefreshAsync(); // 0.0007 sold

        var rebuy = Assert.Single(g.Guard.Rebuy);
        Assert.Equal((0.0007m, 53_000m, false), (rebuy.Sold, rebuy.Low, rebuy.Signal));

        g.Mid(52_100m);
        g.Mid(52_000m); // two mids in a row lower: the low is the higher of them, 52,100, then 52,000
        g.Mid(48_000m); // one wick: 52,000 and 48,000 make 52,000, not 48,000
        var lowAt = g.Rig.Time.GetUtcNow();
        g.Mid(52_500m);
        rebuy = Assert.Single(g.Guard.Rebuy);
        Assert.Equal((52_000m, 54_600m), (rebuy.Low, rebuy.SignalPrice));

        Day(55_000m, days: 13); // above the signal price, but the low is only 13 days old
        await g.RefreshAsync();
        Assert.False(Assert.Single(g.Guard.Rebuy).Signal);
        Assert.Empty(g.GuardEntries("rebuy-signal"));

        Day(54_000m, days: 2); // 15 days, but below the signal price
        await g.RefreshAsync();
        Assert.Empty(g.GuardEntries("rebuy-signal"));

        g.Mid(55_000m);
        g.Mid(55_000m);
        await g.RefreshAsync();
        rebuy = Assert.Single(g.Guard.Rebuy);
        Assert.True(rebuy.Signal);
        Assert.Equal(lowAt + TimeSpan.FromDays(14), rebuy.CalmUntil);
        var signal = Assert.Single(g.GuardEntries("rebuy-signal"));
        Assert.Equal((0.0007m, 52_000m), (ProtectionRig.D(signal.Data!["sold"]), ProtectionRig.D(signal.Data["low"])));

        g.Mid(51_500m);
        g.Mid(51_000m); // a new low: the wait starts again
        Assert.Equal((51_500m, false), (g.Guard.Rebuy[0].Low, g.Guard.Rebuy[0].Signal));

        g.Rig.Exchange.ExtraBalances["BTC"] = 0.0007m; // the owner buys back
        await g.RefreshAsync();
        await g.RefreshAsync();
        Assert.Empty(g.Guard.Rebuy);
        Assert.Single(g.GuardEntries("rebuy-done"));
        Assert.Null(g.Rig.Store.Current.Guard!.Rebuy);

        void Day(decimal mid, int days)
        {
            for (var d = 0; d < days; d++)
            {
                g.Mid(mid, TimeSpan.FromDays(1));
                g.Mid(mid);
            }
        }
    }

    [Fact]
    public async Task ARestart_KeepsTheKeptShare_TheWaitForTheRest_AndTheLowSinceTheSale()
    {
        var store = new InMemoryEngineStateStore();
        var g = GuardRig.Defaults(btc: 0.002m, store: store);
        await g.RefreshAsync();
        g.Hold(53_000m, TimeSpan.FromMinutes(3));
        await g.RefreshAsync(); // the first stop sold
        var restNotBefore = g.Coin.RestNotBefore;

        var restarted = g.NewGuard(store);
        await restarted.StopsAsync(CancellationToken.None);

        var coin = Assert.Single(restarted.Coins);
        Assert.Equal((1, 0.0013m, 0.0006m, restNotBefore), (coin.Stage, coin.Held, coin.Kept, coin.RestNotBefore));
        Assert.Equal((0.0007m, 53_000m), (restarted.Rebuy[0].Sold, restarted.Rebuy[0].Low));
    }

    [Fact]
    public async Task APartialFirstSale_ThenALargerKeptShare_LeavesTheRestToTheSecondStop_NotWithoutAStop()
    {
        var g = new GuardRig(btc: 0.004m, options: new GuardOptions { Enabled = true, ConfirmFor = TimeSpan.Zero }); // 0.0012 kept
        await g.RefreshAsync();
        g.Protection.Book = (_, n) => n == 1
            ? new MarketQuote(Btc, 52_995m, 0.0012m, 53_005m, 0.01m, g.Rig.Time.GetUtcNow()) // 0.0012 of the 0.0014 half bid
            : new MarketQuote(Btc, 59_995m, 0.01m, 60_005m, 0.01m, g.Rig.Time.GetUtcNow()); // back up
        g.Mid(53_000m);
        Assert.Equal(1, await g.RefreshAsync());
        Assert.Equal((0, 0.0028m), (g.Coin.Stage, g.Coin.Held));
        g.Protection.Book = null;

        await g.Guard.SetAsync(null, 0.5m, "owner"); // 0.002 kept: the half of what may be sold (0.001) is already sold

        Assert.Equal((1, 0.002m), (g.Coin.Stage, g.Coin.Kept));
        Assert.Equal(g.Rig.Time.GetUtcNow() + TimeSpan.FromHours(1), g.Coin.RestNotBefore);
        g.Hold(50_000m, TimeSpan.FromMinutes(61)); // below the second stop, an hour on
        Assert.Equal(1, await g.RefreshAsync());
        Assert.Equal(0.002m, await g.Protection.Held()); // the rest above the kept share sold
    }

    [Fact]
    public void AFirstStageSavedBeforeTheKeptShare_WithItsHalfSold_MovesOnToTheSecondStop()
    {
        var store = new InMemoryEngineStateStore();
        store.Update(s => s with { Guard = new GuardState(Coins: new Dictionary<string, GuardCoin>
        {
            [Btc] = new(0.0012m, 60_000m, Rig.T0, Rig.T0, 0, 0.002m, 0.0008m), // 0.0008 of the old 0.001 half sold, then recovered
        }) });

        var g = GuardRig.Defaults(btc: 0.0012m, store: store); // 0.0006 kept: the new half, 0.0007, is sold

        Assert.Equal((1, 0.0006m), (g.Coin.Stage, g.Coin.Kept));
        Assert.Equal(Rig.T0 + TimeSpan.FromSeconds(2) + TimeSpan.FromHours(1), g.Coin.RestNotBefore); // from the first quote
    }

    [Fact]
    public void ASecondStageSavedBeforeTheGap_WaitsTheGapFromTheRestart()
    {
        var store = new InMemoryEngineStateStore();
        store.Update(s => s with { Guard = new GuardState(Coins: new Dictionary<string, GuardCoin>
        {
            [Btc] = new(0.001m, 60_000m, Rig.T0, Rig.T0, 1, 0.002m, 0m), // no StageAt
        }) });
        var restart = Rig.T0;

        var g = GuardRig.Defaults(btc: 0.001m, store: store);

        Assert.Equal(1, g.Coin.Stage);
        Assert.True(g.Coin.RestNotBefore >= restart + TimeSpan.FromHours(1));
    }

    [Fact]
    public async Task ARemainderAboveTheKeptShareWorthLessThanTheDust_ArmsNoStop()
    {
        var store = new InMemoryEngineStateStore();
        store.Update(s => s with { Guard = new GuardState(Coins: new Dictionary<string, GuardCoin>
        {
            // Both stops done: 0.0006 kept and 0.00001 left over above it, worth under a euro.
            [Btc] = new(0.00061m, 60_000m, Rig.T0, Rig.T0, 1, 0.002m, 0m, Position: 0.002m, StageAt: Rig.T0),
        }) });
        var g = new GuardRig(btc: 0.00061m, store: store,
            options: new GuardOptions { Enabled = true, ConfirmFor = TimeSpan.Zero, StageGap = TimeSpan.Zero });
        await g.RefreshAsync();

        g.Hold(45_000m, TimeSpan.FromMinutes(5)); // far below the second stop

        Assert.Equal(0, await g.RefreshAsync());
        Assert.Null(g.Trigger.StopFor(Btc));
        Assert.Empty(g.Protection.Orders());
        Assert.Equal(0.00061m, await g.Protection.Held());
    }

    [Fact]
    public async Task ALaterSale_StartsTheBuyBackWaitAgainFromItsPrice()
    {
        var g = new GuardRig(btc: 0.002m, options: new GuardOptions { Enabled = true, ConfirmFor = TimeSpan.Zero, StageGap = TimeSpan.Zero });
        await g.RefreshAsync();
        g.Hold(53_000m, TimeSpan.FromMinutes(1));
        await g.RefreshAsync(); // 0.0007 sold at 53,000

        for (var d = 0; d < 15; d++)
        {
            g.Mid(70_000m, TimeSpan.FromDays(1));
            g.Mid(70_000m); // a new peak: half of what may be sold first again
        }

        await g.RefreshAsync();
        Assert.True(Assert.Single(g.Guard.Rebuy).Signal);

        g.Hold(62_000m, TimeSpan.FromMinutes(1)); // under the new first stop, 63,000
        Assert.Equal(1, await g.RefreshAsync()); // half of the 0.0007 above the kept share

        var rebuy = Assert.Single(g.Guard.Rebuy);
        Assert.Equal((0.00105m, 62_000m, false), (rebuy.Sold, rebuy.Low, rebuy.Signal));
    }

    [Fact]
    public void ACoinSavedBeforeTheKeptShare_CountsItFromWhatWasHeld()
    {
        var store = new InMemoryEngineStateStore();
        store.Update(s => s with { Guard = new GuardState(Coins: new Dictionary<string, GuardCoin>
        {
            [Btc] = new(0.002m, 60_000m, Rig.T0, Rig.T0, 0, 0.002m, 0m), // no Position, no StageAt
        }) });

        var g = GuardRig.Defaults(store: store);

        Assert.Equal(0.0006m, g.Coin.Kept);
    }
}

