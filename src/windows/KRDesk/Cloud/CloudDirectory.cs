using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using KRDesk.Platform;

namespace KRDesk.Cloud;

internal sealed record CloudOptions(bool Enabled, string Address);
internal sealed record CloudAccount(string Username);
internal sealed record CloudSession(string AccessToken, DateTimeOffset ExpiresAt, CloudAccount Account);
internal sealed record CloudDevice(Guid Id, Guid InstallationId, string Name, string Platform);
internal sealed record CloudDevices(CloudDevice[] Devices);
internal sealed record CloudError(CloudErrorBody Error);
internal sealed record CloudErrorBody(string Message);

internal sealed class CloudDirectory(DeviceSettings store)
{
    private static readonly HttpClient Client = new(new HttpClientHandler { AllowAutoRedirect = false })
    {
        Timeout = TimeSpan.FromSeconds(10), MaxResponseContentBufferSize = 512 * 1024
    };
    private static readonly JsonSerializerOptions Json = new() { PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower };
    private Uri? endpoint;
    private Guid installation;

    internal CloudOptions Options => store.ReadJson<CloudOptions>("cloud-options.json") ?? new(false, "");
    internal CloudSession? Session { get; private set; }
    internal CloudDevice[] Devices { get; private set; } = [];
    internal bool Enabled { get; private set; }

    internal async Task Open(CloudOptions options, CancellationToken token, bool save = false)
    {
        var address = options.Address.Trim();
        Uri? next = address.Length == 0 ? null : ApiEndpoint(address);
        if (save) store.WriteJson("cloud-options.json", options);
        endpoint = next;
        Enabled = options.Enabled && next is not null;
        Session = null;
        Devices = [];
        if (!Enabled) return;
        if (store.ReadJson<string>("installation.json") is not { } identifier || !Guid.TryParse(identifier, out installation))
        {
            installation = Guid.NewGuid();
            store.WriteJson("installation.json", installation.ToString());
        }
        if (store.ReadProtected(Key()) is not { } secret) return;
        var saved = JsonSerializer.Deserialize<CloudSession>(secret, Json);
        if (saved is null || saved.ExpiresAt <= DateTimeOffset.UtcNow) { Clear(); return; }
        Session = saved;
        await Refresh(token);
    }

    internal async Task SignIn(string username, string password, CancellationToken token)
    {
        var response = await Send<CloudSession>(HttpMethod.Post, "sessions", new { username, password }, null, token);
        if (response.ExpiresAt <= DateTimeOffset.UtcNow || string.IsNullOrEmpty(response.AccessToken) || response.Account is null)
            throw new IOException("云平台返回的登录会话无效。");
        string name = string.Concat(Environment.MachineName.EnumerateRunes().Take(80).Select(value => value.ToString()));
        await Send<CloudDevice>(HttpMethod.Put, $"devices/installations/{installation}",
            new { name = string.IsNullOrWhiteSpace(name) ? "Windows" : name, platform = "windows", preserve_name = true }, response.AccessToken, token);
        store.WriteProtected(Key(), JsonSerializer.SerializeToUtf8Bytes(response, Json));
        Session = response;
        await Refresh(token);
    }

    internal async Task SignOut(CancellationToken token)
    {
        var bearer = RequireSession();
        await Send<object>(HttpMethod.Delete, $"devices/installations/{installation}", null, bearer, token);
        await Send<object>(HttpMethod.Delete, "sessions/current", null, bearer, token);
        Clear();
    }

    internal async Task Refresh(CancellationToken token)
    {
        var result = await Send<CloudDevices>(HttpMethod.Get, "devices", null, RequireSession(), token);
        Devices = result.Devices ?? [];
    }

    internal async Task Rename(CloudDevice selected, string name, CancellationToken token)
    {
        var updated = await Send<CloudDevice>(HttpMethod.Put, $"devices/{selected.Id}/name", new { name }, RequireSession(), token);
        Devices = Devices.Select(device => device.Id == updated.Id ? updated : device).ToArray();
    }

    private string RequireSession()
    {
        if (Session is { } current && current.ExpiresAt > DateTimeOffset.UtcNow) return current.AccessToken;
        Clear();
        throw new IOException("云平台登录已过期。");
    }

    private void Clear()
    {
        Session = null;
        Devices = [];
        store.Remove(Key());
    }

    private string Key() => "cloud-" + Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(endpoint!.AbsoluteUri)));

    private async Task<T> Send<T>(HttpMethod method, string path, object? body, string? bearer, CancellationToken token)
    {
        if (!Enabled || endpoint is null) throw new InvalidOperationException("请先启用并设置云平台地址。");
        using var request = new HttpRequestMessage(method, new Uri(endpoint, path));
        if (body is not null) request.Content = JsonContent.Create(body, options: Json);
        if (bearer is not null) request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", bearer);
        using var response = await Client.SendAsync(request, token);
        if (!response.IsSuccessStatusCode)
        {
            if (response.StatusCode == HttpStatusCode.Unauthorized && bearer is not null && Session is not null) Clear();
            CloudError? failure = null;
            try { failure = await response.Content.ReadFromJsonAsync<CloudError>(Json, token); }
            catch (JsonException) { }
            throw new IOException(failure?.Error?.Message ?? $"云平台请求失败（HTTP {(int)response.StatusCode}）。");
        }
        if (response.StatusCode == HttpStatusCode.NoContent) return default!;
        return await response.Content.ReadFromJsonAsync<T>(Json, token) ?? throw new IOException("云平台响应为空。");
    }

    private static Uri ApiEndpoint(string value)
    {
        if (!Uri.TryCreate(value, UriKind.Absolute, out var uri) ||
            uri.Scheme != Uri.UriSchemeHttps && (uri.Scheme != Uri.UriSchemeHttp || !Local(uri)) ||
            uri.UserInfo.Length != 0 || uri.Query.Length != 0 || uri.Fragment.Length != 0)
            throw new ArgumentException("请输入 HTTPS API 地址。本机和私有 IPv4 地址可使用 HTTP。");
        var path = uri.AbsolutePath.TrimEnd('/');
        var builder = new UriBuilder(uri) { Path = (path.EndsWith("/api/v1", StringComparison.Ordinal) ? path : path + "/api/v1") + "/" };
        return builder.Uri;
    }

    private static bool Local(Uri uri)
    {
        if (uri.IsLoopback) return true;
        return IPAddress.TryParse(uri.Host, out var ip) && ip.GetAddressBytes() is [var first, var second, _, _] &&
            (first == 10 || first == 192 && second == 168 || first == 172 && second is >= 16 and <= 31);
    }
}
