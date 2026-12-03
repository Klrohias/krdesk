mod host;
mod pages;

use host::ServiceStatus;

use std::{cell::Cell, rc::Rc, sync::Arc};

use anyhow::{Result, ensure};
use gpui::{
    AnyWindowHandle, App, Application, Bounds, ClipboardItem, Context, Entity, FocusHandle,
    IntoElement, Modifiers, MouseButton, Pixels, Point, Render, RenderImage, ScrollHandle,
    SharedString, Subscription, TitlebarOptions, Window, WindowBounds, WindowControlArea,
    WindowOptions, canvas, div, point, prelude::*, px, rgb, size,
};
use gpui_component::{
    Disableable, Root, Theme, ThemeMode,
    button::{Button, ButtonVariants},
    input::{Input, InputEvent, InputState},
};
use tokio::{
    runtime::{Builder, Runtime},
    sync::{mpsc, oneshot, watch},
};

use crate::{
    auth::{self, CodeMode},
    p2p::Credentials,
    platform::tray::{Action as TrayAction, Tray},
    preferences::{self, HostMode, IncomingMode, Preferences, RecentTarget, Target},
    service,
    session::{
        self, HostEvent, HostOptions, ViewCommand, ViewEvent, ViewStats, ViewerOptions,
        ViewerTarget,
    },
    transport::Store,
    wire::{
        DEFAULT_PORT,
        pb::{
            self,
            input::{self, Event},
        },
    },
};
use pages::{CloudState, Destination, SettingsTab};

const BG: u32 = 0x111519;
const PANEL: u32 = 0x1a2026;
const LINE: u32 = 0x333f48;
const TEXT: u32 = 0xe9eff1;
const MUTED: u32 = 0xa2b1b8;
const ACCENT: u32 = 0x89e3cb;
const ALERT: u32 = 0xffb598;

pub fn run() {
    let app = Application::new();
    app.run(move |cx| {
        gpui_component::init(cx);
        gpui_component::set_locale("zh-CN");
        Theme::change(ThemeMode::Dark, None, cx);
        let theme = Theme::global_mut(cx);
        theme.background = rgb(PANEL).into();
        theme.foreground = rgb(TEXT).into();
        theme.border = rgb(LINE).into();
        theme.input = rgb(0x46545d).into();
        theme.primary = rgb(ACCENT).into();
        theme.primary_hover = rgb(0xa5f0dd).into();
        theme.primary_active = rgb(0x6dc7b2).into();
        theme.primary_foreground = rgb(0x102a27).into();
        theme.secondary = rgb(0x28323a).into();
        theme.secondary_hover = rgb(0x35444f).into();
        theme.secondary_active = rgb(0x243038).into();
        theme.secondary_foreground = rgb(TEXT).into();
        theme.muted_foreground = rgb(MUTED).into();
        theme.ring = rgb(ACCENT).into();
        let runtime = Arc::new(
            Builder::new_multi_thread()
                .enable_all()
                .build()
                .expect("failed to start QUIC runtime"),
        );
        cx.on_window_closed(|cx| {
            if cx.windows().is_empty() {
                cx.quit();
            }
        })
        .detach();
        let bounds = Bounds::centered(None, size(px(1110.), px(700.)), cx);
        match cx.open_window(
            WindowOptions {
                titlebar: Some(TitlebarOptions {
                    title: Some("krdesk".into()),
                    appears_transparent: true,
                    ..Default::default()
                }),
                window_bounds: Some(WindowBounds::Windowed(bounds)),
                window_min_size: Some(size(px(950.), px(580.))),
                ..Default::default()
            },
            |window, cx| {
                let app = cx.new(|cx| Desk::new(runtime, window, cx));
                cx.new(|cx| Root::new(app, window, cx))
            },
        ) {
            Ok(_) => cx.activate(true),
            Err(error) => {
                eprintln!("krdesk: {error:#}");
                cx.quit();
            }
        }
    });
}

fn field(
    window: &mut Window,
    cx: &mut Context<Desk>,
    value: impl Into<SharedString>,
    placeholder: &'static str,
    masked: bool,
) -> Entity<InputState> {
    cx.new(|cx| {
        InputState::new(window, cx)
            .default_value(value)
            .placeholder(placeholder)
            .masked(masked)
    })
}

struct HostHandle {
    stop: watch::Sender<bool>,
    cloud: watch::Sender<Option<Credentials>>,
    cloud_online: bool,
    cloud_error: Option<String>,
    finished: watch::Receiver<bool>,
    disconnect: Option<watch::Sender<bool>>,
    connected: bool,
    fingerprint: Option<String>,
    code: Option<String>,
    detail: String,
    input_error: Option<String>,
}

struct ViewHandle {
    stop: watch::Sender<bool>,
    commands: mpsc::Sender<ViewCommand>,
    pointer: watch::Sender<Option<pb::Pointer>>,
    target: RecentTarget,
    trust: Option<(String, oneshot::Sender<bool>)>,
    active: bool,
    visible: bool,
    text: bool,
    text_open: bool,
    muted: bool,
    image: Option<Arc<RenderImage>>,
    desktop_switching: bool,
    detail: String,
    sequence: u32,
    modifiers: Modifiers,
    settings: pb::Settings,
    stats: Option<ViewStats>,
    quality_open: bool,
    quality_error: Option<String>,
    controls_open: bool,
    info_open: bool,
    quality_pending: bool,
    remote_buttons: [bool; 3],
}

struct Desk {
    runtime: Arc<Runtime>,
    window: AnyWindowHandle,
    preferences: Preferences,
    preferences_status: String,
    destination: Destination,
    page_scroll: ScrollHandle,
    direct_form_y: Cell<Option<Pixels>>,
    settings_tab: SettingsTab,
    cloud: CloudState,
    fixed_saved: bool,
    startup: bool,
    service: ServiceStatus,
    service_busy: bool,
    service_revision: u64,
    tray: Option<Tray>,
    address: Entity<InputState>,
    view_code: Entity<InputState>,
    code_prompt: Option<RecentTarget>,
    host_port: Entity<InputState>,
    fixed_code: Entity<InputState>,
    bitrate: Entity<InputState>,
    session_bitrate: Entity<InputState>,
    session_fps: u32,
    committed: Entity<InputState>,
    mode: CodeMode,
    fps: u32,
    host: Option<HostHandle>,
    viewer: Option<ViewHandle>,
    host_status: String,
    view_status: String,
    show_host_fingerprint: bool,
    cloud_view_status: Option<(uuid::Uuid, String)>,
    viewport: Rc<Cell<Option<Bounds<Pixels>>>>,
    focus: FocusHandle,
    _subscriptions: Vec<Subscription>,
}

impl Desk {
    fn new(runtime: Arc<Runtime>, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let (preferences, preferences_status) = match Preferences::load() {
            Ok(preferences) => (preferences, String::new()),
            Err(error) => (
                Preferences::default(),
                format!("无法读取本地设置 · {error}"),
            ),
        };
        let fixed_saved =
            preferences::read_secret("fixed-code").is_ok_and(|secret| secret.is_some());
        let cloud = CloudState::new(&preferences, window, cx);
        cx.defer_in(window, |this, _, cx| {
            this.restore_cloud(cx);
        });
        Self::observe_service(runtime.clone(), cx);
        Self::observe_cloud(cx);
        let focus = cx.focus_handle();
        let committed = field(window, cx, "", "输入要发送的文字", false);
        let view_code = field(window, cx, "", "主机显示的访问码", true);
        let address = field(window, cx, "", "IP 地址、主机名或主机:端口", false);
        let fixed_code = field(window, cx, "", "8–64 个 UTF-8 字节", true);
        let (tray_actions, mut actions) = mpsc::unbounded_channel();
        let tray = Tray::new(window, tray_actions).ok();
        let desk = cx.weak_entity();
        window.on_window_should_close(cx, move |_, cx| {
            desk.update(cx, |this, _| {
                if this.service_busy || this.cloud_mutating() {
                    return false;
                }
                if this.host.is_some()
                    && let Some(tray) = &this.tray
                {
                    if let Some(view) = &this.viewer {
                        view.stop.send_replace(true);
                    }
                    tray.hide();
                    return false;
                }
                this.stop_for_exit();
                true
            })
            .unwrap_or(true)
        });
        cx.spawn(async move |this, cx| {
            while let Some(action) = actions.recv().await {
                if this
                    .update(cx, |this, cx| this.tray_action(action, cx))
                    .is_err()
                {
                    break;
                }
            }
        })
        .detach();
        let subscriptions = vec![
            cx.on_app_quit(|this, _| {
                this.stop_for_exit();
                this.tray.take();
                std::future::ready(())
            }),
            cx.observe_window_activation(window, |this, window, _| {
                if !window.is_window_active() {
                    this.release_input();
                }
            }),
            cx.on_blur(&focus, window, |this, _, _| this.release_input()),
            cx.subscribe_in(&fixed_code, window, |this, _, event, window, cx| {
                if matches!(event, InputEvent::PressEnter { .. }) {
                    this.save_fixed(window, cx);
                }
            }),
            cx.subscribe_in(&cloud.password, window, |this, _, event, window, cx| {
                if matches!(event, InputEvent::PressEnter { .. }) {
                    this.login_cloud(window, cx);
                }
            }),
            cx.subscribe_in(&cloud.name, window, |this, _, event, _, cx| {
                if matches!(event, InputEvent::PressEnter { .. }) {
                    this.rename_cloud(cx);
                }
            }),
            cx.subscribe_in(&cloud.address, window, |this, _, event, _, cx| {
                if matches!(event, InputEvent::PressEnter { .. }) {
                    let address = this.cloud.address.read(cx).value().to_string();
                    this.configure_cloud(this.preferences.cloud_enabled, address, cx);
                }
            }),
            cx.subscribe_in(&committed, window, |this, _, event, window, cx| {
                if matches!(event, InputEvent::PressEnter { .. }) {
                    this.send_text(window, cx);
                }
            }),
            cx.subscribe_in(&view_code, window, |this, _, event, window, cx| {
                if matches!(event, InputEvent::PressEnter { .. }) {
                    this.submit_code(window, cx);
                }
            }),
            cx.subscribe_in(&address, window, |this, _, event, window, cx| {
                if matches!(event, InputEvent::PressEnter { .. }) {
                    this.connect(window, cx);
                }
            }),
        ];
        Self {
            runtime,
            window: window.window_handle(),
            preferences_status,
            destination: Destination::Assistance,
            page_scroll: ScrollHandle::new(),
            direct_form_y: Cell::new(None),
            settings_tab: SettingsTab::Remote,
            cloud,
            fixed_saved,
            startup: preferences::startup_enabled(),
            service: ServiceStatus::Checking,
            service_busy: false,
            service_revision: 0,
            tray,
            focus,
            committed,
            view_code,
            address,
            code_prompt: None,
            host_port: field(
                window,
                cx,
                preferences.host_port.to_string(),
                "UDP 端口",
                false,
            ),
            fixed_code,
            bitrate: field(
                window,
                cx,
                (f64::from(preferences.bitrate) / 1_000_000.).to_string(),
                "0.5–50",
                false,
            ),
            session_bitrate: field(window, cx, "", "0.5–50", false),
            session_fps: preferences.fps,
            mode: preferences.code_mode,
            fps: preferences.fps,
            preferences,
            host: None,
            viewer: None,
            host_status: String::new(),
            view_status: String::new(),
            show_host_fingerprint: false,
            cloud_view_status: None,
            viewport: Rc::new(Cell::new(None)),
            _subscriptions: subscriptions,
        }
    }

    fn endpoint(&self, cx: &App) -> Result<(String, u16)> {
        direct_endpoint(&self.address.read(cx).value(), &DEFAULT_PORT.to_string())
    }

    fn quality(&self, cx: &App) -> Result<pb::Settings> {
        quality(&self.bitrate.read(cx).value(), self.fps)
    }

    fn navigate(&mut self, destination: Destination) {
        if self.destination != destination {
            self.destination = destination;
            self.page_scroll.set_offset(point(px(0.), px(0.)));
        }
    }

    fn start_host(&mut self, cx: &mut Context<Self>) {
        if self.host.is_some() {
            return;
        }
        let options = self.host_options(true);
        match options {
            Ok(options) => {
                let (stop, stopped) = watch::channel(false);
                let (events, mut incoming) = mpsc::unbounded_channel();
                let (completed, finished) = watch::channel(false);
                let (cloud, cloud_changes) = watch::channel(self.host_cloud_credentials());
                let task =
                    self.runtime
                        .spawn(session::host(options, cloud_changes, events, stopped));
                self.host_status.clear();
                self.host = Some(HostHandle {
                    stop,
                    cloud,
                    cloud_online: false,
                    cloud_error: None,
                    finished,
                    disconnect: None,
                    connected: false,
                    fingerprint: None,
                    code: None,
                    detail: String::new(),
                    input_error: None,
                });
                cx.spawn(async move |this, cx| {
                    while let Some(event) = incoming.recv().await {
                        if this
                            .update(cx, |this, cx| {
                                if let Some(host) = &mut this.host {
                                    match event {
                                        HostEvent::Ready { fingerprint, code } => {
                                            host.fingerprint = Some(fingerprint);
                                            host.code = code;
                                        }
                                        HostEvent::Active {
                                            connected,
                                            code,
                                            disconnect,
                                        } => {
                                            host.connected = connected;
                                            host.code = code;
                                            host.disconnect = disconnect;
                                            if !connected {
                                                host.input_error = None;
                                            }
                                        }
                                        HostEvent::Detail(detail) => host.detail = detail,
                                        HostEvent::InputStatus(error) => host.input_error = error,
                                        HostEvent::NetworkCheck(_) => {}
                                        HostEvent::CloudStatus { online, error } => {
                                            host.cloud_online = online;
                                            host.cloud_error = error;
                                        }
                                    }
                                    this.update_tray();
                                    cx.notify();
                                }
                            })
                            .is_err()
                        {
                            return;
                        }
                    }
                    let status = task
                        .await
                        .map_err(anyhow::Error::from)
                        .and_then(|result| result);
                    let _ = this.update(cx, |this, cx| {
                        this.host = None;
                        this.update_tray();
                        if !this.service_busy {
                            this.host_status = status
                                .err()
                                .map_or_else(String::new, |error| format!("{error:#}"));
                        }
                        cx.notify();
                    });
                    completed.send_replace(true);
                })
                .detach();
            }
            Err(error) => self.host_status = error.to_string(),
        }
        cx.notify();
    }

    fn stop_host(&mut self, cx: &mut Context<Self>) {
        if let Some(host) = &self.host {
            host.stop.send_replace(true);
        }
        cx.notify();
    }

    fn stop_for_exit(&self) {
        if let Some(host) = &self.host {
            host.stop.send_replace(true);
        }
        if let Some(view) = &self.viewer {
            view.stop.send_replace(true);
        }
    }

    fn update_tray(&mut self) {
        let state = self.host_snapshot();
        if let Some(tray) = &mut self.tray {
            tray.update(state.enabled, state.connected);
        }
    }

    fn tray_action(&mut self, action: TrayAction, cx: &mut Context<Self>) {
        match action {
            TrayAction::Show => {
                if let Some(tray) = &self.tray {
                    tray.show();
                }
            }
            TrayAction::ToggleHost => {
                self.toggle_host(cx);
                if !self.host_status.is_empty()
                    && let Some(tray) = &self.tray
                {
                    tray.show();
                }
            }
            TrayAction::Disconnect => self.disconnect_host(cx),
            TrayAction::Quit => {
                if !self.service_busy && !self.cloud_mutating() {
                    self.stop_for_exit();
                    cx.quit();
                }
            }
        }
    }

    fn connect(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.viewer.is_some() || self.code_prompt.is_some() {
            return;
        }
        let target = (|| -> Result<_> {
            let address = self.address.read(cx).value();
            let address = address.trim();
            if self.preferences.cloud_enabled
                && !address.is_empty()
                && address.bytes().all(|byte| byte.is_ascii_digit())
            {
                return self.assistance_target(address);
            }
            let (host, port) = self.endpoint(cx)?;
            Ok(RecentTarget::Direct(Target { host, port }))
        })();
        match target {
            Ok(target) => {
                self.view_status.clear();
                self.code_prompt = Some(target);
                self.view_code
                    .update(cx, |field, cx| field.set_value("", window, cx));
                cx.on_next_frame(window, |this, window, cx| {
                    this.view_code
                        .update(cx, |field, cx| field.focus(window, cx))
                });
                cx.notify();
            }
            Err(error) => {
                self.view_status = error.to_string();
                cx.notify();
            }
        }
    }

    fn submit_code(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(target) = self.code_prompt.clone() else {
            return;
        };
        let options = (|| -> Result<_> {
            let access_code = self.view_code.read(cx).value().to_string();
            ensure!(
                auth::valid_code(&access_code),
                "请输入 8 至 64 字节的主机验证码"
            );
            let viewer_target = match &target {
                RecentTarget::Direct(target) => ViewerTarget::Direct {
                    target: target.clone(),
                    access_code,
                },
                RecentTarget::Assistance { public_id, .. } => {
                    ensure!(
                        self.assistance_target(public_id)?.same_device(&target),
                        "云平台账号已变更，请重新连接"
                    );
                    ViewerTarget::Cloud {
                        credentials: self.assistance_credentials(public_id)?,
                        target: crate::p2p::Target::Assistance(public_id.clone()),
                        access_code,
                    }
                }
                RecentTarget::Cloud { .. } => {
                    unreachable!("same-account sessions do not prompt for codes")
                }
            };
            Ok(ViewerOptions {
                target: viewer_target,
                settings: self.quality(cx)?,
            })
        })();
        match options {
            Ok(options) => {
                self.dismiss_code(window, cx);
                self.start_viewer(options, target, cx);
            }
            Err(error) => {
                self.view_status = error.to_string();
                cx.notify();
            }
        }
    }

    fn dismiss_code(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.code_prompt = None;
        self.view_status.clear();
        self.view_code
            .update(cx, |field, cx| field.set_value("", window, cx));
        cx.notify();
    }

    fn start_viewer(
        &mut self,
        options: ViewerOptions,
        target: RecentTarget,
        cx: &mut Context<Self>,
    ) {
        if self.viewer.is_some() {
            return;
        }
        let (stop, stopped) = watch::channel(false);
        let view_stop = stop.clone();
        let (events, mut incoming) = mpsc::unbounded_channel();
        let (commands, command_rx) = mpsc::channel(128);
        let (pointer, pointer_rx) = watch::channel(None);
        let (images, mut image_rx) = watch::channel(None);
        let settings = options.settings;
        let task = self.runtime.spawn(session::viewer(
            options, events, command_rx, pointer_rx, images, stopped,
        ));
        match &target {
            RecentTarget::Direct(_) | RecentTarget::Assistance { .. } => self.view_status.clear(),
            RecentTarget::Cloud { .. } => self.cloud_view_status = None,
        }
        self.viewer = Some(ViewHandle {
            stop,
            commands,
            pointer,
            target,
            trust: None,
            active: false,
            visible: false,
            text: false,
            text_open: false,
            muted: false,
            image: None,
            desktop_switching: false,
            detail: "正在连接".into(),
            sequence: 0,
            modifiers: Modifiers::default(),
            settings,
            stats: None,
            quality_open: false,
            quality_error: None,
            controls_open: false,
            info_open: false,
            quality_pending: false,
            remote_buttons: [false; 3],
        });
        let window = self.window;
        cx.spawn(async move |this, cx| {
            while let Some(event) = incoming.recv().await {
                if this
                    .update(cx, |this, cx| {
                        if let Some(view) = &mut this.viewer {
                            match event {
                                ViewEvent::Trust {
                                    fingerprint,
                                    answer,
                                } => view.trust = Some((fingerprint, answer)),
                                ViewEvent::Active { text, settings } => {
                                    view.active = true;
                                    view.visible = true;
                                    view.text = text;
                                    view.settings = settings;
                                    view.detail = "等待远端画面".into();
                                    this.preferences.record(
                                        view.target.clone(),
                                        time::OffsetDateTime::now_utc(),
                                    );
                                    if let Err(error) = this.preferences.save() {
                                        this.preferences_status =
                                            format!("无法保存最近连接 · {error}");
                                    }
                                }
                                ViewEvent::Settings { settings, message } => {
                                    view.settings = settings;
                                    view.quality_pending = false;
                                    view.quality_error = Some(message);
                                }
                                ViewEvent::Stats(stats) => view.stats = Some(stats),
                                ViewEvent::Detail(detail) => view.detail = detail,
                                ViewEvent::DesktopSwitching(switching) => {
                                    view.desktop_switching = switching;
                                    view.remote_buttons = [false; 3];
                                    view.modifiers = Modifiers::default();
                                }
                            }
                            cx.notify();
                        }
                    })
                    .is_err()
                {
                    return;
                }
            }
            let status = task
                .await
                .map_err(anyhow::Error::from)
                .and_then(|result| result);
            let _ = window.update(cx, |_, window, _| {
                if window.is_fullscreen() {
                    window.toggle_fullscreen();
                }
            });
            let _ = this.update(cx, |this, cx| {
                this.viewport.set(None);
                let message = status
                    .err()
                    .map_or_else(|| "连接已结束".to_owned(), |error| format!("{error:#}"));
                if let Some(view) = this.viewer.take() {
                    if let Some(image) = view.image {
                        cx.drop_image(image, None);
                    }
                    match view.target {
                        RecentTarget::Direct(_) | RecentTarget::Assistance { .. } => {
                            this.view_status = message
                        }
                        RecentTarget::Cloud { device, .. } => {
                            this.cloud_view_status = Some((device, message))
                        }
                    }
                }
                cx.notify();
            });
        })
        .detach();
        cx.spawn(async move |this, cx| {
            while image_rx.changed().await.is_ok() {
                let image = image_rx.borrow_and_update().clone();
                if this
                    .update(cx, |this, cx| {
                        if let Some(view) = &mut this.viewer
                            && view.stop.same_channel(&view_stop)
                        {
                            if let Some(old) = std::mem::replace(&mut view.image, image) {
                                cx.drop_image(old, None);
                            }
                            cx.notify();
                        }
                    })
                    .is_err()
                {
                    break;
                }
            }
        })
        .detach();
        cx.notify();
    }

    fn command(&mut self, command: ViewCommand) -> bool {
        let Some(view) = &mut self.viewer else {
            return false;
        };
        if view.commands.try_send(command).is_ok() {
            return true;
        }
        view.stop.send_replace(true);
        false
    }

    fn input(&mut self, event: Event) {
        if self
            .viewer
            .as_ref()
            .is_some_and(|view| view.desktop_switching)
        {
            return;
        }
        self.command(ViewCommand::Input(pb::Input { event: Some(event) }));
    }

    fn release_input(&mut self) {
        if let Some(view) = &mut self.viewer
            && view.active
        {
            view.modifiers = Modifiers::default();
            view.remote_buttons = [false; 3];
            self.input(Event::ReleaseAll(pb::Empty {}));
        }
    }

    fn pointer(&mut self, position: Point<Pixels>, clamp: bool) -> Option<pb::Pointer> {
        if self
            .viewer
            .as_ref()
            .is_some_and(|view| view.desktop_switching)
        {
            return None;
        }
        let bounds = self.viewport.get()?;
        if !clamp && !bounds.contains(&position) {
            return None;
        }
        let view = self.viewer.as_mut()?;
        view.sequence = view.sequence.wrapping_add(1);
        let normalize = |position: Pixels, length: Pixels| {
            (f32::from(position) / f32::from(length))
                .clamp(0., 1.)
                .mul_add(65535., 0.)
                .round() as u32
        };
        Some(pb::Pointer {
            sequence: view.sequence,
            x: normalize(position.x - bounds.left(), bounds.size.width),
            y: normalize(position.y - bounds.top(), bounds.size.height),
        })
    }

    fn mouse_button(
        &mut self,
        button: MouseButton,
        position: Point<Pixels>,
        clicks: usize,
        down: bool,
    ) -> bool {
        let index = match button {
            MouseButton::Left => 0,
            MouseButton::Right => 1,
            MouseButton::Middle => 2,
            _ => return false,
        };
        if !down
            && !self
                .viewer
                .as_ref()
                .is_some_and(|view| view.remote_buttons[index])
        {
            return false;
        }
        let Some(pointer) = self.pointer(position, !down) else {
            return false;
        };
        if let Some(view) = &mut self.viewer {
            view.remote_buttons[index] = down;
        }
        self.input(Event::Button(input::Button {
            button: index as u32,
            down: Some(down),
            pointer: Some(pointer),
            clicks: Some(clicks.min(255) as u32),
        }));
        true
    }

    fn key(&mut self, key: &str, down: bool) -> bool {
        if let Some(usage) = hid_usage(key) {
            self.input(Event::Key(input::Key {
                usage,
                down: Some(down),
            }));
            true
        } else {
            false
        }
    }

    fn modifiers(&mut self, modifiers: Modifiers) {
        let Some(view) = &mut self.viewer else { return };
        let previous = std::mem::replace(&mut view.modifiers, modifiers);
        for (usage, before, after) in [
            (224, previous.control, modifiers.control),
            (225, previous.shift, modifiers.shift),
            (226, previous.alt, modifiers.alt),
            (227, previous.platform, modifiers.platform),
        ] {
            if before != after {
                self.input(Event::Key(input::Key {
                    usage,
                    down: Some(after),
                }));
            }
        }
    }

    fn send_text(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let text = self.committed.read(cx).value();
        let mut start = 0;
        while start < text.len() {
            let mut end = (start + 900).min(text.len());
            while !text.is_char_boundary(end) {
                end -= 1;
            }
            self.input(Event::Text(text[start..end].to_owned()));
            start = end;
        }
        self.committed
            .update(cx, |field, cx| field.set_value("", window, cx));
    }

    fn render_home(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let view = self.viewer.as_ref();
        let connecting = view.is_some();
        let connected = view.is_some_and(|view| view.active);
        let desk = cx.weak_entity();
        div()
            .flex()
            .flex_col()
            .gap_6()
            .child(
                div()
                    .text_sm()
                    .text_color(rgb(MUTED))
                    .child("允许他人连接这台电脑，或发起到另一台设备的远程连接。"),
            )
            .child(self.host_card(cx))
            .child(
                panel()
                    .relative()
                    .child(
                        canvas(
                            move |bounds, _, cx| {
                                if let Some(desk) = desk.upgrade() {
                                    let desk = desk.read(cx);
                                    let offset = desk.page_scroll.offset().y;
                                    desk.direct_form_y.set(Some(
                                        desk.page_scroll.bounds().top() - bounds.top() + offset,
                                    ));
                                }
                            },
                            |_, (), _, _| {},
                        )
                        .absolute()
                        .top_0()
                        .left_0()
                        .size(px(1.)),
                    )
                    .child(card_title("发起远程连接", Symbol::Outgoing))
                    .child(field_row(
                        if self.preferences.cloud_enabled {
                            "设备 ID 或远程地址"
                        } else {
                            "远程地址"
                        },
                        Input::new(&self.address).disabled(connecting),
                    ))
                    .when_some(view.filter(|view| !view.active), |card, view| {
                        card.child(note(view.detail.clone(), MUTED))
                    })
                    .when(!self.view_status.is_empty(), |card| {
                        card.child(note(self.view_status.clone(), ALERT))
                    })
                    .child(
                        div()
                            .flex()
                            .gap_2()
                            .items_center()
                            .when(connected, |actions| {
                                actions.child(
                                    Button::new("resume-view")
                                        .primary()
                                        .label("返回远程会话")
                                        .on_click(cx.listener(|this, _, _, cx| {
                                            if let Some(view) = &mut this.viewer {
                                                view.visible = true;
                                            }
                                            cx.notify();
                                        })),
                                )
                            })
                            .child(if let Some(view) = view {
                                let stop = view.stop.clone();
                                Button::new("cancel")
                                    .label(if connected {
                                        "断开连接"
                                    } else {
                                        "取消连接"
                                    })
                                    .on_click(move |_, _, _| {
                                        stop.send_replace(true);
                                    })
                            } else {
                                Button::new("connect")
                                    .primary()
                                    .label("连接")
                                    .flex_1()
                                    .on_click(
                                        cx.listener(|this, _, window, cx| this.connect(window, cx)),
                                    )
                            })
                            .child(
                                Button::new("forget")
                                    .ghost()
                                    .label("忘记设备")
                                    .disabled(connecting)
                                    .on_click(cx.listener(|this, _, _, cx| {
                                        this.view_status = this
                                            .endpoint(cx)
                                            .and_then(|(host, port)| {
                                                Store::local()?.forget(&host, port)
                                            })
                                            .map_or_else(
                                                |err| err.to_string(),
                                                |_| "已忘记该地址的设备指纹".into(),
                                            );
                                        cx.notify();
                                    })),
                            ),
                    ),
            )
            .child(self.recent_devices(cx))
    }

    fn answer(&mut self, trusted: bool, cx: &mut Context<Self>) {
        if let Some(view) = &mut self.viewer
            && let Some((_, answer)) = view.trust.take()
        {
            let _ = answer.send(trusted);
        }
        cx.notify();
    }

    fn quality_fields(&self, disabled: bool, cx: &mut Context<Self>) -> impl IntoElement {
        self.quality_inputs(&self.bitrate, self.fps, false, disabled, cx)
    }

    fn quality_inputs(
        &self,
        bitrate: &Entity<InputState>,
        fps: u32,
        current_session: bool,
        disabled: bool,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        div()
            .flex()
            .items_end()
            .gap_3()
            .child(div().w(px(114.)).child(field_row(
                "码率（Mbps）",
                Input::new(bitrate).disabled(disabled),
            )))
            .child(
                div().flex().flex_col().gap_1().child(label("帧率")).child(
                    div()
                        .flex()
                        .gap_2()
                        .children([30, 60].into_iter().map(|choice| {
                            let button = Button::new(("fps", choice as usize))
                                .label(format!("{choice} fps"))
                                .disabled(disabled);
                            let button = if fps == choice {
                                button.primary()
                            } else {
                                button
                            };
                            button.on_click(cx.listener(move |this, _, _, cx| {
                                if current_session {
                                    this.session_fps = choice;
                                } else {
                                    this.fps = choice;
                                }
                                cx.notify();
                            }))
                        })),
                ),
            )
    }

    fn render_viewer(
        &self,
        view: &ViewHandle,
        fullscreen: bool,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let image = (!view.desktop_switching)
            .then(|| view.image.clone())
            .flatten();
        let viewport = self.viewport.clone();
        let mut video = div()
            .id("desktop")
            .relative()
            .w_full()
            .flex_1()
            .overflow_hidden()
            .bg(rgb(0x06090c))
            .track_focus(&self.focus)
            .on_mouse_move(cx.listener(|this, event: &gpui::MouseMoveEvent, _, _| {
                let dragging = this
                    .viewer
                    .as_ref()
                    .is_some_and(|view| view.remote_buttons.contains(&true));
                if let Some(pointer) = this.pointer(event.position, dragging)
                    && let Some(view) = &this.viewer
                {
                    view.pointer.send_replace(Some(pointer));
                }
            }))
            .on_scroll_wheel(cx.listener(|this, event: &gpui::ScrollWheelEvent, _, cx| {
                if let Some(pointer) = this.pointer(event.position, false) {
                    let delta = event.delta.pixel_delta(px(40.));
                    let coordinate = |value| {
                        f32::from(value)
                            .round()
                            .clamp(i16::MIN as f32, i16::MAX as f32) as i32
                    };
                    this.input(Event::Scroll(input::Scroll {
                        pointer: Some(pointer),
                        dx: coordinate(delta.x),
                        dy: coordinate(delta.y),
                    }));
                    cx.stop_propagation();
                }
            }))
            .on_key_down(cx.listener(|this, event: &gpui::KeyDownEvent, _, cx| {
                if this.key(&event.keystroke.key, true) {
                    cx.stop_propagation();
                }
            }))
            .on_key_up(cx.listener(|this, event: &gpui::KeyUpEvent, _, cx| {
                if this.key(&event.keystroke.key, false) {
                    cx.stop_propagation();
                }
            }))
            .on_modifiers_changed(cx.listener(
                |this, event: &gpui::ModifiersChangedEvent, window, cx| {
                    if this.focus.is_focused(window) {
                        this.modifiers(event.modifiers);
                        cx.stop_propagation();
                    }
                },
            ))
            .child(
                canvas(
                    move |bounds, _, _| {
                        let frame = image.as_ref().map(|image| {
                            let pixels = image.size(0);
                            let width = pixels.width.0 as f32;
                            let height = pixels.height.0 as f32;
                            let ratio = (f32::from(bounds.size.width) / width)
                                .min(f32::from(bounds.size.height) / height);
                            let size = size(px(width * ratio), px(height * ratio));
                            let origin = point(
                                bounds.origin.x + (bounds.size.width - size.width) / 2.,
                                bounds.origin.y + (bounds.size.height - size.height) / 2.,
                            );
                            (Bounds { origin, size }, image.clone())
                        });
                        viewport.set(frame.as_ref().map(|(bounds, _)| *bounds));
                        frame
                    },
                    |_, frame, window, _| {
                        if let Some((bounds, image)) = frame {
                            let _ = window.paint_image(bounds, Default::default(), image, 0, false);
                        }
                    },
                )
                .size_full(),
            )
            .when(view.image.is_none() || view.desktop_switching, |video| {
                video.child(
                    div()
                        .absolute()
                        .inset_0()
                        .flex()
                        .items_center()
                        .justify_center()
                        .child(note(
                            if view.desktop_switching {
                                "正在等待新的 Windows 桌面"
                            } else {
                                "正在等待主机画面"
                            },
                            MUTED,
                        )),
                )
            });
        for button in [MouseButton::Left, MouseButton::Right, MouseButton::Middle] {
            video = video
                .on_mouse_down(
                    button,
                    cx.listener(|this, event: &gpui::MouseDownEvent, window, cx| {
                        if this.mouse_button(event.button, event.position, event.click_count, true)
                        {
                            this.focus.focus(window);
                            this.modifiers(event.modifiers);
                            cx.stop_propagation();
                        }
                    }),
                )
                .on_mouse_up(
                    button,
                    cx.listener(|this, event: &gpui::MouseUpEvent, _, cx| {
                        if this.mouse_button(event.button, event.position, event.click_count, false)
                        {
                            cx.stop_propagation();
                        }
                    }),
                )
                .on_mouse_up_out(
                    button,
                    cx.listener(|this, event: &gpui::MouseUpEvent, _, _| {
                        this.mouse_button(event.button, event.position, event.click_count, false);
                    }),
                );
        }
        div()
            .size_full()
            .relative()
            .flex()
            .flex_col()
            .bg(rgb(BG))
            .text_color(rgb(TEXT))
            .when(!fullscreen || view.controls_open, |page| {
                page.child(
                    div()
                        .when(fullscreen, |bar| {
                            bar.absolute()
                                .top_2()
                                .right_3()
                                .rounded_lg()
                                .bg(rgb(PANEL))
                                .occlude()
                        })
                        .flex()
                        .items_center()
                        .justify_between()
                        .gap_2()
                        .px_3()
                        .py_2()
                        .border_b_1()
                        .border_color(rgb(LINE))
                        .when(!fullscreen, |bar| {
                            bar.child(
                                div()
                                    .min_w_0()
                                    .flex_1()
                                    .flex()
                                    .flex_col()
                                    .child(div().text_sm().truncate().child(view.target.display()))
                                    .child(note(
                                        if view.desktop_switching {
                                            "正在切换桌面"
                                        } else {
                                            "远程会话"
                                        },
                                        MUTED,
                                    )),
                            )
                        })
                        .when(!fullscreen, |bar| {
                            bar.child(self.viewer_menu_button(false, cx))
                        })
                        .when(view.controls_open, |bar| {
                            bar.child(
                                div()
                                    .flex()
                                    .gap_2()
                                    .child(
                                        Button::new("viewer-home")
                                            .ghost()
                                            .label("主界面")
                                            .on_click(cx.listener(|this, _, window, cx| {
                                                this.release_input();
                                                if window.is_fullscreen() {
                                                    window.toggle_fullscreen();
                                                }
                                                if let Some(view) = &mut this.viewer {
                                                    view.visible = false;
                                                }
                                                cx.notify();
                                            })),
                                    )
                                    .when(view.text, |div| {
                                        div.child(
                                            Button::new("text-input")
                                                .label(if view.text_open {
                                                    "关闭输入"
                                                } else {
                                                    "发送文字"
                                                })
                                                .on_click(cx.listener(|this, _, window, cx| {
                                                    if let Some(view) = &mut this.viewer {
                                                        view.text_open = !view.text_open;
                                                    }
                                                    if this
                                                        .viewer
                                                        .as_ref()
                                                        .is_some_and(|view| view.text_open)
                                                    {
                                                        this.committed.update(cx, |input, cx| {
                                                            input.focus(window, cx)
                                                        });
                                                    }
                                                    cx.notify();
                                                })),
                                        )
                                    })
                                    .child(
                                        Button::new("audio")
                                            .label(if view.muted {
                                                "取消静音"
                                            } else {
                                                "静音"
                                            })
                                            .on_click(cx.listener(|this, _, _, cx| {
                                                if let Some(view) = &mut this.viewer {
                                                    view.muted = !view.muted;
                                                    let _ = view
                                                        .commands
                                                        .try_send(ViewCommand::Mute(view.muted));
                                                }
                                                cx.notify();
                                            })),
                                    )
                                    .child(
                                        Button::new("viewer-quality")
                                            .label(if view.quality_open {
                                                "关闭画质"
                                            } else {
                                                "画质"
                                            })
                                            .on_click(cx.listener(|this, _, window, cx| {
                                                let Some(view) = &mut this.viewer else {
                                                    return;
                                                };
                                                view.quality_open = !view.quality_open;
                                                if view.quality_open && !view.quality_pending {
                                                    this.session_fps = view.settings.fps;
                                                    let bitrate =
                                                        (f64::from(view.settings.bitrate)
                                                            / 1_000_000.)
                                                            .to_string();
                                                    this.session_bitrate.update(cx, |input, cx| {
                                                        input.set_value(bitrate, window, cx)
                                                    });
                                                } else if !view.quality_open {
                                                    this.focus.focus(window);
                                                }
                                                cx.notify();
                                            })),
                                    )
                                    .child(
                                        Button::new("connection-info")
                                            .label(if view.info_open {
                                                "隐藏连接信息"
                                            } else {
                                                "连接信息"
                                            })
                                            .on_click(cx.listener(|this, _, _, cx| {
                                                if let Some(view) = &mut this.viewer {
                                                    view.info_open = !view.info_open;
                                                    view.controls_open = false;
                                                }
                                                cx.notify();
                                            })),
                                    )
                                    .child(
                                        Button::new("fullscreen")
                                            .label(if fullscreen {
                                                "退出全屏"
                                            } else {
                                                "进入全屏"
                                            })
                                            .on_click(cx.listener(|this, _, window, cx| {
                                                this.release_input();
                                                if let Some(view) = &mut this.viewer {
                                                    view.controls_open = false;
                                                }
                                                window.toggle_fullscreen();
                                                cx.notify();
                                            })),
                                    )
                                    .child(
                                        Button::new("disconnect").label("断开").danger().on_click(
                                            cx.listener(|this, _, _, _| {
                                                if let Some(view) = &this.viewer {
                                                    view.stop.send_replace(true);
                                                }
                                            }),
                                        ),
                                    ),
                            )
                        })
                        .map(|bar| {
                            if fullscreen {
                                gpui::deferred(bar).into_any_element()
                            } else {
                                bar.into_any_element()
                            }
                        }),
                )
            })
            .when(view.quality_open, |page| {
                page.child(
                    div()
                        .flex()
                        .items_end()
                        .gap_3()
                        .px_3()
                        .py_2()
                        .bg(rgb(PANEL))
                        .border_b_1()
                        .border_color(rgb(LINE))
                        .child(self.quality_inputs(
                            &self.session_bitrate,
                            self.session_fps,
                            true,
                            view.quality_pending,
                            cx,
                        ))
                        .child(
                            Button::new("apply-quality")
                                .label(if view.quality_pending {
                                    "正在应用"
                                } else {
                                    "应用画质"
                                })
                                .disabled(view.quality_pending)
                                .on_click(cx.listener(|this, _, _, cx| {
                                    match quality(
                                        &this.session_bitrate.read(cx).value(),
                                        this.session_fps,
                                    ) {
                                        Ok(settings) => {
                                            if this.command(ViewCommand::Settings(settings))
                                                && let Some(view) = &mut this.viewer
                                            {
                                                view.quality_pending = true;
                                                view.quality_error = None;
                                            }
                                        }
                                        Err(error) => {
                                            if let Some(view) = &mut this.viewer {
                                                view.quality_error = Some(error.to_string());
                                            }
                                        }
                                    }
                                    cx.notify();
                                })),
                        )
                        .when_some(view.quality_error.as_ref(), |panel, message| {
                            panel.child(note(message.clone(), MUTED))
                        }),
                )
            })
            .child(video)
            .when(fullscreen, |page| {
                page.child(
                    div()
                        .absolute()
                        .right_3()
                        .top(gpui::relative(0.42))
                        .occlude()
                        .child(self.viewer_menu_button(true, cx)),
                )
            })
            .when(view.text_open, |page| {
                page.child(
                    div()
                        .flex()
                        .gap_2()
                        .items_center()
                        .px_3()
                        .py_2()
                        .child(div().flex_1().child(Input::new(&self.committed)))
                        .child(Button::new("send-text").primary().label("发送").on_click(
                            cx.listener(|this, _, window, cx| this.send_text(window, cx)),
                        )),
                )
            })
            .when(view.info_open, |page| {
                page.child(
                    div()
                        .absolute()
                        .top_12()
                        .left_3()
                        .rounded_lg()
                        .bg(gpui::rgba(0x10151be8))
                        .flex()
                        .flex_col()
                        .gap_1()
                        .px_3()
                        .py_2()
                        .border_t_1()
                        .border_color(rgb(LINE))
                        .child(note(
                            if view.image.is_none() {
                                view.detail.clone()
                            } else if view.detail.starts_with("音频") {
                                view.detail.clone()
                            } else {
                                format!(
                                    "目标 {} fps · {:.1} Mbps",
                                    view.settings.fps,
                                    f64::from(view.settings.bitrate) / 1_000_000.
                                )
                            },
                            MUTED,
                        ))
                        .when_some(view.stats.as_ref(), |bar, stats| {
                            bar.child(note(
                                format!(
                                    "解码 {:.1} fps · 接收 {:.1} Mbps · 往返 {} ms",
                                    stats.decoded_fps, stats.received_mbps, stats.rtt_ms
                                ),
                                MUTED,
                            ))
                        }),
                )
            })
    }

    fn viewer_menu_button(&self, floating: bool, cx: &mut Context<Self>) -> Button {
        let button = Button::new("viewer-controls")
            .label("⋯")
            .tooltip("远程控制菜单");
        let button = if floating {
            button.primary().rounded_full().size(px(44.))
        } else {
            button.ghost()
        };
        button.on_click(cx.listener(|this, _, _, cx| {
            this.release_input();
            if let Some(view) = &mut this.viewer {
                view.controls_open = !view.controls_open;
            }
            cx.notify();
        }))
    }
}

impl Render for Desk {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        div()
            .size_full()
            .relative()
            .flex()
            .flex_col()
            .bg(rgb(BG))
            .font_family("Microsoft YaHei UI")
            .when(!window.is_fullscreen(), |root| {
                root.child(titlebar(window.is_maximized()))
            })
            .child(
                div().relative().flex_1().min_h_0().child(
                    if let Some(view) = self
                        .viewer
                        .as_ref()
                        .filter(|view| view.active && view.visible)
                    {
                        self.render_viewer(view, window.is_fullscreen(), cx)
                            .into_any_element()
                    } else {
                        self.shell(cx).into_any_element()
                    },
                ),
            )
    }
}

fn titlebar(maximized: bool) -> impl IntoElement {
    let control = |id, area, symbol, color| {
        div()
            .id(id)
            .window_control_area(area)
            .w(px(47.))
            .h_full()
            .flex()
            .items_center()
            .justify_center()
            .text_color(rgb(TEXT))
            .hover(move |style| style.bg(rgb(color)))
            .child(
                div()
                    .text_size(px(15.))
                    .font_family("Segoe UI Symbol")
                    .child(symbol),
            )
    };
    div()
        .h(px(36.))
        .flex_none()
        .flex()
        .bg(rgb(0x171c21))
        .border_b_1()
        .border_color(rgb(LINE))
        .child(
            div()
                .window_control_area(WindowControlArea::Drag)
                .flex_1()
                .h_full()
                .flex()
                .items_center()
                .px_4(),
        )
        .child(control("minimize", WindowControlArea::Min, "─", 0x28333c))
        .child(control(
            "maximize",
            WindowControlArea::Max,
            if maximized { "❐" } else { "□" },
            0x28333c,
        ))
        .child(control("close", WindowControlArea::Close, "×", 0xb72d3e))
}

fn quality(bitrate: &str, fps: u32) -> Result<pb::Settings> {
    let mbps: f64 = bitrate
        .trim()
        .parse()
        .map_err(|_| anyhow::anyhow!("请输入 0.5–50 Mbps 的码率"))?;
    ensure!((0.5..=50.0).contains(&mbps), "请输入 0.5–50 Mbps 的码率");
    Ok(pb::Settings {
        bitrate: (mbps * 1_000_000.0).round() as u32,
        fps,
    })
}

fn direct_endpoint(address: &str, fallback_port: &str) -> Result<(String, u16)> {
    let address = address.trim();
    let invalid_address = || anyhow::anyhow!("请输入有效的 IP 地址或主机名");
    let (host, explicit_port) = if let Some(bracketed) = address.strip_prefix('[') {
        let (host, suffix) = bracketed.split_once(']').ok_or_else(invalid_address)?;
        ensure!(
            host.contains(':') && valid_ipv6(host),
            "请输入有效的 IPv6 地址"
        );
        let explicit = if suffix.is_empty() {
            None
        } else {
            Some(suffix.strip_prefix(':').ok_or_else(invalid_address)?)
        };
        (host, explicit)
    } else if address.bytes().filter(|&byte| byte == b':').count() == 1 {
        let (host, explicit) = address.split_once(':').expect("one colon");
        (host, Some(explicit))
    } else {
        ensure!(
            !address.contains(':') || valid_ipv6(address),
            "请输入有效的 IPv6 地址"
        );
        (address, None)
    };
    ensure!(
        !host.is_empty()
            && !host.contains(|ch: char| ch.is_whitespace()
                || ch.is_control()
                || matches!(ch, '/' | '\\' | '[' | ']' | '@' | '?' | '#')),
        "请输入有效的 IP 地址或主机名"
    );
    Ok((
        host.to_owned(),
        port(explicit_port.unwrap_or(fallback_port))?,
    ))
}

fn valid_ipv6(host: &str) -> bool {
    let (ip, scope) = host
        .split_once('%')
        .map_or((host, None), |(ip, scope)| (ip, Some(scope)));
    ip.parse::<std::net::Ipv6Addr>().is_ok()
        && scope.is_none_or(|scope| scope.parse::<u32>().is_ok())
}

#[cfg(test)]
mod tests {
    use super::direct_endpoint;

    #[test]
    fn direct_endpoint_accepts_pasted_ipv4_hostnames_and_ipv6() {
        for (input, fallback, host, port) in [
            ("office-pc", "47321", "office-pc", 47321),
            (" 192.168.1.4:45000 ", "", "192.168.1.4", 45000),
            ("[2001:db8::1]:44444", "47321", "2001:db8::1", 44444),
            ("[::1]", "47321", "::1", 47321),
            ("fe80::4%3", "47321", "fe80::4%3", 47321),
        ] {
            assert_eq!(
                direct_endpoint(input, fallback).unwrap(),
                (host.to_owned(), port)
            );
        }
        for input in [
            "tcp://office-pc",
            "host:0",
            "host:",
            "[::1]oops",
            "::g",
            "office pc:47321",
        ] {
            assert!(direct_endpoint(input, "47321").is_err(), "{input}");
        }
    }
}

fn port(text: &str) -> Result<u16> {
    let port: u16 = text
        .trim()
        .parse()
        .map_err(|_| anyhow::anyhow!("UDP 端口须为 1–65535"))?;
    ensure!(port != 0, "UDP 端口须为 1–65535");
    Ok(port)
}

fn panel() -> gpui::Div {
    div()
        .w_full()
        .min_w_0()
        .flex()
        .flex_col()
        .p_5()
        .gap_4()
        .bg(rgb(PANEL))
        .border_1()
        .border_color(rgb(LINE))
        .rounded(px(17.))
}

fn card_title(title: &'static str, icon: Symbol) -> gpui::Div {
    div()
        .flex()
        .items_center()
        .gap_3()
        .child(
            div()
                .size(px(34.))
                .flex_none()
                .rounded_lg()
                .bg(gpui::rgba(0x89e3cb1c))
                .flex()
                .items_center()
                .justify_center()
                .text_color(rgb(ACCENT))
                .child(symbol(icon, ACCENT)),
        )
        .child(
            div()
                .text_base()
                .font_weight(gpui::FontWeight::SEMIBOLD)
                .child(title),
        )
}

#[derive(Clone, Copy)]
enum Symbol {
    Incoming,
    Outgoing,
    History,
    Display,
    Phone,
    Account,
    Down,
    Right,
    Network,
    Check,
    Settings,
    Info,
}

fn symbol(icon: Symbol, color: u32) -> impl IntoElement {
    let lines: &[&[(f32, f32)]] = match icon {
        Symbol::Incoming => &[
            &[(3., 4.), (15., 4.), (15., 12.), (3., 12.), (3., 4.)],
            &[(1., 15.), (17., 15.)],
            &[(9., 2.), (9., 9.)],
            &[(6., 7.), (9., 10.), (12., 7.)],
        ],
        Symbol::Outgoing => &[&[(6., 5.), (14., 5.), (14., 13.)], &[(14., 5.), (4., 15.)]],
        Symbol::History => &[
            &[
                (3., 8.),
                (5., 4.),
                (9., 2.),
                (13., 3.),
                (16., 7.),
                (16., 11.),
                (13., 15.),
                (9., 16.),
                (5., 14.),
            ],
            &[(3., 4.), (3., 8.), (7., 8.)],
            &[(9., 5.), (9., 9.), (12., 11.)],
        ],
        Symbol::Display => &[
            &[(2., 3.), (16., 3.), (16., 12.), (2., 12.), (2., 3.)],
            &[(9., 12.), (9., 16.)],
            &[(6., 16.), (12., 16.)],
        ],
        Symbol::Phone => &[
            &[(5., 2.), (13., 2.), (13., 16.), (5., 16.), (5., 2.)],
            &[(8., 13.), (10., 13.)],
        ],
        Symbol::Account => &[
            &[
                (9., 2.),
                (12., 4.),
                (12., 7.),
                (9., 9.),
                (6., 7.),
                (6., 4.),
                (9., 2.),
            ],
            &[
                (3., 15.),
                (4., 12.),
                (7., 11.),
                (11., 11.),
                (14., 12.),
                (15., 15.),
            ],
        ],
        Symbol::Down => &[&[(5., 7.), (9., 11.), (13., 7.)]],
        Symbol::Right => &[&[(7., 5.), (11., 9.), (7., 13.)]],
        Symbol::Network => &[
            &[
                (9., 2.),
                (16., 6.),
                (16., 12.),
                (9., 16.),
                (2., 12.),
                (2., 6.),
                (9., 2.),
            ],
            &[(2., 6.), (9., 10.), (16., 6.)],
            &[(9., 10.), (9., 16.)],
        ],
        Symbol::Check => &[
            &[
                (9., 2.),
                (15., 5.),
                (14., 12.),
                (9., 16.),
                (4., 12.),
                (3., 5.),
                (9., 2.),
            ],
            &[(6., 9.), (8., 11.), (12., 7.)],
        ],
        Symbol::Settings => &[
            &[(2., 4.), (16., 4.)],
            &[(6., 2.), (6., 6.)],
            &[(2., 9.), (16., 9.)],
            &[(12., 7.), (12., 11.)],
            &[(2., 14.), (16., 14.)],
            &[(8., 12.), (8., 16.)],
        ],
        Symbol::Info => &[
            &[
                (9., 2.),
                (14., 4.),
                (16., 9.),
                (14., 14.),
                (9., 16.),
                (4., 14.),
                (2., 9.),
                (4., 4.),
                (9., 2.),
            ],
            &[(9., 8.), (9., 13.)],
            &[(9., 5.), (9., 6.)],
        ],
    };
    canvas(
        |bounds, _, _| bounds.origin,
        move |_, origin, window, _| {
            let mut path = gpui::PathBuilder::stroke(px(1.35));
            let to_point = |(x, y)| point(origin.x + px(x), origin.y + px(y));
            for line in lines {
                if let Some((&first, rest)) = line.split_first() {
                    path.move_to(to_point(first));
                    for &vertex in rest {
                        path.line_to(to_point(vertex));
                    }
                }
            }
            if let Ok(path) = path.build() {
                window.paint_path(path, rgb(color));
            }
        },
    )
    .size(px(18.))
    .flex_none()
}

fn note(text: impl Into<SharedString>, color: u32) -> gpui::Div {
    div().text_xs().text_color(rgb(color)).child(text.into())
}
fn label(text: &'static str) -> gpui::Div {
    note(text, MUTED)
}
fn field_row(label_text: &'static str, input: Input) -> gpui::Div {
    div()
        .flex()
        .flex_col()
        .gap_1()
        .child(label(label_text))
        .child(input)
}

fn fingerprint(pin: &str) -> gpui::Div {
    let rows = pin.split(':').collect::<Vec<_>>();
    div()
        .flex()
        .flex_col()
        .gap_1()
        .rounded_md()
        .bg(rgb(BG))
        .p_2()
        .font_family("Consolas")
        .text_sm()
        .text_color(rgb(ACCENT))
        .children(rows.chunks(8).map(|chunk| div().child(chunk.join(":"))))
}

fn hid_usage(key: &str) -> Option<u32> {
    if let [character] = key.as_bytes() {
        return Some(match character.to_ascii_lowercase() {
            b'a'..=b'z' => u32::from(character.to_ascii_lowercase() - b'a') + 4,
            b'1'..=b'9' => u32::from(*character - b'1') + 30,
            b'0' => 39,
            b' ' => 44,
            b'-' => 45,
            b'=' => 46,
            b'[' => 47,
            b']' => 48,
            b'\\' => 49,
            b';' => 51,
            b'\'' => 52,
            b'`' => 53,
            b',' => 54,
            b'.' => 55,
            b'/' => 56,
            _ => return None,
        });
    }
    if let Some(index) = key
        .strip_prefix('f')
        .and_then(|value| value.parse::<u32>().ok())
    {
        return match index {
            1..=12 => Some(57 + index),
            13..=24 => Some(91 + index),
            _ => None,
        };
    }
    Some(match key {
        "enter" => 40,
        "escape" => 41,
        "backspace" => 42,
        "tab" => 43,
        "space" => 44,
        "capslock" => 57,
        "printscreen" => 70,
        "scrolllock" => 71,
        "pause" => 72,
        "insert" => 73,
        "home" => 74,
        "pageup" => 75,
        "delete" => 76,
        "end" => 77,
        "pagedown" => 78,
        "right" => 79,
        "left" => 80,
        "down" => 81,
        "up" => 82,
        "menu" => 101,
        _ => return None,
    })
}
