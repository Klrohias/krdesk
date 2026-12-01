using System.Threading.Channels;
using KRDesk.Protocol;

namespace KRDesk.Transport;

internal interface IControlChannel
{
    ChannelReader<Wire.Control> Records { get; }
    void Send<T>(Message type, T payload, bool fin = false);
    Task FinishSent(CancellationToken token);
}

/// Supplies application channels independently of how the peers established the connection.
internal interface ISessionConnection : IAsyncDisposable
{
    ChannelReader<byte[]> Video { get; }
    ChannelReader<AudioPacket> Audio { get; }
    ChannelReader<Pointer> Pointer { get; }
    ChannelReader<Frame> Recoveries { get; }
    bool SupportsVideo { get; }
    Task Ended { get; }
    Exception? Failure { get; }

    Task WaitReady(CancellationToken token);
    Task<IControlChannel> Control(CancellationToken token);
    void Fail(Exception cause);
    bool SendVideo(Frame frame, bool fec);
    bool SendAudio(AudioPacket packet);
    bool SendPointer(Pointer pointer);
    void SendRecovery(Frame frame);
    void CancelRecovery();
}

internal delegate Task<ISessionConnection> ConnectSession(CancellationToken token);
