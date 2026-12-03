using System.Net;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.RegularExpressions;
using System.Threading.Channels;
using KRDesk.Network;
using Meziantou.Framework.MsQuic;

namespace KRDesk.Checks;

internal static class Program
{
    private static async Task Main(string[] args)
    {
        await WireVectors();
        Codes();
        Console.WriteLine("PASS shared byte vectors, FEC, stream framing and access-code admission");
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(45));
        if (args.Contains("--probe"))
        {
            Console.WriteLine(await DirectConnection.Discover(Address.Parse(args[1], args[2]), timeout.Token));
            return;
        }
        if (!args.Contains("--transport")) return;
        if (!MsQuicLibrary.IsSupported) throw new PlatformNotSupportedException(MsQuicLibrary.NotSupportedReason);
        using var identity = Certificate();
        foreach (var ip in new[] { IPAddress.Loopback, IPAddress.IPv6Loopback })
            await Transport(identity, ip, timeout.Token);
    }

    private static async Task WireVectors()
    {
        var doc = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "test-vectors.md"));
        var vectors = Regex.Matches(doc, @"`([0-9a-f]+)` \|\r?$", RegexOptions.Multiline)
            .Select(match => Convert.FromHexString(match.Groups[1].Value)).ToArray();
        var quality = new Settings { Bitrate = 8_000_000, Fps = 60 };
        var point = new Pointer { Sequence = 4, X = 32768, Y = 65535 };
        var frame = new VideoUnit(1, 3, 10000, true, [0, 0, 0, 2, 0x65, 0x88]);
        var hello = new Hello { Settings = quality, Codecs = { Codec.H264, Codec.Hevc }, Features = { "xor8" } };
        byte[][] actual =
        [
            Records.Encode(ControlType.Settings, quality),
            Records.Encode(ControlType.KeyframeRequest, new Empty()),
            Records.Encode(ControlType.Input, new Input { Scroll = new() { Pointer = point, Dx = -3, Dy = 8 } }),
            Records.Encode(ControlType.Input, new Input { Key = new() { Usage = 4, Down = false } }),
            Packets.Encode(point),
            Packets.Encode(new Sound(1, 10_000, [0xfc, 0xff, 0xfe])),
            Packets.EncodeRecovery(frame),
            Packets.Fragment(frame, 282, false).Single(),
            Records.Encode(ControlType.Hello, hello),
            Records.Encode(ControlType.Welcome, new Welcome { Codec = Codec.H264, Desktop = Desktop.Available, Features = { "xor8" } }),
            Records.Encode(ControlType.Authenticate, new Authentication { Code = "00112233" }),
            Records.Encode(ControlType.AuthResult, new Reply { Result = Result.Accepted, Settings = quality }),
            Records.Encode(ControlType.AuthResult, new Reply { Result = Result.InvalidCode })
        ];
        Require(vectors.Length == actual.Length && actual.Zip(vectors).All(pair => pair.First.SequenceEqual(pair.Second)), "shared vectors");

        using var controls = new SlowStream([..actual[8], ..actual[1]]);
        Require((await Records.Read(controls, default)).Parse(Hello.Parser).Equals(hello), "fragmented Hello");
        Require((await Records.Read(controls, default)).Body.Length == 0, "zero-length record");
        using var recovery = new SlowStream(actual[6]);
        Require((await Packets.ReadRecovery(recovery, default)).Data.SequenceEqual(frame.Data), "fragmented recovery");
        using var bad = new MemoryStream([1, 0, 1, 0, 1]);
        try { await Records.Read(bad, default); throw new Exception("Accepted oversize control"); }
        catch (InvalidDataException) { }

        var pixels = RandomNumberGenerator.GetBytes(27_000);
        var fecFrame = frame with { Sequence = uint.MaxValue, Data = pixels };
        var shards = Packets.Fragment(fecFrame, 1150, true);
        var assembler = new VideoAssembler();
        assembler.Reset(1);
        var result = shards.Skip(1).Reverse().Select(shard => assembler.Receive(shard, 1, true)).OfType<VideoUnit>().Single();
        Require(result.Data.SequenceEqual(pixels) && result.Sequence == uint.MaxValue, "FEC reordered, first shard lost");
        Require(Records.Newer(0, uint.MaxValue), "sequence wrap");
    }

    private static void Codes()
    {
        var gate = new AccessCodes(CodeMode.Either, AccessCodes.MakeVerifier("测试 code"));
        string code = gate.Temporary;
        Require(gate.Authenticate(code, "a", true) == Result.Accepted && gate.Temporary != code, "temporary code rotated");
        Require(gate.Authenticate("测试 code", "a", true) == Result.Busy, "only one host session");
        gate.Release();
        for (int i = 0; i < 5; i++) Require(gate.Authenticate("bad", "a", true) == Result.InvalidCode, "wrong code");
        Require(gate.Authenticate("测试 code", "a", true) == Result.Throttled, "source rate limit");
        Require(gate.Authenticate("测试 code", "b", true) == Result.Accepted, "fixed code");
    }

    private static async Task Transport(X509Certificate2 identity, IPAddress bind, CancellationToken token)
    {
        await using var listener = await DirectConnection.Listen(new(bind, 0), identity, token);
        var endpoint = new Address(bind.ToString(), listener.LocalEndPoint.Port);
        string expected = DirectConnection.Fingerprint(identity);
        var discover = DirectConnection.Discover(endpoint, token);
        await using (var discovered = await listener.AcceptConnectionAsync(token))
            Require(await discover == expected, "certificate discovery");
        try
        {
            await using var wrong = await DirectConnection.Connect(endpoint, new string('0', 64), token);
            throw new Exception("Accepted incorrect pin");
        }
        catch (IOException error) when (error.Message.Contains("指纹", StringComparison.Ordinal)) { }

        for (int attempt = 0; attempt < 2; attempt++)
        {
            var connection = DirectConnection.Connect(endpoint, expected, token);
            var accepted = await listener.AcceptConnectionAsync(token);
            await using var server = await Peer.Open(accepted, host: true, token);
            await using var viewer = await connection;
            await viewer.Write(ControlType.Ping, new Clock { Sequence = 42 }, token);
            var ping = await server.Read(token);
            await server.Write(ControlType.Pong, ping.Parse(Clock.Parser), token);
            Require((await viewer.Read(token)).Parse(Clock.Parser).Sequence == 42, "bidi stream and preface");
            Require(await viewer.SendDatagram(Packets.Encode(new Pointer { X = 10, Y = 20 }), token), "pointer send");
            Require(Packets.ReadPointer(await server.ReadDatagram(token)).X == 10, "pointer receive");
            Require(await server.SendDatagram(Packets.Encode(new Sound(1, 1000, [1])), token), "audio send");
            Require(Packets.ReadSound(await viewer.ReadDatagram(token)).Sequence == 1, "audio receive");

            using var streams = CancellationTokenSource.CreateLinkedTokenSource(token);
            var frames = Channel.CreateBounded<VideoUnit>(1);
            Task read = viewer.ReadStreams(frame => frames.Writer.TryWrite(frame), streams.Token);
            try
            {
                byte[] bytes = RandomNumberGenerator.GetBytes(180_000);
                byte[] dependent = RandomNumberGenerator.GetBytes(12_000);
                var video = new VideoAssembler();
                video.Reset(1);
                for (uint sequence = 0; sequence < 24; sequence++)
                {
                    var payload = new VideoUnit(1, 2 * sequence, sequence * 1000, true, bytes);
                    var send = server.SendRecovery(payload, token);
                    var received = await frames.Reader.ReadAsync(token);
                    Require(received.Sequence == payload.Sequence && received.Data.SequenceEqual(bytes), "recovery payload and replenished MAX_STREAMS");
                    await viewer.Write(ControlType.KeyframeAck, payload.Reference, token);
                    Require((await server.Read(token)).Parse(FrameRef.Parser).Equals(payload.Reference), "recovery ACK");
                    await send;

                    var next = new VideoUnit(1, payload.Sequence + 1, payload.Timestamp + 500, false, dependent);
                    var fragments = Packets.Fragment(next, server.DatagramLimit, true);
                    Require(fragments.Count > 1, "video datagram capacity");
                    foreach (var fragment in fragments.Skip(1))
                        Require(await server.SendDatagram(fragment, token), "video datagram send");
                    VideoUnit? resumed = null;
                    while (resumed is null) resumed = video.Receive(await viewer.ReadDatagram(token), Records.Now, true);
                    Require(resumed.Value.Sequence == next.Sequence && resumed.Value.Data.SequenceEqual(dependent), "video resumes after recovery");
                }
                var fin = server.Finish(ControlType.Close, new Empty());
                Require((await viewer.Read(token)).Type == ControlType.Close, "final record delivered");
                await fin;
            }
            finally
            {
                await streams.CancelAsync();
                try { await read; }
                catch (OperationCanceledException) { }
            }
        }
        Console.WriteLine($"PASS {bind}: pinned QUIC, control, RFC 9221 datagrams, two sessions with 24 recoveries each, close");
    }

    private static X509Certificate2 Certificate()
    {
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        return new CertificateRequest("CN=krdesk checks", key, HashAlgorithmName.SHA256)
            .CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddDays(1));
    }

    private static void Require(bool success, string label)
    {
        if (!success) throw new InvalidOperationException(label);
    }

    private sealed class SlowStream(byte[] bytes) : MemoryStream(bytes)
    {
        public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken token = default) =>
            base.ReadAsync(buffer[..Math.Min(1, buffer.Length)], token);
    }
}
