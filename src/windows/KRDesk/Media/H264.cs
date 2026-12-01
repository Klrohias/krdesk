using System.Buffers.Binary;
using System.IO;
using KRDesk.Protocol;

namespace KRDesk.Media;

internal static class H264
{
    private static ReadOnlySpan<byte> StartCode => [0, 0, 0, 1];

    internal static (byte[] AccessUnit, byte[][] Parameters, bool Idr) ParseEncoder(byte[] source)
    {
        var nals = SplitAnnexB(source);
        if (nals.Count == 0) nals = SplitLengthPrefixed(source);
        var parameterSets = nals.Where(nal => (nal.Span[0] & 31) is 7 or 8).Select(nal => nal.ToArray()).ToArray();
        var size = nals.Sum(nal => nal.Length + 4);
        if (size > Wire.MaxFrame) throw Wire.Invalid("编码帧超出 2 MiB。");
        var access = new byte[size];
        var offset = 0;
        foreach (var nal in nals)
        {
            BinaryPrimitives.WriteInt32BigEndian(access.AsSpan(offset), nal.Length);
            nal.Span.CopyTo(access.AsSpan(offset + 4));
            offset += 4 + nal.Length;
        }
        return (access, parameterSets, nals.Any(nal => (nal.Span[0] & 31) == 5));
    }

    internal static bool ValidParameters(byte[][] sets) => sets is { Length: >= 2 and <= 32 } &&
        sets.All(nal => nal is { Length: > 1 and <= 16_384 } && (nal[0] & 31) is 7 or 8) &&
        sets.Any(nal => (nal[0] & 31) == 7) && sets.Any(nal => (nal[0] & 31) == 8);

    internal static byte[][] ParseParameters(byte[] source)
    {
        var nals = SplitAnnexB(source);
        if (nals.Count > 0) return nals.Where(nal => (nal.Span[0] & 31) is 7 or 8).Select(nal => nal.ToArray()).ToArray();
        // AVCDecoderConfigurationRecord, as returned by some encoders.
        if (source.Length < 7 || source[0] != 1) return [];
        List<byte[]> sets = [];
        var offset = 6;
        var count = source[5] & 31;
        for (var group = 0; group < 2; group++)
        {
            for (var i = 0; i < count; i++)
            {
                if (source.Length - offset < 2) return [];
                var size = BinaryPrimitives.ReadUInt16BigEndian(source.AsSpan(offset));
                offset += 2;
                if (size == 0 || size > source.Length - offset) return [];
                sets.Add(source.AsSpan(offset, size).ToArray());
                offset += size;
            }
            if (group != 0) continue;
            if (offset == source.Length) return [];
            count = source[offset++];
        }
        return sets.ToArray();
    }

    internal static byte[] AnnexB(byte[] payload, byte[][]? prepend = null, bool requireIdr = false)
    {
        var nals = SplitLengthPrefixed(payload);
        if (requireIdr && !nals.Any(nal => (nal.Span[0] & 31) == 5)) throw Wire.Invalid("恢复帧没有 H.264 IDR 图像。");
        var result = new byte[payload.Length + (prepend?.Sum(nal => nal.Length + 4) ?? 0)];
        var offset = 0;
        if (prepend is not null)
            foreach (var set in prepend) offset = WriteNal(result, offset, set);
        foreach (var nal in nals) offset = WriteNal(result, offset, nal.Span);
        return result;
    }

    private static int WriteNal(byte[] target, int offset, ReadOnlySpan<byte> nal)
    {
        StartCode.CopyTo(target.AsSpan(offset));
        nal.CopyTo(target.AsSpan(offset + 4));
        return offset + 4 + nal.Length;
    }

    private static List<ReadOnlyMemory<byte>> SplitLengthPrefixed(byte[] data)
    {
        List<ReadOnlyMemory<byte>> nals = [];
        var offset = 0;
        while (offset < data.Length)
        {
            if (data.Length - offset < 4 || nals.Count >= 512) throw Wire.Invalid("H.264 NAL 分帧无效。");
            var length = BinaryPrimitives.ReadInt32BigEndian(data.AsSpan(offset));
            offset += 4;
            if (length <= 0 || length > data.Length - offset) throw Wire.Invalid("H.264 NAL 长度无效。");
            nals.Add(data.AsMemory(offset, length));
            offset += length;
        }
        if (nals.Count == 0) throw Wire.Invalid("空 H.264 帧。");
        return nals;
    }

    private static List<ReadOnlyMemory<byte>> SplitAnnexB(byte[] data)
    {
        List<ReadOnlyMemory<byte>> nals = [];
        var start = -1;
        var zeros = 0;
        for (var i = 0; i < data.Length; i++)
        {
            if (data[i] == 0) { zeros++; continue; }
            if (data[i] == 1 && zeros >= 2)
            {
                if (start < 0 && i != zeros) return [];
                if (start >= 0 && i - zeros > start) nals.Add(data.AsMemory(start, i - zeros - start));
                start = i + 1;
            }
            zeros = 0;
        }
        if (start >= 0 && data.Length - zeros > start) nals.Add(data.AsMemory(start, data.Length - zeros - start));
        return nals;
    }
}
