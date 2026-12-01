using System.Buffers.Binary;
using System.Diagnostics;
using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace KRDesk.Protocol;

internal enum Message : byte
{
    Hello = 1, Welcome, Authenticate, AuthResult, Settings, SettingsResult, VideoConfig,
    KeyframeRequest, KeyframeAck, Input, Status, Ping, Pong, Close
}

internal enum Result { Accepted, InvalidCode, Throttled, Busy, Unavailable, Unsupported, InvalidSettings }
internal enum DesktopState { Available, Unavailable }
internal enum InputKind { Key, Button, Scroll, ReleaseAll }

internal readonly record struct Settings(uint Bitrate, ushort Fps)
{
    internal static Settings Default => new(8_000_000, 60);
    internal bool Supported => Bitrate is >= 500_000 and <= 50_000_000 && Fps is 30 or 60;
}

internal sealed record Hello(string[] Codecs, Settings Settings, string[] Features);
internal sealed record Welcome(string Codec, DesktopState Desktop, string[] Features);
internal sealed record Authentication(string Code);
internal sealed record Reply(Result Result, Settings? Settings = null);
internal sealed record VideoConfig(uint Generation, string Codec, ushort Width, ushort Height, byte[][] ParameterSets);
internal readonly record struct FrameRef(uint Generation, uint Sequence);
internal readonly record struct Clock(uint Sequence);
internal sealed record Status(DesktopState Desktop);
internal readonly record struct Pointer(uint Sequence, ushort X, ushort Y);
internal sealed record Input(InputKind Kind, ushort? Key = null, bool? Down = null, byte? Button = null,
    Pointer? Pointer = null, short? Dx = null, short? Dy = null, byte? Clicks = null);
internal readonly record struct Empty;
internal readonly record struct Frame(FrameRef Ref, ulong Pts, bool Keyframe, byte[] Payload);
internal readonly record struct AudioPacket(uint Sequence, ulong Pts, byte[] Payload);

internal static class Wire
{
    internal static ReadOnlySpan<byte> Preface => "krdesk/1"u8;
    internal const string H264 = "h264";
    internal const string Xor = "xor8";
    internal const ushort DefaultPort = 47321;
    internal const int MaxControl = 65_536, MaxDatagram = 1150, MaxFrame = 2 * 1024 * 1024;
    internal const int VideoHeader = 26, RecoveryHeader = 21, AudioHeader = 13;
    internal const int MinVideoShard = 256, MinVideoDatagram = VideoHeader + MinVideoShard;
    internal static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        RespectRequiredConstructorParameters = true,
        RespectNullableAnnotations = true,
        MaxDepth = 12,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.CamelCase, allowIntegerValues: false) }
    };

    internal static ulong Now => Micros(Stopwatch.GetTimestamp());
    internal static ulong Micros(long ticks) => (ulong)(ticks / Stopwatch.Frequency) * 1_000_000
        + (ulong)((ticks % Stopwatch.Frequency) * 1_000_000 / Stopwatch.Frequency);
    internal static bool After(uint incoming, uint current) => unchecked((int)(incoming - current)) > 0;
    internal static InvalidDataException Invalid(string message = "无效的 krdesk/1 消息。") => new(message);

    internal static byte[] Record<T>(Message type, T value)
    {
        var json = JsonSerializer.SerializeToUtf8Bytes(value, Json);
        if (json.Length is < 2 or > MaxControl) throw Invalid();
        var bytes = new byte[5 + json.Length];
        bytes[0] = (byte)type;
        BinaryPrimitives.WriteInt32BigEndian(bytes.AsSpan(1), json.Length);
        json.CopyTo(bytes, 5);
        return bytes;
    }

    internal readonly record struct Control(Message Type, byte[] Body)
    {
        internal T Read<T>()
        {
            try
            {
                if (Body[0] != '{')
                {
                    using var document = JsonDocument.Parse(Body);
                    if (document.RootElement.ValueKind != JsonValueKind.Object) throw Invalid();
                }
                return JsonSerializer.Deserialize<T>(Body, Json) ?? throw Invalid();
            }
            catch (JsonException error) { throw new InvalidDataException("无效的控制消息。", error); }
        }
    }

    internal sealed class ControlReader(bool expectPreface)
    {
        private readonly byte[] header = new byte[5];
        private int prefix = expectPreface ? 0 : Preface.Length;
        private int headerBytes;
        private byte[]? body;
        private int bodyBytes;
        internal bool HasPartialRecord => prefix != Preface.Length || headerBytes != 0 || body is not null;

        internal void Receive(ReadOnlySpan<byte> bytes, Action<Control> output)
        {
            while (!bytes.IsEmpty)
            {
                if (prefix < Preface.Length)
                {
                    if (bytes[0] != Preface[prefix++]) throw Invalid("无效的控制流前缀。");
                    bytes = bytes[1..];
                    continue;
                }
                if (body is null)
                {
                    var count = Math.Min(bytes.Length, header.Length - headerBytes);
                    bytes[..count].CopyTo(header.AsSpan(headerBytes));
                    bytes = bytes[count..];
                    headerBytes += count;
                    if (headerBytes != header.Length) continue;
                    var length = BinaryPrimitives.ReadUInt32BigEndian(header.AsSpan(1));
                    if (header[0] is < 1 or > (byte)Message.Close || length is < 2 or > MaxControl) throw Invalid();
                    body = new byte[length];
                    bodyBytes = 0;
                }
                var copied = Math.Min(body.Length - bodyBytes, bytes.Length);
                bytes[..copied].CopyTo(body.AsSpan(bodyBytes));
                bytes = bytes[copied..];
                bodyBytes += copied;
                if (bodyBytes != body.Length) continue;
                var record = new Control((Message)header[0], body);
                body = null;
                headerBytes = 0;
                output(record);
            }
        }
    }

    internal static byte[] Packet(Pointer pointer)
    {
        var bytes = new byte[9];
        bytes[0] = 4;
        BinaryPrimitives.WriteUInt32BigEndian(bytes.AsSpan(1), pointer.Sequence);
        BinaryPrimitives.WriteUInt16BigEndian(bytes.AsSpan(5), pointer.X);
        BinaryPrimitives.WriteUInt16BigEndian(bytes.AsSpan(7), pointer.Y);
        return bytes;
    }

    internal static Pointer ReadPointer(ReadOnlySpan<byte> bytes)
    {
        if (bytes.Length != 9 || bytes[0] != 4) throw Invalid();
        return new(BinaryPrimitives.ReadUInt32BigEndian(bytes[1..]), BinaryPrimitives.ReadUInt16BigEndian(bytes[5..]),
            BinaryPrimitives.ReadUInt16BigEndian(bytes[7..]));
    }

    internal static byte[] Packet(AudioPacket packet)
    {
        if (packet.Payload.Length is < 1 or > MaxDatagram - AudioHeader) throw Invalid();
        var bytes = new byte[AudioHeader + packet.Payload.Length];
        bytes[0] = 3;
        BinaryPrimitives.WriteUInt32BigEndian(bytes.AsSpan(1), packet.Sequence);
        BinaryPrimitives.WriteUInt64BigEndian(bytes.AsSpan(5), packet.Pts);
        packet.Payload.CopyTo(bytes, AudioHeader);
        return bytes;
    }

    internal static AudioPacket ReadAudio(ReadOnlySpan<byte> bytes)
    {
        if (bytes.Length is <= AudioHeader or > MaxDatagram || bytes[0] != 3) throw Invalid();
        return new(BinaryPrimitives.ReadUInt32BigEndian(bytes[1..]), BinaryPrimitives.ReadUInt64BigEndian(bytes[5..]),
            bytes[AudioHeader..].ToArray());
    }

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
