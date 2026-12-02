using System.IO;
using Meziantou.Framework.MsQuic;
using KRDesk.Protocol;

namespace KRDesk.Transport;

internal sealed class QuicDatagramSender(MsQuicConnection connection)
{
    private readonly Lock gate = new();
    private readonly Budget video = new(256);
    private readonly Budget audio = new(8);
    private readonly Budget pointer = new(2);
    private bool stopped;

    internal int Limit => Math.Min(Wire.MaxDatagram, connection.MaxDatagramSendSize);

    internal bool SendVideo(Frame frame, bool fec)
    {
        int limit = Limit;
        int shard = limit - Wire.VideoHeader;
        if (shard < Wire.MinVideoShard || frame.Payload.Length is < 1 or > Wire.MaxFrame) return false;
        int count = (frame.Payload.Length + shard - 1) / shard;
        if (fec) count += (count + Fragments.Group - 1) / Fragments.Group;
        if (!video.Reserve(count)) return false;
        var remaining = count;
        try
        {
            return Fragments.Send(frame, limit, fec, packet =>
            {
                if (!Submit(packet, video)) return false;
                remaining--;
                return true;
            });
        }
        finally { video.Release(remaining); }
    }

    internal bool SendAudio(AudioPacket packet) => Send(Wire.Packet(packet), audio);
    internal bool SendPointer(Pointer point) => Send(Wire.Packet(point), pointer);

    internal void Stop() { lock (gate) stopped = true; }

    private bool Send(byte[] packet, Budget budget)
    {
        if (!budget.Reserve(1)) return false;
        if (Submit(packet, budget)) return true;
        budget.Release(1);
        return false;
    }

    private bool Submit(byte[] bytes, Budget budget)
    {
        Task transfer;
        lock (gate)
        {
            if (stopped || bytes.Length > Limit) return false;
            try { transfer = connection.SendDatagramAsync(bytes); }
            catch (MsQuicException) { return false; }
        }
        _ = ReleaseWhenSent(transfer, budget);
        return true;
    }

    private static async Task ReleaseWhenSent(Task transfer, Budget budget)
    {
        try { await transfer.ConfigureAwait(false); }
        catch (IOException) { /* Loss or connection shutdown does not affect reliable control. */ }
        finally { budget.Release(1); }
    }

    private sealed class Budget(int capacity)
    {
        private int pending;

        internal bool Reserve(int count)
        {
            if (Interlocked.Add(ref pending, count) <= capacity) return true;
            Release(count);
            return false;
        }

        internal void Release(int count) => Interlocked.Add(ref pending, -count);
    }
}
