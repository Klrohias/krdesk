using System.Buffers.Binary;
using System.Diagnostics;
using Google.Protobuf;

namespace KRDesk.Protocol;

internal readonly record struct Record(ControlType Type, byte[] Body)
{
    internal T Parse<T>(MessageParser<T> parser) where T : IMessage<T> => parser.ParseFrom(Body);
}

internal static class Records
{
    internal const int DefaultPort = 47321;
    internal const int MaximumBody = 65_536;
    internal static ReadOnlySpan<byte> Preface => "krdesk/1"u8;

    internal static async ValueTask<Record> Read(Stream stream, CancellationToken token)
    {
        var header = new byte[5];
        await stream.ReadExactlyAsync(header, token);
        var type = (ControlType)header[0];
        int length = BinaryPrimitives.ReadInt32BigEndian(header.AsSpan(1));
        if (type == ControlType.Unspecified || !Enum.IsDefined(type) || length is < 0 or > MaximumBody)
            throw new InvalidDataException("控制消息格式无效。");
        var body = new byte[length];
        await stream.ReadExactlyAsync(body, token);
        return new(type, body);
    }

    internal static byte[] Encode(ControlType type, IMessage message)
    {
        int length = message.CalculateSize();
        if (length > MaximumBody) throw new InvalidDataException("控制消息过大。");
        var bytes = new byte[5 + length];
        bytes[0] = checked((byte)type);
        BinaryPrimitives.WriteInt32BigEndian(bytes.AsSpan(1), length);
        message.WriteTo(bytes.AsSpan(5));
        return bytes;
    }

    internal static bool Valid(Settings? value) =>
        value is { Bitrate: >= 500_000 and <= 50_000_000, Fps: 30 or 60 };

    internal static bool Newer(uint candidate, uint previous) => unchecked((int)(candidate - previous)) > 0;

    internal static ulong Now => (ulong)Stopwatch.GetElapsedTime(0).TotalMicroseconds;
}
