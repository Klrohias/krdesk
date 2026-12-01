using System.Buffers.Binary;
using System.IO;
using System.Net;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using KRDesk.Protocol;

namespace KRDesk.Transport;

// Stable v2 x64 ABI, msquic.h from Microsoft.Native.Quic.MsQuic.OpenSSL 2.5.12.
internal sealed unsafe class MsQuic
{
    [StructLayout(LayoutKind.Sequential)]
    internal struct Buffer { internal uint Length; internal byte* Data; }
    [StructLayout(LayoutKind.Sequential)]
    private struct RegistrationConfig { internal byte* Name; internal uint Profile; }
    [StructLayout(LayoutKind.Explicit, Size = 144)]
    private struct QuicSettings
    {
        [FieldOffset(0)] internal ulong Set;
        [FieldOffset(16)] internal ulong HandshakeIdle;
        [FieldOffset(24)] internal ulong Idle;
        [FieldOffset(56)] internal uint ConnectionWindow;
        [FieldOffset(94)] internal ushort PeerBidi;
        [FieldOffset(96)] internal ushort PeerUni;
        [FieldOffset(106)] internal byte FeatureBits;
        [FieldOffset(128)] internal uint BidiLocalWindow;
        [FieldOffset(132)] internal uint BidiRemoteWindow;
        [FieldOffset(136)] internal uint UniWindow;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct Credentials
    {
        internal uint Type, Flags;
        internal nint Certificate, Principal, Reserved, AsyncHandler;
        internal uint Ciphers;
        internal nint CaFile;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct Pkcs12 { internal byte* Data; internal uint Length; internal byte* Password; }

    [StructLayout(LayoutKind.Explicit)]
    internal struct Event
    {
        [FieldOffset(0)] internal int Type;
        [FieldOffset(8)] internal int Status;
        [FieldOffset(8)] internal byte Flag;
        [FieldOffset(8)] internal nint First;
        [FieldOffset(16)] internal nint Second;
        [FieldOffset(16)] internal ulong StreamLength;
        [FieldOffset(16)] internal int Int;
        [FieldOffset(10)] internal ushort DatagramLimit;
        [FieldOffset(24)] internal Buffer* StreamBuffers;
        [FieldOffset(32)] internal uint StreamCount;
        [FieldOffset(36)] internal uint StreamFlags;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Api
    {
        internal nint SetContext, GetContext;
        internal delegate* unmanaged<nint, nint, nint, void> SetCallback;
        internal delegate* unmanaged<nint, uint, uint, void*, int> SetParam;
        internal delegate* unmanaged<nint, uint, uint*, void*, int> GetParam;
        internal delegate* unmanaged<RegistrationConfig*, nint*, int> RegistrationOpen;
        internal nint RegistrationClose, RegistrationShutdown;
        internal delegate* unmanaged<nint, Buffer*, uint, QuicSettings*, uint, nint, nint*, int> ConfigurationOpen;
        internal delegate* unmanaged<nint, void> ConfigurationClose;
        internal delegate* unmanaged<nint, Credentials*, int> ConfigurationLoadCredential;
        internal delegate* unmanaged<nint, nint, nint, nint*, int> ListenerOpen;
        internal delegate* unmanaged<nint, void> ListenerClose;
        internal delegate* unmanaged<nint, Buffer*, uint, byte*, int> ListenerStart;
        internal nint ListenerStop;
        internal delegate* unmanaged<nint, nint, nint, nint*, int> ConnectionOpen;
        internal delegate* unmanaged<nint, void> ConnectionClose;
        internal delegate* unmanaged<nint, uint, ulong, void> ConnectionShutdown;
        internal delegate* unmanaged<nint, nint, ushort, byte*, ushort, int> ConnectionStart;
        internal delegate* unmanaged<nint, nint, int> ConnectionSetConfiguration;
        internal nint ConnectionSendResumptionTicket;
        internal delegate* unmanaged<nint, uint, nint, nint, nint*, int> StreamOpen;
        internal delegate* unmanaged<nint, void> StreamClose;
        internal delegate* unmanaged<nint, uint, int> StreamStart;
        internal delegate* unmanaged<nint, uint, ulong, int> StreamShutdown;
        internal delegate* unmanaged<nint, Buffer*, uint, uint, nint, int> StreamSend;
        internal nint StreamReceiveComplete, StreamReceiveSetEnabled;
        internal delegate* unmanaged<nint, Buffer*, uint, uint, nint, int> DatagramSend;
    }

    private static readonly Lazy<MsQuic> instance = new(() => new MsQuic());
    internal static MsQuic Shared => instance.Value;
    internal const int Abort = unchecked((int)0x80004004);
    internal const int InvalidParameter = unchecked((int)0x80070057);
    private readonly Api* api;
    private readonly nint registration;
    internal nint ClientConfiguration { get; }

    private MsQuic()
    {
        var library = NativeLibrary.Load(Path.Combine(AppContext.BaseDirectory, "krdesk-msquic.dll"));
        var open = (delegate* unmanaged<uint, Api**, int>)NativeLibrary.GetExport(library, "MsQuicOpenVersion");
        Api* table = null;
        Check(open(2, &table), "加载 MsQuic");
        api = table;
        fixed (byte* name = "krdesk\0"u8)
        {
            var config = new RegistrationConfig { Name = name };
            nint handle = 0;
            Check(api->RegistrationOpen(&config, &handle), "初始化 MsQuic");
            registration = handle;
        }
        ClientConfiguration = Configuration(null);
    }

    internal nint Configuration(X509Certificate2? certificate)
    {
        var settings = new QuicSettings
        {
            Set = (1UL << 1) | (1UL << 2) | (1UL << 8) | (1UL << 18) | (1UL << 19) | (1UL << 27) |
                (1UL << 35) | (1UL << 36) | (1UL << 37),
            HandshakeIdle = 10_000, Idle = 10_000, ConnectionWindow = 8 * 1024 * 1024,
            PeerBidi = 2, PeerUni = 4,
            FeatureBits = 1 << 3, BidiLocalWindow = 128 * 1024, BidiRemoteWindow = 128 * 1024,
            UniWindow = 4 * 1024 * 1024
        };
        nint handle = 0;
        fixed (byte* alpn = Wire.Preface)
        {
            var buffer = new Buffer { Length = (uint)Wire.Preface.Length, Data = alpn };
            Check(api->ConfigurationOpen(registration, &buffer, 1, &settings, (uint)sizeof(QuicSettings), 0, &handle), "配置 QUIC");
        }
        try
        {
            if (certificate is null)
            {
                // The certificate callback rejects unknown pins. TLS still verifies possession of the pinned key.
                var credentials = new Credentials { Flags = 0x1 | 0x4 | 0x10 | 0x4000 };
                Check(api->ConfigurationLoadCredential(handle, &credentials), "配置证书核验");
            }
            else
            {
                var bytes = certificate.Export(X509ContentType.Pkcs12, "");
                try
                {
                    fixed (byte* data = bytes, password = "\0"u8)
                    {
                        var certificateData = new Pkcs12 { Data = data, Length = (uint)bytes.Length, Password = password };
                        var credentials = new Credentials { Type = 6, Certificate = (nint)(&certificateData) };
                        Check(api->ConfigurationLoadCredential(handle, &credentials), "加载本机证书");
                    }
                }
                finally { CryptographicOperations.ZeroMemory(bytes); }
            }
            return handle;
        }
        catch { api->ConfigurationClose(handle); throw; }
    }

    internal void CloseConfiguration(nint handle) => api->ConfigurationClose(handle);
    internal nint Listen(nint callback, nint context, ushort port, IPAddress? address)
    {
        nint listener = 0;
        Check(api->ListenerOpen(registration, callback, context, &listener), "创建监听器");
        try
        {
            Span<byte> socket = stackalloc byte[28];
            socket.Clear();
            BinaryPrimitives.WriteUInt16BigEndian(socket[2..], port);
            if (address is not null)
            {
                var ipv4 = address.AddressFamily == System.Net.Sockets.AddressFamily.InterNetwork;
                BinaryPrimitives.WriteUInt16LittleEndian(socket, ipv4 ? (ushort)2 : (ushort)23);
                address.GetAddressBytes().CopyTo(socket[(ipv4 ? 4 : 8)..]);
                if (!ipv4) BinaryPrimitives.WriteUInt32LittleEndian(socket[24..], (uint)address.ScopeId);
            }
            fixed (byte* alpn = Wire.Preface, addr = socket)
            {
                var buffer = new Buffer { Length = (uint)Wire.Preface.Length, Data = alpn };
                Check(api->ListenerStart(listener, &buffer, 1, addr), "监听 UDP 端口");
            }
            return listener;
        }
        catch { api->ListenerClose(listener); throw; }
    }

    internal ushort LocalPort(nint listener)
    {
        byte* socket = stackalloc byte[28];
        uint size = 28;
        Check(api->GetParam(listener, 0x04000000, &size, socket), "读取 UDP 端口");
        return BinaryPrimitives.ReadUInt16BigEndian(new ReadOnlySpan<byte>(socket + 2, 2));
    }

    internal static string Address(nint pointer)
    {
        var bytes = new ReadOnlySpan<byte>((void*)pointer, 28);
        if (BinaryPrimitives.ReadUInt16LittleEndian(bytes) == 2) return new IPAddress(bytes.Slice(4, 4)).ToString();
        var address = new IPAddress(bytes.Slice(8, 16));
        return (address.IsIPv4MappedToIPv6 ? address.MapToIPv4() : address).ToString();
    }

    internal void CloseListener(nint listener) => api->ListenerClose(listener);

    internal nint Open(nint callback, nint context)
    {
        nint connection = 0;
        Check(api->ConnectionOpen(registration, callback, context, &connection), "创建 QUIC 连接");
        return connection;
    }

    internal void Start(nint connection, Endpoint endpoint)
    {
        var name = System.Text.Encoding.UTF8.GetBytes(endpoint.Host + '\0');
        fixed (byte* host = name) Check(api->ConnectionStart(connection, ClientConfiguration, 0, host, endpoint.Port), "连接远程设备");
    }

    internal int Accept(nint connection, nint configuration) => api->ConnectionSetConfiguration(connection, configuration);
    internal bool CanSendDatagrams(nint connection)
    {
        byte enabled = 0;
        uint size = sizeof(byte);
        const uint sendEnabled = 0x0500000E; // QUIC_PARAM_CONN_DATAGRAM_SEND_ENABLED
        Check(api->GetParam(connection, sendEnabled, &size, &enabled), "读取 QUIC DATAGRAM 协商状态");
        return enabled != 0;
    }

    internal void SetCallback(nint handle, nint callback, nint context) => api->SetCallback(handle, callback, context);
    internal void CloseConnection(nint connection) => api->ConnectionClose(connection);
    internal void Shutdown(nint connection) => api->ConnectionShutdown(connection, 0, 0);

    internal nint OpenStream(nint connection, nint callback, nint context, bool uni)
    {
        nint stream = 0;
        Check(api->StreamOpen(connection, uni ? 1u : 0, callback, context, &stream), "创建 QUIC 流");
        return stream;
    }

    internal void Prioritize(nint stream)
    {
        ushort priority = 0xffff;
        Check(api->SetParam(stream, 0x08000003, 2, &priority), "设置控制流优先级");
    }

    internal int StartStream(nint stream) => api->StreamStart(stream, 4);
    internal void AbortStream(nint stream) => _ = api->StreamShutdown(stream, 6, 0);
    internal void FinishStream(nint stream) => _ = api->StreamShutdown(stream, 1, 0);
    internal void CloseStream(nint stream) => api->StreamClose(stream);
    internal int StreamSend(nint stream, Buffer* buffer, bool fin) => api->StreamSend(stream, buffer, 1, fin ? 4u : 0, (nint)buffer);
    internal int Datagram(nint connection, Buffer* buffer, bool priority) => api->DatagramSend(connection, buffer, 1, priority ? 8u : 0, (nint)buffer);

    internal static Buffer* Allocate(ReadOnlySpan<byte> data)
    {
        var buffer = (Buffer*)NativeMemory.Alloc((nuint)(sizeof(Buffer) + data.Length));
        buffer->Length = (uint)data.Length;
        buffer->Data = (byte*)(buffer + 1);
        data.CopyTo(new Span<byte>(buffer->Data, data.Length));
        return buffer;
    }

    internal static void Free(nint buffer)
    {
        if (buffer == 0) return;
        var block = (Buffer*)buffer;
        CryptographicOperations.ZeroMemory(new Span<byte>(block->Data, (int)block->Length));
        NativeMemory.Free(block);
    }

    internal static void Check(int status, string operation)
    {
        if (status < 0) throw new IOException($"{operation}失败 (0x{status:X8})。");
    }
}
