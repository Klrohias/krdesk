using Google.Protobuf;
using Meziantou.Framework.MsQuic;

namespace KRDesk.Network;

internal sealed class Peer : IAsyncDisposable
{
    private readonly MsQuicConnection connection;
    private readonly MsQuicStream control;
    private readonly SemaphoreSlim writer = new(1);
    private bool finished;

    private Peer(MsQuicConnection connection, MsQuicStream control)
    {
        this.connection = connection;
        this.control = control;
    }

    internal int DatagramLimit => Math.Min(connection.MaxDatagramSendSize, Packets.MaximumDatagram);
    internal Task<MsQuicException> Closed => connection.Closed;

    internal static async Task<Peer> Open(MsQuicConnection connection, bool host, CancellationToken token)
    {
        var stream = host ? await connection.AcceptInboundStreamAsync(token)
            : await connection.OpenOutboundStreamAsync(MsQuicStreamType.Bidirectional, token);
        try
        {
            if (stream.Type != MsQuicStreamType.Bidirectional || (stream.Id & 3) != 0 || !host && stream.Id != 0)
                throw new InvalidDataException("远端打开了意外的控制流。");
            stream.Priority = ushort.MaxValue;
            if (host)
            {
                var prefix = new byte[Records.Preface.Length];
                await stream.ReadExactlyAsync(prefix, token);
                if (!prefix.AsSpan().SequenceEqual(Records.Preface)) throw new InvalidDataException("控制流协议前缀无效。");
            }
            else
            {
                await stream.WriteAsync(Records.Preface.ToArray(), token);
            }
            return new(connection, stream);
        }
        catch
        {
            stream.Abort(MsQuicAbortDirection.Both, 1);
            await connection.CloseAsync(0);
            await stream.DisposeAsync();
            throw;
        }
    }

    internal ValueTask<Record> Read(CancellationToken token) => Records.Read(control, token);

    internal async Task Write(ControlType type, IMessage message, CancellationToken token, bool final = false)
    {
        var bytes = Records.Encode(type, message);
        await writer.WaitAsync(token);
        try
        {
            if (finished) throw new IOException("控制流已关闭。");
            finished = final;
            await control.WriteAsync(bytes, final, token);
        }
        finally { writer.Release(); }
    }

    internal async Task Finish(ControlType type, IMessage message)
    {
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(2));
        try
        {
            await Write(type, message, deadline.Token, final: true);
            await control.WritesClosed.WaitAsync(deadline.Token);
        }
        catch (IOException) { }
        catch (OperationCanceledException) { }
    }

    internal ValueTask<byte[]> ReadDatagram(CancellationToken token) => connection.ReceiveDatagramAsync(token);

    internal async Task<bool> SendDatagram(byte[] bytes, CancellationToken token)
    {
        if (bytes.Length > DatagramLimit) return false;
        try
        {
            await connection.SendDatagramAsync(bytes, token);
            return true;
        }
        catch (MsQuicException) { return false; }
    }

    internal async Task SendRecovery(VideoUnit frame, CancellationToken token)
    {
        await using var stream = await connection.OpenOutboundStreamAsync(MsQuicStreamType.Unidirectional, token);
        try
        {
            await stream.WriteAsync(Packets.EncodeRecovery(frame), completeWrites: true, token);
            await stream.WritesClosed.WaitAsync(token);
        }
        catch (Exception error) when (error is OperationCanceledException or IOException)
        {
            stream.Abort(MsQuicAbortDirection.Write, 1);
            throw;
        }
    }

    internal async Task ReadStreams(Action<VideoUnit>? recovery, CancellationToken token)
    {
        var reads = new List<Task>(2);
        try
        {
            while (true)
            {
                var stream = await connection.AcceptInboundStreamAsync(token);
                foreach (var complete in reads.Where(task => task.IsCompleted)) await complete;
                reads.RemoveAll(task => task.IsCompleted);
                if (recovery is not null && stream.Type == MsQuicStreamType.Unidirectional && (stream.Id & 3) == 3 && reads.Count < 2)
                    reads.Add(ReceiveRecovery(stream, recovery, token));
                else
                {
                    stream.Abort(stream.CanWrite ? MsQuicAbortDirection.Both : MsQuicAbortDirection.Read, 1);
                    await stream.DisposeAsync();
                }
            }
        }
        finally
        {
            await Task.WhenAll(reads);
        }
    }

    private static async Task ReceiveRecovery(MsQuicStream stream, Action<VideoUnit> deliver, CancellationToken token)
    {
        await using (stream)
        {
            try { deliver(await Packets.ReadRecovery(stream, token)); }
            catch (Exception error) when (error is IOException or InvalidDataException or OperationCanceledException)
            {
                stream.Abort(MsQuicAbortDirection.Read, 1);
            }
        }
    }

    public async ValueTask DisposeAsync()
    {
        try { await connection.CloseAsync(0); }
        finally
        {
            await control.DisposeAsync();
            await connection.DisposeAsync();
            writer.Dispose();
        }
    }
}
