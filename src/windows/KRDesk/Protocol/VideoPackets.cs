using System.Buffers.Binary;

namespace KRDesk.Protocol;

internal static partial class Wire
{
    internal const int VideoHeader = 26, RecoveryHeader = 21;
    internal const int MinVideoShard = 256, MinVideoDatagram = VideoHeader + MinVideoShard;

    internal static byte[] Recovery(Frame frame)
    {
        if (!frame.Keyframe || frame.Payload.Length is < 1 or > MaxFrame) throw Invalid();
        var bytes = new byte[RecoveryHeader + frame.Payload.Length];
        bytes[0] = 1;
        WriteFrameHeader(bytes.AsSpan(1), frame);
        frame.Payload.CopyTo(bytes, RecoveryHeader);
        return bytes;
    }

    internal static Frame ReadRecovery(ReadOnlySpan<byte> bytes)
    {
        if (bytes.Length is <= RecoveryHeader or > RecoveryHeader + MaxFrame || bytes[0] != 1 ||
            BinaryPrimitives.ReadUInt32BigEndian(bytes[17..]) != bytes.Length - RecoveryHeader) throw Invalid();
        return new(ReadRef(bytes[1..]), BinaryPrimitives.ReadUInt64BigEndian(bytes[9..]), true, bytes[RecoveryHeader..].ToArray());
    }

    internal static FrameRef ReadRef(ReadOnlySpan<byte> bytes) =>
        new(BinaryPrimitives.ReadUInt32BigEndian(bytes), BinaryPrimitives.ReadUInt32BigEndian(bytes[4..]));

    internal static void WriteFrameHeader(Span<byte> bytes, Frame frame)
    {
        BinaryPrimitives.WriteUInt32BigEndian(bytes, frame.Ref.Generation);
        BinaryPrimitives.WriteUInt32BigEndian(bytes[4..], frame.Ref.Sequence);
        BinaryPrimitives.WriteUInt64BigEndian(bytes[8..], frame.Pts);
        BinaryPrimitives.WriteInt32BigEndian(bytes[16..], frame.Payload.Length);
    }
}
