using System.IO;
using System.Threading.Channels;
using Meziantou.Framework.MsQuic;
using KRDesk.Protocol;

namespace KRDesk.Transport;

internal sealed class QuicLink : ISessionConnection
{
    private readonly MsQuicConnection connection;
    private readonly bool host;
    private readonly CancellationTokenSource lifetime = new();
    private readonly TaskCompletionSource stopping = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly TaskCompletionSource<IControlChannel> control = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly Channel<byte[]> video = Latest<byte[]>(512);
    private readonly Channel<AudioPacket> audio = Latest<AudioPacket>(12);
    private readonly Channel<Pointer> pointer = Latest<Pointer>(1);
    private readonly Channel<Frame> recoveries = Latest<Frame>(2);
    private readonly QuicDatagramSender datagrams;
    private readonly QuicRecovery recovery;
    private readonly Task run;
    private Exception? failure;

    internal QuicLink(MsQuicConnection connection, bool host)
    {
        this.connection = connection;
        this.host = host;
        datagrams = new(connection);
        recovery = new(connection, recoveries.Writer);
        run = Task.Run(Run);
    }

    internal static Task<DevicePin> Probe(Endpoint endpoint, CancellationToken token) => QuicDialer.Probe(endpoint, token);

    internal static async Task<QuicLink> Connect(Endpoint endpoint, DevicePin pin, CancellationToken token)
    {
        var link = new QuicLink(await QuicDialer.Connect(endpoint, pin, token), host: false);
        try
        {
            await link.WaitReady(token);
            return link;
        }
        catch
        {
            await link.DisposeAsync();
            throw;
        }
    }

    internal int DatagramLimit => datagrams.Limit;
    public bool SupportsVideo => DatagramLimit >= Wire.MinVideoDatagram;
    public ChannelReader<byte[]> Video => video.Reader;
    public ChannelReader<AudioPacket> Audio => audio.Reader;
    public ChannelReader<Pointer> Pointer => pointer.Reader;
    public ChannelReader<Frame> Recoveries => recoveries.Reader;
    public Task Ended => run;
    public Exception? Failure => Volatile.Read(ref failure);

    public Task WaitReady(CancellationToken token) => control.Task.WaitAsync(token);
    public async Task<IControlChannel> Control(CancellationToken token) => await control.Task.WaitAsync(token);

    public void Fail(Exception cause)
    {
        Interlocked.CompareExchange(ref failure, cause, null);
        stopping.TrySetResult();
    }

    public bool SendVideo(Frame frame, bool fec) => host && !stopping.Task.IsCompleted && datagrams.SendVideo(frame, fec);
    public bool SendAudio(AudioPacket packet) => host && !stopping.Task.IsCompleted && datagrams.SendAudio(packet);
    public bool SendPointer(Pointer point) => !host && !stopping.Task.IsCompleted && datagrams.SendPointer(point);
    public void SendRecovery(Frame frame) { if (host && !stopping.Task.IsCompleted) recovery.Send(frame); }
    public void CancelRecovery() => recovery.CancelSend();

    public ValueTask DisposeAsync()
    {
        stopping.TrySetResult();
        return new(run);
    }

    private async Task Run()
    {
        var token = lifetime.Token;
        MsQuicStream? stream = null;
        QuicControlChannel? channel = null;
        Task? inbound = null;
        Task? outboundRecovery = null;
        Task? inboundDatagrams = null;
        try
        {
            using var setup = CancellationTokenSource.CreateLinkedTokenSource(token);
            setup.CancelAfter(TimeSpan.FromSeconds(10));
            // Dispose may be called while the host is still waiting for a preface.
            var opening = OpenControl(setup.Token);
            if (await Task.WhenAny(opening, stopping.Task) != opening) await setup.CancelAsync();
            stream = await opening;
            if (!SupportsVideo) throw new IOException("当前连接未协商出可用于串流的 QUIC 数据报容量。");
            channel = new QuicControlChannel(stream, token, Fail);
            control.TrySetResult(channel);
            inbound = AcceptStreams(token);
            inboundDatagrams = ReadDatagrams(token);
            if (host) outboundRecovery = recovery.SendFrames(token);
            var recoveryWorker = outboundRecovery ?? stopping.Task;
            await Task.WhenAny(stopping.Task, connection.Closed, inbound, inboundDatagrams, channel.Ended, recoveryWorker);
            // An inbound FIN closes just that direction. Leave records readable and allow a final reply.
            if (channel.Ended.IsCompletedSuccessfully && !stopping.Task.IsCompleted && !inbound.IsCompleted)
                await Task.WhenAny(stopping.Task, connection.Closed, inbound, inboundDatagrams, recoveryWorker,
                    Task.Delay(TimeSpan.FromSeconds(2), token));
            if (connection.Closed.IsCompleted) throw await connection.Closed;
            if (inboundDatagrams.IsCompleted) await inboundDatagrams;
            if (inbound.IsCompleted) await inbound;
            if (channel.Ended.IsCompleted) await channel.Ended;
            if (recoveryWorker.IsCompleted) await recoveryWorker;
        }
        catch (MsQuicException error) when (error.ApplicationErrorCode == 0) { }
        catch (OperationCanceledException) when (stopping.Task.IsCompleted) { }
        catch (Exception error) { Fail(error); }
        finally
        {
            stopping.TrySetResult();
            control.TrySetException(Failure ?? new IOException("远程连接已关闭。"));
            _ = control.Task.Exception;
            datagrams.Stop();
            await lifetime.CancelAsync();
            recovery.CancelSend();
            try
            {
                await Join(connection.CloseAsync(0).AsTask());
                if (inbound is not null) await Join(inbound);
                if (inboundDatagrams is not null) await Join(inboundDatagrams);
                if (outboundRecovery is not null) await Join(outboundRecovery);
                if (channel is not null) await Join(channel.Completion);
                if (stream is not null) await Join(stream.DisposeAsync().AsTask());
            }
            finally
            {
                try { await Join(connection.DisposeAsync().AsTask()); }
                finally
                {
                    lifetime.Dispose();
                    video.Writer.TryComplete();
                    audio.Writer.TryComplete();
                    pointer.Writer.TryComplete();
                    recoveries.Writer.TryComplete();
                }
            }
        }
    }

    private async Task<MsQuicStream> OpenControl(CancellationToken token)
    {
        var stream = host ? await connection.AcceptInboundStreamAsync(token) :
            await connection.OpenOutboundStreamAsync(MsQuicStreamType.Bidirectional, token);
        try
        {
            // Hosts accept the first viewer bidi stream with the application preface.
            // Current viewers always open stream 0.
            if (stream.Type != MsQuicStreamType.Bidirectional || (stream.Id & 3) != 0 || (!host && stream.Id != 0))
                throw Wire.Invalid("无效的 QUIC 控制流。");
            stream.Priority = ushort.MaxValue;
            var preface = Wire.Preface.ToArray();
            if (!host) await stream.WriteAsync(preface, token);
            else
            {
                var received = new byte[preface.Length];
                await stream.ReadExactlyAsync(received, token);
                if (!received.AsSpan().SequenceEqual(preface)) throw Wire.Invalid("无效的控制流前缀。");
            }
            return stream;
        }
        catch
        {
            stream.Abort(MsQuicAbortDirection.Both, 1);
            await stream.DisposeAsync();
            throw;
        }
    }

    private async Task AcceptStreams(CancellationToken token)
    {
        var transfers = new List<Task>(2);
        try
        {
            while (true)
            {
                var stream = await connection.AcceptInboundStreamAsync(token);
                transfers.RemoveAll(task => task.IsCompletedSuccessfully);
                if (!host && stream.Type == MsQuicStreamType.Unidirectional && (stream.Id & 3) == 3 && transfers.Count < 2)
                    transfers.Add(recovery.Receive(stream, token));
                else if (!host && stream.Type == MsQuicStreamType.Unidirectional && (stream.Id & 3) == 3)
                {
                    stream.Abort(MsQuicAbortDirection.Read, 1);
                    await stream.DisposeAsync();
                }
                else
                {
                    stream.Abort(stream.CanWrite ? MsQuicAbortDirection.Both : MsQuicAbortDirection.Read, 1);
                    await stream.DisposeAsync();
                    throw Wire.Invalid("远程设备打开了意外的 QUIC 流。");
                }
            }
        }
        finally
        {
            await Task.WhenAll(transfers);
        }
    }

    private async Task ReadDatagrams(CancellationToken token)
    {
        while (!token.IsCancellationRequested) RouteDatagram(await connection.ReceiveDatagramAsync(token));
    }

    private void RouteDatagram(byte[] bytes)
    {
        if (stopping.Task.IsCompleted || bytes.Length is < 1 or > Wire.MaxDatagram) return;
        switch ((DatagramKind)bytes[0])
        {
            case DatagramKind.Video or DatagramKind.VideoParity when !host && bytes.Length > Wire.VideoHeader:
                video.Writer.TryWrite(bytes);
                break;
            case DatagramKind.Audio when !host && bytes.Length > Wire.AudioHeader:
                audio.Writer.TryWrite(Wire.ReadAudio(bytes));
                break;
            case DatagramKind.Pointer when host && bytes.Length == Wire.PointerBytes:
                pointer.Writer.TryWrite(Wire.ReadPointer(bytes));
                break;
        }
    }

    private async Task Join(Task task)
    {
        try { await task; }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (MsQuicException error) when (error.ApplicationErrorCode == 0) { }
        catch (Exception error) { Interlocked.CompareExchange(ref failure, error, null); }
    }

    private static Channel<T> Latest<T>(int capacity) => Channel.CreateBounded<T>(new BoundedChannelOptions(capacity)
    {
        SingleReader = true, FullMode = BoundedChannelFullMode.DropOldest
    });
}
