using System.Buffers.Binary;

namespace KRDesk.Media;

internal static class Avc
{
    internal static (byte[] Payload, byte[][] Parameters, bool Keyframe) FromEncoder(byte[] buffer)
    {
        var nals = AnnexUnits(buffer);
        if (nals.Count == 0) nals = WireUnits(buffer);
        byte[] payload = Join(nals, wire: true);
        if (payload.Length > Packets.MaximumFrame) throw new IOException("编码帧超过协议大小限制。");
        return (payload, nals.Where(nal => (nal.Span[0] & 31) is 7 or 8).Select(nal => nal.ToArray()).ToArray(),
            nals.Any(nal => (nal.Span[0] & 31) == 5));
    }

    internal static byte[] ToDecoder(VideoUnit value, VideoConfig config)
    {
        var nals = WireUnits(value.Data);
        if (value.Keyframe)
        {
            if (!nals.Any(nal => (nal.Span[0] & 31) == 5)) throw new InvalidDataException("恢复帧缺少 H.264 IDR。");
            nals.InsertRange(0, config.ParameterSets.Select(set => set.Memory));
        }
        return Join(nals, wire: false);
    }

    internal static byte[][] Parameters(byte[] buffer)
    {
        var sets = AnnexUnits(buffer);
        if (sets.Count > 0) return sets.Select(nal => nal.ToArray()).ToArray();
        if (buffer.Length < 7 || buffer[0] != 1) return [];
        var result = new List<byte[]>();
        int offset = 5;
        for (int group = 0; group < 2; group++)
        {
            if (offset >= buffer.Length) return [];
            int count = buffer[offset++];
            if (group == 0) count &= 31;
            for (int i = 0; i < count; i++)
            {
                if (buffer.Length - offset < 2) return [];
                int size = BinaryPrimitives.ReadUInt16BigEndian(buffer.AsSpan(offset));
                offset += 2;
                if (size == 0 || size > buffer.Length - offset) return [];
                result.Add(buffer.AsSpan(offset, size).ToArray());
                offset += size;
            }
        }
        return result.ToArray();
    }

    private static byte[] Join(List<ReadOnlyMemory<byte>> units, bool wire)
    {
        var result = new byte[units.Sum(unit => unit.Length + 4)];
        int position = 0;
        foreach (var unit in units)
        {
            BinaryPrimitives.WriteInt32BigEndian(result.AsSpan(position), wire ? unit.Length : 1);
            unit.Span.CopyTo(result.AsSpan(position + 4));
            position += 4 + unit.Length;
        }
        return result;
    }

    private static List<ReadOnlyMemory<byte>> WireUnits(byte[] bytes)
    {
        List<ReadOnlyMemory<byte>> result = [];
        for (int i = 0; i < bytes.Length;)
        {
            if (bytes.Length - i < 4 || result.Count == 512) throw new InvalidDataException("H.264 NAL 格式无效。");
            int size = BinaryPrimitives.ReadInt32BigEndian(bytes.AsSpan(i));
            i += 4;
            if (size <= 0 || size > bytes.Length - i) throw new InvalidDataException("H.264 NAL 长度无效。");
            result.Add(bytes.AsMemory(i, size));
            i += size;
        }
        if (result.Count == 0) throw new InvalidDataException("H.264 帧为空。");
        return result;
    }

    private static List<ReadOnlyMemory<byte>> AnnexUnits(byte[] bytes)
    {
        List<ReadOnlyMemory<byte>> units = [];
        int start = -1, zeros = 0;
        for (int i = 0; i < bytes.Length; i++)
        {
            if (bytes[i] == 0)
            {
                zeros++;
                continue;
            }
            if (bytes[i] == 1 && zeros >= 2)
            {
                if (start < 0 && i != zeros) return [];
                if (start >= 0 && i - zeros > start) units.Add(bytes.AsMemory(start, i - zeros - start));
                start = i + 1;
            }
            zeros = 0;
        }
        if (start >= 0 && bytes.Length - zeros > start) units.Add(bytes.AsMemory(start, bytes.Length - zeros - start));
        return units;
    }
}
