using System.Buffers.Binary;
using System.Numerics;

namespace KRDesk.Protocol;

internal static class Fragments
{
    internal const int Group = 8;

    internal static bool Send(Frame frame, int limit, bool fec, Func<byte[], bool> send)
    {
        var shard = Math.Min(limit, Wire.MaxDatagram) - Wire.VideoHeader;
        if (shard < Wire.MinVideoShard || frame.Payload.Length is < 1 or > Wire.MaxFrame) return false;
        var count = (frame.Payload.Length + shard - 1) / shard;
        for (int index = 0; index < count;)
        {
            var end = Math.Min(index + Group, count);
            var parity = fec ? Header(frame, DatagramKind.VideoParity, shard, index / Group, shard) : null;
            for (; index < end; index++)
            {
                var payload = frame.Payload.AsSpan(index * shard, Math.Min(shard, frame.Payload.Length - index * shard));
                var bytes = Header(frame, DatagramKind.Video, shard, index, payload.Length);
                payload.CopyTo(bytes.AsSpan(Wire.VideoHeader));
                if (parity is not null) Xor(payload, parity.AsSpan(Wire.VideoHeader));
                if (!send(bytes)) return false;
            }
            if (parity is not null && !send(parity)) return false;
        }
        return true;
    }

    private static byte[] Header(Frame frame, DatagramKind kind, int shard, int index, int payload)
    {
        var bytes = new byte[Wire.VideoHeader + payload];
        bytes[0] = (byte)kind;
        bytes[1] = frame.Keyframe ? (byte)1 : (byte)0;
        Wire.WriteFrameHeader(bytes.AsSpan(2), frame);
        BinaryPrimitives.WriteUInt16BigEndian(bytes.AsSpan(22), (ushort)shard);
        BinaryPrimitives.WriteUInt16BigEndian(bytes.AsSpan(24), (ushort)index);
        return bytes;
    }

    private static void Xor(ReadOnlySpan<byte> from, Span<byte> to)
    {
        while (from.Length >= Vector<byte>.Count)
        {
            (new Vector<byte>(from) ^ new Vector<byte>(to)).CopyTo(to);
            from = from[Vector<byte>.Count..];
            to = to[Vector<byte>.Count..];
        }
        for (var i = 0; i < from.Length; i++) to[i] ^= from[i];
    }

    private readonly record struct HeaderInfo(FrameRef Ref, ulong Pts, bool Keyframe, int Length, int Shard)
    {
        internal int Count => (Length + Shard - 1) / Shard;
        internal int Groups => (Count + Group - 1) / Group;
        internal int Capacity => Length + Groups * Shard;
        internal int Size(int index) => Math.Min(Shard, Length - index * Shard);
    }

    private sealed class Assembly(HeaderInfo first, ulong arrival)
    {
        private readonly byte[] payload = new byte[first.Length];
        private readonly bool[] received = new bool[first.Count];
        private readonly byte[]?[] parity = new byte[first.Groups][];
        private int count;
        internal HeaderInfo First => first;
        internal ulong Arrival => arrival;

        internal Frame? Add(int index, bool isParity, ReadOnlySpan<byte> bytes)
        {
            var group = isParity ? index : index / Group;
            if (isParity) parity[group] ??= bytes.ToArray();
            else if (!received[index])
            {
                bytes.CopyTo(payload.AsSpan(index * first.Shard));
                received[index] = true;
                count++;
            }
            if (parity[group] is { } recovery)
            {
                var start = group * Group;
                var end = Math.Min(start + Group, received.Length);
                var missing = -1;
                for (var i = start; i < end; i++)
                {
                    if (received[i]) continue;
                    if (missing >= 0) { missing = -2; break; }
                    missing = i;
                }
                if (missing >= 0)
                {
                    for (var i = start; i < end; i++)
                        if (i != missing) Xor(payload.AsSpan(i * first.Shard, first.Size(i)), recovery);
                    recovery.AsSpan(0, first.Size(missing)).CopyTo(payload.AsSpan(missing * first.Shard));
                    received[missing] = true;
                    count++;
                }
                if (missing != -2) parity[group] = null;
            }
            return count == received.Length ? new Frame(first.Ref, first.Pts, first.Keyframe, payload) : null;
        }
    }

    internal sealed class Receiver
    {
        private const int MemoryLimit = 8 * 1024 * 1024;
        private const ulong Expiry = 55_000;
        private readonly Dictionary<uint, Assembly> frames = [];
        private readonly HashSet<uint> recent = [];
        private readonly Queue<uint> order = [];
        private uint? generation;
        private int allocated;

        internal void Reset(uint current)
        {
            generation = current;
            frames.Clear();
            recent.Clear();
            order.Clear();
            allocated = 0;
        }

        internal Frame? Receive(ReadOnlySpan<byte> bytes, ulong now, bool fec)
        {
            if (bytes.Length is <= Wire.VideoHeader or > Wire.MaxDatagram || (DatagramKind)bytes[0] is not (DatagramKind.Video or DatagramKind.VideoParity) || bytes[1] > 1)
                return null;
            var reference = Wire.ReadRef(bytes[2..]);
            var sequence = reference.Sequence;
            if (reference.Generation != generation || recent.Contains(sequence)) return null;
            var length = BinaryPrimitives.ReadInt32BigEndian(bytes[18..]);
            var shard = BinaryPrimitives.ReadUInt16BigEndian(bytes[22..]);
            var index = BinaryPrimitives.ReadUInt16BigEndian(bytes[24..]);
            if (length is < 1 or > Wire.MaxFrame || shard is < Wire.MinVideoShard or > Wire.MaxDatagram - Wire.VideoHeader) return null;
            var header = new HeaderInfo(reference, BinaryPrimitives.ReadUInt64BigEndian(bytes[10..]), bytes[1] == 1, length, shard);
            var isParity = bytes[0] == (byte)DatagramKind.VideoParity;
            if (isParity && (!fec || index >= header.Groups) || !isParity && index >= header.Count) return null;
            if (bytes.Length - Wire.VideoHeader != (isParity ? shard : header.Size(index))) return null;
            foreach (var pair in frames)
                if (now > pair.Value.Arrival && now - pair.Value.Arrival > Expiry) Remove(pair.Key);
            if (recent.Contains(sequence)) return null;
            if (!frames.TryGetValue(sequence, out var assembly))
            {
                while (frames.Count >= 8 || allocated + header.Capacity > MemoryLimit)
                    Remove(frames.MinBy(pair => pair.Value.Arrival).Key);
                assembly = new Assembly(header, now);
                frames.Add(sequence, assembly);
                allocated += header.Capacity;
            }
            if (assembly.First != header) return null;
            var result = assembly.Add(index, isParity, bytes[Wire.VideoHeader..]);
            if (result.HasValue) Remove(sequence);
            return result;
        }

        private void Remove(uint sequence)
        {
            if (!frames.Remove(sequence, out var frame)) return;
            allocated -= frame.First.Capacity;
            recent.Add(sequence);
            order.Enqueue(sequence);
            if (order.Count > 128) recent.Remove(order.Dequeue());
        }
    }
}
