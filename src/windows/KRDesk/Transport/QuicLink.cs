using System.IO;
using System.Net;
using System.Runtime.InteropServices;
using System.Security.Cryptography.X509Certificates;
using System.Threading.Channels;
using KRDesk.Protocol;

namespace KRDesk.Transport;

internal sealed class QuicLink : ISessionConnection
{
    private readonly MsQuic api = MsQuic.Shared;
    private readonly Lock handles = new();
    private readonly DevicePin? expectedPin;
    private readonly bool host;
    private readonly TaskCompletionSource ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly TaskCompletionSource ended = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly TaskCompletionSource<QuicStream> controlReady = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly Channel<Frame> recoveries = Lossy<Frame>(2);
    private readonly Channel<byte[]> video = Lossy<byte[]>(432);
    private readonly Channel<AudioPacket> audio = Lossy<AudioPacket>(12);
    private readonly Channel<Pointer> pointer = Lossy<Pointer>(1);
    private GCHandle context;
    private nint handle;
    private Task? disposal;
    private QuicStream? recovery;
    private int inboundRecoveries;
    private int reportedDatagramLimit = -1;
    private int fallbackDatagramLimit;
    private readonly int[] pending = new int[5];
    private DevicePin? observed;
    private Exception? error;
    private volatile bool closing;

    private QuicLink(bool host, DevicePin? pin) { this.host = host; expectedPin = pin; }
    internal int DatagramLimit
    {
        get
        {
            var reported = Volatile.Read(ref reportedDatagramLimit);
            return reported >= 0 ? Math.Min(Wire.MaxDatagram, reported) : Volatile.Read(ref fallbackDatagramLimit);
        }
    }
    public bool SupportsVideo => DatagramLimit >= Wire.MinVideoDatagram;
    public ChannelReader<byte[]> Video => video.Reader;
    public ChannelReader<AudioPacket> Audio => audio.Reader;
    public ChannelReader<Pointer> Pointer => pointer.Reader;
    public ChannelReader<Frame> Recoveries => recoveries.Reader;
    public Task Ended => ended.Task;
    public Exception? Failure => error;

    private static Channel<T> Lossy<T>(int capacity) => Channel.CreateBounded<T>(new BoundedChannelOptions(capacity)
    {
        SingleReader = true, SingleWriter = true, FullMode = BoundedChannelFullMode.DropOldest
    });

    private unsafe void Open(Endpoint endpoint)
    {
        context = GCHandle.Alloc(this);
        try
        {
            handle = api.Open((nint)(delegate* unmanaged<nint, nint, MsQuic.Event*, int>)&Callback, GCHandle.ToIntPtr(context));
            api.Start(handle, endpoint);
        }
        catch
        {
            if (handle != 0) api.CloseConnection(handle);
            handle = 0;
            context.Free();
            throw;
        }
    }

    internal static async Task<DevicePin> Probe(Endpoint endpoint, CancellationToken token)
    {
        await using var link = new QuicLink(false, null);
        link.Open(endpoint);
        await link.ended.Task.WaitAsync(token);
        return link.observed ?? throw link.error ?? new IOException("远程设备未提供证书。");
    }

    internal static async Task<QuicLink> Connect(Endpoint endpoint, DevicePin pin, CancellationToken token)
    {
        var link = new QuicLink(false, pin);
        link.Open(endpoint);
        try
        {
            await link.WaitReady(token);
            lock (link.handles)
            {
                if (link.closing) throw new IOException("远程连接已关闭。");
                var stream = QuicStream.Open(link, link.handle, uni: false);
                link.controlReady.TrySetResult(stream);
                stream.Send(Wire.Preface);
            }
            return link;
        }
        catch { await link.DisposeAsync(); throw; }
    }

    internal static unsafe int Adopt(nint connection, nint configuration, out QuicLink link)
    {
        link = new QuicLink(true, null) { handle = connection };
        link.context = GCHandle.Alloc(link);
        link.api.SetCallback(connection, (nint)(delegate* unmanaged<nint, nint, MsQuic.Event*, int>)&Callback, GCHandle.ToIntPtr(link.context));
        var result = link.api.Accept(connection, configuration);
        if (result < 0) link.context.Free();
        return result;
    }

    public Task WaitReady(CancellationToken token) => ready.Task.WaitAsync(token);
    public async Task<IControlChannel> Control(CancellationToken token) => await controlReady.Task.WaitAsync(token);
    public void Fail(Exception cause)
    {
        Interlocked.CompareExchange(ref error, cause, null);
        Stop();
    }

    private void Stop()
    {
        lock (handles)
        {
            if (closing || handle == 0) return;
            closing = true;
            api.Shutdown(handle);
        }
    }

    public bool SendVideo(Frame frame, bool fec) => Fragments.Send(frame, DatagramLimit, fec, SendVideoShard);
    public bool SendAudio(AudioPacket packet) => SendDatagram(Wire.Packet(packet), DatagramKind.Audio);
    public bool SendPointer(Pointer point) => SendDatagram(Wire.Packet(point), DatagramKind.Pointer);
    private bool SendVideoShard(byte[] bytes) => SendDatagram(bytes, DatagramKind.Video);

    private unsafe bool SendDatagram(byte[] bytes, DatagramKind channel)
    {
        var kind = (int)channel;
        var limit = channel switch { DatagramKind.Video => 256, DatagramKind.Audio => 8, _ => 2 };
        lock (handles)
        {
            if (closing || bytes.Length > DatagramLimit) return false;
            if (Interlocked.Increment(ref pending[kind]) > limit)
            {
                Interlocked.Decrement(ref pending[kind]);
                return false;
            }
            var buffer = MsQuic.Allocate(bytes);
            var status = api.Datagram(handle, buffer, channel != DatagramKind.Video);
            if (status >= 0) return true;
            MsQuic.Free((nint)buffer);
            Interlocked.Decrement(ref pending[kind]);
            if (status == MsQuic.InvalidParameter && Volatile.Read(ref reportedDatagramLimit) < 0)
            {
                // MsQuic rejects overlong sends synchronously. Lower the trial size until it fits or it is below the protocol minimum.
                var smaller = bytes.Length > Wire.MinVideoDatagram ? Math.Max(Wire.MinVideoDatagram, bytes.Length / 2) : 0;
                Volatile.Write(ref fallbackDatagramLimit, smaller);
            }
            return false;
        }
    }

    public void SendRecovery(Frame frame)
    {
        lock (handles)
        {
            if (closing) return;
            recovery?.Abort();
            recovery = QuicStream.Open(this, handle, uni: true);
            recovery.Send(Wire.Recovery(frame), fin: true);
        }
    }

    public void CancelRecovery()
    {
        lock (handles) { recovery?.Abort(); recovery = null; }
    }

    internal void Recovered(Frame frame) => recoveries.Writer.TryWrite(frame);
    internal void ReleaseRecovery() => Interlocked.Decrement(ref inboundRecoveries);

    public ValueTask DisposeAsync()
    {
        lock (handles) return new(disposal ??= DisposeCore());
    }

    private async Task DisposeCore()
    {
        if (handle == 0) return;
        Stop();
        await ended.Task.ConfigureAwait(false);
        // A callback may still be unwinding after it signaled completion.
        await Task.Yield();
        nint connection;
        lock (handles) { connection = handle; handle = 0; }
        api.CloseConnection(connection);
        context.Free();
    }

    [UnmanagedCallersOnly]
    private static unsafe int Callback(nint native, nint context, MsQuic.Event* evt)
    {
        var link = (QuicLink)GCHandle.FromIntPtr(context).Target!;
        try { return link.Receive(evt); }
        catch (Exception failure) { link.Fail(failure); return MsQuic.Abort; }
    }

    private unsafe int Receive(MsQuic.Event* evt)
    {
        switch (evt->Type)
        {
            case 0:
                if (!host && (expectedPin is null || observed is null || !expectedPin.Matches(observed))) return MsQuic.Abort;
                // On a server MsQuic can process the peer parameters before the listener owns the connection.
                // In that case a size-change event may arrive later or may never be raised for the first limit.
                if (reportedDatagramLimit < 0 && api.CanSendDatagrams(handle))
                    Volatile.Write(ref fallbackDatagramLimit, Wire.MaxDatagram);
                ready.TrySetResult();
                break;
            case 1:
                Interlocked.CompareExchange(ref error, new IOException($"QUIC 连接已结束 (0x{evt->Status:X8})。"), null);
                break;
            case 3:
                closing = true;
                var failure = error ?? new IOException("远程连接已关闭。");
                ready.TrySetException(failure);
                controlReady.TrySetException(failure);
                recoveries.Writer.TryComplete();
                video.Writer.TryComplete();
                audio.Writer.TryComplete();
                pointer.Writer.TryComplete();
                ended.TrySetResult();
                break;
            case 6:
                var uni = (evt->Int & 1) != 0;
                if (host && !uni && !controlReady.Task.IsCompleted)
                    controlReady.TrySetResult(QuicStream.Adopt(this, evt->First, false));
                else if (!host && uni && Interlocked.Increment(ref inboundRecoveries) <= 2)
                    QuicStream.Adopt(this, evt->First, true);
                else
                {
                    if (!host && uni) ReleaseRecovery();
                    var extra = QuicStream.Adopt(this, evt->First, false);
                    extra.Abort();
                    Fail(Wire.Invalid("远程设备打开了意外的 QUIC 流。"));
                }
                break;
            case 10:
                Volatile.Write(ref reportedDatagramLimit, evt->Flag != 0 ? evt->DatagramLimit : 0);
                break;
            case 11:
                var data = (MsQuic.Buffer*)evt->First;
                if (data->Length is < 1 or > Wire.MaxDatagram || (evt->Int & 1) != 0) break;
                RouteDatagram(new ReadOnlySpan<byte>(data->Data, (int)data->Length));
                break;
            case 12:
                if (evt->First != 0 && (evt->Int == 1 || evt->Int >= 3))
                {
                    var sent = (MsQuic.Buffer*)evt->First;
                    var kind = (DatagramKind)sent->Data[0];
                    var channel = kind == DatagramKind.VideoParity ? DatagramKind.Video : kind;
                    Interlocked.Decrement(ref pending[(int)channel]);
                    MsQuic.Free(evt->First);
                    evt->First = 0;
                }
                break;
            case 15:
                if (evt->First == 0) return MsQuic.Abort;
                var der = (MsQuic.Buffer*)evt->First;
                if (der->Length is < 1 or > 65_536) return MsQuic.Abort;
                using (var certificate = X509CertificateLoader.LoadCertificate(new ReadOnlySpan<byte>(der->Data, (int)der->Length)))
                    observed = DevicePin.From(certificate);
                if (expectedPin is null) return MsQuic.Abort;
                if (!expectedPin.Matches(observed))
                {
                    error = new IOException("设备指纹已变化。核实新指纹后，请先忘记此设备再连接。");
                    return MsQuic.Abort;
                }
                break;
        }
        return 0;
    }

    private void RouteDatagram(ReadOnlySpan<byte> bytes)
    {
        switch ((DatagramKind)bytes[0])
        {
            case DatagramKind.Video or DatagramKind.VideoParity when !host:
                video.Writer.TryWrite(bytes.ToArray());
                break;
            case DatagramKind.Audio when !host && bytes.Length > Wire.AudioHeader:
                audio.Writer.TryWrite(Wire.ReadAudio(bytes));
                break;
            case DatagramKind.Pointer when host && bytes.Length == Wire.PointerBytes:
                pointer.Writer.TryWrite(Wire.ReadPointer(bytes));
                break;
        }
    }
}

internal sealed class QuicStream : IControlChannel
{
    private readonly MsQuic api = MsQuic.Shared;
    private readonly QuicLink link;
    private readonly Lock handles = new();
    private readonly Wire.ControlReader? parser;
    private readonly MemoryStream? recovery;
    private readonly Channel<Wire.Control> records = Channel.CreateBounded<Wire.Control>(128);
    private readonly TaskCompletionSource sentFin = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private GCHandle context;
    private nint handle;
    private int pending;
    private bool recoveryEmitted;

    private QuicStream(QuicLink link, bool inbound, bool uni)
    {
        this.link = link;
        if (!uni) parser = new Wire.ControlReader(inbound);
        else if (inbound) recovery = new MemoryStream();
    }

    public ChannelReader<Wire.Control> Records => records.Reader;

    internal static unsafe QuicStream Open(QuicLink link, nint connection, bool uni)
    {
        var stream = new QuicStream(link, false, uni);
        stream.context = GCHandle.Alloc(stream);
        try
        {
            stream.handle = stream.api.OpenStream(connection, Address, GCHandle.ToIntPtr(stream.context), uni);
            if (!uni) stream.api.Prioritize(stream.handle);
            MsQuic.Check(stream.api.StartStream(stream.handle), "启动 QUIC 流");
            return stream;
        }
        catch
        {
            if (stream.handle != 0) stream.api.CloseStream(stream.handle);
            stream.context.Free();
            throw;
        }
    }

    internal static unsafe QuicStream Adopt(QuicLink link, nint handle, bool uni)
    {
        var stream = new QuicStream(link, true, uni) { handle = handle };
        stream.context = GCHandle.Alloc(stream);
        stream.api.SetCallback(handle, Address, GCHandle.ToIntPtr(stream.context));
        if (!uni) stream.api.Prioritize(handle);
        return stream;
    }

    public void Send<T>(Message type, T payload, bool fin = false) => Send(Wire.Record(type, payload), fin);

    internal unsafe void Send(ReadOnlySpan<byte> bytes, bool fin = false)
    {
        lock (handles)
        {
            if (handle == 0) throw new IOException("QUIC 流已关闭。");
            if (Interlocked.Increment(ref pending) > 128)
            {
                Interlocked.Decrement(ref pending);
                var error = new IOException("远程控制流积压。");
                link.Fail(error);
                throw error;
            }
            var buffer = MsQuic.Allocate(bytes);
            var status = api.StreamSend(handle, buffer, fin);
            if (status >= 0) return;
            MsQuic.Free((nint)buffer);
            Interlocked.Decrement(ref pending);
            MsQuic.Check(status, "发送 QUIC 流数据");
        }
    }

    public Task FinishSent(CancellationToken token) => sentFin.Task.WaitAsync(TimeSpan.FromMilliseconds(400), token);
    internal void Abort() { lock (handles) { if (handle != 0) api.AbortStream(handle); } }

    private static unsafe nint Address => (nint)(delegate* unmanaged<nint, nint, MsQuic.Event*, int>)&Callback;

    [UnmanagedCallersOnly]
    private static unsafe int Callback(nint native, nint context, MsQuic.Event* evt)
    {
        var stream = (QuicStream)GCHandle.FromIntPtr(context).Target!;
        try { stream.Receive(native, evt); return 0; }
        catch (Exception failure) { stream.link.Fail(failure); return MsQuic.Abort; }
    }

    private unsafe void Receive(nint native, MsQuic.Event* evt)
    {
        switch (evt->Type)
        {
            case 0 when evt->Status < 0 && parser is not null:
                MsQuic.Check(evt->Status, "启动控制流");
                break;
            case 1:
                if ((evt->StreamFlags & 1) != 0) throw Wire.Invalid("应用消息必须使用 1-RTT。");
                if (recovery is not null && evt->StreamLength > (ulong)(Wire.MaxFrame + Wire.RecoveryHeader - recovery.Length))
                    throw Wire.Invalid("恢复帧超出大小上限。");
                for (var i = 0; i < evt->StreamCount; i++)
                {
                    var buffer = evt->StreamBuffers[i];
                    var bytes = new ReadOnlySpan<byte>(buffer.Data, checked((int)buffer.Length));
                    if (parser is not null) parser.Receive(bytes, record =>
                    {
                        if (!records.Writer.TryWrite(record)) throw Wire.Invalid("控制流接收队列已满。");
                    });
                    else recovery?.Write(bytes);
                }
                if (recovery is not null && (evt->StreamFlags & 2) != 0) EmitRecovery();
                break;
            case 2:
                MsQuic.Free(evt->Second);
                Interlocked.Decrement(ref pending);
                break;
            case 3:
                if (recovery is not null) EmitRecovery();
                if (parser is { } control)
                {
                    if (control.HasPartialRecord) throw Wire.Invalid("控制流在记录尚未接收完整时结束。");
                    records.Writer.TryComplete();
                }
                break;
            case 4 or 5:
                if (parser is not null) records.Writer.TryComplete();
                break;
            case 6:
                sentFin.TrySetResult();
                break;
            case 7:
                lock (handles) handle = 0;
                records.Writer.TryComplete();
                sentFin.TrySetResult();
                if (recovery is not null)
                {
                    recovery.Dispose();
                    link.ReleaseRecovery();
                }
                api.CloseStream(native);
                context.Free();
                break;
        }
    }

    private void EmitRecovery()
    {
        if (recoveryEmitted || recovery is null) return;
        recoveryEmitted = true;
        link.Recovered(Wire.ReadRecovery(recovery.GetBuffer().AsSpan(0, (int)recovery.Length)));
    }
}

internal sealed class QuicHost : IDisposable
{
    private readonly MsQuic api = MsQuic.Shared;
    private readonly nint configuration;
    private readonly Action<QuicLink, string> accepted;
    private readonly GCHandle context;
    private nint listener;
    private int count, disposed;
    internal ushort Port { get; }

    internal unsafe QuicHost(ushort port, X509Certificate2 identity, Action<QuicLink, string> accepted, IPAddress? bind = null)
    {
        this.accepted = accepted;
        configuration = api.Configuration(identity);
        context = GCHandle.Alloc(this);
        try
        {
            listener = api.Listen((nint)(delegate* unmanaged<nint, nint, MsQuic.Event*, int>)&Callback, GCHandle.ToIntPtr(context), port, bind);
            Port = api.LocalPort(listener);
        }
        catch { Dispose(); throw; }
    }

    internal void Released() => Interlocked.Decrement(ref count);

    [UnmanagedCallersOnly]
    private static unsafe int Callback(nint native, nint context, MsQuic.Event* evt)
    {
        if (evt->Type != 0) return 0;
        var host = (QuicHost)GCHandle.FromIntPtr(context).Target!;
        if (Interlocked.Increment(ref host.count) > 8) { host.Released(); return MsQuic.Abort; }
        var source = MsQuic.Address(((nint*)evt->First)[2]);
        try
        {
            var result = QuicLink.Adopt(evt->Second, host.configuration, out var link);
            if (result < 0) { host.Released(); return result; }
            _ = Task.Run(() => host.Run(link, source));
            return 0;
        }
        catch { host.Released(); return MsQuic.Abort; }
    }

    private async Task Run(QuicLink link, string source)
    {
        try { accepted(link, source); await link.Ended.ConfigureAwait(false); }
        catch (Exception error) { link.Fail(error); }
        finally { await link.DisposeAsync(); Released(); }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref disposed, 1) != 0) return;
        var handle = Interlocked.Exchange(ref listener, 0);
        if (handle != 0) api.CloseListener(handle);
        api.CloseConfiguration(configuration);
        context.Free();
    }
}
