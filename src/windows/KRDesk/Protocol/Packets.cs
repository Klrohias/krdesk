using System.Buffers.Binary;

namespace KRDesk.Protocol;

internal readonly record struct VideoUnit(uint Generation, uint Sequence, ulong Timestamp, bool Keyframe, byte[] Data)
{
    internal FrameRef Reference => new() { Generation = Generation, Sequence = Sequence };
}

internal readonly record struct Sound(uint Sequence, ulong Timestamp, byte[] Data);

internal static class Packets
{
    internal const int MaximumDatagram = 1150;
    internal const int MaximumFrame = 2 * 1024 * 1024;
    internal const int VideoHeader = 26, RecoveryHeader = 21, AudioHeader = 13, MinimumShard = 256, ParityGroup = 8;

    internal static byte[] Encode(Pointer value)
    {
        var bytes = new byte[9];
        bytes[0] = 4;
        BinaryPrimitives.WriteUInt32BigEndian(bytes.AsSpan(1), value.Sequence);
        BinaryPrimitives.WriteUInt16BigEndian(bytes.AsSpan(5), checked((ushort)value.X));
        BinaryPrimitives.WriteUInt16BigEndian(bytes.AsSpan(7), checked((ushort)value.Y));
        return bytes;
    }

    internal static Pointer ReadPointer(byte[] bytes) => new()
    {
        Sequence = BinaryPrimitives.ReadUInt32BigEndian(bytes.AsSpan(1)),
        X = BinaryPrimitives.ReadUInt16BigEndian(bytes.AsSpan(5)),
        Y = BinaryPrimitives.ReadUInt16BigEndian(bytes.AsSpan(7))
    };

    internal static byte[] Encode(Sound value)
    {
        var bytes = new byte[AudioHeader + value.Data.Length];
        bytes[0] = 3;
        BinaryPrimitives.WriteUInt32BigEndian(bytes.AsSpan(1), value.Sequence);
        BinaryPrimitives.WriteUInt64BigEndian(bytes.AsSpan(5), value.Timestamp);
        value.Data.CopyTo(bytes, AudioHeader);
        return bytes;
    }

    internal static Sound ReadSound(byte[] bytes) => new(
        BinaryPrimitives.ReadUInt32BigEndian(bytes.AsSpan(1)),
        BinaryPrimitives.ReadUInt64BigEndian(bytes.AsSpan(5)), bytes[AudioHeader..]);

    internal static byte[] EncodeRecovery(VideoUnit frame)
    {
        var bytes = new byte[RecoveryHeader + frame.Data.Length];
        bytes[0] = 1;
        WriteFrame(bytes.AsSpan(1), frame);
        frame.Data.CopyTo(bytes, RecoveryHeader);
        return bytes;
    }

    internal static async Task<VideoUnit> ReadRecovery(Stream stream, CancellationToken token)
    {
        using var idle = CancellationTokenSource.CreateLinkedTokenSource(token);
        async Task Read(Memory<byte> output)
        {
            while (!output.IsEmpty)
            {
                idle.CancelAfter(TimeSpan.FromSeconds(2));
                int count = await stream.ReadAsync(output, idle.Token);
                if (count == 0) throw new EndOfStreamException();
                output = output[count..];
            }
        }

        var prefix = new byte[RecoveryHeader];
        await Read(prefix);
        int length = BinaryPrimitives.ReadInt32BigEndian(prefix.AsSpan(17));
        if (prefix[0] != 1 || length is < 1 or > MaximumFrame) throw new InvalidDataException("恢复帧格式无效。");
        var payload = new byte[length];
        await Read(payload);
        idle.CancelAfter(TimeSpan.FromSeconds(2));
        if (await stream.ReadAsync(prefix.AsMemory(0, 1), idle.Token) != 0) throw new InvalidDataException("恢复流包含多余数据。");
        return new(BinaryPrimitives.ReadUInt32BigEndian(prefix.AsSpan(1)),
            BinaryPrimitives.ReadUInt32BigEndian(prefix.AsSpan(5)),
            BinaryPrimitives.ReadUInt64BigEndian(prefix.AsSpan(9)), true, payload);
    }

    internal static List<byte[]> Fragment(VideoUnit frame, int limit, bool parity)
    {
        int size = Math.Min(limit, MaximumDatagram) - VideoHeader;
        if (size < MinimumShard || frame.Data.Length is < 1 or > MaximumFrame) return [];
        int count = (frame.Data.Length + size - 1) / size;
        List<byte[]> packets = new(count + (parity ? (count + ParityGroup - 1) / ParityGroup : 0));
        for (int group = 0; group * ParityGroup < count; group++)
        {
            var repair = parity ? Shard(frame, 2, group, size, size) : null;
            int end = Math.Min(count, (group + 1) * ParityGroup);
            for (int i = group * ParityGroup; i < end; i++)
            {
                int length = Math.Min(size, frame.Data.Length - size * i);
                var shard = Shard(frame, 1, i, size, length);
                frame.Data.AsSpan(size * i, length).CopyTo(shard.AsSpan(VideoHeader));
                if (repair is not null) Xor(shard.AsSpan(VideoHeader), repair.AsSpan(VideoHeader));
                packets.Add(shard);
            }
            if (repair is not null) packets.Add(repair);
        }
        return packets;
    }

    private static byte[] Shard(VideoUnit frame, byte kind, int index, int size, int length)
    {
        var bytes = new byte[VideoHeader + length];
        bytes[0] = kind;
        bytes[1] = frame.Keyframe ? (byte)1 : (byte)0;
        WriteFrame(bytes.AsSpan(2), frame);
        BinaryPrimitives.WriteUInt16BigEndian(bytes.AsSpan(22), (ushort)size);
        BinaryPrimitives.WriteUInt16BigEndian(bytes.AsSpan(24), (ushort)index);
        return bytes;
    }

    private static void WriteFrame(Span<byte> header, VideoUnit frame)
    {
        BinaryPrimitives.WriteUInt32BigEndian(header, frame.Generation);
        BinaryPrimitives.WriteUInt32BigEndian(header[4..], frame.Sequence);
        BinaryPrimitives.WriteUInt64BigEndian(header[8..], frame.Timestamp);
        BinaryPrimitives.WriteInt32BigEndian(header[16..], frame.Data.Length);
    }

    internal static void Xor(ReadOnlySpan<byte> source, Span<byte> target)
    {
        for (int i = 0; i < source.Length; i++) target[i] ^= source[i];
    }
}

internal sealed class VideoAssembler
{
    private readonly record struct Header(uint Generation, uint Sequence, ulong Timestamp, bool Keyframe, int Length, int Size)
    {
        internal int Count => (Length + Size - 1) / Size;
        internal int Chunk(int index) => Math.Min(Size, Length - Size * index);
    }

    private sealed class Assembly(Header header, ulong arrival)
    {
        internal Header Info { get; } = header;
        internal ulong Arrival { get; } = arrival;
        internal byte[] Data { get; } = new byte[header.Length];
        internal bool[] Present { get; } = new bool[header.Count];
        internal Dictionary<int, byte[]> Repair { get; } = [];
        internal int Count { get; private set; }

        internal void Add(int index, ReadOnlySpan<byte> bytes)
        {
            if (Present[index]) return;
            bytes.CopyTo(Data.AsSpan(index * Info.Size, Info.Chunk(index)));
            Present[index] = true;
            Count++;
        }

        internal void Recover(int group)
        {
            if (!Repair.TryGetValue(group, out var repair)) return;
            int start = group * Packets.ParityGroup;
            int end = Math.Min(start + Packets.ParityGroup, Info.Count);
            int missing = -1;
            for (int i = start; i < end; i++)
            {
                if (Present[i]) continue;
                if (missing >= 0) return;
                missing = i;
            }
            Repair.Remove(group);
            if (missing < 0) return;
            for (int i = start; i < end; i++)
                if (i != missing) Packets.Xor(Data.AsSpan(i * Info.Size, Info.Chunk(i)), repair);
            Add(missing, repair.AsSpan(0, Info.Chunk(missing)));
        }
    }

    private readonly Dictionary<uint, Assembly> pending = [];
    private readonly HashSet<uint> completed = [];
    private readonly Queue<uint> recent = new();
    private uint generation;

    internal void Reset(uint value)
    {
        generation = value;
        pending.Clear();
        completed.Clear();
        recent.Clear();
    }

    internal VideoUnit? Receive(byte[] bytes, ulong now, bool parity)
    {
        if (bytes.Length is <= Packets.VideoHeader or > Packets.MaximumDatagram ||
            bytes[0] is not (1 or 2) || bytes[1] > 1 || bytes[0] == 2 && !parity) return null;
        var header = new Header(BinaryPrimitives.ReadUInt32BigEndian(bytes.AsSpan(2)),
            BinaryPrimitives.ReadUInt32BigEndian(bytes.AsSpan(6)), BinaryPrimitives.ReadUInt64BigEndian(bytes.AsSpan(10)),
            bytes[1] == 1, BinaryPrimitives.ReadInt32BigEndian(bytes.AsSpan(18)),
            BinaryPrimitives.ReadUInt16BigEndian(bytes.AsSpan(22)));
        if (header.Generation != generation || completed.Contains(header.Sequence) ||
            header.Length is < 1 or > Packets.MaximumFrame ||
            header.Size is < Packets.MinimumShard or > Packets.MaximumDatagram - Packets.VideoHeader) return null;
        int index = BinaryPrimitives.ReadUInt16BigEndian(bytes.AsSpan(24));
        bool repair = bytes[0] == 2;
        int limit = repair ? (header.Count + Packets.ParityGroup - 1) / Packets.ParityGroup : header.Count;
        if (index >= limit || bytes.Length - Packets.VideoHeader != (repair ? header.Size : header.Chunk(index))) return null;

        if (!pending.TryGetValue(header.Sequence, out var assembly) || now - assembly.Arrival > 55_000)
        {
            if (pending.Count == 3) pending.Remove(pending.MinBy(pair => pair.Value.Arrival).Key);
            pending[header.Sequence] = assembly = new(header, now);
        }
        if (assembly.Info != header) return null;
        if (repair) assembly.Repair.TryAdd(index, bytes[Packets.VideoHeader..]);
        else assembly.Add(index, bytes.AsSpan(Packets.VideoHeader));
        assembly.Recover(repair ? index : index / Packets.ParityGroup);
        if (assembly.Count != header.Count) return null;
        pending.Remove(header.Sequence);
        completed.Add(header.Sequence);
        recent.Enqueue(header.Sequence);
        if (recent.Count > 32) completed.Remove(recent.Dequeue());
        return new(header.Generation, header.Sequence, header.Timestamp, header.Keyframe, assembly.Data);
    }
}
