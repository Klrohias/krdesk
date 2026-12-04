use std::{
    collections::HashMap,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    thread,
    time::{Duration, Instant},
};

use anyhow::{Context, Result, anyhow, bail, ensure};
use bytes::Bytes;
use gpui::RenderImage;
use tokio::{
    sync::{mpsc, oneshot, watch},
    task::JoinSet,
    time::{self, MissedTickBehavior},
};

use super::{FEATURES, close, result_name, send, settings_from};
use crate::{
    p2p::{self, Credentials},
    platform::{
        audio::Player,
        video::{Decoder, MediaFoundation},
    },
    transport::{self, HANDSHAKE},
    wire::{
        self, AudioPacket, Control, FRAME_DEADLINE, Frame, PREFACE, Reassembly, newer,
        pb::{self, ControlType},
    },
};

pub struct ViewerOptions {
    pub target: ViewerTarget,
    pub settings: pb::Settings,
}

pub enum ViewerTarget {
    Direct {
        target: crate::preferences::Target,
        access_code: String,
    },
    Cloud {
        credentials: Credentials,
        target: p2p::Target,
        access_code: String,
    },
}

pub enum ViewEvent {
    Trust {
        fingerprint: String,
        answer: oneshot::Sender<bool>,
    },
    Active {
        text: bool,
        settings: pb::Settings,
    },
    Settings {
        settings: pb::Settings,
        message: String,
    },
    Detail(String),
    DesktopSwitching(bool),
    Stats(ViewStats),
}

pub struct ViewStats {
    pub rtt_ms: u128,
    pub decoded_fps: f64,
    pub received_mbps: f64,
}

pub enum ViewCommand {
    Input(pb::Input),
    Settings(pb::Settings),
    Mute(bool),
}

type Events = mpsc::UnboundedSender<ViewEvent>;

pub async fn viewer(
    options: ViewerOptions,
    events: Events,
    commands: mpsc::Receiver<ViewCommand>,
    pointer: watch::Receiver<Option<pb::Pointer>>,
    images: watch::Sender<Option<Arc<RenderImage>>>,
    mut stop: watch::Receiver<bool>,
) -> Result<()> {
    let connect = async {
        let (peer, auth) = match options.target {
            ViewerTarget::Cloud {
                credentials,
                target,
                access_code,
            } => {
                let (peer, mut auth) = p2p::dial(credentials, target, |message| {
                    let _ = events.send(ViewEvent::Detail(message.to_owned()));
                })
                .await?;
                auth.code = access_code;
                (peer, auth)
            }
            ViewerTarget::Direct {
                target,
                access_code,
            } => {
                let Some(peer) = dial_direct(&target, &events).await? else {
                    return Ok(None);
                };
                (
                    peer,
                    pb::Authentication {
                        code: access_code,
                        ..Default::default()
                    },
                )
            }
        };
        let (stream, control, features, settings) = time::timeout(
            HANDSHAKE,
            authenticate(&peer.connection, options.settings, auth),
        )
        .await
        .context("UDP/QUIC 握手已完成，但主机未及时回应接入验证")??;
        Ok::<_, anyhow::Error>(Some((peer, stream, control, features, settings)))
    };
    let ready = tokio::select! { _ = stop.changed() => return Ok(()), result = connect => result? };
    let Some((peer, mut stream, control, features, settings)) = ready else {
        return Ok(());
    };
    let has = |key: &str| features.iter().any(|value| value == key);
    let _ = events.send(ViewEvent::Active {
        text: has("text-input"),
        settings,
    });
    let mut view = ActiveViewer::new(
        peer.connection.clone(),
        events,
        images,
        has("xor8"),
        has("desktop-transition"),
    );
    let result = view
        .run(&mut stream, control, commands, pointer, stop)
        .await;
    let release = pb::Input {
        event: Some(pb::input::Event::ReleaseAll(pb::Empty {})),
    };
    let _ = time::timeout(
        Duration::from_millis(250),
        send(&mut stream, ControlType::Input, &release),
    )
    .await;
    close(&mut stream).await;
    result
}

async fn dial_direct(
    target: &crate::preferences::Target,
    events: &Events,
) -> Result<Option<transport::Peer>> {
    let store = transport::Store::local()?;
    let known = store.pin(&target.host, target.port)?;
    let pin = if let Some(pin) = known {
        pin
    } else {
        let probe = transport::dial(&target.host, target.port, None).await?;
        let pin = probe.pin;
        drop(probe);
        let (answer, approved) = oneshot::channel();
        events
            .send(ViewEvent::Trust {
                fingerprint: pin.display(),
                answer,
            })
            .map_err(|_| anyhow!("窗口已关闭"))?;
        if !approved.await.unwrap_or(false) {
            return Ok(None);
        }
        pin
    };
    let peer = transport::dial(&target.host, target.port, Some(pin)).await?;
    if known.is_none() {
        store.remember(&target.host, target.port, pin)?;
    }
    Ok(Some(peer))
}

async fn authenticate(
    connection: &quinn::Connection,
    settings: pb::Settings,
    auth: pb::Authentication,
) -> Result<(quinn::SendStream, Control, Vec<String>, pb::Settings)> {
    let (mut stream, recv) = connection.open_bi().await?;
    stream.set_priority(10)?;
    stream.write_all(PREFACE).await?;
    let mut control = Control::new(recv);
    send(
        &mut stream,
        ControlType::Hello,
        &pb::Hello {
            codecs: vec![pb::Codec::H264 as i32],
            settings: Some(settings),
            features: FEATURES.into_iter().map(str::to_owned).collect(),
            ..Default::default()
        },
    )
    .await?;
    let record = control.required().await?;
    if record.kind == ControlType::AuthResult {
        let reply = record.decode::<pb::Reply>()?;
        ensure!(
            reply.result() != pb::Result::Accepted,
            "主机在认证前接受了连接"
        );
        bail!("{}", result_name(reply.result()));
    }
    ensure!(record.kind == ControlType::Welcome, "期望 Welcome");
    let welcome = record.decode::<pb::Welcome>()?;
    ensure!(
        welcome.codec() == pb::Codec::H264 && welcome.desktop() != pb::Desktop::Unspecified,
        "主机返回的欢迎信息无效"
    );
    ensure!(
        welcome.desktop() == pb::Desktop::Available,
        "主机桌面不可用"
    );
    send(&mut stream, ControlType::Authenticate, &auth).await?;
    let record = control.required().await?;
    ensure!(record.kind == ControlType::AuthResult, "期望 AuthResult");
    let reply = record.decode::<pb::Reply>()?;
    ensure!(
        reply.result() == pb::Result::Accepted,
        "{}",
        result_name(reply.result())
    );
    Ok((stream, control, welcome.features, settings_from(&reply)?))
}

enum DecodeCommand {
    Configure(pb::VideoConfig),
    Frame { frame: Frame, reliable: bool },
}

enum DecodeEvent {
    Accepted(pb::FrameRef),
    Presented(u32),
    InvalidFrame(u32),
    Failed(String),
}

fn decode_worker(
    mut commands: mpsc::Receiver<DecodeCommand>,
    events: &mpsc::Sender<DecodeEvent>,
    images: &watch::Sender<Option<Arc<RenderImage>>>,
    decoded_frames: &AtomicU64,
) -> Result<()> {
    let _mf = MediaFoundation::start()?;
    let mut decoder = None;
    let mut config = None;
    let mut presented = false;
    while let Some(command) = commands.blocking_recv() {
        match command {
            DecodeCommand::Configure(video) => {
                decoder = Some(Decoder::new(video.clone())?);
                config = Some(video);
                presented = false;
                images.send_replace(None);
            }
            DecodeCommand::Frame { frame, reliable } => {
                let Some(config) = &config else { continue };
                if frame.reference.generation != config.generation {
                    continue;
                }
                if frame.key && decoder.is_none() {
                    decoder = Some(Decoder::new(config.clone())?);
                }
                let Some(active) = &mut decoder else { continue };
                match active.decode(&frame) {
                    Ok(image) => {
                        if reliable
                            && events
                                .blocking_send(DecodeEvent::Accepted(frame.reference))
                                .is_err()
                        {
                            break;
                        }
                        if let Some(image) = image {
                            let rendered =
                                Arc::new(RenderImage::new([image::Frame::new(image)].to_vec()));
                            images.send_replace(Some(rendered));
                            decoded_frames.fetch_add(1, Ordering::Relaxed);
                            if !presented {
                                presented = true;
                                if events
                                    .blocking_send(DecodeEvent::Presented(
                                        frame.reference.generation,
                                    ))
                                    .is_err()
                                {
                                    break;
                                }
                            }
                        }
                    }
                    Err(error) => {
                        eprintln!("H.264 decode: {error:#}");
                        decoder = None;
                        if events
                            .blocking_send(DecodeEvent::InvalidFrame(frame.reference.generation))
                            .is_err()
                        {
                            break;
                        }
                    }
                }
            }
        }
    }
    Ok(())
}

struct Clock {
    capture: u64,
    arrival: Instant,
}

impl Clock {
    fn due(&self, pts: u64, now: Instant) -> Instant {
        let delta = Duration::from_micros(pts.abs_diff(self.capture).min(30_000_000));
        let estimated = if pts >= self.capture {
            self.arrival.checked_add(delta)
        } else {
            self.arrival.checked_sub(delta)
        }
        .unwrap_or(now);
        (estimated + Duration::from_millis(30)).clamp(now, now + Duration::from_millis(60))
    }
}

struct ActiveViewer {
    peer: quinn::Connection,
    events: Events,
    decode: mpsc::Sender<DecodeCommand>,
    decoded: mpsc::Receiver<DecodeEvent>,
    decoded_frames: Arc<AtomicU64>,
    generation: u32,
    expected: Option<u32>,
    last_submitted: Option<u32>,
    recovery: Option<Frame>,
    awaiting: Option<(pb::FrameRef, Instant)>,
    frames: HashMap<u32, (Frame, Instant)>,
    shards: Reassembly,
    fec: bool,
    request_sent: Instant,
    waiting: bool,
    audio: Option<Player>,
    audio_off: bool,
    muted: bool,
    clock: Option<Clock>,
    last_video: Instant,
    stalled: bool,
    transitions: bool,
    desktop_paused: bool,
    resume_generation: Option<u32>,
}

impl ActiveViewer {
    fn new(
        peer: quinn::Connection,
        events: Events,
        images: watch::Sender<Option<Arc<RenderImage>>>,
        fec: bool,
        transitions: bool,
    ) -> Self {
        let (decode, outgoing) = mpsc::channel(4);
        let (incoming, decoded) = mpsc::channel(8);
        let decoded_frames = Arc::new(AtomicU64::new(0));
        let worker_frames = decoded_frames.clone();
        thread::spawn(move || {
            if let Err(error) = decode_worker(outgoing, &incoming, &images, &worker_frames) {
                let _ = incoming.blocking_send(DecodeEvent::Failed(format!("{error:#}")));
            }
        });
        let now = Instant::now();
        Self {
            peer,
            events,
            decode,
            decoded,
            decoded_frames,
            generation: 0,
            expected: None,
            last_submitted: None,
            recovery: None,
            awaiting: None,
            frames: HashMap::new(),
            shards: Reassembly::default(),
            fec,
            request_sent: now,
            waiting: true,
            audio: None,
            audio_off: false,
            muted: false,
            clock: None,
            last_video: now,
            stalled: false,
            transitions,
            desktop_paused: false,
            resume_generation: None,
        }
    }

    async fn run(
        &mut self,
        stream: &mut quinn::SendStream,
        mut control: Control,
        mut commands: mpsc::Receiver<ViewCommand>,
        mut pointer: watch::Receiver<Option<pb::Pointer>>,
        mut stop: watch::Receiver<bool>,
    ) -> Result<()> {
        let mut recoveries = JoinSet::new();
        let mut timer = time::interval(Duration::from_millis(5));
        timer.set_missed_tick_behavior(MissedTickBehavior::Skip);
        let period = Duration::from_secs(2);
        let mut ping = time::interval_at(time::Instant::now() + period, period);
        ping.set_missed_tick_behavior(MissedTickBehavior::Skip);
        let mut sequence = 0u32;
        let mut sampled_at = Instant::now();
        let mut received = self.peer.stats().udp_rx.bytes;
        while !*stop.borrow() {
            tokio::select! {
                _ = stop.changed() => break,
                changed = pointer.changed() => {
                    if changed.is_ok() && let Some(pointer) = *pointer.borrow_and_update() && !self.desktop_paused {
                        let _ = self.peer.send_datagram(wire::pointer_packet(pointer));
                    }
                }
                command = commands.recv() => match command {
                    Some(ViewCommand::Input(input)) if !self.desktop_paused => send(stream, ControlType::Input, &input).await?,
                    Some(ViewCommand::Input(_)) => {},
                    Some(ViewCommand::Settings(settings)) => send(stream, ControlType::Settings, &settings).await?,
                    Some(ViewCommand::Mute(muted)) => self.muted = muted,
                    None => break,
                },
                record = control.next() => {
                    let Some(record) = record? else { break; };
                    match record.kind {
                        ControlType::Close => { record.decode::<pb::Empty>()?; break; },
                        ControlType::VideoConfig => self.configure(record.decode()?).await?,
                        ControlType::SettingsResult => {
                            let reply = record.decode::<pb::Reply>()?;
                            let settings = settings_from(&reply)?;
                            let _ = self.events.send(ViewEvent::Settings { settings, message: result_name(reply.result()).to_owned() });
                        }
                        ControlType::Status => {
                            let status = record.decode::<pb::Status>()?;
                            if status.desktop() == pb::Desktop::Unavailable && self.transitions {
                                self.desktop_paused = true;
                                self.resume_generation = None;
                                self.need_keyframe();
                                self.recovery = None;
                                let _ = self.events.send(ViewEvent::DesktopSwitching(true));
                            } else {
                                ensure!(status.desktop() == pb::Desktop::Available, "主机桌面不可用，会话已结束");
                            }
                        }
                        ControlType::Pong => { record.decode::<pb::Clock>()?; }
                        _ => bail!("主控收到不适用于当前会话的控制记录"),
                    }
                }
                packet = self.peer.read_datagram() => self.datagram(packet?),
                incoming = self.peer.accept_uni(), if recoveries.len() < 2 => {
                    let incoming = incoming?;
                    recoveries.spawn(Frame::read_recovery(incoming));
                }
                complete = recoveries.join_next(), if !recoveries.is_empty() => {
                    if let Some(Ok(Ok(frame))) = complete { self.reliable(frame).await?; }
                }
                decoded = self.decoded.recv() => match decoded {
                    Some(DecodeEvent::Accepted(reference)) => {
                        if self.awaiting.is_some_and(|(awaiting, _)| reference == awaiting) {
                            self.awaiting = None;
                            self.waiting = false;
                            self.expected = Some(reference.sequence.wrapping_add(1));
                            send(stream, ControlType::KeyframeAck, &reference).await?;
                        }
                    }
                    Some(DecodeEvent::Presented(generation)) if self.resume_generation == Some(generation) && !self.waiting => {
                        self.desktop_paused = false;
                        self.resume_generation = None;
                        pointer.borrow_and_update();
                        while let Ok(command) = commands.try_recv() {
                            match command {
                                ViewCommand::Input(_) => {},
                                ViewCommand::Settings(settings) => send(stream, ControlType::Settings, &settings).await?,
                                ViewCommand::Mute(muted) => self.muted = muted,
                            }
                        }
                        let _ = self.events.send(ViewEvent::DesktopSwitching(false));
                    }
                    Some(DecodeEvent::Presented(_)) => {},
                    Some(DecodeEvent::InvalidFrame(generation)) if generation == self.generation => self.need_keyframe(),
                    Some(DecodeEvent::InvalidFrame(_)) => {},
                    Some(DecodeEvent::Failed(error)) => bail!("{error}"),
                    None => bail!("视频解码已结束"),
                },
                _ = ping.tick() => {
                    sequence = sequence.wrapping_add(1);
                    let now = Instant::now();
                    let elapsed = now.duration_since(sampled_at).as_secs_f64().max(0.001);
                    let bytes = self.peer.stats().udp_rx.bytes;
                    let frames = self.decoded_frames.swap(0, Ordering::Relaxed);
                    let _ = self.events.send(ViewEvent::Stats(ViewStats {
                        rtt_ms: self.peer.rtt().as_millis(),
                        decoded_fps: frames as f64 / elapsed,
                        received_mbps: bytes.saturating_sub(received) as f64 * 8. / elapsed / 1_000_000.,
                    }));
                    sampled_at = now;
                    received = bytes;
                    send(stream, ControlType::Ping, &pb::Clock { sequence }).await?;
                }
                _ = timer.tick() => self.tick(stream).await?,
            }
        }
        Ok(())
    }

    fn need_keyframe(&mut self) {
        self.frames.clear();
        self.shards = Reassembly::default();
        self.expected = None;
        self.awaiting = None;
        self.waiting = true;
    }

    async fn configure(&mut self, config: pb::VideoConfig) -> Result<()> {
        ensure!(
            config.generation != 0 && newer(config.generation, self.generation),
            "主机发送了无效视频配置版本"
        );
        self.generation = config.generation;
        if self.desktop_paused {
            self.resume_generation = Some(config.generation);
        }
        self.need_keyframe();
        self.last_submitted = None;
        self.stalled = false;
        self.last_video = Instant::now();
        self.request_sent = Instant::now();
        self.decode
            .send(DecodeCommand::Configure(config))
            .await
            .context("视频解码已结束")?;
        if let Some(frame) = self.recovery.take() {
            self.reliable(frame).await?;
        }
        Ok(())
    }

    async fn reliable(&mut self, frame: Frame) -> Result<()> {
        if frame.reference.generation != self.generation {
            if newer(frame.reference.generation, self.generation)
                && self.recovery.as_ref().is_none_or(|previous| {
                    newer(frame.reference.generation, previous.reference.generation)
                        || (frame.reference.generation == previous.reference.generation
                            && newer(frame.reference.sequence, previous.reference.sequence))
                })
            {
                self.recovery = Some(frame);
            }
            return Ok(());
        }
        if self
            .last_submitted
            .is_some_and(|last| !newer(frame.reference.sequence, last))
        {
            return Ok(());
        }
        self.need_keyframe();
        self.awaiting = Some((frame.reference, Instant::now() + Duration::from_millis(800)));
        self.last_submitted = Some(frame.reference.sequence);
        let now = Instant::now();
        self.last_video = now;
        self.clock.get_or_insert(Clock {
            capture: frame.pts,
            arrival: now,
        });
        self.decode
            .send(DecodeCommand::Frame {
                frame,
                reliable: true,
            })
            .await
            .context("视频解码已结束")?;
        Ok(())
    }

    fn observe_video(&mut self, pts: u64) {
        let now = Instant::now();
        self.last_video = now;
        self.stalled = false;
        self.clock.get_or_insert(Clock {
            capture: pts,
            arrival: now,
        });
    }

    fn datagram(&mut self, packet: Bytes) {
        if packet.first() == Some(&3) {
            if !self.audio_off
                && let Some(packet) = AudioPacket::decode(packet)
            {
                if self.audio.is_none() {
                    match Player::new() {
                        Ok(player) => self.audio = Some(player),
                        Err(error) => {
                            self.audio_off = true;
                            let _ = self
                                .events
                                .send(ViewEvent::Detail(format!("音频播放不可用 · {error}")));
                        }
                    }
                }
                if let Some(audio) = &mut self.audio {
                    let now = Instant::now();
                    let clock = self.clock.get_or_insert(Clock {
                        capture: packet.pts,
                        arrival: now,
                    });
                    let due = clock.due(packet.pts, now);
                    audio.receive(packet, due);
                }
            }
            return;
        }
        let Some(mut expected) = self.expected else {
            return;
        };
        let now = Instant::now();
        if packet.len() >= 10 && matches!(packet[0], 1 | 2) {
            let sequence =
                u32::from_be_bytes(packet[6..10].try_into().expect("four byte sequence"));
            let generation =
                u32::from_be_bytes(packet[2..6].try_into().expect("four byte generation"));
            if generation == self.generation
                && newer(sequence, expected)
                && sequence.wrapping_sub(expected) >= 8
            {
                self.need_keyframe();
                return;
            }
        }
        let Some(frame) = self
            .shards
            .push(packet, self.generation, expected, self.fec, now)
        else {
            return;
        };
        if frame.key && frame.reference.sequence != expected {
            self.frames.clear();
            expected = frame.reference.sequence;
        }
        self.frames
            .entry(frame.reference.sequence)
            .or_insert((frame, now));
        while let Some((frame, _)) = self.frames.remove(&expected) {
            self.observe_video(frame.pts);
            if self
                .decode
                .try_send(DecodeCommand::Frame {
                    frame,
                    reliable: false,
                })
                .is_err()
            {
                self.need_keyframe();
                return;
            }
            self.last_submitted = Some(expected);
            expected = expected.wrapping_add(1);
            self.expected = Some(expected);
        }
    }

    async fn tick(&mut self, stream: &mut quinn::SendStream) -> Result<()> {
        let now = Instant::now();
        self.shards.expire(now);
        if let Some(audio) = &mut self.audio {
            audio.tick(now, self.muted);
        }
        if self.awaiting.is_some_and(|(_, deadline)| now >= deadline)
            || self
                .frames
                .values()
                .any(|(_, arrival)| now.duration_since(*arrival) > FRAME_DEADLINE)
        {
            self.need_keyframe();
        }
        if !self.stalled && now.duration_since(self.last_video) > Duration::from_millis(1500) {
            self.stalled = true;
            self.need_keyframe();
        }
        if self.waiting
            && self.awaiting.is_none()
            && self.request_sent.elapsed() >= Duration::from_millis(500)
        {
            self.request_sent = now;
            send(stream, ControlType::KeyframeRequest, &pb::Empty {}).await?;
        }
        Ok(())
    }
}
