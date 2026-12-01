global using Message = KRDesk.Protocol.Protobuf.ControlType;
global using Result = KRDesk.Protocol.Protobuf.Result;
global using DesktopState = KRDesk.Protocol.Protobuf.Desktop;

using System.Buffers.Binary;
using System.Diagnostics;
using System.IO;
using Google.Protobuf;

namespace KRDesk.Protocol;

internal enum InputKind { Key, Button, Scroll, ReleaseAll, Text }

internal readonly record struct Settings(uint Bitrate, ushort Fps)
{
    internal static Settings Default => new(8_000_000, 60);
    internal bool Supported => Bitrate is >= 500_000 and <= 50_000_000 && Fps is 30 or 60;
}

internal sealed record VideoConfig(uint Generation, Protobuf.Codec Codec, ushort Width, ushort Height, byte[][] ParameterSets);
internal readonly record struct FrameRef(uint Generation, uint Sequence);
internal readonly record struct Pointer(uint Sequence, ushort X, ushort Y);
internal sealed record Input(InputKind Kind, ushort? Key = null, bool? Down = null, byte? Button = null,
    Pointer? Pointer = null, short? Dx = null, short? Dy = null, byte? Clicks = null, string? Text = null);
internal readonly record struct Frame(FrameRef Ref, ulong Pts, bool Keyframe, byte[] Payload);
internal readonly record struct AudioPacket(uint Sequence, ulong Pts, byte[] Payload);

internal static partial class Wire
{
    internal static ReadOnlySpan<byte> Preface => "krdesk/1"u8;
    internal const Protobuf.Codec H264 = Protobuf.Codec.H264;
    internal const string Xor = "xor8";
    internal const ushort DefaultPort = 47321;
    internal const int MaxControl = 65_536, MaxDatagram = 1150, MaxFrame = 2 * 1024 * 1024;
    internal static ulong Now => Micros(Stopwatch.GetTimestamp());
    internal static ulong Micros(long ticks) => (ulong)(ticks / Stopwatch.Frequency) * 1_000_000
        + (ulong)((ticks % Stopwatch.Frequency) * 1_000_000 / Stopwatch.Frequency);
    internal static bool After(uint incoming, uint current) => unchecked((int)(incoming - current)) > 0;
    internal static InvalidDataException Invalid(string message = "无效的 krdesk/1 消息。") => new(message);

    internal static byte[] Record<T>(Message type, T value)
    {
        var message = ControlPayload.Encode(type, value);
        var length = message.CalculateSize();
        if (length > MaxControl) throw Invalid();
        var bytes = new byte[5 + length];
        bytes[0] = (byte)type;
        BinaryPrimitives.WriteInt32BigEndian(bytes.AsSpan(1), length);
        message.WriteTo(bytes.AsSpan(5));
        return bytes;
    }

    internal readonly record struct Control(Message Type, byte[] Body)
    {
        internal T Read<T>()
        {
            try
            {
                return ControlPayload.Decode(Type, Body) is T value ? value : throw Invalid();
            }
            catch (Exception error) when (error is InvalidProtocolBufferException or OverflowException)
            {
                throw new InvalidDataException("无效的控制消息。", error);
            }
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
                    if (header[0] == 0 || !Enum.IsDefined((Message)header[0]) || length > MaxControl) throw Invalid();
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
}
