using System.Buffers.Binary;

namespace KRDesk.Protocol;

internal enum DatagramKind : byte { Video = 1, VideoParity, Audio, Pointer }

internal static partial class Wire
{
    internal const int AudioHeader = 13, PointerBytes = 9;

    internal static byte[] Packet(Pointer pointer)
    {
        var bytes = new byte[PointerBytes];
        bytes[0] = (byte)DatagramKind.Pointer;
        BinaryPrimitives.WriteUInt32BigEndian(bytes.AsSpan(1), pointer.Sequence);
        BinaryPrimitives.WriteUInt16BigEndian(bytes.AsSpan(5), pointer.X);
        BinaryPrimitives.WriteUInt16BigEndian(bytes.AsSpan(7), pointer.Y);
        return bytes;
    }

    internal static Pointer ReadPointer(ReadOnlySpan<byte> bytes)
    {
        if (bytes.Length != PointerBytes || bytes[0] != (byte)DatagramKind.Pointer) throw Invalid();
        return new(BinaryPrimitives.ReadUInt32BigEndian(bytes[1..]), BinaryPrimitives.ReadUInt16BigEndian(bytes[5..]),
            BinaryPrimitives.ReadUInt16BigEndian(bytes[7..]));
    }

    internal static byte[] Packet(AudioPacket packet)
    {
        if (packet.Payload.Length is < 1 or > MaxDatagram - AudioHeader) throw Invalid();
        var bytes = new byte[AudioHeader + packet.Payload.Length];
        bytes[0] = (byte)DatagramKind.Audio;
        BinaryPrimitives.WriteUInt32BigEndian(bytes.AsSpan(1), packet.Sequence);
        BinaryPrimitives.WriteUInt64BigEndian(bytes.AsSpan(5), packet.Pts);
        packet.Payload.CopyTo(bytes, AudioHeader);
        return bytes;
    }

    internal static AudioPacket ReadAudio(ReadOnlySpan<byte> bytes)
    {
        if (bytes.Length is <= AudioHeader or > MaxDatagram || bytes[0] != (byte)DatagramKind.Audio) throw Invalid();
        return new(BinaryPrimitives.ReadUInt32BigEndian(bytes[1..]), BinaryPrimitives.ReadUInt64BigEndian(bytes[5..]),
            bytes[AudioHeader..].ToArray());
    }
}
