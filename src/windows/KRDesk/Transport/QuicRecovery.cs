using System.Buffers.Binary;
using System.IO;
using System.Threading.Channels;
using Meziantou.Framework.MsQuic;
using KRDesk.Protocol;

namespace KRDesk.Transport;

internal sealed class QuicRecovery(MsQuicConnection connection, ChannelWriter<Frame> received)
{
    private readonly Lock gate = new();
    private readonly Channel<bool> wake = Channel.CreateBounded<bool>(1);
    private Frame? pending;
    private CancellationTokenSource? sending;

    internal void Send(Frame frame)
    {
        if (!frame.Keyframe || frame.Payload.Length is < 1 or > Wire.MaxFrame) return;
        lock (gate)
        {
            pending = frame;
            sending?.Cancel();
            wake.Writer.TryWrite(true);
        }
    }

    internal void CancelSend()
    {
        lock (gate)
        {
            pending = null;
            sending?.Cancel();
        }
    }

    internal async Task SendFrames(CancellationToken lifetime)
    {
        await foreach (var _ in wake.Reader.ReadAllAsync(lifetime))
        {
            using var current = CancellationTokenSource.CreateLinkedTokenSource(lifetime);
            Frame? next;
            lock (gate)
            {
                next = pending;
                pending = null;
                sending = current;
            }
            try
            {
                if (next is not { } frame) continue;
                await using var stream = await connection.OpenOutboundStreamAsync(MsQuicStreamType.Unidirectional, current.Token);
                try
                {
                    await stream.WriteAsync(Wire.Recovery(frame), completeWrites: true, current.Token);
                    await stream.WritesClosed.WaitAsync(current.Token);
                }
                catch (OperationCanceledException) { stream.Abort(MsQuicAbortDirection.Write, 1); }
            }
            catch (OperationCanceledException) when (current.IsCancellationRequested) { }
            catch (MsQuicException) { /* Recovery is retried by the application after a reset. */ }
            finally { lock (gate) sending = null; }
        }
    }

    internal async Task Receive(MsQuicStream stream, CancellationToken lifetime)
    {
        await using (stream)
        {
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(lifetime);
            deadline.CancelAfter(TimeSpan.FromSeconds(2));
            var token = deadline.Token;
            try
            {
                var header = new byte[Wire.RecoveryHeader];
                await stream.ReadExactlyAsync(header, token);
                var size = BinaryPrimitives.ReadUInt32BigEndian(header.AsSpan(17));
                if (header[0] != 1 || size is < 1 or > Wire.MaxFrame) throw Wire.Invalid();
                var record = new byte[header.Length + size];
                header.CopyTo(record, 0);
                await stream.ReadExactlyAsync(record.AsMemory(header.Length), token);
                if (await stream.ReadAsync(header.AsMemory(0, 1), token) != 0) throw Wire.Invalid();
                received.TryWrite(Wire.ReadRecovery(record));
            }
            catch (Exception error) when (error is IOException or OperationCanceledException)
            {
                stream.Abort(MsQuicAbortDirection.Read, 1);
            }
        }
    }
}
