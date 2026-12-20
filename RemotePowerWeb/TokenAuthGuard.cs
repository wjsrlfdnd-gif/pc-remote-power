using System.Collections.Concurrent;
using System.Net;
using System.Security.Cryptography;
using System.Text;

namespace RemotePowerWeb;

/// <summary>
/// 상수 시간 토큰 비교 및 잘못된 토큰 시도 횟수 제한을 처리합니다.
/// </summary>
public sealed class TokenAuthGuard
{
    private const int MaxTrackedIps = 5000;
    private static readonly TimeSpan WindowDuration = TimeSpan.FromMinutes(1);
    private static readonly TimeSpan BlockDuration = TimeSpan.FromMinutes(5);
    private static readonly TimeSpan CleanupInterval = TimeSpan.FromMinutes(5);

    private sealed class AttemptRecord
    {
        public int Count;
        public DateTimeOffset WindowStartUtc;
        public DateTimeOffset BlockedUntilUtc;
    }

    private readonly byte[] _expectedTokenBytes;
    private readonly bool _allowQueryToken;
    private readonly ConcurrentDictionary<string, AttemptRecord> _attempts = new();
    private long _lastCleanupTicks = DateTimeOffset.UtcNow.UtcTicks;

    public TokenAuthGuard(string expectedToken, bool allowQueryToken = false)
    {
        _expectedTokenBytes = Encoding.UTF8.GetBytes(expectedToken);
        _allowQueryToken = allowQueryToken;
    }

    public int TrackedIpCount => _attempts.Count;

    /// <summary>
    /// cloudflared 등 로컬 루프백 리버스 프록시를 경유한 경우 CF-Connecting-IP / X-Forwarded-For에서 실제 클라이언트 IP를 추출합니다.
    /// </summary>
    public static string ResolveClientIp(HttpContext context)
    {
        var remoteIp = context.Connection.RemoteIpAddress;
        if (remoteIp is null)
        {
            return "unknown";
        }

        var normalized = remoteIp.IsIPv4MappedToIPv6 ? remoteIp.MapToIPv4() : remoteIp;
        if (IPAddress.IsLoopback(normalized))
        {
            if (context.Request.Headers.TryGetValue("CF-Connecting-IP", out var cfIp))
            {
                var value = cfIp.ToString().Trim();
                if (IPAddress.TryParse(value, out var parsedCfIp))
                {
                    return parsedCfIp.IsIPv4MappedToIPv6 ? parsedCfIp.MapToIPv4().ToString() : parsedCfIp.ToString();
                }
            }

            if (context.Request.Headers.TryGetValue("X-Forwarded-For", out var xff))
            {
                // 프록시가 기존 헤더 끝에 실제 접속 IP를 추가하므로 오른쪽에서부터 유효한 IP를 찾습니다.
                var candidates = xff.ToString().Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
                for (var i = candidates.Length - 1; i >= 0; i--)
                {
                    if (IPAddress.TryParse(candidates[i], out var parsedXffIp))
                    {
                        return parsedXffIp.IsIPv4MappedToIPv6 ? parsedXffIp.MapToIPv4().ToString() : parsedXffIp.ToString();
                    }
                }
            }
        }

        return normalized.ToString();
    }

    public (bool Authorized, int StatusCode, string ErrorMessage) Authorize(HttpContext context)
    {
        var ipKey = ResolveClientIp(context);
        var now = DateTimeOffset.UtcNow;
        CleanupExpiredIfNeeded(now);

        if (_attempts.TryGetValue(ipKey, out var existing))
        {
            lock (existing)
            {
                if (existing.BlockedUntilUtc > now)
                {
                    return (false, StatusCodes.Status429TooManyRequests, "인증 실패 횟수가 많아 잠시 차단되었습니다. 5분 뒤 다시 시도하세요.");
                }
            }
        }

        var provided = ExtractToken(context.Request);
        if (!string.IsNullOrEmpty(provided))
        {
            var providedBytes = Encoding.UTF8.GetBytes(provided);
            if (providedBytes.Length == _expectedTokenBytes.Length &&
                CryptographicOperations.FixedTimeEquals(providedBytes, _expectedTokenBytes))
            {
                _attempts.TryRemove(ipKey, out _);
                return (true, StatusCodes.Status200OK, string.Empty);
            }
        }

        var record = _attempts.GetOrAdd(ipKey, _ => new AttemptRecord { WindowStartUtc = now });
        lock (record)
        {
            if (now - record.WindowStartUtc > WindowDuration)
            {
                record.Count = 0;
                record.WindowStartUtc = now;
            }

            record.Count++;
            if (record.Count >= 10)
            {
                record.BlockedUntilUtc = now.Add(BlockDuration);
            }
        }

        return (false, StatusCodes.Status401Unauthorized, "유효한 API 토큰이 필요합니다.");
    }

    private void CleanupExpiredIfNeeded(DateTimeOffset now)
    {
        var lastTicks = Interlocked.Read(ref _lastCleanupTicks);
        var shouldCleanup = _attempts.Count >= 100 || (now.UtcTicks - lastTicks) >= CleanupInterval.Ticks;
        if (!shouldCleanup)
        {
            return;
        }

        if (Interlocked.CompareExchange(ref _lastCleanupTicks, now.UtcTicks, lastTicks) != lastTicks)
        {
            return;
        }

        foreach (var kvp in _attempts)
        {
            var remove = false;
            lock (kvp.Value)
            {
                var windowExpired = now - kvp.Value.WindowStartUtc > WindowDuration;
                var blockExpired = kvp.Value.BlockedUntilUtc <= now;
                remove = windowExpired && blockExpired;
            }

            if (remove)
            {
                _attempts.TryRemove(kvp.Key, out _);
            }
        }

        // 만료 정리 후에도 상한을 넘으면 차단 만료가 임박한 항목부터 정리해 메모리 누수를 방지합니다.
        if (_attempts.Count > MaxTrackedIps)
        {
            var overflow = _attempts.Count - MaxTrackedIps;
            var victims = _attempts
                .OrderBy(kvp => kvp.Value.BlockedUntilUtc)
                .ThenBy(kvp => kvp.Value.WindowStartUtc)
                .Take(overflow)
                .Select(kvp => kvp.Key)
                .ToList();

            foreach (var key in victims)
            {
                _attempts.TryRemove(key, out _);
            }
        }
    }

    private string? ExtractToken(HttpRequest request)
    {
        if (request.Headers.TryGetValue("X-Auth-Token", out var headerVal) &&
            !string.IsNullOrWhiteSpace(headerVal.ToString()))
        {
            return headerVal.ToString().Trim();
        }

        if (request.Headers.TryGetValue("Authorization", out var authVal))
        {
            var raw = authVal.ToString().Trim();
            if (raw.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
            {
                return raw["Bearer ".Length..].Trim();
            }
        }

        if (_allowQueryToken &&
            request.Query.TryGetValue("token", out var queryVal) &&
            !string.IsNullOrWhiteSpace(queryVal.ToString()))
        {
            return queryVal.ToString().Trim();
        }

        return null;
    }
}
