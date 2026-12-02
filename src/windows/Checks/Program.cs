using Proto = KRDesk.Protocol.Protobuf;
using Message = KRDesk.Protocol.Protobuf.ControlType;
using Result = KRDesk.Protocol.Protobuf.Result;
using DesktopState = KRDesk.Protocol.Protobuf.Desktop;
using System.Net;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using System.Security.Cryptography.X509Certificates;
using System.Text.RegularExpressions;
using Concentus;
using Concentus.Enums;
using KRDesk.Desktop;
using KRDesk.Media;
using KRDesk.Protocol;
using KRDesk.Sessions;
using KRDesk.Transport;
using Vortice.MediaFoundation;

var probe = Array.IndexOf(args, "--probe");
if (probe >= 0 && probe + 1 < args.Length)
{
    var endpoint = Endpoint.Parse(args[probe + 1], probe + 2 < args.Length ? args[probe + 2] : Wire.DefaultPort.ToString());
    using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(12));
    var pin = await QuicLink.Probe(endpoint, timeout.Token);
    Console.WriteLine($"{endpoint}\n{pin.Display}");
    return;
}
var remote = Array.IndexOf(args, "--viewer");
if (remote >= 0 && remote + 2 < args.Length)
{
    var code = Console.ReadLine();
    if (string.IsNullOrEmpty(code)) throw new ArgumentException("Supply the viewer access code on redirected standard input.");
    await CheckViewer(Endpoint.Parse(args[remote + 1], args[remote + 2]), code);
    return;
}

Vectors();
Codes();
Geometry();
if (args.Contains("--media")) { Media(); Opus(); }
if (args.Contains("--desktop")) Desktop();
if (!args.Contains("--protocol-only"))
{
    var bind = Array.IndexOf(args, "--bind");
    if (bind >= 0 && bind + 1 < args.Length) await Loopback(LocalAddress(args[bind + 1]), args.Contains("--load"));
    else
    {
        await Loopback(IPAddress.Loopback, args.Contains("--load"));
        await Loopback(IPAddress.IPv6Loopback, load: false);
    }
}
var sessionBind = Array.IndexOf(args, "--session");
if (sessionBind >= 0 && sessionBind + 1 < args.Length) await DesktopSession(LocalAddress(args[sessionBind + 1]));

static IPAddress LocalAddress(string value)
{
    var address = IPAddress.Parse(value);
    if (IPAddress.IsLoopback(address) || NetworkInterface.GetAllNetworkInterfaces().Any(adapter =>
        adapter.GetIPProperties().UnicastAddresses.Any(local => local.Address.Equals(address)))) return address;
    throw new ArgumentException("The smoke test address must belong to this machine.");
}

static void Verify(bool pass, string check)
{
    if (!pass) throw new InvalidOperationException(check);
}

static void Vectors()
{
    var fixture = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "test-vectors.md"));
    var vectors = Regex.Matches(fixture, @"`([0-9a-f]+)` \|\r?$", RegexOptions.Multiline)
        .Select(match => Convert.FromHexString(match.Groups[1].Value)).ToArray();
    Verify(vectors.Length == 13, "Protocol fixture count");
    Verify(Wire.Record(Message.Settings, Settings.Default).AsSpan().SequenceEqual(vectors[0]), "Settings vector");
    Verify(Wire.Record(Message.KeyframeRequest, new Proto.Empty()).AsSpan().SequenceEqual(vectors[1]), "Empty control vector");
    var pointer = new Pointer(4, 32768, 65535);
    var scroll = new Input(InputKind.Scroll, Pointer: pointer, Dx: -3, Dy: 8);
    var release = new Input(InputKind.Key, Key: 4, Down: false);
    Verify(Wire.Record(Message.Input, scroll).AsSpan().SequenceEqual(vectors[2]), "Scroll control vector");
    Verify(Wire.Record(Message.Input, release).AsSpan().SequenceEqual(vectors[3]), "Key release control vector");
    Verify(Wire.Packet(pointer).AsSpan().SequenceEqual(vectors[4]), "Pointer vector");
    Verify(Wire.Packet(new AudioPacket(1, 10_000, [0xfc, 0xff, 0xfe])).AsSpan().SequenceEqual(vectors[5]), "Audio vector");
    var fixtureFrame = new Frame(new(1, 3), 10_000, true, [0, 0, 0, 2, 0x65, 0x88]);
    Verify(Wire.Recovery(fixtureFrame).AsSpan().SequenceEqual(vectors[6]), "Recovery vector");
    Verify(Fragments.Send(fixtureFrame, 256 + Wire.VideoHeader, false, packet => packet.AsSpan().SequenceEqual(vectors[7])), "Shard vector");
    var hello = new Proto.Hello
    {
        Codecs = { Proto.Codec.H264, Proto.Codec.Hevc }, Settings = ControlPayload.EncodeSettings(Settings.Default), Features = { Wire.Xor }
    };
    var welcome = new Proto.Welcome { Codec = Wire.H264, Desktop = DesktopState.Available, Features = { Wire.Xor } };
    var auth = new Proto.Authentication { Code = "00112233" };
    var accepted = new Proto.Reply { Result = Result.Accepted, Settings = hello.Settings };
    var rejected = new Proto.Reply { Result = Result.InvalidCode };
    Verify(Wire.Record(Message.Hello, hello).AsSpan().SequenceEqual(vectors[8]), "Hello vector");
    Verify(Wire.Record(Message.Welcome, welcome).AsSpan().SequenceEqual(vectors[9]), "Welcome vector");
    Verify(Wire.Record(Message.Authenticate, auth).AsSpan().SequenceEqual(vectors[10]), "Authenticate vector");
    Verify(Wire.Record(Message.AuthResult, accepted).AsSpan().SequenceEqual(vectors[11]), "Accepted vector");
    Verify(Wire.Record(Message.AuthResult, rejected).AsSpan().SequenceEqual(vectors[12]), "Rejected vector");
    var handshake = new List<Wire.Control>();
    new Wire.ControlReader(false).Receive(vectors.Skip(8).SelectMany(record => record).ToArray(), handshake.Add);
    Verify(handshake.Count == 5 && handshake[0].Read<Proto.Hello>().Equals(hello) && handshake[1].Read<Proto.Welcome>().Equals(welcome) &&
        handshake[2].Read<Proto.Authentication>().Equals(auth) && handshake[3].Read<Proto.Reply>().Equals(accepted) &&
        handshake[4].Read<Proto.Reply>().Equals(rejected), "Handshake control payloads");
    var text = new Input(InputKind.Text, Text: "中文🙂");
    var textRecord = Wire.Record(Message.Input, text);
    Verify(textRecord.AsSpan().SequenceEqual(Convert.FromHexString("0a0000000c2a0ae4b8ade69687f09f9982")), "Committed text vector");
    new Wire.ControlReader(false).Receive(textRecord, control => Verify(control.Read<Input>() == text, "Committed text decode"));
    var joined = Wire.Preface.ToArray().Concat(vectors.Take(4).SelectMany(record => record)).ToArray();
    for (var split = 0; split <= joined.Length; split++)
    {
        var decoder = new Wire.ControlReader(true);
        var records = new List<Wire.Control>();
        decoder.Receive(joined.AsSpan(0, split), records.Add);
        decoder.Receive(joined.AsSpan(split), records.Add);
        Verify(records.Count == 4 && records[0].Read<Settings>() == Settings.Default && records[1].Read<Proto.Empty>().Equals(new Proto.Empty()) &&
            records[2].Read<Input>() == scroll && records[3].Read<Input>() == release && !decoder.HasPartialRecord, "Fragmented controls");
    }
    try
    {
        new Wire.ControlReader(false).Receive([5, 0, 1, 0, 1], _ => { });
        throw new InvalidOperationException("Oversize was accepted");
    }
    catch (InvalidDataException) { }
    var frame = new Frame(new(1, 4), 15_000, false, Enumerable.Range(0, 800).Select(i => (byte)i).ToArray());
    var datagrams = new List<byte[]>();
    Verify(Fragments.Send(frame, 256 + Wire.VideoHeader, true, bytes => { datagrams.Add(bytes); return true; }), "Packetization");
    var receiver = new Fragments.Receiver();
    receiver.Reset(1);
    var recovered = datagrams.Where((_, index) => index != 1).Reverse().Select(bytes => receiver.Receive(bytes, 1, true)).Single(value => value.HasValue);
    Verify(recovered!.Value.Payload.AsSpan().SequenceEqual(frame.Payload), "Reverse-order XOR recovery");
    receiver.Reset(1);
    receiver.Receive(datagrams[0], 1, false);
    Verify(datagrams.Skip(1).All(bytes => !receiver.Receive(bytes, 60_000, false).HasValue), "Expired video shards");
    Verify(Wire.After(0, uint.MaxValue) && !Wire.After(uint.MaxValue, 0), "Sequence wrap");
    var test = new Fragments.Receiver();
    test.Reset(2);
    for (uint i = 0; i < 10; i++)
    {
        var partial = new Frame(new(2, i), 0, false, new byte[Wire.MaxFrame]);
        Fragments.Send(partial, Wire.MaxDatagram, true, bytes => { test.Receive(bytes, 100 + i, true); return false; });
    }
    Verify(Wire.ReadRecovery(vectors[6]).Payload.AsSpan().SequenceEqual(fixtureFrame.Payload), "Recovery decoding");
    Console.WriteLine("PASS protocol vectors, split control records, XOR, expiry and sequence wrap");
}

static void Codes()
{
    const string fixedCode = "独立 fixed code";
    var gate = new CodeGate(CodeMode.Either, CodeGate.MakeVerifier(fixedCode));
    var temporary = gate.Temporary;
    Verify(gate.Admit(fixedCode, "a", 0, false) == Result.Unavailable, "Unavailable desktop");
    Verify(gate.Admit(temporary, "a", 0, true) == Result.Accepted && gate.Temporary != temporary, "One-time code rotation");
    Verify(gate.Admit(fixedCode, "a", 0, true) == Result.Busy, "One active viewer");
    gate.Release();
    for (var index = 0; index < 5; index++) Verify(gate.Admit("invalid", "a", 0, true) == Result.InvalidCode, "Invalid code");
    Verify(gate.Admit(fixedCode, "a", 59, true) == Result.Throttled, "Source limit");
    for (var index = 0; index < 25; index++) gate.Admit("invalid", index.ToString(), 0, true);
    Verify(gate.Admit(fixedCode, "b", 59, true) == Result.Throttled, "Global limit");
    Verify(gate.Admit(fixedCode, "a", 60, true) == Result.Accepted, "Limit expiry and fixed code");
    Console.WriteLine("PASS authorization, rotation, one active viewer and rate limits");
}

static void Geometry()
{
    Verify(VideoPresenter.Fit(1000, 1000, 1920, 1080) == new DesktopRect(0, 219, 1000, 562), "Letterboxing");
    Verify(VideoPresenter.Fit(1920, 1080, 1080, 1080) == new DesktopRect(420, 0, 1080, 1080), "Pillarboxing");
    Verify(HidKeys.Scan(4) == 0x1e && HidKeys.Scan(44) == 0x39 && HidKeys.Scan(79) == 0xe04d && HidKeys.Scan(228) == 0xe01d, "HID mapping");
    Verify(HidKeys.Usage((nint)0x014d0000, 0x27) == 79, "Extended scan code mapping");
    Console.WriteLine("PASS viewport geometry and HID mapping");
}

static async Task Loopback(IPAddress address, bool load)
{
    var root = Path.Combine(Path.GetTempPath(), $"krdesk-check-{Guid.NewGuid():N}");
    try
    {
        var store = new DeviceStore(root);
        using var identity = store.LoadIdentity();
        using var same = store.LoadIdentity();
        var expected = DevicePin.From(identity);
        Verify(expected.Matches(DevicePin.From(same)), "DPAPI-backed key persistence");
        using var other = new DeviceStore(Path.Combine(root, "other")).LoadIdentity();
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        var token = timeout.Token;
        var accepted = System.Threading.Channels.Channel.CreateUnbounded<QuicLink>();
        using var listener = new QuicHost(0, identity, (link, source) =>
        {
            Verify(source == address.ToString(), $"Unexpected loopback address {source}");
            accepted.Writer.TryWrite(link);
        }, address);
        var endpoint = new Endpoint(address.ToString(), listener.Port);
        var probe = await QuicLink.Probe(endpoint, token);
        Verify(expected.Matches(probe), "Certificate probe");
        try
        {
            await using var wrong = await QuicLink.Connect(endpoint, DevicePin.From(other), token);
            throw new InvalidOperationException("Wrong pin was accepted");
        }
        catch (IOException error) when (error.Message.Contains("指纹")) { }
        await using var viewer = await QuicLink.Connect(endpoint, probe, token);
        await using var host = await ReadReadyHost(accepted.Reader, token);
        await host.WaitReady(token);
        var hostControl = await host.Control(token);
        Verify(host.DatagramLimit >= Wire.MinVideoDatagram && viewer.DatagramLimit >= Wire.MinVideoDatagram,
            "DATAGRAM capacity is initialized by handshake completion");
        var viewerControl = await viewer.Control(token);
        viewerControl.Send(Message.Hello, new Proto.Hello
        {
            Codecs = { Wire.H264 }, Settings = ControlPayload.EncodeSettings(Settings.Default), Features = { Wire.Xor }
        });
        Verify((await hostControl.Records.ReadAsync(token)).Read<Proto.Hello>().Codecs.Single() == Wire.H264, "Control preface and hello");
        hostControl.Send(Message.Welcome, new Proto.Welcome { Codec = Wire.H264, Desktop = DesktopState.Available, Features = { Wire.Xor } });
        Verify((await viewerControl.Records.ReadAsync(token)).Read<Proto.Welcome>().Codec == Wire.H264, "Control reply");
        viewerControl.Send(Message.Authenticate, new Proto.Authentication { Code = "12345678" });
        Verify((await hostControl.Records.ReadAsync(token)).Read<Proto.Authentication>().Code == "12345678", "Authentication control");
        hostControl.Send(Message.AuthResult, new Proto.Reply { Result = Result.Accepted, Settings = ControlPayload.EncodeSettings(Settings.Default) });
        Verify((await viewerControl.Records.ReadAsync(token)).Read<Proto.Reply>().Result == Result.Accepted, "Auth result control");
        var frame = new Frame(new(1, 0), 0, true, new byte[180_000]);
        Random.Shared.NextBytes(frame.Payload);
        host.SendRecovery(frame);
        Verify(host.SendAudio(new AudioPacket(9, 30_000, [0xfc, 0xff, 0xfe])), "Send audio DATAGRAM");
        Verify(viewer.SendPointer(new Pointer(3, 4, 5)), "Send pointer DATAGRAM");
        Verify((await viewer.Audio.ReadAsync(token)).Sequence == 9, "Receive audio during recovery");
        Verify((await host.Pointer.ReadAsync(token)) == new Pointer(3, 4, 5), "Receive input during recovery");
        Verify((await viewer.Recoveries.ReadAsync(token)).Payload.AsSpan().SequenceEqual(frame.Payload), "180 KB unidirectional recovery stream");
        viewerControl.Send(Message.KeyframeAck, frame.Ref);
        Verify((await hostControl.Records.ReadAsync(token)).Read<FrameRef>() == frame.Ref, "Recovery ACK");
        host.CancelRecovery();
        for (uint sequence = 1; sequence <= 24; sequence++)
        {
            var next = frame with { Ref = new FrameRef(1, sequence) };
            host.SendRecovery(next);
            Verify((await viewer.Recoveries.ReadAsync(token)).Ref == next.Ref, "Recovery stream credit");
            viewerControl.Send(Message.KeyframeAck, next.Ref);
            Verify((await hostControl.Records.ReadAsync(token)).Read<FrameRef>() == next.Ref, "Control during repeated recovery");
            host.CancelRecovery();
        }
        if (load) await Load(host, viewer, token);
        Console.WriteLine($"PASS {address} TLS pin and probe, control stream, bidirectional DATAGRAM and recovery");
    }
    finally { if (Directory.Exists(root)) Directory.Delete(root, recursive: true); }
}

static async Task<QuicLink> ReadReadyHost(System.Threading.Channels.ChannelReader<QuicLink> links, CancellationToken token)
{
    while (true)
    {
        var link = await links.ReadAsync(token);
        try { await link.WaitReady(token); return link; }
        catch (IOException) { await link.DisposeAsync(); }
    }
}

static async Task Load(QuicLink host, QuicLink viewer, CancellationToken token)
{
    var frames = 0;
    var receiver = new Fragments.Receiver();
    receiver.Reset(2);
    using var reading = CancellationTokenSource.CreateLinkedTokenSource(token);
    var drain = Task.Run(async () =>
    {
        try
        {
            await foreach (var datagram in viewer.Video.ReadAllAsync(reading.Token))
                if (receiver.Receive(datagram, Wire.Now, true).HasValue) Interlocked.Increment(ref frames);
        }
        catch (OperationCanceledException) when (reading.IsCancellationRequested) { }
    }, token);
    using var timer = new MultimediaTimer();
    var image = new byte[50_000_000 / 8 / 60];
    Random.Shared.NextBytes(image);
    var start = Wire.Now;
    for (uint sequence = 0; sequence < 120; sequence++)
    {
        var due = start + sequence * 1_000_000UL / 60;
        while (Wire.Now < due) await Task.Delay(1, token);
        host.SendVideo(new Frame(new(2, sequence), Wire.Now, false, image), true);
    }
    await Task.Delay(110, token);
    reading.Cancel();
    await drain;
    Verify(frames >= 114, $"Real-time UDP load returned {frames}/120 frames");
    Console.WriteLine($"PASS synthetic 60 fps / 50 Mbps transport load ({frames}/120 frames)");
}

static void Media()
{
    using var gpu = Gpu.Create();
    var encoder = HardwareH264.Open(gpu, true, 1920, 1080, Settings.Default);
    HardwareH264? decoder = null;
    try
    {
        decoder = HardwareH264.Open(gpu, false, 1920, 1080, Settings.Default);
        using var texture = gpu.Texture(1920, 1080, Vortice.DXGI.Format.NV12, Vortice.Direct3D11.BindFlags.RenderTarget);
        var decoded = false;
        byte[][] parameters = [];
        var submitted = 0;
        var encoded = 0;
        var last = Wire.Now;
        for (var i = 0; i < 500 && !decoded; i++)
        {
            decoder.Pump(sample =>
            {
                using var buffer = sample.GetBufferByIndex(0);
                using var surface = buffer.QueryInterface<IMFDXGIBuffer>();
                decoded = sample.SampleTime >= 100;
            });
            encoder.Pump(sample =>
            {
                var frame = H264.ParseEncoder(HardwareH264.CompressedBytes(sample));
                encoded++;
                Verify(frame.Idr, "Hardware IDR");
                parameters = H264.ValidParameters(frame.Parameters) ? frame.Parameters : encoder.Parameters();
                Verify(H264.ValidParameters(parameters), "Hardware SPS/PPS");
                if (decoder.CanAccept) Verify(decoder.Decode(H264.AnnexB(frame.AccessUnit, parameters, true), (ulong)sample.SampleTime / 10, true), "Accept hardware decoder input");
            });
            if (Wire.Now - last > 17_000 && encoder.CanAccept && decoder.CanAccept && submitted < 4 &&
                encoder.Encode(texture, (ulong)(10 + submitted * 16666), 60, true)) { submitted++; last = Wire.Now; }
            Thread.Sleep(2);
        }
        Verify(decoded, $"Decode hardware IDR into a GPU surface ({submitted} inputs, {encoded} encoded frames)");
        Console.WriteLine("PASS 1080p hardware H.264 encoder, decoder and GPU output sample");
    }
    finally { encoder.Shutdown(); decoder?.Shutdown(); }
}

static void Desktop()
{
    using var capture = new DesktopCapture();
    for (var i = 0; i < 30 && !capture.HasFrame; i++) capture.Poll(50);
    Verify(capture.HasFrame, "DXGI desktop frame");
    using var converter = new GpuBlit(capture.Gpu, (uint)capture.Bounds.Width, (uint)capture.Bounds.Height, capture.Width, capture.Height);
    using var image = capture.MakeNv12(converter);
    Verify(image.Description.Format == Vortice.DXGI.Format.NV12, "GPU NV12 conversion");
    Console.WriteLine($"PASS primary desktop capture at {capture.Width}×{capture.Height}");
}

static void Opus()
{
    using var encoder = OpusCodecFactory.CreateEncoder(AudioCapture.Rate, AudioCapture.Channels, OpusApplication.OPUS_APPLICATION_AUDIO);
    using var decoder = OpusCodecFactory.CreateDecoder(AudioCapture.Rate, AudioCapture.Channels);
    var samples = new float[AudioCapture.Samples * AudioCapture.Channels];
    var decoded = new float[samples.Length];
    var packet = new byte[Wire.MaxDatagram - Wire.AudioHeader];
    for (var i = 0; i < AudioCapture.Samples; i++)
    {
        samples[i * 2] = (float)Math.Sin(i * 2 * Math.PI * 440 / AudioCapture.Rate) / 2;
        samples[i * 2 + 1] = (float)Math.Sin(i * 2 * Math.PI * 660 / AudioCapture.Rate) / 2;
    }
    var length = encoder.Encode(samples, AudioCapture.Samples, packet, packet.Length);
    var datagram = Wire.Packet(new AudioPacket(1, 10_000, packet.AsSpan(0, length).ToArray()));
    Verify(decoder.Decode(Wire.ReadAudio(datagram).Payload, decoded, AudioCapture.Samples, false) == AudioCapture.Samples &&
        decoded.Any(sample => Math.Abs(sample) > 0.01), "Decode a 10 ms stereo Opus payload");
    Verify(decoder.Decode(ReadOnlySpan<byte>.Empty, decoded, AudioCapture.Samples, false) == AudioCapture.Samples, "Opus loss concealment");
    Console.WriteLine("PASS 48 kHz stereo Opus wire packet and 10 ms loss concealment");
}

static async Task DesktopSession(IPAddress address)
{
    using var key = System.Security.Cryptography.ECDsa.Create(System.Security.Cryptography.ECCurve.NamedCurves.nistP256);
    var request = new CertificateRequest("CN=krdesk local self-test", key, System.Security.Cryptography.HashAlgorithmName.SHA256);
    using var identity = request.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddDays(1));
    await using var host = new HostServer(0, identity, CodeMode.Temporary, null, address);
    var error = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
    host.Problem += message => error.TrySetResult(message);
    using var canvas = new CheckWindow();
    using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(12));
    var handle = await canvas.Ready.WaitAsync(timeout.Token);
    var endpoint = new Endpoint(address.ToString(), host.Port);
    var pin = DevicePin.From(identity);
    await Present(host, endpoint, pin, handle, error.Task, changeSettings: true);
    await Present(host, endpoint, pin, handle, error.Task, changeSettings: false);
    Console.WriteLine("PASS two consecutive Windows sessions on the same listener, with hardware video and live settings");
}

static async Task Present(HostServer host, Endpoint endpoint, DevicePin pin, nint handle, Task<string> hostError, bool changeSettings)
{
    using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(12));
    var disconnected = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    void OnHostChanged() { if (!host.Connected) disconnected.TrySetResult(); }
    var temporary = host.TemporaryCode;
    var session = await ViewerSession.Open(async token => await QuicLink.Connect(endpoint, pin, token), temporary, Settings.Default, handle, () => { }, timeout.Token);
    session.Mute(true);
    var shown = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);
    var changed = new TaskCompletionSource<Proto.Reply>(TaskCreationOptions.RunContinuationsAsynchronously);
    var generation = new TaskCompletionSource<uint>(TaskCreationOptions.RunContinuationsAsynchronously);
    session.Configured += config =>
    {
        Console.WriteLine($"Desktop video configuration {config.Generation}: {config.Width}×{config.Height}");
        if (config.Generation == 2) generation.TrySetResult(config.Generation);
    };
    session.FrameRate += fps => { if (fps > 0) shown.TrySetResult(fps); };
    session.SettingsChanged += value => changed.TrySetResult(value);
    host.Changed += OnHostChanged;
    var running = session.Run(timeout.Token);
    try
    {
        var first = await Task.WhenAny(shown.Task, running, hostError).WaitAsync(timeout.Token);
        if (first == hostError) throw new InvalidOperationException(await hostError);
        if (first == running) { await running; throw new InvalidOperationException("Desktop session exited early"); }
        Verify(host.Connected && host.TemporaryCode != temporary, "Live temporary code rotation");
        if (!changeSettings) return;
        session.Input(new Input(InputKind.ReleaseAll));
        session.Change(new Settings(5_000_000, 30));
        var reply = await changed.Task.WaitAsync(timeout.Token);
        Verify(reply.Result == Result.Accepted && ControlPayload.DecodeSettings(reply.Settings) == new Settings(5_000_000, 30), "Apply live stream settings");
        Verify(await generation.Task.WaitAsync(timeout.Token) == 2, "New video generation");
    }
    finally
    {
        timeout.Cancel();
        try
        {
            await running;
            OnHostChanged();
            await disconnected.Task.WaitAsync(TimeSpan.FromSeconds(3));
        }
        finally { host.Changed -= OnHostChanged; }
    }
}

static async Task CheckViewer(Endpoint endpoint, string code)
{
    var pin = DevicePin.Parse(DeviceStore.ForUser().LoadPin(endpoint) ?? throw new InvalidOperationException("Connect only to a previously verified device."));
    using var canvas = new CheckWindow();
    using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(12));
    var handle = await canvas.Ready.WaitAsync(timeout.Token);
    var viewer = await ViewerSession.Open(async token => await QuicLink.Connect(endpoint, pin, token), code, Settings.Default, handle, () => { }, timeout.Token);
    viewer.Mute(true);
    var presented = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);
    var pong = new TaskCompletionSource<double>(TaskCreationOptions.RunContinuationsAsynchronously);
    viewer.Configured += config => Console.WriteLine($"Remote H.264 configuration {config.Width}×{config.Height}");
    viewer.FrameRate += fps => { if (fps > 0) presented.TrySetResult(fps); };
    viewer.RoundTrip += rtt => pong.TrySetResult(rtt);
    var running = viewer.Run(timeout.Token);
    try
    {
        var results = Task.WhenAll(presented.Task, pong.Task);
        var first = await Task.WhenAny(running, results).WaitAsync(timeout.Token);
        if (first == running) { await running; throw new InvalidOperationException("Remote session exited before presenting a frame."); }
        Console.WriteLine($"PASS verified remote viewer, H.264 presentation and pong on {endpoint} ({await pong.Task:F1} ms RTT)");
    }
    finally { timeout.Cancel(); await running; }
}

internal sealed partial class CheckWindow : IDisposable
{
    private readonly TaskCompletionSource<nint> ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly Thread thread;
    private bool stop;

    internal CheckWindow()
    {
        thread = new Thread(Show) { IsBackground = true };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
    }

    internal Task<nint> Ready => ready.Task;

    private void Show()
    {
        const uint overlappedWindow = 0x00cf0000, visible = 0x10000000;
        var window = CreateWindowEx(0x08000080, "STATIC", "krdesk self-test", overlappedWindow | visible, 16, 16, 360, 240, 0, 0, 0, 0);
        if (window == 0) { ready.TrySetException(new InvalidOperationException("Cannot create self-test HWND")); return; }
        ready.TrySetResult(window);
        try
        {
            while (!Volatile.Read(ref stop))
            {
                while (PeekMessage(out var message, 0, 0, 0, 1)) DispatchMessage(in message);
                Thread.Sleep(8);
            }
        }
        finally { DestroyWindow(window); }
    }

    public void Dispose() { Volatile.Write(ref stop, true); thread.Join(); }

    [StructLayout(LayoutKind.Sequential)]
    private struct Msg { internal nint Window; internal uint Message; internal nuint WParam; internal nint LParam; internal uint Time; internal int X, Y; internal uint Private; }

    [LibraryImport("user32.dll", EntryPoint = "CreateWindowExW", StringMarshalling = StringMarshalling.Utf16)]
    private static partial nint CreateWindowEx(uint ex, string className, string title, uint style, int x, int y, int w, int h,
        nint parent, nint menu, nint instance, nint parameter);
    [LibraryImport("user32.dll")]
    private static partial int DestroyWindow(nint hwnd);
    [LibraryImport("user32.dll", EntryPoint = "PeekMessageW")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool PeekMessage(out Msg message, nint hwnd, uint first, uint last, uint remove);
    [LibraryImport("user32.dll", EntryPoint = "DispatchMessageW")]
    private static partial nint DispatchMessage(in Msg message);
}
