using System.Globalization;
using System.Text.Json.Nodes;
using Cix.Engine.Guard;
using Cix.Engine.Manual;
using Microsoft.Extensions.Logging.Abstractions;

namespace Cix.Engine.Tests;

/// <summary>The Watchdog field on the dashboard (ADR-0033): the owner sets the fall that sells, through a request.</summary>
public sealed class GuardSettingsTests
{
    private sealed class Setup
    {
        public Setup(FixedLease? lease = null)
        {
            Rig = new Rig(btc: 0.002m, protectiveOnly: true);
            Guard = new GuardService(new GuardOptions { Enabled = true }, Rig.Store, Rig.State, Rig.Exchange.GetBalancesAsync, Rig.Time,
                NullLogger<GuardService>.Instance, Rig.Journal);
            Service = new GuardSettingsService(Requests, Guard, new TradingContext(TradingMode.Paper), Rig.Time,
                NullLogger<GuardSettingsService>.Instance, lease);
        }

        public Rig Rig { get; }

        public GuardService Guard { get; }

        public InMemoryManualRequestStore Requests { get; } = new("ok");

        public GuardSettingsService Service { get; }

        public void Request(string id, string? drop, int minute = 0, string mode = "paper", string? keep = null)
        {
            var at = Rig.T0.AddMinutes(minute);
            var doc = new JsonObject
            {
                ["id"] = id, ["day"] = at.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture),
                ["createdAt"] = at.ToString("O", CultureInfo.InvariantCulture),
                ["type"] = GuardSettingsService.RequestType, ["dropFraction"] = drop,
                ["requestedBy"] = "owner", ["tradingMode"] = mode, ["status"] = "new",
            };
            if (keep is not null)
                doc["keepFraction"] = keep;
            Requests.Add(doc);
        }

        public string? Detail(string id) => Requests.Find(id)!.Document["events"]!.AsArray().Last()!["detail"]!.GetValue<string>();

        public string? Status(string id) => Requests.Find(id)?.Document["status"]?.GetValue<string>();

        public Task<int> PollAsync() => Service.PollOnceAsync(CancellationToken.None);
    }

    [Fact]
    public async Task ASetting_ChangesTheFall_SavesIt_AndJournalsIt()
    {
        var s = new Setup();
        s.Request("guard-req-0001", "0.05");

        Assert.Equal(1, await s.PollAsync());

        Assert.Equal(0.05m, s.Guard.DropFraction);
        Assert.Equal((0.05m, "owner"), (s.Rig.Store.Current.Guard!.DropFraction, s.Rig.Store.Current.Guard.SetBy));
        Assert.Equal("accepted", s.Status("guard-req-0001"));
        Assert.Equal("Set: half sells at a fall of 5% from the peak, the rest at 7.5% (was 10%).", // the dashboard's Russian reads this format
            s.Requests.Find("guard-req-0001")!.Document["events"]!.AsArray().Last()!["detail"]!.GetValue<string>());
        var entry = Assert.Single(s.Rig.Journal.Entries, e => e.Kind == GuardService.JournalKind);
        Assert.Equal(("drop-set", "0.05", "0.10"), (entry.Data!["event"], entry.Data["dropFraction"], entry.Data["dropBefore"]));
    }

    [Theory]
    [InlineData("0.01")]
    [InlineData("0.25")]
    [InlineData("0.055555")]
    [InlineData("-0.05")]
    [InlineData("5")]
    [InlineData(null)]
    public async Task AFallOutOfRange_IsRefused_AndChangesNothing(string? drop)
    {
        var s = new Setup();
        s.Request("guard-req-0001", drop);

        await s.PollAsync();

        Assert.Equal("invalid", s.Status("guard-req-0001"));
        Assert.Equal(0.10m, s.Guard.DropFraction);
    }

    [Fact]
    public async Task TheNewestSettingWins_TheOlderAreSuperseded()
    {
        var s = new Setup();
        s.Request("guard-req-0001", "0.05", minute: 0);
        s.Request("guard-req-0002", "0.08", minute: 1);
        s.Rig.Time.Advance(TimeSpan.FromMinutes(2));

        Assert.Equal(2, await s.PollAsync());

        Assert.Equal(0.08m, s.Guard.DropFraction);
        Assert.Equal(("superseded", "accepted"), (s.Status("guard-req-0001"), s.Status("guard-req-0002")));
    }

    [Fact]
    public async Task AfterARestart_AnOlderSettingStillWaiting_IsNotApplied()
    {
        var s = new Setup();
        s.Request("guard-req-0002", "0.08", minute: 1);
        s.Rig.Time.Advance(TimeSpan.FromMinutes(2));
        await s.PollAsync();
        s.Request("guard-req-0001", "0.05", minute: 0); // older, its "superseded" never written

        var restarted = new GuardSettingsService(s.Requests, s.Guard, new TradingContext(TradingMode.Paper), s.Rig.Time,
            NullLogger<GuardSettingsService>.Instance);
        await restarted.PollOnceAsync(CancellationToken.None);

        Assert.Equal(0.08m, s.Guard.DropFraction);
        Assert.Equal("superseded", s.Status("guard-req-0001"));
    }

    [Fact]
    public async Task AStaleSetting_Expires()
    {
        var s = new Setup();
        s.Request("guard-req-0001", "0.05");
        s.Rig.Time.Advance(TimeSpan.FromMinutes(6));

        await s.PollAsync();

        Assert.Equal("expired", s.Status("guard-req-0001"));
        Assert.Equal(0.10m, s.Guard.DropFraction);
    }

    [Fact]
    public async Task OnlyTheEngineHoldingTheLease_AndOnlyItsMode_TakeASetting()
    {
        var standby = new Setup(new FixedLease(false));
        standby.Request("guard-req-0001", "0.05");
        Assert.Equal(0, await standby.PollAsync());

        var other = new Setup();
        other.Request("guard-req-0002", "0.05", mode: "other");
        Assert.Equal(0, await other.PollAsync());
        Assert.Equal(0.10m, other.Guard.DropFraction);
    }

    [Fact]
    public async Task ASettingWithTheKeptShare_SetsBoth_AndSaysSo()
    {
        var s = new Setup();
        s.Request("guard-req-0001", "0.08", keep: "0.4");

        Assert.Equal(1, await s.PollAsync());

        Assert.Equal((0.08m, 0.4m), (s.Guard.DropFraction, s.Guard.KeepFraction));
        Assert.Equal("accepted", s.Status("guard-req-0001"));
        Assert.Equal("Set: half sells at a fall of 8% from the peak, the rest at 12% (was 10%). Kept, never sold: 40% of each position (was 30%).",
            s.Detail("guard-req-0001")); // the dashboard's Russian reads this format
        Assert.Equal(["drop-set", "keep-set"], s.Rig.Journal.Entries.Where(e => e.Kind == GuardService.JournalKind).Select(e => e.Data!["event"]));
    }

    [Fact]
    public async Task ASettingWithTheKeptShareAlone_LeavesTheFallAsItIs()
    {
        var s = new Setup();
        s.Request("guard-req-0001", null, keep: "0");

        await s.PollAsync();

        Assert.Equal((0.10m, 0m), (s.Guard.DropFraction, s.Guard.KeepFraction));
        Assert.Equal("Kept, never sold: 0% of each position (was 30%).", s.Detail("guard-req-0001"));
    }

    [Theory]
    [InlineData("0.6")]
    [InlineData("-0.1")]
    [InlineData("0.123456")]
    [InlineData("thirty")]
    public async Task AKeptShareOutOfRange_IsRefused_AndChangesNothing(string keep)
    {
        var s = new Setup();
        s.Request("guard-req-0001", "0.05", keep: keep);

        await s.PollAsync();

        Assert.Equal("invalid", s.Status("guard-req-0001"));
        Assert.Equal((0.10m, 0.30m), (s.Guard.DropFraction, s.Guard.KeepFraction));
        Assert.Equal("keepFraction must be a fraction from 0 to 0.50 (0% to 50%), to 0.01%.", s.Detail("guard-req-0001"));
    }
}
