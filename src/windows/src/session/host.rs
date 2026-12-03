use std::{
    collections::VecDeque,
    net::{Ipv4Addr, Ipv6Addr, SocketAddr},
    sync::{Arc, Mutex},
    thread,
    time::{Duration, Instant},
};

use anyhow::{Context, Result, ensure};
use bytes::Bytes;
use tokio::{
    sync::{Semaphore, mpsc, watch},
    task::JoinSet,
    time::{self, MissedTickBehavior},
};
use windows::Win32::Foundation::RECT;

use super::{FEATURES, close, send};
use crate::{
    auth::{CodeMode, Gate},
    platform::{
        audio,
        input::{self, Injector},
        video::{Capture, Encoder, MediaFoundation},
    },
    transport::{self, HANDSHAKE},
    wire::{
        self, Control, Frame, MAX_FRAME, PREFACE,
        pb::{self, ControlType},
    },
};

pub struct HostOptions {
    pub port: u16,
    pub mode: CodeMode,
    pub fixed_code: String,
}

pub enum HostEvent {
    Ready {
        fingerprint: String,
        code: Option<String>,
    },
    Active {
        connected: bool,
        code: Option<String>,
        disconnect: Option<watch::Sender<bool>>,
    },
    Detail(String),
}

type Events = mpsc::UnboundedSender<HostEvent>;

pub async fn host(
    options: HostOptions,
    events: Events,
    mut stop: watch::Receiver<bool>,
) -> Result<()> {
    let identity = transport::Store::local()?.identity()?;
    let endpoint = identity
        .listen(SocketAddr::from((Ipv6Addr::UNSPECIFIED, options.port)))
        .or_else(|_| identity.listen(SocketAddr::from((Ipv4Addr::UNSPECIFIED, options.port))))
        .context("无法监听所选 UDP 端口")?;
    let gate = Gate::new(options.mode, &options.fixed_code);
    let _ = events.send(HostEvent::Ready {
        fingerprint: identity.pin.display(),
        code: gate.temporary().map(str::to_owned),
    });
    let gate = Arc::new(Mutex::new(gate));
    let limit = Arc::new(Semaphore::new(32));
    let mut sessions = JoinSet::new();
    while !*stop.borrow() {
        tokio::select! {
            _ = stop.changed() => break,
            _ = sessions.join_next(), if !sessions.is_empty() => {},
            incoming = endpoint.accept() => {
                let Some(incoming) = incoming else { break };
                let Ok(permit) = limit.clone().try_acquire_owned() else { incoming.refuse(); continue };
                if !incoming.remote_address_validated() && incoming.may_retry() {
                    let _ = incoming.retry();
                    continue;
                }
                let gate = gate.clone();
                let events = events.clone();
                let stop = stop.clone();
                sessions.spawn(async move {
                    let _permit = permit;
                    if let Ok(Ok(peer)) = time::timeout(HANDSHAKE, incoming).await {
                        if let Err(error) = serve(&peer, gate, &events, stop).await {
                            eprintln!("host {}: {error:#}", peer.remote_address());
                        }
                        peer.close(0u32.into(), b"finished");
                    }
                });
            }
        }
    }
    let _ = time::timeout(Duration::from_secs(2), async {
        while sessions.join_next().await.is_some() {}
    })
    .await;
    endpoint.close(0u32.into(), b"host stopped");
    Ok(())
}

struct Admission {
    gate: Arc<Mutex<Gate>>,
    events: Events,
}

impl Drop for Admission {
    fn drop(&mut self) {
        if let Ok(mut gate) = self.gate.lock() {
            gate.release();
            let _ = self.events.send(HostEvent::Active {
                connected: false,
                code: gate.temporary().map(str::to_owned),
                disconnect: None,
            });
        }
    }
}

async fn serve(
    peer: &quinn::Connection,
    gate: Arc<Mutex<Gate>>,
    events: &Events,
    mut stop: watch::Receiver<bool>,
) -> Result<()> {
    let negotiate = async {
        let (mut send_stream, mut recv) = peer.accept_bi().await?;
        let mut preface = [0; PREFACE.len()];
        recv.read_exact(&mut preface).await?;
        ensure!(
            &preface == PREFACE && recv.id().index() == 0 && peer.max_datagram_size().is_some(),
            "无效的 krdesk 控制流"
        );
        send_stream.set_priority(10)?;
        let mut control = Control::new(recv);
        let hello = control.required().await?;
        ensure!(hello.kind == ControlType::Hello, "期望 Hello");
        let hello = hello.decode::<pb::Hello>()?;
        let settings = hello.settings.unwrap_or_default();
        let rejected = if !wire::valid_settings(settings) {
            Some(pb::Result::InvalidSettings)
        } else if !hello.codecs.contains(&(pb::Codec::H264 as i32)) {
            Some(pb::Result::Unsupported)
        } else {
            None
        };
        if let Some(result) = rejected {
            send(
                &mut send_stream,
                ControlType::AuthResult,
                &pb::Reply {
                    result: result as i32,
                    settings: None,
                },
            )
            .await?;
            transport::finish(&mut send_stream).await;
            return Ok(None);
        }
        let features: Vec<String> = FEATURES
            .iter()
            .filter(|feature| hello.features.iter().any(|offered| offered == **feature))
            .map(|feature| (*feature).to_owned())
            .collect();
        let desktop = if input::desktop_available() {
            pb::Desktop::Available
        } else {
            pb::Desktop::Unavailable
        };
        send(
            &mut send_stream,
            ControlType::Welcome,
            &pb::Welcome {
                codec: pb::Codec::H264 as i32,
                desktop: desktop as i32,
                features: features.clone(),
            },
        )
        .await?;
        let auth = control.required().await?;
        ensure!(auth.kind == ControlType::Authenticate, "期望 Authenticate");
        let code = auth.decode::<pb::Authentication>()?.code;
        let display = input::primary_display()
            .ok()
            .filter(|_| input::desktop_available());
        let (disconnect, disconnected) = watch::channel(false);
        let result = {
            let mut guard = gate
                .lock()
                .map_err(|_| anyhow::anyhow!("主机认证状态不可用"))?;
            let result = guard.admit(
                &code,
                peer.remote_address().ip(),
                display.is_some(),
                Instant::now(),
            );
            if result == pb::Result::Accepted {
                let _ = events.send(HostEvent::Active {
                    connected: true,
                    code: guard.temporary().map(str::to_owned),
                    disconnect: Some(disconnect),
                });
            }
            result
        };
        let admitted = (result == pb::Result::Accepted).then(|| Admission {
            gate: gate.clone(),
            events: events.clone(),
        });
        send(
            &mut send_stream,
            ControlType::AuthResult,
            &pb::Reply {
                result: result as i32,
                settings: admitted.as_ref().map(|_| settings),
            },
        )
        .await?;
        let Some(admitted) = admitted else {
            transport::finish(&mut send_stream).await;
            return Ok(None);
        };
        Ok::<_, anyhow::Error>(Some((
            send_stream,
            control,
            settings,
            display.context("主显示器不可用")?,
            features,
            admitted,
            disconnected,
        )))
    };
    let active = tokio::select! {
        _ = stop.changed() => return Ok(()),
        ready = time::timeout(HANDSHAKE, negotiate) => ready??,
    };
    let Some((mut stream, control, settings, display, features, _admitted, disconnected)) = active
    else {
        return Ok(());
    };
    let mut active = ActiveHost::new(peer, settings, display, &features, events.clone());
    let result = active.run(&mut stream, control, stop, disconnected).await;
    let unavailable = active.unavailable;
    drop(active);
    if unavailable {
        let _ = send(
            &mut stream,
            ControlType::Status,
            &pb::Status {
                desktop: pb::Desktop::Unavailable as i32,
            },
        )
        .await;
    }
    close(&mut stream).await;
    result
}

#[derive(Clone, Copy, Default)]
struct CaptureControl {
    stop: bool,
    update: Option<(u32, pb::Settings)>,
    key: u32,
    blocked: bool,
    followup: u32,
}

enum CaptureEvent {
    Config(pb::VideoConfig, bool),
    Frame(Frame),
    Settings(pb::Settings, pb::Result),
    Failed(String),
}

struct ActiveHost {
    peer: quinn::Connection,
    injector: Injector,
    capture: watch::Sender<CaptureControl>,
    media: mpsc::Receiver<CaptureEvent>,
    worker: Option<thread::JoinHandle<()>>,
    _audio: Option<cpal::Stream>,
    display: RECT,
    settings: pb::Settings,
    settings_request: u32,
    generation: u32,
    last_move: Instant,
    awaiting: Option<(pb::FrameRef, Instant)>,
    recovering: bool,
    fec: bool,
    text: bool,
    followup: bool,
    unavailable: bool,
    events: Events,
}

impl ActiveHost {
    fn new(
        peer: &quinn::Connection,
        settings: pb::Settings,
        display: RECT,
        features: &[String],
        events: Events,
    ) -> Self {
        let origin = Instant::now();
        let (capture, commands) = watch::channel(CaptureControl {
            key: 1,
            blocked: true,
            ..Default::default()
        });
        let (media, incoming) = mpsc::channel(4);
        let worker = thread::spawn(move || {
            if let Err(error) = capture_desktop(display, settings, origin, commands, &media) {
                let _ = media.blocking_send(CaptureEvent::Failed(format!("{error:#}")));
            }
        });
        let audio = match audio::loopback(peer.clone(), origin) {
            Ok(audio) => Some(audio),
            Err(error) => {
                let _ = events.send(HostEvent::Detail(format!("系统音频未启用 · {error}")));
                None
            }
        };
        let has = |key: &str| features.iter().any(|value| value == key);
        Self {
            peer: peer.clone(),
            injector: Injector::new(display),
            capture,
            media: incoming,
            worker: Some(worker),
            _audio: audio,
            display,
            settings,
            settings_request: 0,
            generation: 0,
            last_move: origin,
            awaiting: None,
            recovering: true,
            fec: has("xor8"),
            text: has("text-input"),
            followup: has("recovery-followup"),
            unavailable: false,
            events,
        }
    }

    async fn run(
        &mut self,
        stream: &mut quinn::SendStream,
        mut control: Control,
        mut stop: watch::Receiver<bool>,
        mut disconnect: watch::Receiver<bool>,
    ) -> Result<()> {
        let mut timer = time::interval(Duration::from_millis(75));
        timer.set_missed_tick_behavior(MissedTickBehavior::Skip);
        let mut recovery = JoinSet::new();
        let mut desktop_checked = Instant::now();
        while !*stop.borrow() && !*disconnect.borrow() {
            tokio::select! {
                _ = stop.changed() => break,
                _ = disconnect.changed() => break,
                record = control.next() => {
                    let Some(record) = record? else { break };
                    match record.kind {
                        ControlType::Close => { record.decode::<pb::Empty>()?; break; },
                        ControlType::Ping => send(stream, ControlType::Pong, &record.decode::<pb::Clock>()?).await?,
                        ControlType::Input => self.injector.receive(record.decode()?, self.text)?,
                        ControlType::Settings => {
                            let requested = record.decode::<pb::Settings>()?;
                            let result = if !wire::valid_settings(requested) { Some(pb::Result::InvalidSettings) }
                                else if self.capture.borrow().update.is_some() { Some(pb::Result::Busy) }
                                else if requested == self.settings { Some(pb::Result::Accepted) }
                                else {
                                    self.settings_request = self.settings_request.wrapping_add(1);
                                    self.capture.send_modify(|control| control.update = Some((self.settings_request, requested)));
                                    None
                                };
                            if let Some(result) = result { self.reply(stream, result).await?; }
                        }
                        ControlType::KeyframeAck => {
                            let ack = record.decode::<pb::FrameRef>()?;
                            if self.awaiting.is_some_and(|(reference, _)| reference == ack) {
                                self.awaiting = None;
                                self.recovering = false;
                                self.capture.send_modify(|control| {
                                    control.blocked = false;
                                    if self.followup { control.followup = control.followup.wrapping_add(1); }
                                });
                            }
                        }
                        ControlType::KeyframeRequest => {
                            record.decode::<pb::Empty>()?;
                            if self.awaiting.is_none() && !self.recovering { self.request_keyframe(); }
                        }
                        _ => anyhow::bail!("主机收到不适用于当前会话的控制记录"),
                    }
                }
                packet = self.peer.read_datagram() => {
                    let packet = packet?;
                    if self.last_move.elapsed() >= Duration::from_millis(2)
                        && let Some(pointer) = wire::read_pointer(packet)
                    {
                        self.last_move = Instant::now();
                        self.injector.pointer(pointer);
                    }
                }
                event = self.media.recv() => match event {
                    Some(CaptureEvent::Config(config, hardware)) => {
                        self.generation = config.generation;
                        self.recovering = true;
                        self.awaiting = None;
                        self.capture.send_modify(|control| control.blocked = true);
                        recovery.abort_all();
                        let label = if hardware { "H.264 硬件编码" } else { "H.264 软件编码" };
                        let _ = self.events.send(HostEvent::Detail(format!("{} × {} · {label}", config.width, config.height)));
                        send(stream, ControlType::VideoConfig, &config).await?;
                    }
                    Some(CaptureEvent::Frame(frame)) if frame.reference.generation == self.generation => {
                        if !self.recovering && frame.key && !self.video_buffer_available(&frame) {
                            self.recovering = true;
                            self.capture.send_modify(|control| control.blocked = true);
                        }
                        if self.recovering && self.awaiting.is_none() && frame.key {
                            let bytes = frame.bytes.len() as u64;
                            let timeout = Duration::from_millis(900 + bytes * 8000 / u64::from(self.settings.bitrate));
                            self.awaiting = Some((frame.reference, Instant::now() + timeout));
                            let peer = self.peer.clone();
                            recovery.spawn(async move { (frame.reference, frame.send_recovery_with_timeout(&peer, timeout).await) });
                        } else if !self.recovering && !self.video_datagrams(&frame) {
                            self.request_keyframe();
                        }
                    }
                    Some(CaptureEvent::Frame(_)) => {},
                    Some(CaptureEvent::Settings(settings, result)) => {
                        self.settings = settings;
                        self.capture.send_modify(|control| control.update = None);
                        self.reply(stream, result).await?;
                    }
                    Some(CaptureEvent::Failed(error)) => {
                        self.unavailable = true;
                        let _ = self.events.send(HostEvent::Detail(error));
                        break;
                    }
                    None => break,
                },
                result = recovery.join_next(), if !recovery.is_empty() => {
                    if let Some(Ok((reference, Err(_)))) = result
                        && self.awaiting.is_some_and(|(waiting, _)| waiting == reference)
                    { self.request_keyframe(); }
                }
                _ = timer.tick() => {
                    if desktop_checked.elapsed() >= Duration::from_millis(250) {
                        desktop_checked = Instant::now();
                        if !input::desktop_available() || input::primary_display().ok() != Some(self.display) {
                            self.unavailable = true;
                            break;
                        }
                    }
                    if self.awaiting.is_some_and(|(_, deadline)| Instant::now() >= deadline) {
                        recovery.abort_all();
                        self.request_keyframe();
                    }
                }
            }
        }
        Ok(())
    }

    async fn reply(&self, stream: &mut quinn::SendStream, result: pb::Result) -> Result<()> {
        send(
            stream,
            ControlType::SettingsResult,
            &pb::Reply {
                result: result as i32,
                settings: Some(self.settings),
            },
        )
        .await
    }

    fn request_keyframe(&mut self) {
        self.awaiting = None;
        self.recovering = true;
        self.capture.send_modify(|control| {
            control.blocked = true;
            control.key = control.key.wrapping_add(1);
        });
    }

    fn video_datagrams(&self, frame: &Frame) -> bool {
        self.peer.max_datagram_size().is_some_and(|limit| {
            self.video_buffer_available(frame)
                && frame.packetize(limit, self.fec, |packet: Bytes| {
                    self.peer.send_datagram(packet).is_ok()
                })
        })
    }

    fn video_buffer_available(&self, frame: &Frame) -> bool {
        self.peer
            .max_datagram_size()
            .and_then(|limit| frame.packetized_size(limit, self.fec))
            .is_some_and(|bytes| bytes + 4096 <= self.peer.datagram_send_buffer_space())
    }
}

impl Drop for ActiveHost {
    fn drop(&mut self) {
        self.capture.send_modify(|control| control.stop = true);
        self.media.close();
        if let Some(worker) = self.worker.take() {
            // The thread owns Media Foundation and can finish driver calls after session teardown.
            drop(worker);
        }
    }
}

fn capture_desktop(
    display: RECT,
    mut settings: pb::Settings,
    origin: Instant,
    commands: watch::Receiver<CaptureControl>,
    events: &mpsc::Sender<CaptureEvent>,
) -> Result<()> {
    let _mf = MediaFoundation::start()?;
    let mut capture = Capture::new(display)?;
    let (width, height) = (capture.width, capture.height);
    let mut encoder = Encoder::new(width, height, settings)?;
    let mut pixels = vec![0; (width * height * 3 / 2) as usize];
    let mut generation = 1u32;
    let mut sequence = 0u32;
    let mut configured = false;
    let mut ready = false;
    let mut dirty = false;
    let mut need_key = true;
    let mut request = 0;
    let mut followup_epoch = 0;
    let mut followup = 0u32;
    let mut update = None;
    let mut next_input = Instant::now();
    let mut last_output = Instant::now();
    let mut waiting_key = false;
    let mut queue_lost = false;
    let mut deferred = VecDeque::with_capacity(4);
    loop {
        let command = *commands.borrow();
        if command.stop || events.is_closed() {
            return Ok(());
        }
        if let Some((id, requested)) = command.update
            && Some(id) != update
        {
            update = Some(id);
            let result = match Encoder::new(width, height, requested) {
                Ok(replacement) => {
                    encoder = replacement;
                    settings = requested;
                    generation = generation.wrapping_add(1);
                    sequence = 0;
                    configured = false;
                    need_key = true;
                    waiting_key = false;
                    queue_lost = false;
                    deferred.clear();
                    last_output = Instant::now();
                    pb::Result::Accepted
                }
                Err(_) => pb::Result::InvalidSettings,
            };
            if events
                .blocking_send(CaptureEvent::Settings(settings, result))
                .is_err()
            {
                return Ok(());
            }
        }
        if command.key != request {
            request = command.key;
            need_key = true;
            waiting_key = false;
            queue_lost = false;
            deferred.clear();
            last_output = Instant::now();
        }
        if command.followup != followup_epoch {
            followup_epoch = command.followup;
            followup = 4;
        }
        if waiting_key && last_output.elapsed() > Duration::from_secs(3) {
            ensure!(encoder.hardware, "H.264 编码器未生成关键帧");
            encoder = Encoder::software(width, height, settings)?;
            if configured {
                generation = generation.wrapping_add(1);
            }
            configured = false;
            need_key = true;
            waiting_key = false;
            sequence = 0;
            deferred.clear();
            last_output = Instant::now();
        }
        if !command.blocked && !queue_lost {
            while let Some(frame) = deferred.pop_front() {
                if events.try_send(CaptureEvent::Frame(frame)).is_err() {
                    deferred.clear();
                    queue_lost = true;
                    need_key = true;
                    break;
                }
            }
        }
        while let Some(encoded) = encoder.poll()? {
            if !configured && (!encoded.key || encoder.parameters.len() < 2) {
                continue;
            }
            if encoded.key {
                waiting_key = false;
                need_key = false;
                queue_lost = false;
                deferred.clear();
                last_output = Instant::now();
            }
            if encoded.bytes.len() > MAX_FRAME {
                sequence = sequence.wrapping_add(1);
                need_key = true;
                continue;
            }
            if !configured {
                let config = pb::VideoConfig {
                    generation,
                    codec: pb::Codec::H264 as i32,
                    width,
                    height,
                    parameter_sets: encoder.parameters.clone(),
                };
                if events
                    .blocking_send(CaptureEvent::Config(config, encoder.hardware))
                    .is_err()
                {
                    return Ok(());
                }
                configured = true;
            }
            let frame = Frame {
                reference: pb::FrameRef {
                    generation,
                    sequence,
                },
                pts: encoded.pts,
                key: encoded.key,
                bytes: encoded.bytes,
            };
            sequence = sequence.wrapping_add(1);
            if encoded.key {
                if events.blocking_send(CaptureEvent::Frame(frame)).is_err() {
                    return Ok(());
                }
            } else if command.blocked && deferred.len() < 4 {
                deferred.push_back(frame);
            } else if !command.blocked
                && !queue_lost
                && events.try_send(CaptureEvent::Frame(frame)).is_err()
            {
                queue_lost = true;
                need_key = true;
            }
        }
        let now = Instant::now();
        if now >= next_input {
            if capture.read(&mut pixels)? {
                ready = true;
                dirty = true;
            }
            let submit =
                ready && (need_key || waiting_key || (!command.blocked && (dirty || followup > 0)));
            if submit && encoder.push(&pixels, origin.elapsed().as_micros() as u64, need_key)? {
                if need_key {
                    waiting_key = true;
                }
                need_key = false;
                dirty = false;
                followup = followup.saturating_sub(1);
                let period = Duration::from_nanos(1_000_000_000 / u64::from(settings.fps));
                next_input = (next_input + period).max(now + period / 2);
            } else if !submit {
                next_input = now + Duration::from_millis(4);
            }
        }
        thread::sleep(Duration::from_millis(1));
    }
}
