using System.Text;
using Google.Protobuf;
using Proto = KRDesk.Protocol.Protobuf;

namespace KRDesk.Protocol;

internal static class ControlPayload
{
    internal static IMessage Encode<T>(Message type, T value) => (type, value) switch
    {
        (Message.Hello, Proto.Hello hello) => Validate(hello),
        (Message.Welcome, Proto.Welcome welcome) => Validate(welcome),
        (Message.Authenticate, Proto.Authentication auth) => auth,
        (Message.AuthResult or Message.SettingsResult, Proto.Reply reply) => Validate(reply),
        (Message.Settings, Settings settings) => EncodeSettings(settings),
        (Message.VideoConfig, VideoConfig config) => new Proto.VideoConfig
        {
            Generation = config.Generation, Codec = ValidateCodec(config.Codec), Width = config.Width, Height = config.Height,
            ParameterSets = { config.ParameterSets.Select(ByteString.CopyFrom) }
        },
        (Message.KeyframeRequest or Message.Close, Proto.Empty empty) => empty,
        (Message.KeyframeAck, FrameRef frame) => new Proto.FrameRef { Generation = frame.Generation, Sequence = frame.Sequence },
        (Message.Input, Input input) => EncodeInput(input),
        (Message.Status, Proto.Status status) => Validate(status),
        (Message.Ping or Message.Pong, Proto.Clock clock) => clock,
        _ => throw Wire.Invalid()
    };

    internal static object Decode(Message type, byte[] body) => type switch
    {
        Message.Hello => Validate(Proto.Hello.Parser.ParseFrom(body)),
        Message.Welcome => Validate(Proto.Welcome.Parser.ParseFrom(body)),
        Message.Authenticate => Proto.Authentication.Parser.ParseFrom(body),
        Message.AuthResult or Message.SettingsResult => Validate(Proto.Reply.Parser.ParseFrom(body)),
        Message.Settings => DecodeSettings(Proto.Settings.Parser.ParseFrom(body)),
        Message.VideoConfig => DecodeVideoConfig(Proto.VideoConfig.Parser.ParseFrom(body)),
        Message.KeyframeRequest or Message.Close => Proto.Empty.Parser.ParseFrom(body),
        Message.KeyframeAck => DecodeFrameRef(Proto.FrameRef.Parser.ParseFrom(body)),
        Message.Input => DecodeInput(Proto.Input.Parser.ParseFrom(body)),
        Message.Status => Validate(Proto.Status.Parser.ParseFrom(body)),
        Message.Ping or Message.Pong => Proto.Clock.Parser.ParseFrom(body),
        _ => throw Wire.Invalid()
    };

    internal static Proto.Settings EncodeSettings(Settings value) => new() { Bitrate = value.Bitrate, Fps = value.Fps };
    internal static Settings DecodeSettings(Proto.Settings value) => new(value.Bitrate, checked((ushort)value.Fps));

    private static Proto.Hello Validate(Proto.Hello value)
    {
        if (value.Settings is null || value.Settings.Fps > ushort.MaxValue) throw Wire.Invalid();
        return value;
    }

    private static Proto.Welcome Validate(Proto.Welcome value)
    {
        ValidateCodec(value.Codec);
        ValidateDesktop(value.Desktop);
        return value;
    }

    private static Proto.Reply Validate(Proto.Reply value)
    {
        if (value.Result == Result.Unspecified || !Enum.IsDefined(value.Result) || value.Settings is { Fps: > ushort.MaxValue })
            throw Wire.Invalid();
        return value;
    }

    private static Proto.Status Validate(Proto.Status value)
    {
        ValidateDesktop(value.Desktop);
        return value;
    }

    private static VideoConfig DecodeVideoConfig(Proto.VideoConfig value)
    {
        if (value.Width == 0 || value.Height == 0) throw Wire.Invalid();
        return new(value.Generation, ValidateCodec(value.Codec),
            checked((ushort)value.Width), checked((ushort)value.Height), value.ParameterSets.Select(set => set.ToByteArray()).ToArray());
    }

    private static FrameRef DecodeFrameRef(Proto.FrameRef value) => new(value.Generation, value.Sequence);

    private static Proto.Input EncodeInput(Input input) => input switch
    {
        { Kind: InputKind.Key, Key: { } key, Down: { } down } =>
            new() { Key = new() { Usage = key, Down = down } },
        { Kind: InputKind.Button, Button: <= 2 and { } button, Down: { } down, Pointer: { } pointer } =>
            new() { Button = EncodeButton(button, down, pointer, input.Clicks) },
        { Kind: InputKind.Scroll, Pointer: { } pointer, Dx: { } dx, Dy: { } dy } =>
            new() { Scroll = new() { Pointer = EncodePointer(pointer), Dx = dx, Dy = dy } },
        { Kind: InputKind.ReleaseAll } => new() { ReleaseAll = new() },
        { Kind: InputKind.Text, Text: { } text } when ValidText(text) => new() { Text = text },
        _ => throw Wire.Invalid()
    };

    private static Proto.Input.Types.Button EncodeButton(byte button, bool down, Pointer pointer, byte? clicks)
    {
        var result = new Proto.Input.Types.Button { Button_ = button, Down = down, Pointer = EncodePointer(pointer) };
        if (clicks is { } count) result.Clicks = count;
        return result;
    }

    private static Input DecodeInput(Proto.Input input) => input.EventCase switch
    {
        Proto.Input.EventOneofCase.Key when input.Key.HasDown =>
            new(InputKind.Key, Key: checked((ushort)input.Key.Usage), Down: input.Key.Down),
        Proto.Input.EventOneofCase.Button when input.Button is { HasDown: true, Button_: <= 2, Pointer: { } pointer } =>
            new(InputKind.Button, Down: input.Button.Down, Button: (byte)input.Button.Button_, Pointer: DecodePointer(pointer),
                Clicks: input.Button.HasClicks ? checked((byte)input.Button.Clicks) : null),
        Proto.Input.EventOneofCase.Scroll when input.Scroll.Pointer is { } pointer =>
            new(InputKind.Scroll, Pointer: DecodePointer(pointer), Dx: checked((short)input.Scroll.Dx), Dy: checked((short)input.Scroll.Dy)),
        Proto.Input.EventOneofCase.ReleaseAll => new(InputKind.ReleaseAll),
        Proto.Input.EventOneofCase.Text when ValidText(input.Text) => new(InputKind.Text, Text: input.Text),
        _ => throw Wire.Invalid()
    };

    private static bool ValidText(string text) => Encoding.UTF8.GetByteCount(text) is >= 1 and <= 900;

    private static Proto.Pointer EncodePointer(Pointer value) => new() { Sequence = value.Sequence, X = value.X, Y = value.Y };
    private static Pointer DecodePointer(Proto.Pointer value) => new(value.Sequence, checked((ushort)value.X), checked((ushort)value.Y));

    private static Proto.Codec ValidateCodec(Proto.Codec value) => value is Proto.Codec.H264 or Proto.Codec.Hevc
        ? value : throw Wire.Invalid();

    private static void ValidateDesktop(DesktopState value)
    {
        if (value is not (DesktopState.Available or DesktopState.Unavailable)) throw Wire.Invalid();
    }
}
