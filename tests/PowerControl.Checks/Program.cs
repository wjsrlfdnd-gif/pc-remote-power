using System.Net;
using System.Text.Json;
using Microsoft.AspNetCore.Http;
using PowerCore;
using RemotePowerWeb;

// 외부 NuGet 패키지 없이 오프라인에서도 즉시 실행되는 핵심 로직 검증 러너입니다.
var passed = 0;

void Assert(bool condition, string name)
{
    if (!condition)
    {
        throw new InvalidOperationException($"[실패] {name}");
    }
    passed++;
    Console.WriteLine($"[통과] {name}");
}

// 1. PowerController.SanitizeReason
Assert(PowerController.SanitizeReason("hello\r\n\"world\"") == "hello  'world'", "SanitizeReason 따옴표/개행 치환");
Assert(PowerController.SanitizeReason("   ").Length > 0, "SanitizeReason 공백 기본값");
Assert(PowerController.SanitizeReason(new string('a', 300)).Length == 128, "SanitizeReason 길이 제한");

// 2. WebConfig.Validate
var validCfg = new WebConfig { ApiToken = "1234567890123456", ListenAddress = "127.0.0.1" };
Assert(validCfg.Validate().IsValid, "WebConfig 정상 설정");
Assert(!new WebConfig { ApiToken = "short" }.Validate().IsValid, "WebConfig 짧은 토큰 거부");
Assert(!new WebConfig { ApiToken = "CHANGE_ME_1234567890" }.Validate().IsValid, "WebConfig 기본값 토큰 거부");
Assert(!new WebConfig { ApiToken = "1234567890123456", ListenAddress = "not-an-ip" }.Validate().IsValid, "WebConfig 잘못된 ListenAddress 거부");

// 3. TokenAuthGuard (기본 쿼리스트링 차단, 헤더/Bearer 허용, 429 차단)
var guardStrict = new TokenAuthGuard("secret-token-123456", allowQueryToken: false);

DefaultHttpContext MakeCtx(string remoteIp, string? xAuth = null, string? bearer = null, string? queryToken = null, string? cfIp = null, string? xff = null, string? origin = null, string host = "pc.example.com")
{
    var ctx = new DefaultHttpContext();
    ctx.Connection.RemoteIpAddress = IPAddress.Parse(remoteIp);
    ctx.Request.Host = new HostString(host);
    if (xAuth is not null) ctx.Request.Headers["X-Auth-Token"] = xAuth;
    if (bearer is not null) ctx.Request.Headers["Authorization"] = $"Bearer {bearer}";
    if (queryToken is not null) ctx.Request.QueryString = new QueryString($"?token={Uri.EscapeDataString(queryToken)}");
    if (cfIp is not null) ctx.Request.Headers["CF-Connecting-IP"] = cfIp;
    if (xff is not null) ctx.Request.Headers["X-Forwarded-For"] = xff;
    if (origin is not null) ctx.Request.Headers.Origin = origin;
    return ctx;
}

Assert(guardStrict.Authorize(MakeCtx("192.168.0.5", xAuth: "secret-token-123456")).Authorized, "X-Auth-Token 인증 성공");
Assert(guardStrict.Authorize(MakeCtx("192.168.0.5", bearer: "secret-token-123456")).Authorized, "Bearer 인증 성공");
Assert(!guardStrict.Authorize(MakeCtx("192.168.0.5", queryToken: "secret-token-123456")).Authorized, "기본값에서 쿼리스트링 토큰 차단");

var guardQuery = new TokenAuthGuard("secret-token-123456", allowQueryToken: true);
Assert(guardQuery.Authorize(MakeCtx("192.168.0.5", queryToken: "secret-token-123456")).Authorized, "AllowQueryToken=true 시 허용");

// 10회 실패 후 다음(11번째) 요청부터 429 차단
for (var i = 0; i < 10; i++)
{
    var r = guardStrict.Authorize(MakeCtx("10.0.0.9", xAuth: "wrong"));
    Assert(r.StatusCode == 401, $"실패 {i + 1}회 401");
}
Assert(guardStrict.Authorize(MakeCtx("10.0.0.9", xAuth: "wrong")).StatusCode == 429, "10회 실패 후 다음 요청 429 차단");
Assert(guardStrict.Authorize(MakeCtx("10.0.0.10", xAuth: "secret-token-123456")).Authorized, "타 IP는 영향 없음");

// 4. ResolveClientIp
Assert(TokenAuthGuard.ResolveClientIp(MakeCtx("127.0.0.1", cfIp: "192.0.2.1", xff: "198.51.100.5")) == "192.0.2.1", "CF-Connecting-IP 우선");
Assert(TokenAuthGuard.ResolveClientIp(MakeCtx("127.0.0.1", xff: "bad-ip, 203.0.113.1, 198.51.100.42")) == "198.51.100.42", "X-Forwarded-For 오른쪽 유효 IP 채택");
Assert(TokenAuthGuard.ResolveClientIp(MakeCtx("203.0.113.7", cfIp: "192.0.2.1")) == "203.0.113.7", "비루프백 IP 헤더 무시");

// 5. MobileUi.BuildManifest (JSON 이스케이프 검증)
var manifestJson = MobileUi.BuildManifest("PC \"A\" & <B>");
using (var doc = JsonDocument.Parse(manifestJson))
{
    var name = doc.RootElement.GetProperty("name").GetString();
    Assert(name == "PC \"A\" & <B> 원격 전원", "Manifest JSON 특수문자 보존");
}

// 6. Program.ResolveAllowedOrigin
var req = MakeCtx("127.0.0.1", host: "pc.example.com").Request;
Assert(RemotePowerWeb.Program.ResolveAllowedOrigin("https://wjsrlfdnd-gif.github.io", req, null) == "https://wjsrlfdnd-gif.github.io", "기본 GitHub Pages 오리진 허용");
Assert(RemotePowerWeb.Program.ResolveAllowedOrigin("https://evil.example.com", req, null) == "", "임의 오리진 차단");
Assert(RemotePowerWeb.Program.ResolveAllowedOrigin("https://pc.example.com", req, null) == "https://pc.example.com", "동일 Host 허용");
Assert(RemotePowerWeb.Program.ResolveAllowedOrigin("https://custom.example.com", req, ["https://custom.example.com"]) == "https://custom.example.com", "사용자 지정 오리진 허용");
Assert(RemotePowerWeb.Program.ResolveAllowedOrigin("https://any.example.com", req, ["*"]) == "*", "명시적 와일드카드 허용");

Console.WriteLine($"모든 .NET 검증 통과: {passed}건");
