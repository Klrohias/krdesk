use std::{
    fs,
    io::{ErrorKind, Write},
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use anyhow::{Context, Result, anyhow, ensure};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use quinn::crypto::rustls::{QuicClientConfig, QuicServerConfig};
use rustls::{
    DigitallySignedStruct, SignatureScheme,
    client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    crypto::{WebPkiSupportedAlgorithms, ring, verify_tls12_signature, verify_tls13_signature},
    pki_types::{CertificateDer, PrivatePkcs8KeyDer, ServerName, UnixTime},
};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;
use x509_parser::prelude::{FromDer, X509Certificate};

use crate::wire::{MAX_FRAME, PREFACE};

pub const HANDSHAKE: Duration = Duration::from_secs(8);

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Pin([u8; 32]);

impl Pin {
    fn from_certificate(der: &[u8]) -> Result<Self> {
        let (remaining, cert) =
            X509Certificate::from_der(der).map_err(|e| anyhow!("证书解析失败: {e}"))?;
        ensure!(remaining.is_empty(), "证书中存在多余数据");
        let key = cert.public_key();
        ensure!(
            key.algorithm.algorithm.to_id_string() == "1.2.840.10045.2.1"
                && key
                    .algorithm
                    .parameters
                    .as_ref()
                    .and_then(|p| p.as_oid().ok())
                    .is_some_and(|oid| oid.to_id_string() == "1.2.840.10045.3.1.7"),
            "主机证书需要使用 P-256"
        );
        Ok(Self(Sha256::digest(key.raw).into()))
    }

    pub fn display(self) -> String {
        self.0
            .iter()
            .map(|byte| format!("{byte:02X}"))
            .collect::<Vec<_>>()
            .join(":")
    }

    pub fn record(self) -> String {
        format!("krdesk:v1:{}", self.encoded())
    }

    pub fn encoded(self) -> String {
        URL_SAFE_NO_PAD.encode(self.0)
    }

    fn parse(value: &str) -> Result<Self> {
        let value = value
            .strip_prefix("krdesk:v1:")
            .context("设备指纹格式无效")?;
        Self::from_encoded(value)
    }

    pub fn from_encoded(value: &str) -> Result<Self> {
        Ok(Self(
            URL_SAFE_NO_PAD
                .decode(value)?
                .try_into()
                .map_err(|_| anyhow!("设备指纹长度无效"))?,
        ))
    }
}

pub struct Store(PathBuf);

impl Store {
    pub fn at(directory: PathBuf) -> Self {
        Self(directory)
    }

    pub fn local() -> Result<Self> {
        Ok(Self(
            PathBuf::from(std::env::var_os("LOCALAPPDATA").context("无法找到本地应用数据目录")?)
                .join("com.klrotech.krdesk")
                .join("rust"),
        ))
    }

    pub fn directory(&self) -> &Path {
        &self.0
    }

    fn pin_path(&self, host: &str, port: u16) -> PathBuf {
        let digest = Sha256::digest(format!("{}:{port}", host.to_ascii_lowercase()));
        self.0.join("trust").join(URL_SAFE_NO_PAD.encode(digest))
    }

    pub fn pin(&self, host: &str, port: u16) -> Result<Option<Pin>> {
        match fs::read_to_string(self.pin_path(host, port)) {
            Ok(value) => Ok(Some(Pin::parse(&value)?)),
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    pub fn remember(&self, host: &str, port: u16, pin: Pin) -> Result<()> {
        let path = self.pin_path(host, port);
        fs::create_dir_all(path.parent().context("无法找到信任目录")?)?;
        if !write_new(&path, pin.record().as_bytes())? {
            ensure!(
                self.pin(host, port)? == Some(pin),
                "此地址已保存另一个设备指纹"
            );
        }
        Ok(())
    }

    pub fn forget(&self, host: &str, port: u16) -> Result<()> {
        match fs::remove_file(self.pin_path(host, port)) {
            Ok(()) => Ok(()),
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(()),
            Err(error) => Err(error.into()),
        }
    }

    pub fn identity(&self) -> Result<Identity> {
        Identity::new(self.identity_key()?)
    }

    pub fn identity_key(&self) -> Result<Vec<u8>> {
        fs::create_dir_all(&self.0)?;
        let path = self.0.join("host-p256.pk8");
        let private = match fs::read(&path) {
            Ok(private) => private,
            Err(error) if error.kind() == ErrorKind::NotFound => {
                let key = rcgen::KeyPair::generate_for(&rcgen::PKCS_ECDSA_P256_SHA256)?;
                let private = key.serialize_der();
                if write_new(&path, &private)? {
                    private
                } else {
                    fs::read(path)?
                }
            }
            Err(error) => return Err(error.into()),
        };
        Ok(private)
    }
}

fn write_new(path: &Path, bytes: &[u8]) -> Result<bool> {
    let parent = path.parent().context("无法找到设备数据目录")?;
    let mut file = tempfile::NamedTempFile::new_in(parent)?;
    file.write_all(bytes)?;
    file.as_file().sync_all()?;
    match file.persist_noclobber(path) {
        Ok(_) => Ok(true),
        Err(error) if error.error.kind() == ErrorKind::AlreadyExists => Ok(false),
        Err(error) => Err(error.error.into()),
    }
}

pub struct Identity {
    pub pin: Pin,
    certificate: CertificateDer<'static>,
    private: PrivatePkcs8KeyDer<'static>,
}

impl Identity {
    pub fn temporary() -> Result<Self> {
        Self::new(rcgen::KeyPair::generate_for(&rcgen::PKCS_ECDSA_P256_SHA256)?.serialize_der())
    }

    pub fn new(private: Vec<u8>) -> Result<Self> {
        let private = PrivatePkcs8KeyDer::from(private);
        let key =
            rcgen::KeyPair::from_pkcs8_der_and_sign_algo(&private, &rcgen::PKCS_ECDSA_P256_SHA256)?;
        let certificate = rcgen::CertificateParams::new(vec!["krdesk.local".into()])?
            .self_signed(&key)?
            .der()
            .clone();
        Ok(Self {
            pin: Pin::from_certificate(&certificate)?,
            certificate,
            private,
        })
    }

    pub fn listen(&self, addr: SocketAddr) -> Result<quinn::Endpoint> {
        let server = self.server_config(false)?;
        let socket = socket2::Socket::new(
            socket2::Domain::for_address(addr),
            socket2::Type::DGRAM,
            Some(socket2::Protocol::UDP),
        )?;
        if addr.is_ipv6() && addr.ip().is_unspecified() {
            socket.set_only_v6(false)?;
        }
        let _ = socket.set_recv_buffer_size(1024 * 1024);
        let _ = socket.set_send_buffer_size(512 * 1024);
        socket.bind(&addr.into())?;
        Ok(quinn::Endpoint::new(
            quinn::EndpointConfig::default(),
            Some(server),
            socket.into(),
            Arc::new(quinn::TokioRuntime),
        )?)
    }

    pub async fn accept_cloud(
        &self,
        socket: Arc<dyn quinn::AsyncUdpSocket>,
    ) -> Result<(quinn::Endpoint, quinn::Connection)> {
        let endpoint = quinn::Endpoint::new_with_abstract_socket(
            cloud_endpoint_config()?,
            Some(self.server_config(true)?),
            socket,
            Arc::new(quinn::TokioRuntime),
        )?;
        // The socket already admits packets from only the authenticated nominated address.
        let connection = endpoint.accept().await.context("P2P 监听已关闭")?.await?;
        endpoint.set_server_config(None);
        Ok((endpoint, connection))
    }

    fn server_config(&self, p2p: bool) -> Result<quinn::ServerConfig> {
        let mut tls =
            rustls::ServerConfig::builder_with_provider(Arc::new(ring::default_provider()))
                .with_protocol_versions(&[&rustls::version::TLS13])?
                .with_no_client_auth()
                .with_single_cert(
                    vec![self.certificate.clone()],
                    self.private.clone_key().into(),
                )?;
        tls.alpn_protocols = vec![PREFACE.to_vec()];
        tls.send_tls13_tickets = 0;
        let mut server =
            quinn::ServerConfig::with_crypto(Arc::new(QuicServerConfig::try_from(tls)?));
        server.transport_config(Arc::new(transport(true, p2p)));
        if p2p {
            server.migration(false);
        }
        Ok(server)
    }
}

#[derive(Debug)]
struct VerifyPin {
    pin: Option<Pin>,
    algorithms: WebPkiSupportedAlgorithms,
}

impl ServerCertVerifier for VerifyPin {
    fn verify_server_cert(
        &self,
        cert: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let actual =
            Pin::from_certificate(cert).map_err(|e| rustls::Error::General(e.to_string()))?;
        if self
            .pin
            .is_some_and(|pin| !bool::from(pin.0.ct_eq(&actual.0)))
        {
            return Err(rustls::Error::General(
                "远端设备指纹已变化，请核对后忘记设备".into(),
            ));
        }
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        signature: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls12_signature(message, cert, signature, &self.algorithms)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        signature: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls13_signature(message, cert, signature, &self.algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![SignatureScheme::ECDSA_NISTP256_SHA256]
    }
}

fn transport(server: bool, p2p: bool) -> quinn::TransportConfig {
    let mut config = quinn::TransportConfig::default();
    config.max_concurrent_bidi_streams(u32::from(server).into());
    config.max_concurrent_uni_streams(if server { 0u32 } else { 2u32 }.into());
    config.stream_receive_window(((MAX_FRAME + 21) as u32).into());
    config.receive_window((5 * 1024 * 1024u32).into());
    config.datagram_receive_buffer_size(Some(if server { 64 * 1024 } else { 512 * 1024 }));
    config.datagram_send_buffer_size(if server { 192 * 1024 } else { 16 * 1024 });
    config.max_idle_timeout(Some(
        Duration::from_secs(10)
            .try_into()
            .expect("valid idle timeout"),
    ));
    if p2p {
        // The reference clients forward datagrams over a 1200-byte UDP path.
        config.initial_mtu(1200).mtu_discovery_config(None);
    }
    config
}

pub struct Peer {
    pub connection: quinn::Connection,
    pub pin: Pin,
    endpoint: quinn::Endpoint,
}

impl Drop for Peer {
    fn drop(&mut self) {
        self.endpoint.close(0u32.into(), b"finished");
    }
}

pub async fn dial(host: &str, port: u16, pin: Option<Pin>) -> Result<Peer> {
    let config = client_config(pin, false)?;
    let mut error = anyhow!("地址没有可连接的 IP");
    let addresses =
        tokio::time::timeout(HANDSHAKE, tokio::net::lookup_host((host, port))).await??;
    for addr in addresses.take(8) {
        let result =
            tokio::time::timeout(Duration::from_secs(3), dial_address(addr, config.clone())).await;
        match result {
            Ok(Ok(peer)) => return Ok(peer),
            Ok(Err(failure)) => {
                if failure
                    .downcast_ref::<quinn::ConnectionError>()
                    .is_some_and(|e| matches!(e, quinn::ConnectionError::TransportError(_)))
                {
                    return Err(failure);
                }
                error = failure;
            }
            Err(_) => error = anyhow!("与 {addr} 的 UDP/QUIC 握手超时"),
        }
    }
    Err(error)
}

#[derive(Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct LoopbackCheck {
    pub port: u16,
    pub ipv4: bool,
    pub ipv6: Option<bool>,
    #[serde(default)]
    pub raw_ipv4: Option<bool>,
    #[serde(default)]
    pub raw_ipv6: Option<bool>,
}

pub async fn check_loopback(bound: SocketAddr, pin: Pin) -> LoopbackCheck {
    let port = bound.port();
    let ((ipv4, raw_ipv4), ipv6) =
        tokio::join!(check_family(Ipv4Addr::LOCALHOST.into(), port, pin), async {
            if bound.is_ipv6() {
                Some(check_family(Ipv6Addr::LOCALHOST.into(), port, pin).await)
            } else {
                None
            }
        });
    LoopbackCheck {
        port,
        ipv4,
        ipv6: ipv6.map(|(quic, _)| quic),
        raw_ipv4,
        raw_ipv6: ipv6.and_then(|(_, raw)| raw),
    }
}

async fn check_family(ip: IpAddr, port: u16, pin: Pin) -> (bool, Option<bool>) {
    if dial(&ip.to_string(), port, Some(pin)).await.is_ok() {
        return (true, None);
    }
    let echo = tokio::time::timeout(Duration::from_secs(1), raw_udp_loopback(ip))
        .await
        .is_ok_and(|result| result.is_ok());
    (false, Some(echo))
}

async fn raw_udp_loopback(ip: IpAddr) -> Result<()> {
    let receiver = tokio::net::UdpSocket::bind((ip, 0)).await?;
    let sender = tokio::net::UdpSocket::bind((ip, 0)).await?;
    let receiver_address = receiver.local_addr()?;
    let sender_address = sender.local_addr()?;
    let probe = b"krdesk-udp-check";
    let mut buffer = [0; 32];
    sender.send_to(probe, receiver_address).await?;
    let (len, origin) = receiver.recv_from(&mut buffer).await?;
    ensure!(
        origin == sender_address && &buffer[..len] == probe,
        "UDP 回环探测数据不匹配"
    );
    receiver.send_to(probe, sender_address).await?;
    let (len, origin) = sender.recv_from(&mut buffer).await?;
    ensure!(
        origin == receiver_address && &buffer[..len] == probe,
        "UDP 回环应答不匹配"
    );
    Ok(())
}

fn client_config(pin: Option<Pin>, p2p: bool) -> Result<quinn::ClientConfig> {
    let provider = ring::default_provider();
    let verifier = Arc::new(VerifyPin {
        pin,
        algorithms: provider.signature_verification_algorithms,
    });
    let mut tls = rustls::ClientConfig::builder_with_provider(Arc::new(provider))
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_no_client_auth();
    tls.alpn_protocols = vec![PREFACE.to_vec()];
    let mut config = quinn::ClientConfig::new(Arc::new(QuicClientConfig::try_from(tls)?));
    config.transport_config(Arc::new(transport(false, p2p)));

    Ok(config)
}

pub async fn dial_cloud(
    socket: Arc<dyn quinn::AsyncUdpSocket>,
    addr: SocketAddr,
    pin: Pin,
) -> Result<Peer> {
    let endpoint = quinn::Endpoint::new_with_abstract_socket(
        cloud_endpoint_config()?,
        None,
        socket,
        Arc::new(quinn::TokioRuntime),
    )?;
    connect(endpoint, addr, client_config(Some(pin), true)?).await
}

fn cloud_endpoint_config() -> Result<quinn::EndpointConfig> {
    let mut config = quinn::EndpointConfig::default();
    config.max_udp_payload_size(1200)?;
    Ok(config)
}

async fn dial_address(addr: SocketAddr, config: quinn::ClientConfig) -> Result<Peer> {
    let local = if addr.is_ipv4() {
        SocketAddr::from((Ipv4Addr::UNSPECIFIED, 0))
    } else {
        SocketAddr::from((Ipv6Addr::UNSPECIFIED, 0))
    };
    let endpoint = quinn::Endpoint::client(local)?;
    connect(endpoint, addr, config).await
}

async fn connect(
    mut endpoint: quinn::Endpoint,
    addr: SocketAddr,
    config: quinn::ClientConfig,
) -> Result<Peer> {
    endpoint.set_default_client_config(config);
    let connection = endpoint.connect(addr, "krdesk.local")?.await?;
    ensure!(
        connection.max_datagram_size().is_some(),
        "远端不支持 QUIC DATAGRAM"
    );
    let identity = connection.peer_identity().context("远端未提供设备证书")?;
    let chain = identity
        .downcast::<Vec<CertificateDer<'static>>>()
        .map_err(|_| anyhow!("远端证书格式无效"))?;
    let pin = Pin::from_certificate(chain.first().context("远端未提供设备证书")?)?;
    Ok(Peer {
        connection,
        pin,
        endpoint,
    })
}

pub async fn finish(stream: &mut quinn::SendStream) {
    if stream.finish().is_ok() {
        let _ = tokio::time::timeout(Duration::from_millis(400), stream.stopped()).await;
    }
}

#[cfg(test)]
mod tests {
    use std::{
        collections::HashMap,
        io::{self, IoSliceMut},
        pin::Pin as Pinned,
        sync::Mutex,
        task::{Context, Poll},
    };

    use super::*;
    use crate::wire::{self, Control, Frame, pb};
    use bytes::Bytes;
    use quinn::{
        AsyncUdpSocket, UdpPoller,
        udp::{RecvMeta, Transmit},
    };
    use tokio::sync::mpsc;

    fn test_identity() -> Identity {
        Identity::new(rcgen::KeyPair::generate().unwrap().serialize_der()).unwrap()
    }

    #[tokio::test]
    async fn pinned_quic_datagrams_and_recovery_credit() {
        exercise(true).await;
    }

    #[tokio::test]
    #[ignore = "requires working Windows loopback UDP"]
    async fn windows_dual_stack_udp() {
        exercise(false).await;
    }

    async fn exercise(in_memory: bool) {
        let identity = test_identity();
        let network = Arc::new(Mutex::new(HashMap::new()));
        let (address, server) = if in_memory {
            let address = "127.0.0.1:47321".parse().unwrap();
            (
                address,
                memory_endpoint(
                    &network,
                    address,
                    Some(identity.server_config(false).unwrap()),
                ),
            )
        } else {
            let server = identity.listen("[::]:0".parse().unwrap()).unwrap();
            (
                SocketAddr::from((Ipv4Addr::LOCALHOST, server.local_addr().unwrap().port())),
                server,
            )
        };
        let dial_test = |client_port, pin| {
            let network = network.clone();
            async move {
                let config = client_config(pin, false).unwrap();
                time_limit(async {
                    if in_memory {
                        let client = memory_endpoint(
                            &network,
                            SocketAddr::from((Ipv4Addr::LOCALHOST, client_port)),
                            None,
                        );
                        connect(client, address, config).await
                    } else {
                        dial_address(address, config).await
                    }
                })
                .await
            }
        };
        let (peer, probe) = tokio::join!(dial_test(50001, None), async {
            server.accept().await.unwrap().await
        });
        let peer = peer.unwrap();
        let probe = probe.unwrap();
        assert_eq!(peer.pin, identity.pin);
        assert_eq!(Pin::parse(&peer.pin.record()).unwrap(), identity.pin);
        drop(peer);
        assert!(probe.accept_bi().await.is_err());
        let (wrong, attempted) = tokio::join!(dial_test(50002, Some(test_identity().pin)), async {
            server.accept().await.unwrap().await
        });
        assert!(wrong.is_err());
        assert!(attempted.is_err());

        let client = async {
            let peer = dial_test(50003, Some(identity.pin)).await.unwrap();
            let (mut send, recv) = peer.connection.open_bi().await.unwrap();
            send.write_all(PREFACE).await.unwrap();
            wire::send(&mut send, pb::ControlType::Hello, &pb::Hello::default())
                .await
                .unwrap();
            let mut recv = Control::new(recv);
            assert_eq!(
                recv.required().await.unwrap().kind,
                pb::ControlType::Welcome
            );
            for sequence in 0..12 {
                let frame = Frame::read_recovery(peer.connection.accept_uni().await.unwrap())
                    .await
                    .unwrap();
                assert_eq!(frame.reference.sequence, sequence);
                wire::send(&mut send, pb::ControlType::KeyframeAck, &frame.reference)
                    .await
                    .unwrap();
            }
            assert_eq!(
                peer.connection.read_datagram().await.unwrap(),
                Bytes::from_static(b"test")
            );
            finish(&mut send).await;
        };
        let host = async {
            let peer = server.accept().await.unwrap().await.unwrap();
            let (mut send, mut recv) = peer.accept_bi().await.unwrap();
            let mut preface = [0; 8];
            recv.read_exact(&mut preface).await.unwrap();
            assert_eq!(&preface, PREFACE);
            let mut recv = Control::new(recv);
            assert_eq!(recv.required().await.unwrap().kind, pb::ControlType::Hello);
            wire::send(&mut send, pb::ControlType::Welcome, &pb::Welcome::default())
                .await
                .unwrap();
            for sequence in 0..12 {
                let frame = Frame {
                    reference: pb::FrameRef {
                        generation: 1,
                        sequence,
                    },
                    pts: 0,
                    key: true,
                    bytes: Bytes::from(vec![0; 192 * 1024]),
                };
                frame.send_recovery(&peer).await.unwrap();
                assert_eq!(
                    recv.required()
                        .await
                        .unwrap()
                        .decode::<pb::FrameRef>()
                        .unwrap(),
                    frame.reference
                );
            }
            peer.send_datagram(Bytes::from_static(b"test")).unwrap();
            assert!(recv.next().await.unwrap().is_none());
        };
        tokio::time::timeout(HANDSHAKE, async {
            tokio::join!(client, host);
        })
        .await
        .unwrap();
    }

    async fn time_limit<T>(work: impl Future<Output = Result<T>>) -> Result<T> {
        tokio::time::timeout(HANDSHAKE, work).await?
    }

    type Packet = (SocketAddr, Bytes);
    type MemoryNetwork = Arc<Mutex<HashMap<SocketAddr, mpsc::UnboundedSender<Packet>>>>;

    #[derive(Debug)]
    struct MemorySocket {
        address: SocketAddr,
        network: MemoryNetwork,
        incoming: Mutex<mpsc::UnboundedReceiver<Packet>>,
    }

    fn memory_endpoint(
        network: &MemoryNetwork,
        address: SocketAddr,
        server: Option<quinn::ServerConfig>,
    ) -> quinn::Endpoint {
        let (send, incoming) = mpsc::unbounded_channel();
        network.lock().unwrap().insert(address, send);
        let socket = MemorySocket {
            address,
            network: network.clone(),
            incoming: Mutex::new(incoming),
        };
        quinn::Endpoint::new_with_abstract_socket(
            quinn::EndpointConfig::default(),
            server,
            Arc::new(socket),
            Arc::new(quinn::TokioRuntime),
        )
        .unwrap()
    }

    #[derive(Debug)]
    struct MemoryWritable;

    impl UdpPoller for MemoryWritable {
        fn poll_writable(self: Pinned<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
            Poll::Ready(Ok(()))
        }
    }

    impl AsyncUdpSocket for MemorySocket {
        fn create_io_poller(self: Arc<Self>) -> Pinned<Box<dyn UdpPoller>> {
            Box::pin(MemoryWritable)
        }

        fn try_send(&self, packet: &Transmit<'_>) -> io::Result<()> {
            if let Some(destination) = self.network.lock().unwrap().get(&packet.destination) {
                let _ = destination.send((self.address, Bytes::copy_from_slice(packet.contents)));
            }
            Ok(())
        }

        fn poll_recv(
            &self,
            cx: &mut Context<'_>,
            buffers: &mut [IoSliceMut<'_>],
            metadata: &mut [RecvMeta],
        ) -> Poll<io::Result<usize>> {
            let Some((address, bytes)) =
                std::task::ready!(self.incoming.lock().unwrap().poll_recv(cx))
            else {
                return Poll::Pending;
            };
            buffers[0][..bytes.len()].copy_from_slice(&bytes);
            metadata[0] = RecvMeta {
                addr: address,
                len: bytes.len(),
                stride: bytes.len(),
                ecn: None,
                dst_ip: None,
            };
            Poll::Ready(Ok(1))
        }

        fn local_addr(&self) -> io::Result<SocketAddr> {
            Ok(self.address)
        }
    }
}
