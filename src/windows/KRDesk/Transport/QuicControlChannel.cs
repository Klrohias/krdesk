using System.IO;
using System.Threading.Channels;
using Meziantou.Framework.MsQuic;
using KRDesk.Protocol;

namespace KRDesk.Transport;

internal sealed class QuicControlChannel : IControlChannel
{
    private readonly record struct Write(byte[] Bytes, bool Fin);
    private readonly MsQuicStream stream;
    private readonly Action<Exception> fail;
    private readonly Lock sending = new();
    private readonly Channel<Write> writes = Channel.CreateBounded<Write>(128);
    private readonly Channel<Wire.Control> records = Channel.CreateBounded<Wire.Control>(128);
    private readonly Task reader;
    private readonly Task writer;
    private bool finalQueued;

    internal QuicControlChannel(MsQuicStream stream, CancellationToken token, Action<Exception> fail)
    {
        this.stream = stream;
        this.fail = fail;
        reader = Read(token);
        writer = WriteRecords(token);
    }

    public ChannelReader<Wire.Control> Records => records.Reader;
    internal Task Ended => reader;
    internal Task Completion => Task.WhenAll(reader, writer);

    public void Send<T>(Message type, T payload, bool fin = false)
    {
        var bytes = Wire.Record(type, payload);
        lock (sending)
        {
            if (finalQueued) throw new IOException("控制流发送端已关闭。");
            if (!writes.Writer.TryWrite(new(bytes, fin)))
            {
                var error = new IOException("控制流发送队列已满。");
                fail(error);
                throw error;
            }
            if (fin)
            {
                finalQueued = true;
                writes.Writer.TryComplete();
            }
        }
    }

    public async Task FinishSent(CancellationToken token)
    {
        // Bound teardown if the peer disappears before acknowledging the final stream bytes.
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromSeconds(2));
        try
        {
            await writer.WaitAsync(deadline.Token);
            await stream.WritesClosed.WaitAsync(deadline.Token);
        }
        catch (OperationCanceledException) when (!token.IsCancellationRequested)
        {
            throw new TimeoutException("等待控制流发送完成超时。");
        }
    }

    private async Task Read(CancellationToken token)
    {
        var parser = new Wire.ControlReader(expectPreface: false);
        var buffer = new byte[16 * 1024];
        try
        {
            while (await stream.ReadAsync(buffer.AsMemory(), token) is var count && count != 0)
            {
                parser.Receive(buffer.AsSpan(0, count), record =>
                {
                    if (!records.Writer.TryWrite(record)) throw Wire.Invalid("控制流接收队列已满。");
                });
            }
            if (parser.HasPartialRecord) throw Wire.Invalid("控制流在记录尚未完整时结束。");
        }
        finally { records.Writer.TryComplete(); }
    }

    private async Task WriteRecords(CancellationToken token)
    {
        try
        {
            await foreach (var item in writes.Reader.ReadAllAsync(token))
                await stream.WriteAsync(item.Bytes, item.Fin, token);
        }
        catch (Exception error)
        {
            if (!token.IsCancellationRequested && error is not MsQuicException { ApplicationErrorCode: 0 })
                fail(error);
            throw;
        }
        finally
        {
            writes.Writer.TryComplete();
            while (writes.Reader.TryRead(out _)) { }
        }
    }
}
