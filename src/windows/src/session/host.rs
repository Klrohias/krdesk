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
    p2p::{self, CloudAdmission, Credentials},
    platform::{
        audio,
        desktop::{self, Desktop, Scope},
        input::{InjectionError, Injector},
        video::{Capture, Encoder, MediaFoundation},
    },
    transport::{self, HANDSHAKE},
    wire::{
        self, Control, Frame, MAX_FRAME, PREFACE,
        pb::{self, ControlType},
    },
};

mod cloud_host;

pub struct HostOptions {
    pub port: u16,
    pub cloud_only: bool,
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
    InputStatus(Option<String>),
    NetworkCheck(transport::LoopbackCheck),
    CloudStatus {
        online: bool,
        error: Option<String>,
    },
}

type Events = mpsc::UnboundedSender<HostEvent>;

pub async fn host(
    options: HostOptions,
    cloud: watch::Receiver<Option<Credentials>>,
    events: Events,
    stop: watch::Receiver<bool>,
) -> Result<()> {
    let identity = transport::Store::local()?.identity()?;
    let gate = Gate::new(options.mode, &options.fixed_code);
    run_host(
        (!options.cloud_only).then_some(options.port),
        identity,
        gate,
        Scope::User,
        cloud,
        events,
        stop,
    )
    .await
}

pub async fn run_host(
    port: Option<u16>,
    identity: transport::Identity,
    gate: Gate,
    scope: Scope,
    cloud: watch::Receiver<Option<Credentials>>,
    events: Events,
    mut stop: watch::Receiver<bool>,
) -> Result<()> {
    let endpoint = port
        .map(|port| {
            identity
                .listen(SocketAddr::from((Ipv6Addr::UNSPECIFIED, port)))
                .or_else(|_| identity.listen(SocketAddr::from((Ipv4Addr::UNSPECIFIED, port))))
                .context("无法监听所选 UDP 端口")
        })
        .transpose()?;
    let _ = events.send(HostEvent::Ready {
        fingerprint: identity.pin.display(),
        code: gate.temporary().map(str::to_owned),
    });
    let gate = Arc::new(Mutex::new(gate));
    let limit = Arc::new(Semaphore::new(32));
    let mut sessions = JoinSet::new();
    sessions.spawn(cloud_host::run(
        cloud,
        gate.clone(),
        scope,
        events.clone(),
        stop.clone(),
    ));
    if scope == Scope::Console
        && let Some(endpoint) = &endpoint
    {
        let bound = endpoint.local_addr()?;
        let events = events.clone();
        let pin = identity.pin;
        let mut stop = stop.clone();
        sessions.spawn(async move {
            tokio::select! {
                _ = stop.changed() => {},
                result = transport::check_loopback(bound, pin) => {
                    let _ = events.send(HostEvent::NetworkCheck(result));
                }
            }
        });
    }
    while !*stop.borrow() {
        tokio::select! {
            _ = stop.changed() => break,
            _ = sessions.join_next(), if !sessions.is_empty() => {},
            incoming = async {
                match &endpoint {
                    Some(endpoint) => endpoint.accept().await,
                    None => std::future::pending().await,
                }
            } => {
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
                        if let Err(error) = serve(&peer, gate, scope, &events, stop, None).await {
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
    if let Some(endpoint) = endpoint {
        endpoint.close(0u32.into(), b"host stopped");
    }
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
    scope: Scope,
    events: &Events,
    mut stop: watch::Receiver<bool>,
    cloud: Option<CloudAdmission>,
) -> Result<()> {
    if *stop.borrow() {
        return Ok(());
    }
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
        let rejected = if hello.primary_service != pb::Service::Unspecified as i32
            && hello.primary_service != pb::Service::Desktop as i32
        {
            Some(pb::Result::Unsupported)
        } else if !wire::valid_settings(settings) {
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
            .filter(|&&feature| scope == Scope::Console || feature != "desktop-transition")
            .filter(|feature| hello.features.iter().any(|offered| offered == **feature))
            .map(|feature| (*feature).to_owned())
            .collect();
        let desktop = if desktop::available(scope) {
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
                ..Default::default()
            },
        )
        .await?;
        let auth = control.required().await?;
        ensure!(auth.kind == ControlType::Authenticate, "期望 Authenticate");
        let auth = auth.decode::<pb::Authentication>()?;
        let available = desktop::available(scope);
        let (disconnect, disconnected) = watch::channel(false);
        let result = {
            let mut guard = gate
                .lock()
                .map_err(|_| anyhow::anyhow!("主机认证状态不可用"))?;
            let result = match cloud {
                Some(proof) => {
                    proof.admit(&mut guard, &auth, peer.remote_address().ip(), available)
                }
                None if auth.cloud_session.is_empty() && auth.cloud_proof.is_empty() => guard
                    .admit(
                        &auth.code,
                        peer.remote_address().ip(),
                        available,
                        Instant::now(),
                    ),
                _ => pb::Result::InvalidCode,
            };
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
            features,
            admitted,
            disconnected,
        )))
    };
    let active = tokio::select! {
        _ = stop.changed() => return Ok(()),
        ready = time::timeout(HANDSHAKE, negotiate) => ready??,
    };
    let Some((mut stream, control, settings, features, _admitted, disconnected)) = active else {
        return Ok(());
    };
    let mut active = ActiveHost::new(peer, scope, settings, &features, events.clone());
    let result = active.run(&mut stream, control, stop, disconnected).await;
    let unavailable = active.unavailable;
    active.stop_capture().await;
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
    input_generation: Option<u32>,
}

#[derive(Default)]
struct InputRecovery {
    pending: VecDeque<pb::FrameRef>,
}

impl InputRecovery {
    fn record(&mut self, frame: pb::FrameRef) {
        const MAX_PENDING: usize = 16;
        if self.pending.len() == MAX_PENDING {
            self.pending.pop_front();
        }
        self.pending.push_back(frame);
    }

    fn confirm(&mut self, ack: pb::FrameRef) -> bool {
        if !self.pending.contains(&ack) {
            return false;
        }
        self.reset();
        true
    }

    fn reset(&mut self) {
        self.pending.clear();
    }
}

enum CaptureEvent {
    Switching,
    Config(pb::VideoConfig, bool),
    Frame(Frame),
    Settings(pb::Settings, pb::Result),
    Failed(String),
    InputStatus(Option<String>),
}

struct ActiveHost {
    peer: quinn::Connection,
    input: mpsc::Sender<(u32, pb::Input)>,
    pointer: watch::Sender<Option<(u32, pb::Pointer)>>,
    capture: watch::Sender<CaptureControl>,
    media: mpsc::Receiver<CaptureEvent>,
    worker: Option<thread::JoinHandle<()>>,
    _audio: Option<cpal::Stream>,
    settings: pb::Settings,
    settings_request: u32,
    generation: u32,
    last_move: Instant,
    awaiting: Option<(pb::FrameRef, Instant)>,
    input_recovery: InputRecovery,
    recovering: bool,
    fec: bool,
    text: bool,
    followup: bool,
    transition_status: bool,
    switching: bool,
    unavailable: bool,
    events: Events,
}

impl ActiveHost {
    fn new(
        peer: &quinn::Connection,
        scope: Scope,
        settings: pb::Settings,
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
        let (input, input_rx) = mpsc::channel(128);
        let (pointer, pointer_rx) = watch::channel(None);
        let has = |key: &str| features.iter().any(|value| value == key);
        let text = has("text-input");
        let worker = thread::spawn(move || {
            if let Err(error) = capture_desktop(
                scope,
                settings,
                origin,
                commands,
                &media,
                DesktopInput {
                    reliable: input_rx,
                    pointer: pointer_rx,
                    text,
                },
            ) {
                let _ = media.blocking_send(CaptureEvent::Failed(format!("{error:#}")));
            }
        });
        let audio = match (scope == Scope::User)
            .then(|| audio::loopback(peer.clone(), origin))
            .transpose()
        {
            Ok(audio) => audio,
            Err(error) => {
                let _ = events.send(HostEvent::Detail(format!("系统音频未启用 · {error}")));
                None
            }
        };
        Self {
            peer: peer.clone(),
            input,
            pointer,
            capture,
            media: incoming,
            worker: Some(worker),
            _audio: audio,
            settings,
            settings_request: 0,
            generation: 0,
            last_move: origin,
            awaiting: None,
            input_recovery: InputRecovery::default(),
            recovering: true,
            fec: has("xor8"),
            text,
            followup: has("recovery-followup"),
            transition_status: has("desktop-transition"),
            switching: false,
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
        while !*stop.borrow() && !*disconnect.borrow() {
            tokio::select! {
                _ = stop.changed() => break,
                _ = disconnect.changed() => break,
                record = control.next() => {
                    let Some(record) = record? else { break };
                    match record.kind {
                        ControlType::Close => { record.decode::<pb::Empty>()?; break; },
                        ControlType::Ping => send(stream, ControlType::Pong, &record.decode::<pb::Clock>()?).await?,
                        ControlType::Input => {
                            let input = record.decode::<pb::Input>()?;
                            ensure!(input.event.is_some() && (self.text || !matches!(input.event, Some(pb::input::Event::Text(_)))), "无效输入事件");
                            if let Some(generation) = self.capture.borrow().input_generation {
                                self.input.try_send((generation, input)).context("主机输入队列已满")?;
                            }
                        }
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
                            // A delayed acknowledgment still confirms the same desktop for input.
                            // Dependent video frames require the latest recovery acknowledgment.
                            if self.input_recovery.confirm(ack) {
                                self.capture.send_modify(|control| {
                                    control.input_generation = Some(ack.generation);
                                });
                            }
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
                        if let Some(generation) = self.capture.borrow().input_generation {
                            self.pointer.send_replace(Some((generation, pointer)));
                        }
                    }
                }
                event = self.media.recv() => match event {
                    Some(CaptureEvent::Switching) => {
                        self.recovering = true;
                        self.awaiting = None;
                        self.generation = 0;
                        self.input_recovery.reset();
                        recovery.abort_all();
                        self.capture.send_modify(|control| { control.blocked = true; control.input_generation = None; });
                        let _ = self.events.send(HostEvent::Detail("正在切换 Windows 桌面".into()));
                        if self.transition_status && !self.switching {
                            send(stream, ControlType::Status, &pb::Status { desktop: pb::Desktop::Unavailable as i32 }).await?;
                        }
                        self.switching = true;
                    }
                    Some(CaptureEvent::Config(config, hardware)) => {
                        if self.transition_status && self.switching {
                            send(stream, ControlType::Status, &pb::Status { desktop: pb::Desktop::Available as i32 }).await?;
                        }
                        self.switching = false;
                        self.generation = config.generation;
                        self.recovering = true;
                        self.awaiting = None;
                        self.input_recovery.reset();
                        self.capture.send_modify(|control| { control.blocked = true; control.input_generation = None; });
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
                            if self.capture.borrow().input_generation.is_none() {
                                self.input_recovery.record(frame.reference);
                            }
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
                    Some(CaptureEvent::InputStatus(error)) => {
                        let _ = self.events.send(HostEvent::InputStatus(error));
                    }
                    None => break,
                },
                result = recovery.join_next(), if !recovery.is_empty() => {
                    if let Some(Ok((reference, Err(_)))) = result
                        && self.awaiting.is_some_and(|(waiting, _)| waiting == reference)
                    { self.request_keyframe(); }
                }
                _ = timer.tick() => {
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

    async fn stop_capture(&mut self) {
        self.capture.send_modify(|control| control.stop = true);
        self.media.close();
        if let Some(worker) = self.worker.take() {
            let joined = tokio::task::spawn_blocking(move || worker.join());
            let _ = time::timeout(Duration::from_millis(450), joined).await;
        }
    }
}

impl Drop for ActiveHost {
    fn drop(&mut self) {
        self.capture.send_modify(|control| control.stop = true);
        self.media.close();
    }
}

struct DesktopInput {
    reliable: mpsc::Receiver<(u32, pb::Input)>,
    pointer: watch::Receiver<Option<(u32, pb::Pointer)>>,
    text: bool,
}

fn capture_desktop(
    scope: Scope,
    settings: pb::Settings,
    origin: Instant,
    commands: watch::Receiver<CaptureControl>,
    events: &mpsc::Sender<CaptureEvent>,
    mut input: DesktopInput,
) -> Result<()> {
    let mut quality = CaptureQuality {
        settings,
        generation: 0,
        update: None,
    };
    let mut unavailable_since = Instant::now();
    let mut prefer_bitmap = false;
    loop {
        if commands.borrow().stop || events.is_closed() {
            return Ok(());
        }
        let mut run_desktop = || {
            let desktop = Desktop::open_for_capture(scope)?;
            // DXGI, Media Foundation and SendInput belong to this desktop thread.
            let _attached = (scope == Scope::Console)
                .then(|| desktop.attach())
                .transpose()?;
            let display = desktop::display()?;
            capture_attached(
                scope,
                &desktop,
                display,
                &mut quality,
                origin,
                &commands,
                events,
                &mut input,
                &mut unavailable_since,
                prefer_bitmap,
            )
        };
        let result = if scope == Scope::Console {
            // A transform or driver may create thread-owned windows. Windows
            // requires a fresh thread to attach to another desktop in that case.
            thread::scope(|thread| thread.spawn(run_desktop).join())
                .unwrap_or_else(|_| Err(anyhow::anyhow!("Windows 桌面采集线程异常退出")))
        } else {
            run_desktop()
        };
        if commands.borrow().stop || events.is_closed() {
            return Ok(());
        }
        if scope == Scope::User {
            return result.and_then(|_| anyhow::bail!("当前 Windows 桌面不可用"));
        }
        if unavailable_since.elapsed() > Duration::from_secs(20) {
            return result
                .context("切换 Windows 桌面超时")
                .and_then(|_| anyhow::bail!("切换 Windows 桌面超时"));
        }
        prefer_bitmap = result.is_err();
        if prefer_bitmap {
            let _ = events.try_send(CaptureEvent::Switching);
        }
        while input.reliable.try_recv().is_ok() {}
        thread::sleep(Duration::from_millis(80));
    }
}

struct CaptureQuality {
    settings: pb::Settings,
    generation: u32,
    update: Option<u32>,
}

#[allow(clippy::too_many_arguments)]
fn capture_attached(
    scope: Scope,
    desktop: &Desktop,
    display: RECT,
    quality: &mut CaptureQuality,
    origin: Instant,
    commands: &watch::Receiver<CaptureControl>,
    events: &mpsc::Sender<CaptureEvent>,
    input: &mut DesktopInput,
    unavailable_since: &mut Instant,
    prefer_bitmap: bool,
) -> Result<()> {
    let _mf = MediaFoundation::start()?;
    let mut capture = Capture::open_desktop_backend(display, desktop.secure(), prefer_bitmap)?;
    let (width, height) = (capture.width, capture.height);
    let mut encoder = Encoder::new(width, height, quality.settings)?;
    quality.generation = quality.generation.wrapping_add(1).max(1);
    let mut injector = Injector::new(display);
    let mut pixels = vec![0; (width * height * 3 / 2) as usize];
    let mut sequence = 0u32;
    let mut configured = false;
    let mut ready = false;
    let mut dirty = false;
    let mut need_key = true;
    let mut request = 0;
    let mut followup_epoch = 0;
    let mut followup = 0u32;
    let mut next_input = Instant::now();
    let mut last_output = Instant::now();
    let mut waiting_key = false;
    let mut queue_lost = false;
    let mut deferred = VecDeque::with_capacity(4);
    let mut checked_display = Instant::now();
    let mut checked_desktop = Instant::now();
    let first_frame_deadline = Instant::now() + Duration::from_secs(4);
    let input_allowed = desktop.input_error().is_none();
    let mut last_input_error = desktop.input_error().map(str::to_owned);
    let _ = events.blocking_send(CaptureEvent::InputStatus(last_input_error.clone()));
    let mut report_input = |result: Result<bool>| -> Result<()> {
        let error = match result {
            Ok(false) => return Ok(()),
            Ok(true) => None,
            Err(error) if error.is::<InjectionError>() => Some(error.to_string()),
            Err(error) => return Err(error),
        };
        if error != last_input_error {
            let _ = events.blocking_send(CaptureEvent::InputStatus(error.clone()));
            last_input_error = error;
        }
        Ok(())
    };
    loop {
        let command = *commands.borrow();
        if command.stop || events.is_closed() {
            return Ok(());
        }
        let pending_input =
            !input.reliable.is_empty() || input.pointer.has_changed().unwrap_or(false);
        if pending_input || checked_desktop.elapsed() >= Duration::from_millis(50) {
            checked_desktop = Instant::now();
            if !Desktop::open(scope).is_ok_and(|current| desktop.same(&current)) {
                let _ = events.blocking_send(CaptureEvent::Switching);
                return Ok(());
            }
        }
        if checked_display.elapsed() >= Duration::from_millis(250) {
            checked_display = Instant::now();
            if desktop::display().ok() != Some(display) {
                let _ = events.blocking_send(CaptureEvent::Switching);
                return Ok(());
            }
        }
        for _ in 0..32 {
            let Ok((generation, event)) = input.reliable.try_recv() else {
                break;
            };
            if input_allowed
                && command.input_generation == Some(generation)
                && generation == quality.generation
            {
                report_input(injector.receive(event, input.text))?;
            }
        }
        if input.pointer.has_changed().unwrap_or(false)
            && let Some((generation, position)) = *input.pointer.borrow_and_update()
            && input_allowed
            && command.input_generation == Some(generation)
            && generation == quality.generation
        {
            report_input(injector.pointer(position))?;
        }
        if let Some((id, requested)) = command.update
            && Some(id) != quality.update
        {
            quality.update = Some(id);
            let result = match Encoder::new(width, height, requested) {
                Ok(replacement) => {
                    report_input(injector.release_all())?;
                    encoder = replacement;
                    quality.settings = requested;
                    quality.generation = quality.generation.wrapping_add(1).max(1);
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
                .blocking_send(CaptureEvent::Settings(quality.settings, result))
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
            encoder = Encoder::software(width, height, quality.settings)?;
            if configured {
                report_input(injector.release_all())?;
                quality.generation = quality.generation.wrapping_add(1).max(1);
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
                    generation: quality.generation,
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
                    generation: quality.generation,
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
            ensure!(
                ready || Instant::now() < first_frame_deadline,
                "Windows 桌面未返回首帧"
            );
            if ready {
                *unavailable_since = Instant::now();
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
                let fps = if capture.uses_bitmap() {
                    quality.settings.fps.min(20)
                } else {
                    quality.settings.fps
                };
                let period = Duration::from_nanos(1_000_000_000 / u64::from(fps));
                next_input = (next_input + period).max(now + period / 2);
            } else if !submit {
                next_input = now + Duration::from_millis(4);
            }
        }
        thread::sleep(Duration::from_millis(1));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn delayed_recovery_ack_enables_input_only_for_its_desktop() {
        let mut recovery = InputRecovery::default();
        let first = pb::FrameRef {
            generation: 1,
            sequence: 0,
        };
        let retry = pb::FrameRef {
            generation: 1,
            sequence: 4,
        };
        recovery.record(first);
        recovery.record(retry);
        assert!(recovery.confirm(first));
        assert!(!recovery.confirm(retry));

        recovery.record(retry);
        recovery.reset();
        let current = pb::FrameRef {
            generation: 2,
            sequence: 0,
        };
        recovery.record(current);
        assert!(!recovery.confirm(retry));
        assert!(recovery.confirm(current));
    }
}
