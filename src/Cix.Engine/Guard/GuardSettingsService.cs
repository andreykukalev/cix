using System.Globalization;
using System.Text.Json.Nodes;
using Cix.Engine.Manual;
using Cix.Engine.Persistence;

namespace Cix.Engine.Guard;

/// <summary>
/// The Watchdog field on the dashboard (ADR-0033): <see cref="RequestType"/> documents in the <c>requests</c> container, which
/// the dashboard can only create, each with the fall that sells the first half (<c>dropFraction</c>, 2% to 20%), the share of
/// each position the guard never sells (<c>keepFraction</c>, 0% to 50%, ADR-0034), or both. The newest valid request sets them
/// through <see cref="GuardService.SetAsync"/>; older new ones are superseded. The request's document records what became of
/// it.
/// </summary>
public sealed partial class GuardSettingsService(
    IManualRequestStore requests,
    GuardService guard,
    TradingContext trading,
    TimeProvider time,
    ILogger<GuardSettingsService> logger,
    IEngineLease? lease = null) : BackgroundService
{
    /// <summary>The <c>type</c> of a Watchdog setting request.</summary>
    public const string RequestType = "guard-settings";

    /// <summary>Who sets the fall for these requests.</summary>
    public const string Owner = "owner";

    public const string Actor = "engine";

    /// <summary>Documents handled in one poll; the rest wait for the next.</summary>
    public const int MaxPerPoll = 10;

    /// <summary>Settings applied in one UTC day; more are refused.</summary>
    public const int MaxActsPerDay = 50;

    public static readonly TimeSpan Interval = TimeSpan.FromSeconds(10);

    /// <summary>A request older than this when the engine first sees it expires instead of acting on a stale intent.</summary>
    public static readonly TimeSpan RequestMaxAge = TimeSpan.FromMinutes(5);

    /// <summary>How far a request's timestamp may be ahead of the engine's clock.</summary>
    public static readonly TimeSpan ClockSkew = TimeSpan.FromMinutes(1);

    /// <summary>What each request acted on in this run became, so one whose document couldn't be updated keeps its outcome.</summary>
    private readonly Dictionary<string, (string Status, string Detail)> _outcomes = new(StringComparer.Ordinal);

    private DateTimeOffset? _lastActedAt;
    private DateOnly _actsDay;
    private int _actsToday;
    private string? _lastError;

    /// <summary>
    /// Takes the new requests for this engine's mode: sets the fall from the newest valid one and records the outcome on each,
    /// at most <see cref="MaxPerPoll"/> a poll. Returns how many documents it handled. Tests call this instead of the loop.
    /// </summary>
    public async Task<int> PollOnceAsync(CancellationToken cancellationToken)
    {
        if (lease is { IsHeld: false } || requests.State != "ok")
            return 0; // only the engine that trades acts; without the container there is nothing to read
        // After a restart, a request older than the one already applied (whose document couldn't be updated) stays superseded.
        if (guard.DropRequestedAt is { } applied && (_lastActedAt is null || applied > _lastActedAt))
            _lastActedAt = applied;
        var now = time.GetUtcNow();
        var today = DateOnly.FromDateTime(now.UtcDateTime);
        IReadOnlyList<StoredRequest> found;
        try
        {
            found = await requests.ListNewAsync(today.AddDays(-1), today.AddDays(1), trading.Mode.ToString().ToLowerInvariant(), cancellationToken, RequestType)
                .ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is not OperationCanceledException || !cancellationToken.IsCancellationRequested)
        {
            LogFailed(logger, ex.GetType().Name);
            return 0;
        }

        if (found.Count == 0)
            return 0;
        var parsed = found.Select(r => (Stored: r, Parsed: Parse(r.Document, now)))
            .OrderBy(p => p.Parsed.CreatedAt ?? DateTimeOffset.MinValue).ThenBy(p => p.Stored.Id, StringComparer.Ordinal).ToList();
        var newest = parsed.LastOrDefault(p => p.Parsed.Valid && !_outcomes.ContainsKey(p.Stored.Id)).Stored;

        // The newest first: older ones are superseded only once it has acted, so a failure drops none of them.
        var handled = 0;
        foreach (var (stored, request) in parsed.OrderBy(p => ReferenceEquals(p.Stored, newest) ? 0 : 1).Take(MaxPerPoll))
        {
            string status, detail;
            if (_outcomes.TryGetValue(stored.Id, out var done))
                (status, detail) = done;
            else if (!request.Valid)
                (status, detail) = (request.Expired ? ManualRequestStatus.Expired : ManualRequestStatus.Invalid, request.Problem!);
            else if (!ReferenceEquals(stored, newest) || request.CreatedAt <= _lastActedAt)
                (status, detail) = ("superseded", "A newer Watchdog setting replaced this one.");
            else if (await ActAsync(stored.Id, request, now).ConfigureAwait(false) is { } outcome)
                (status, detail) = outcome;
            else
                return handled; // couldn't act: everything stays new and is taken at the next poll

            try
            {
                var basis = ManualRequestDocument.ShapeProblem(stored.Document) is null
                    ? stored.Document
                    : new JsonObject { ["id"] = stored.Id, ["day"] = stored.Day, ["type"] = RequestType };
                await requests.TryReplaceAsync(stored, ManualRequestDocument.WithStatus(basis, status, now, Actor, detail), cancellationToken).ConfigureAwait(false);
            }
            catch (Exception ex) when (ex is not OperationCanceledException || !cancellationToken.IsCancellationRequested)
            {
                LogFailed(logger, ex.GetType().Name); // read again next time; one already acted on isn't acted on again
            }

            handled++;
        }

        return handled;
    }

    /// <summary>Sets the fall once; returns the request's status and detail, or null when it couldn't (retried at the next poll).</summary>
    private async Task<(string Status, string Detail)?> ActAsync(string id, ParsedRequest request, DateTimeOffset now)
    {
        var today = DateOnly.FromDateTime(now.UtcDateTime);
        if (today != _actsDay)
            (_actsDay, _actsToday) = (today, 0);
        if (_actsToday >= MaxActsPerDay)
        {
            return Remember(id, request, (ManualRequestStatus.Rejected, string.Create(CultureInfo.InvariantCulture,
                $"At most {MaxActsPerDay} Watchdog settings a day reach the engine; this one didn't.")));
        }

        try
        {
            var (dropBefore, keepBefore) = await guard.SetAsync(request.Drop, request.Keep, Owner, request.CreatedAt).ConfigureAwait(false);
            _actsToday++;
            LogActed(logger, request.Drop ?? guard.DropFraction, request.Keep ?? guard.KeepFraction, ManualRequestDocument.SafeIdOrInvalid(id));
            var parts = new List<string>();
            if (request.Drop is { } drop)
            {
                parts.Add(string.Create(CultureInfo.InvariantCulture,
                    $"Set: half sells at a fall of {GuardService.Percent(drop)} from the peak, the rest at {GuardService.Percent(drop * GuardOptions.SecondStopFactor)} (was {GuardService.Percent(dropBefore)})."));
            }

            if (request.Keep is { } keep)
                parts.Add(string.Create(CultureInfo.InvariantCulture, $"Kept, never sold: {GuardService.Percent(keep)} of each position (was {GuardService.Percent(keepBefore)})."));
            return Remember(id, request, ("accepted", string.Join(' ', parts)));
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidOperationException)
        {
            LogFailed(logger, ex.GetType().Name); // the engine state couldn't be saved: tried again at the next poll
            return null;
        }
    }

    private (string Status, string Detail) Remember(string id, ParsedRequest request, (string Status, string Detail) outcome)
    {
        _outcomes[id] = outcome;
        if (_lastActedAt is null || request.CreatedAt > _lastActedAt)
            _lastActedAt = request.CreatedAt;
        return outcome;
    }

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        using var timer = new PeriodicTimer(Interval, time);
        try
        {
            do
            {
                try
                {
                    await PollOnceAsync(stoppingToken).ConfigureAwait(false);
                    _lastError = null;
                }
                catch (Exception ex) when (ex is not OperationCanceledException || !stoppingToken.IsCancellationRequested)
                {
                    if (_lastError != ex.GetType().Name)
                        LogFailed(logger, ex.GetType().Name);
                    _lastError = ex.GetType().Name;
                }
            }
            while (await timer.WaitForNextTickAsync(stoppingToken).ConfigureAwait(false));
        }
        catch (OperationCanceledException) when (stoppingToken.IsCancellationRequested)
        {
        }
    }

    internal sealed record ParsedRequest(decimal? Drop, DateTimeOffset? CreatedAt, string? Problem, bool Expired = false, decimal? Keep = null)
    {
        /// <summary>A request that sets something: no problem found, and a fall or a kept share to set.</summary>
        public bool Valid => Problem is null && (Drop is not null || Keep is not null);
    }

    /// <summary>A dashboard request as a fall to set, or why it can't be one. The engine trusts nothing in the document.</summary>
    internal static ParsedRequest Parse(JsonObject document, DateTimeOffset now)
    {
        if (ManualRequestDocument.ShapeProblem(document) is { } shape)
            return new ParsedRequest(null, null, shape);
        if (ManualRequestDocument.SafeIdOrInvalid(ManualRequestDocument.Id(document)) == "invalid-id")
            return new ParsedRequest(null, null, "id must be 8 to 64 letters, digits or dashes.");
        var createdText = ManualRequestDocument.Field(document, "createdAt");
        if (createdText is null || !DateTimeOffset.TryParse(createdText, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var createdAt))
            return new ParsedRequest(null, null, "The request has no valid createdAt.");
        if (ManualRequestDocument.Day(document) != createdAt.UtcDateTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture))
            return new ParsedRequest(null, createdAt, "day must be the UTC date of createdAt.");
        if (createdAt - now > ClockSkew)
            return new ParsedRequest(null, createdAt, "The request's time is in the future.");
        var dropText = ManualRequestDocument.Field(document, "dropFraction");
        var keepText = ManualRequestDocument.Field(document, "keepFraction");
        if (dropText is null && keepText is null)
            return new ParsedRequest(null, createdAt, "The request sets nothing: it needs dropFraction, keepFraction or both.");
        decimal? drop = null, keep = null;
        if (dropText is not null)
        {
            if (!decimal.TryParse(dropText, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var d) || !GuardOptions.IsValidDrop(d) || decimal.Round(d, 4) != d)
                return new ParsedRequest(null, createdAt, "dropFraction must be a fraction from 0.02 to 0.20 (2% to 20%), to 0.01%.");
            drop = d;
        }

        if (keepText is not null)
        {
            if (!decimal.TryParse(keepText, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var k) || !GuardOptions.IsValidKeep(k) || decimal.Round(k, 4) != k)
                return new ParsedRequest(null, createdAt, "keepFraction must be a fraction from 0 to 0.50 (0% to 50%), to 0.01%.");
            keep = k;
        }

        if (now - createdAt > RequestMaxAge)
            return new ParsedRequest(null, createdAt, "The request was more than 5 minutes old when the engine saw it; save the setting again.", Expired: true);
        return new ParsedRequest(drop, createdAt, null, Keep: keep);
    }

    [LoggerMessage(Level = LogLevel.Warning, Message = "Watchdog settings could not be read, applied or updated ({Error}); retried at the next poll")]
    private static partial void LogFailed(ILogger logger, string error);

    [LoggerMessage(Level = LogLevel.Information, Message = "Owner set the Watchdog fall to {Drop} and the kept share to {Keep} (request {Id})")]
    private static partial void LogActed(ILogger logger, decimal drop, decimal keep, string id);
}
