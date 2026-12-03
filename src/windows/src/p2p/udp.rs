use std::{
    io::{self, IoSliceMut},
    net::{Ipv4Addr, SocketAddr, SocketAddrV4},
    os::windows::io::AsRawSocket,
    pin::Pin,
    sync::Arc,
    task::{Context, Poll, ready},
    time::Duration,
};

use anyhow::{Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use quinn::{
    AsyncUdpSocket, Runtime, TokioRuntime, UdpPoller,
    udp::{RecvMeta, Transmit},
};
use ring::hmac;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio::{
    net::UdpSocket,
    time::{self, Instant, MissedTickBehavior},
};
use uuid::Uuid;
use windows::Win32::{
    Foundation::{ERROR_BUFFER_OVERFLOW, NO_ERROR},
    NetworkManagement::{IpHelper::*, Ndis::IfOperStatusUp},
    Networking::WinSock::{
        AF_INET, SIO_UDP_CONNRESET, SOCKADDR_IN, SOCKET, SOCKET_ERROR, WSAGetLastError, WSAIoctl,
    },
};

use crate::wire::pb;

const MAGIC: &[u8; 4] = b"KRP1";
const STUN_COOKIE: [u8; 4] = [0x21, 0x12, 0xa4, 0x42];

#[derive(Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
pub struct Candidate {
    host: Ipv4Addr,
    port: u16,
}

impl Candidate {
    fn new(address: SocketAddr) -> Option<Self> {
        let SocketAddr::V4(address) = address else {
            return None;
        };
        Some(Self {
            host: *address.ip(),
            port: address.port(),
        })
    }

    fn address(self) -> SocketAddr {
        SocketAddrV4::new(self.host, self.port).into()
    }

    fn usable(self, allow_loopback: bool) -> bool {
        let first = self.host.octets()[0];
        self.port != 0
            && (1..224).contains(&first)
            && !self.host.is_link_local()
            && (allow_loopback || !self.host.is_loopback())
    }
}

pub fn bind() -> Result<UdpSocket> {
    let socket = socket2::Socket::new(
        socket2::Domain::IPV4,
        socket2::Type::DGRAM,
        Some(socket2::Protocol::UDP),
    )?;
    socket.set_nonblocking(true)?;
    let _ = socket.set_recv_buffer_size(1024 * 1024);
    let _ = socket.set_send_buffer_size(512 * 1024);
    socket.bind(&SocketAddr::from((Ipv4Addr::UNSPECIFIED, 0)).into())?;
    // An unreachable candidate should not disrupt checks to the other candidates.
    let disabled = 0u32;
    let mut returned = 0;
    let result = unsafe {
        WSAIoctl(
            SOCKET(socket.as_raw_socket() as usize),
            SIO_UDP_CONNRESET,
            Some(std::ptr::from_ref(&disabled).cast()),
            size_of_val(&disabled) as u32,
            None,
            0,
            &mut returned,
            None,
            None,
        )
    };
    if result == SOCKET_ERROR {
        return Err(io::Error::from_raw_os_error(unsafe { WSAGetLastError().0 }).into());
    }
    Ok(UdpSocket::from_std(socket.into())?)
}

fn local_ipv4() -> Result<Vec<Ipv4Addr>> {
    let mut length = 15_360;
    let flags = GET_ADAPTERS_ADDRESSES_FLAGS(
        GAA_FLAG_SKIP_ANYCAST.0
            | GAA_FLAG_SKIP_MULTICAST.0
            | GAA_FLAG_SKIP_DNS_SERVER.0
            | GAA_FLAG_SKIP_FRIENDLY_NAME.0,
    );
    for _ in 0..3 {
        ensure!(length <= 1024 * 1024, "Windows 网络适配器列表过大");
        let mut storage = vec![0u64; (length as usize).div_ceil(size_of::<u64>())];
        let first = storage.as_mut_ptr().cast::<IP_ADAPTER_ADDRESSES_LH>();
        // Windows fills an aligned buffer with linked adapter and sockaddr records.
        let status = unsafe {
            GetAdaptersAddresses(u32::from(AF_INET.0), flags, None, Some(first), &mut length)
        };
        if status == ERROR_BUFFER_OVERFLOW.0 {
            continue;
        }
        if status != NO_ERROR.0 {
            return Err(io::Error::from_raw_os_error(status as i32).into());
        }
        let mut result = Vec::new();
        let mut adapter = first;
        unsafe {
            while let Some(current) = adapter.as_ref() {
                adapter = current.Next;
                if current.OperStatus != IfOperStatusUp {
                    continue;
                }
                let mut address = current.FirstUnicastAddress;
                while let Some(unicast) = address.as_ref() {
                    address = unicast.Next;
                    let socket = unicast.Address;
                    if socket.iSockaddrLength >= size_of::<SOCKADDR_IN>() as i32
                        && let Some(raw) = socket.lpSockaddr.as_ref()
                        && raw.sa_family == AF_INET
                    {
                        let ipv4 = &*socket.lpSockaddr.cast::<SOCKADDR_IN>();
                        result.push(Ipv4Addr::from(ipv4.sin_addr.S_un.S_addr.to_ne_bytes()));
                    }
                }
            }
        }
        return Ok(result);
    }
    bail!("Windows 网络适配器列表正在变化")
}

pub async fn gather(socket: &UdpSocket, stun: &[String], loopback: bool) -> Result<Vec<Candidate>> {
    let mut result = Vec::new();
    for url in stun.iter().take(2) {
        if let Some(candidate) = mapped_address(socket, url, loopback).await
            && !result.contains(&candidate)
        {
            result.push(candidate);
        }
    }
    let port = socket.local_addr()?.port();
    let addresses = tokio::task::spawn_blocking(local_ipv4)
        .await?
        .unwrap_or_default();
    for host in addresses
        .into_iter()
        .chain(loopback.then_some(Ipv4Addr::LOCALHOST))
    {
        let address = Candidate { host, port };
        if address.usable(loopback) && !result.contains(&address) {
            result.push(address);
        }
        if result.len() == 16 {
            break;
        }
    }
    ensure!(!result.is_empty(), "找不到可用于直连的 IPv4 地址");
    Ok(result)
}

async fn mapped_address(socket: &UdpSocket, url: &str, loopback: bool) -> Option<Candidate> {
    let url = url::Url::parse(&format!("udp://{}", url.strip_prefix("stun:")?)).ok()?;
    if !url.username().is_empty()
        || url.password().is_some()
        || !url.path().is_empty()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return None;
    }
    let host = url.host_str()?;
    let port = url.port().unwrap_or(3478);
    let target = time::timeout(
        Duration::from_secs(2),
        tokio::net::lookup_host((host, port)),
    )
    .await
    .ok()?
    .ok()?
    .find(|address| Candidate::new(*address).is_some_and(|candidate| candidate.usable(loopback)))?;
    let mut request = [0u8; 20];
    request[1] = 1;
    request[4..8].copy_from_slice(&STUN_COOKIE);
    let transaction = rand::random::<[u8; 12]>();
    request[8..].copy_from_slice(&transaction);
    let mut packet = vec![0; 65_536];
    for _ in 0..3 {
        let _ = socket.try_send_to(&request, target);
        let deadline = Instant::now() + Duration::from_millis(180);
        while let Ok(Ok((len, sender))) =
            time::timeout_at(deadline, socket.recv_from(&mut packet)).await
        {
            if sender == target
                && let Some(candidate) = parse_mapping(&packet[..len], transaction)
                && candidate.usable(loopback)
            {
                return Some(candidate);
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn checks_match_protocol_and_bind_proof_to_invitation() {
        let id = uuid::uuid!("4291c664-8378-4e2f-92ec-c5b02fd07c11");
        let offer = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
        let answer = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE";
        let checks = Checks::new(id, offer, answer);
        let auth = checks.authentication();
        assert_eq!(
            auth.cloud_proof,
            "uQ5y+jAVxlyaxM1T0iCueWTgFfHTU/L8Fa1E4YtAK/w="
        );
        assert!(checks.verify(&auth));
        assert!(!Checks::new(id, answer, offer).verify(&auth));
        assert!(!Checks::new(Uuid::new_v4(), offer, answer).verify(&auth));
        assert!(checks.valid(&checks.packet(2), 2));
        assert!(!checks.valid(&checks.packet(2), 3));
    }

    #[test]
    fn stun_mapping_requires_matching_transaction_and_valid_lengths() {
        let transaction = [3u8; 12];
        let response = [
            1, 1, 0, 12, 0x21, 0x12, 0xa4, 0x42, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 0, 0x20, 0, 8,
            0, 1, 0xe2, 0x42, 0xea, 0x12, 0xd5, 0x49,
        ];
        let candidate = parse_mapping(&response, transaction).unwrap();
        assert_eq!(candidate.address(), "203.0.113.11:50000".parse().unwrap());
        assert!(parse_mapping(&response, [4; 12]).is_none());
        assert!(parse_mapping(&response[..31], transaction).is_none());
    }

    #[tokio::test]
    #[ignore = "requires native Windows loopback UDP"]
    async fn nominated_windows_socket_carries_pinned_quic_and_replies_to_repeated_selection()
    -> Result<()> {
        use crate::transport::{self, Identity};
        let id = Uuid::new_v4();
        let viewer_checks = Checks::new(id, "offer", "answer");
        let host_checks = Checks::new(id, "offer", "answer");
        let viewer = bind()?;
        let host = bind()?;
        let host_candidate = Candidate {
            host: Ipv4Addr::LOCALHOST,
            port: host.local_addr()?.port(),
        };
        let viewer_candidate = Candidate {
            host: Ipv4Addr::LOCALHOST,
            port: viewer.local_addr()?.port(),
        };
        let identity = Identity::temporary()?;
        let pin = identity.pin;
        time::timeout(Duration::from_secs(12), async {
            let host_candidates = [host_candidate];
            let viewer_candidates = [viewer_candidate];
            let (host_remote, viewer_remote) = tokio::try_join!(
                host_checks.nominate(&host, &viewer_candidates, true, true),
                viewer_checks.nominate(&viewer, &host_candidates, false, true),
            )?;
            assert_eq!(host_remote, viewer_candidate.address());
            assert_eq!(viewer_remote, host_candidate.address());
            let host_socket = selected(host, host_remote, Some(&host_checks))?;
            let server = async { identity.accept_cloud(host_socket).await };
            let client = async {
                viewer
                    .send_to(&viewer_checks.packet(2), viewer_remote)
                    .await?;
                let mut ack = [0; 37];
                loop {
                    let (len, addr) = viewer.recv_from(&mut ack).await?;
                    if addr == viewer_remote && viewer_checks.valid(&ack[..len], 3) {
                        break;
                    }
                }
                transport::dial_cloud(selected(viewer, viewer_remote, None)?, viewer_remote, pin)
                    .await
            };
            let ((_endpoint, host), viewer) = tokio::try_join!(server, client)?;
            viewer
                .connection
                .send_datagram(bytes::Bytes::from_static(b"krdesk"))?;
            assert_eq!(host.read_datagram().await?.as_ref(), b"krdesk");
            Ok::<_, anyhow::Error>(())
        })
        .await??;
        Ok(())
    }
}

fn parse_mapping(packet: &[u8], transaction: [u8; 12]) -> Option<Candidate> {
    let [1, 1, high, low, 0x21, 0x12, 0xa4, 0x42, id @ ..] = packet.get(..20)? else {
        return None;
    };
    if id != transaction {
        return None;
    }
    let length = u16::from_be_bytes([*high, *low]) as usize;
    let mut attrs = packet.get(20..20 + length)?;
    let mut mapped = None;
    while let Some(&[kind_hi, kind_lo, len_hi, len_lo]) = attrs.get(..4) {
        let kind = u16::from_be_bytes([kind_hi, kind_lo]);
        let count = usize::from(u16::from_be_bytes([len_hi, len_lo]));
        let data = attrs.get(4..4 + count)?;
        attrs = attrs.get(4 + count.next_multiple_of(4)..)?;
        if let [0, 1, p0, p1, a, b, c, d] = *data {
            let port = u16::from_be_bytes([p0, p1]);
            let ip = u32::from_be_bytes([a, b, c, d]);
            match kind {
                0x20 => {
                    return Some(Candidate {
                        host: Ipv4Addr::from(ip ^ u32::from_be_bytes(STUN_COOKIE)),
                        port: port ^ 0x2112,
                    });
                }
                0x01 => {
                    mapped = Some(Candidate {
                        host: Ipv4Addr::from(ip),
                        port,
                    })
                }
                _ => {}
            }
        }
    }
    mapped
}

pub struct Checks {
    id: String,
    key: hmac::Key,
}

impl Checks {
    pub fn new(id: Uuid, offer: &str, answer: &str) -> Self {
        let key = Sha256::digest(format!("{offer}:{answer}"));
        Self {
            id: id.to_string(),
            key: hmac::Key::new(hmac::HMAC_SHA256, &key),
        }
    }

    fn input(&self, kind: u8) -> [u8; 37] {
        let mut input = [0; 37];
        input[..36].copy_from_slice(self.id.as_bytes());
        input[36] = kind;
        input
    }

    fn packet(&self, kind: u8) -> [u8; 37] {
        let mut packet = [0; 37];
        packet[..4].copy_from_slice(MAGIC);
        packet[4] = kind;
        packet[5..].copy_from_slice(hmac::sign(&self.key, &self.input(kind)).as_ref());
        packet
    }

    fn valid(&self, packet: &[u8], kind: u8) -> bool {
        packet.len() == 37
            && packet.starts_with(MAGIC)
            && packet[4] == kind
            && hmac::verify(&self.key, &self.input(kind), &packet[5..]).is_ok()
    }

    pub fn authentication(&self) -> pb::Authentication {
        pb::Authentication {
            code: String::new(),
            cloud_session: self.id.clone(),
            cloud_proof: STANDARD.encode(hmac::sign(&self.key, &self.input(4)).as_ref()),
        }
    }

    pub fn verify(&self, auth: &pb::Authentication) -> bool {
        let mut tag = [0; 32];
        auth.cloud_session == self.id
            && auth.cloud_proof.len() == 44
            && STANDARD
                .decode_slice(&auth.cloud_proof, &mut tag)
                .is_ok_and(|length| length == tag.len())
            && hmac::verify(&self.key, &self.input(4), &tag).is_ok()
    }

    pub async fn nominate(
        &self,
        socket: &UdpSocket,
        candidates: &[Candidate],
        host: bool,
        loopback: bool,
    ) -> Result<SocketAddr> {
        let candidates: Vec<_> = candidates
            .iter()
            .filter(|candidate| candidate.usable(loopback))
            .map(|candidate| candidate.address())
            .collect();
        ensure!(!candidates.is_empty(), "远程设备没有可用的 IPv4 候选地址");
        let probe = self.packet(u8::from(host));
        let select = self.packet(2);
        let selected_ack = self.packet(3);
        let mut selected = None;
        let mut interval = time::interval(Duration::from_millis(100));
        interval.set_missed_tick_behavior(MissedTickBehavior::Skip);
        let mut data = vec![0; 65_536];
        time::timeout(Duration::from_secs(10), async {
            loop {
                tokio::select! {
                    _ = interval.tick() => {
                        if let Some(address) = selected {
                            let _ = socket.try_send_to(&select, address);
                        } else {
                            for address in &candidates { let _ = socket.try_send_to(&probe, *address); }
                        }
                    }
                    result = socket.recv_from(&mut data) => {
                        let (len, sender) = result?;
                        if !Candidate::new(sender).is_some_and(|candidate| candidate.usable(loopback)) { continue; }
                        let packet = &data[..len];
                        if host {
                            if self.valid(packet, 0) { let _ = socket.try_send_to(&probe, sender); }
                            if self.valid(packet, 2) {
                                let _ = socket.try_send_to(&selected_ack, sender);
                                return Ok(sender);
                            }
                        } else if selected.is_none() && self.valid(packet, 1) {
                            selected = Some(sender);
                            let _ = socket.try_send_to(&select, sender);
                        } else if selected == Some(sender) && self.valid(packet, 3) {
                            return Ok(sender);
                        }
                    }
                }
            }
        }).await.map_err(|_| anyhow::anyhow!("P2P 打洞超时，当前网络无法建立 UDP 直连"))?
    }
}

pub fn selected(
    socket: UdpSocket,
    remote: SocketAddr,
    host: Option<&Checks>,
) -> Result<Arc<dyn AsyncUdpSocket>> {
    let socket = TokioRuntime.wrap_udp_socket(socket.into_std()?)?;
    Ok(Arc::new(SelectedSocket {
        socket,
        remote,
        reply: host.map(|checks| {
            (
                checks.packet(2),
                checks.packet(3),
                Instant::now() + Duration::from_secs(10),
            )
        }),
    }))
}

#[derive(Debug)]
struct SelectedSocket {
    socket: Arc<dyn AsyncUdpSocket>,
    remote: SocketAddr,
    // Continue answering a retransmitted selection when the first acknowledgment was lost.
    reply: Option<([u8; 37], [u8; 37], Instant)>,
}

impl AsyncUdpSocket for SelectedSocket {
    fn create_io_poller(self: Arc<Self>) -> Pin<Box<dyn UdpPoller>> {
        self.socket.clone().create_io_poller()
    }

    fn try_send(&self, packet: &Transmit<'_>) -> io::Result<()> {
        if packet.destination == self.remote {
            self.socket.try_send(packet)
        } else {
            Ok(())
        }
    }

    fn poll_recv(
        &self,
        cx: &mut Context<'_>,
        buffers: &mut [IoSliceMut<'_>],
        meta: &mut [RecvMeta],
    ) -> Poll<io::Result<usize>> {
        use subtle::ConstantTimeEq;
        for _ in 0..32 {
            let count = ready!(self.socket.poll_recv(cx, buffers, meta))?;
            // Quinn's Windows backend uses one receive buffer and leaves GRO disabled.
            if count == 0 || meta[0].addr != self.remote {
                continue;
            }
            let packet = &buffers[0][..meta[0].len];
            if !packet.starts_with(MAGIC) {
                return Poll::Ready(Ok(count));
            }
            if let Some((expected, response, deadline)) = &self.reply
                && Instant::now() < *deadline
                && bool::from(packet.ct_eq(expected))
            {
                let _ = self.try_send(&Transmit {
                    destination: self.remote,
                    ecn: None,
                    contents: response,
                    segment_size: None,
                    src_ip: meta[0].dst_ip,
                });
            }
        }
        cx.waker().wake_by_ref();
        Poll::Pending
    }

    fn local_addr(&self) -> io::Result<SocketAddr> {
        self.socket.local_addr()
    }
    fn may_fragment(&self) -> bool {
        self.socket.may_fragment()
    }
    fn max_transmit_segments(&self) -> usize {
        self.socket.max_transmit_segments()
    }
    fn max_receive_segments(&self) -> usize {
        self.socket.max_receive_segments()
    }
}
