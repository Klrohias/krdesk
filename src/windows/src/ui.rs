mod pages;

use std::{cell::Cell, rc::Rc, sync::Arc};

use anyhow::{Result, ensure};
use gpui::{
    AnyWindowHandle, App, Application, Bounds, ClipboardItem, Context, Entity, FocusHandle,
    IntoElement, Modifiers, MouseButton, Pixels, Point, Render, RenderImage, SharedString,
    Subscription, TitlebarOptions, Window, WindowBounds, WindowControlArea, WindowOptions, canvas,
    div, point, prelude::*, px, rgb, size,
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
    platform::tray::{Action as TrayAction, Tray},
    preferences::{self, Preferences, Target},
    session::{self, HostEvent, HostOptions, ViewCommand, ViewEvent, ViewerOptions},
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
    disconnect: Option<watch::Sender<bool>>,
    connected: bool,
    fingerprint: Option<String>,
    code: Option<String>,
    detail: String,
}

struct ViewHandle {
    stop: watch::Sender<bool>,
    commands: mpsc::Sender<ViewCommand>,
    pointer: watch::Sender<Option<pb::Pointer>>,
    target: Target,
    trust: Option<(String, oneshot::Sender<bool>)>,
    active: bool,
    visible: bool,
    text: bool,
    text_open: bool,
    muted: bool,
    image: Option<Arc<RenderImage>>,
    detail: String,
    sequence: u32,
    modifiers: Modifiers,
    settings: pb::Settings,
    quality_pending: bool,
    remote_buttons: [bool; 3],
}

struct Desk {
    runtime: Arc<Runtime>,
    window: AnyWindowHandle,
    preferences: Preferences,
    preferences_status: String,
    destination: Destination,
    settings_tab: SettingsTab,
    cloud: CloudState,
    fixed_saved: bool,
    startup: bool,
    tray: Option<Tray>,
    address: Entity<InputState>,
    view_port: Entity<InputState>,
    view_code: Entity<InputState>,
    host_port: Entity<InputState>,
    fixed_code: Entity<InputState>,
    bitrate: Entity<InputState>,
    committed: Entity<InputState>,
    mode: CodeMode,
    fps: u32,
    host: Option<HostHandle>,
    viewer: Option<ViewHandle>,
    host_status: String,
    view_status: String,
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
        let focus = cx.focus_handle();
        let committed = field(window, cx, "", "输入要发送的文字", false);
        let view_code = field(window, cx, "", "主机显示的访问码", true);
        let fixed_code = field(window, cx, "", "8–64 个 UTF-8 字节", true);
        let (tray_actions, mut actions) = mpsc::unbounded_channel();
        let tray = Tray::new(window, tray_actions).ok();
        let desk = cx.weak_entity();
        window.on_window_should_close(cx, move |_, cx| {
            desk.update(cx, |this, _| {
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
            cx.subscribe_in(&view_code, window, |this, _, event, _, cx| {
                if matches!(event, InputEvent::PressEnter { .. }) && this.viewer.is_none() {
                    this.connect(cx);
                }
            }),
        ];
        Self {
            runtime,
            window: window.window_handle(),
            preferences_status,
            destination: Destination::Assistance,
            settings_tab: SettingsTab::Remote,
            cloud,
            fixed_saved,
            startup: preferences::startup_enabled(),
            tray,
            focus,
            committed,
            view_code,
            address: field(window, cx, "", "IP 地址或计算机名", false),
            view_port: field(window, cx, DEFAULT_PORT.to_string(), "UDP 端口", false),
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
            mode: preferences.code_mode,
            fps: preferences.fps,
            preferences,
            host: None,
            viewer: None,
            host_status: String::new(),
            view_status: String::new(),
            viewport: Rc::new(Cell::new(None)),
            _subscriptions: subscriptions,
        }
    }

    fn endpoint(&self, cx: &App) -> Result<(String, u16)> {
        let host = self.address.read(cx).value();
        let host = host.trim();
        let host = host
            .strip_prefix('[')
            .and_then(|value| value.strip_suffix(']'))
            .unwrap_or(host);
        ensure!(!host.is_empty() && !host.contains(|ch: char| ch.is_whitespace() || matches!(ch, '/' | '\\' | '[' | ']')), "请输入有效的 IP 地址或主机名");
        Ok((host.to_owned(), port(&self.view_port.read(cx).value())?))
    }

    fn quality(&self, cx: &App) -> Result<pb::Settings> {
        let mbps: f64 = self
            .bitrate
            .read(cx)
            .value()
            .trim()
            .parse()
            .map_err(|_| anyhow::anyhow!("请输入 0.5–50 Mbps 的码率"))?;
        ensure!((0.5..=50.0).contains(&mbps), "请输入 0.5–50 Mbps 的码率");
        Ok(pb::Settings {
            bitrate: (mbps * 1_000_000.0).round() as u32,
            fps: self.fps,
        })
    }

    fn start_host(&mut self, cx: &mut Context<Self>) {
        if self.host.is_some() {
            return;
        }
        let options = (|| -> Result<_> {
            let fixed_code = if self.mode == CodeMode::Temporary {
                String::new()
            } else {
                String::from_utf8(preferences::read_secret("fixed-code")?.unwrap_or_default())?
            };
            ensure!(
                self.mode == CodeMode::Temporary || auth::valid_code(&fixed_code),
                "请先在远程设置中保存固定访问码"
            );
            Ok(HostOptions {
                port: self.preferences.host_port,
                mode: self.mode,
                fixed_code,
            })
        })();
        match options {
            Ok(options) => {
                let (stop, stopped) = watch::channel(false);
                let (events, mut incoming) = mpsc::unbounded_channel();
                let task = self.runtime.spawn(session::host(options, events, stopped));
                self.host_status.clear();
                self.host = Some(HostHandle {
                    stop,
                    disconnect: None,
                    connected: false,
                    fingerprint: None,
                    code: None,
                    detail: String::new(),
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
                                        }
                                        HostEvent::Detail(detail) => host.detail = detail,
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
                        this.host_status = status
                            .err()
                            .map_or_else(|| "接入已关闭".to_owned(), |error| format!("{error:#}"));
                        cx.notify();
                    });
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
        if let Some(tray) = &mut self.tray {
            tray.update(
                self.host
                    .as_ref()
                    .is_some_and(|host| host.fingerprint.is_some()),
                self.host.as_ref().is_some_and(|host| host.connected),
            );
        }
    }

    fn tray_action(&mut self, action: TrayAction, cx: &mut Context<Self>) {
        match action {
            TrayAction::Show => {
                if let Some(tray) = &self.tray {
                    tray.show();
                }
            }
            TrayAction::ToggleHost if self.host.is_some() => self.stop_host(cx),
            TrayAction::ToggleHost => {
                self.start_host(cx);
                if self.host.is_none()
                    && let Some(tray) = &self.tray
                {
                    tray.show();
                }
            }
            TrayAction::Disconnect => {
                if let Some(disconnect) =
                    self.host.as_ref().and_then(|host| host.disconnect.as_ref())
                {
                    disconnect.send_replace(true);
                }
            }
            TrayAction::Quit => {
                self.stop_for_exit();
                cx.quit();
            }
        }
    }

    fn connect(&mut self, cx: &mut Context<Self>) {
        let options = (|| -> Result<_> {
            let (host, port) = self.endpoint(cx)?;
            let access_code = self.view_code.read(cx).value().to_string();
            ensure!(auth::valid_code(&access_code), "请输入有效的主机访问码");
            Ok(ViewerOptions {
                host,
                port,
                access_code,
                settings: self.quality(cx)?,
            })
        })();
        let options = match options {
            Ok(options) => options,
            Err(error) => {
                self.view_status = error.to_string();
                cx.notify();
                return;
            }
        };
        let (stop, stopped) = watch::channel(false);
        let (events, mut incoming) = mpsc::unbounded_channel();
        let (commands, command_rx) = mpsc::channel(128);
        let (pointer, pointer_rx) = watch::channel(None);
        let (images, mut image_rx) = watch::channel(None);
        let settings = options.settings;
        let target = Target {
            host: options.host.clone(),
            port: options.port,
        };
        let task = self.runtime.spawn(session::viewer(
            options, events, command_rx, pointer_rx, images, stopped,
        ));
        self.view_status.clear();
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
            detail: "正在连接".into(),
            sequence: 0,
            modifiers: Modifiers::default(),
            settings,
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
                                    view.detail = message;
                                }
                                ViewEvent::Detail(detail) => view.detail = detail,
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
                if let Some(image) = this.viewer.take().and_then(|view| view.image) {
                    cx.drop_image(image, None);
                }
                this.viewport.set(None);
                this.view_status = status
                    .err()
                    .map_or_else(|| "连接已结束".to_owned(), |error| format!("{error:#}"));
                cx.notify();
            });
        })
        .detach();
        cx.spawn(async move |this, cx| {
            while image_rx.changed().await.is_ok() {
                let image = image_rx.borrow_and_update().clone();
                if this
                    .update(cx, |this, cx| {
                        if let Some(view) = &mut this.viewer {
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
        let connecting = self.viewer.is_some();
        let connected = self.viewer.as_ref().is_some_and(|view| view.active);
        let host_open = self.host.is_some();
        let host_status = self
            .host
            .as_ref()
            .map(|host| {
                if host.connected {
                    "会话进行中"
                } else if host.fingerprint.is_some() {
                    "等待连接"
                } else {
                    "正在启动"
                }
            })
            .unwrap_or("接入关闭");
        let view_status = if connected {
            "会话进行中"
        } else if connecting {
            "正在连接"
        } else {
            "待连接"
        };
        let host = self.host.as_ref();
        let view = self.viewer.as_ref();
        div()
            .flex()
            .flex_col()
            .gap_5()
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap_1()
                    .child(pages::heading("远程协助"))
                    .child(note(
                        "允许他人连接这台电脑，或发起到另一台设备的远程连接。",
                        MUTED,
                    )),
            )
            .child(
                div()
                    .flex()
                    .gap_4()
                    .items_start()
                    .child(
                        card("控制远程电脑", view_status, connecting)
                            .child(field_row(
                                "主机地址",
                                Input::new(&self.address).disabled(connecting),
                            ))
                            .child(
                                div()
                                    .flex()
                                    .gap_3()
                                    .child(div().w(px(114.)).child(field_row(
                                        "UDP 端口",
                                        Input::new(&self.view_port).disabled(connecting),
                                    )))
                                    .child(div().flex_1().child(field_row(
                                        "访问码",
                                        Input::new(&self.view_code).disabled(connecting),
                                    ))),
                            )
                            .child(self.quality_fields(connecting, cx))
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
                                                "断开"
                                            } else {
                                                "取消连接"
                                            })
                                            .on_click(move |_, _, _| {
                                                stop.send_replace(true);
                                            })
                                    } else {
                                        Button::new("connect").primary().label("连接").on_click(
                                            cx.listener(|this, _, _, cx| this.connect(cx)),
                                        )
                                    })
                                    .child(
                                        Button::new("forget")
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
                            )
                            .when(!self.view_status.is_empty(), |div| {
                                div.child(note(self.view_status.clone(), ALERT))
                            }),
                    )
                    .child(
                        card("允许控制本机", host_status, host_open)
                            .child(
                                div()
                                    .flex()
                                    .items_center()
                                    .justify_between()
                                    .gap_2()
                                    .child(note(
                                        format!("UDP {}", self.preferences.host_port),
                                        MUTED,
                                    ))
                                    .child(
                                        Button::new("access-settings")
                                            .ghost()
                                            .label("接入设置")
                                            .on_click(cx.listener(|this, _, _, cx| {
                                                this.destination = Destination::Settings;
                                                this.settings_tab = SettingsTab::Remote;
                                                cx.notify();
                                            })),
                                    ),
                            )
                            .when(self.mode == CodeMode::Fixed, |section| {
                                section.child(note("使用设置中保存的固定访问码。", MUTED))
                            })
                            .when(host_open && self.tray.is_some(), |section| {
                                section.child(note("关闭窗口后，仍可从通知区域管理接入。", MUTED))
                            })
                            .child(if host.is_some() {
                                Button::new("host-stop")
                                    .label("关闭接入")
                                    .on_click(cx.listener(|this, _, _, cx| this.stop_host(cx)))
                            } else {
                                Button::new("host-start")
                                    .primary()
                                    .label("开启接入")
                                    .on_click(cx.listener(|this, _, _, cx| this.start_host(cx)))
                            })
                            .when_some(
                                host.and_then(|host| host.disconnect.clone()),
                                |section, disconnect| {
                                    section.child(
                                        Button::new("disconnect-incoming")
                                            .label("断开当前会话")
                                            .on_click(move |_, _, _| {
                                                disconnect.send_replace(true);
                                            }),
                                    )
                                },
                            )
                            .when_some(host.and_then(|host| host.code.clone()), |section, code| {
                                let copied = code.clone();
                                section.child(
                                    div()
                                        .flex()
                                        .gap_2()
                                        .items_center()
                                        .child(label("临时访问码"))
                                        .child(
                                            div()
                                                .text_color(rgb(ACCENT))
                                                .font_family("Consolas")
                                                .text_lg()
                                                .child(code),
                                        )
                                        .child(Button::new("copy-code").label("复制").on_click(
                                            move |_, _, cx| {
                                                cx.write_to_clipboard(ClipboardItem::new_string(
                                                    copied.clone(),
                                                ))
                                            },
                                        )),
                                )
                            })
                            .when_some(
                                host.and_then(|host| host.fingerprint.clone()),
                                |section, pin| {
                                    let copied = pin.clone();
                                    section
                                        .child(
                                            div()
                                                .flex()
                                                .items_center()
                                                .justify_between()
                                                .child(label("本机设备指纹"))
                                                .child(
                                                    Button::new("copy-pin").label("复制").on_click(
                                                        move |_, _, cx| {
                                                            cx.write_to_clipboard(
                                                                ClipboardItem::new_string(
                                                                    copied.clone(),
                                                                ),
                                                            )
                                                        },
                                                    ),
                                                ),
                                        )
                                        .child(fingerprint(&pin))
                                },
                            )
                            .when_some(host.filter(|host| !host.detail.is_empty()), |div, host| {
                                div.child(note(host.detail.clone(), MUTED))
                            })
                            .when(!self.host_status.is_empty(), |div| {
                                div.child(note(self.host_status.clone(), ALERT))
                            }),
                    ),
            )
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
        div()
            .flex()
            .items_end()
            .gap_3()
            .child(div().w(px(114.)).child(field_row(
                "码率（Mbps）",
                Input::new(&self.bitrate).disabled(disabled),
            )))
            .child(
                div().flex().flex_col().gap_1().child(label("帧率")).child(
                    div()
                        .flex()
                        .gap_2()
                        .children([30, 60].into_iter().map(|fps| {
                            let button = Button::new(("fps", fps as usize))
                                .label(format!("{fps} fps"))
                                .disabled(disabled);
                            let button = if self.fps == fps {
                                button.primary()
                            } else {
                                button
                            };
                            button.on_click(cx.listener(move |this, _, _, cx| {
                                this.fps = fps;
                                cx.notify();
                            }))
                        })),
                ),
            )
    }

    fn render_viewer(&self, view: &ViewHandle, cx: &mut Context<Self>) -> impl IntoElement {
        let image = view.image.clone();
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
            .when(view.image.is_none(), |video| {
                video.child(
                    div()
                        .absolute()
                        .inset_0()
                        .flex()
                        .items_center()
                        .justify_center()
                        .child(note("正在等待主机画面", MUTED)),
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
            .flex()
            .flex_col()
            .bg(rgb(BG))
            .text_color(rgb(TEXT))
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .gap_2()
                    .px_3()
                    .py_2()
                    .border_b_1()
                    .border_color(rgb(LINE))
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .child(div().text_sm().child(view.target.display()))
                            .child(note(
                                format!(
                                    "{} fps · {:.1} Mbps · {}",
                                    view.settings.fps,
                                    f64::from(view.settings.bitrate) / 1_000_000.,
                                    view.detail
                                ),
                                MUTED,
                            )),
                    )
                    .child(
                        div()
                            .flex()
                            .gap_2()
                            .child(Button::new("viewer-home").ghost().label("主界面").on_click(
                                cx.listener(|this, _, window, cx| {
                                    this.release_input();
                                    if window.is_fullscreen() {
                                        window.toggle_fullscreen();
                                    }
                                    if let Some(view) = &mut this.viewer {
                                        view.visible = false;
                                    }
                                    cx.notify();
                                }),
                            ))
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
                                    .label(if view.muted { "取消静音" } else { "静音" })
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
                                Button::new("fullscreen")
                                    .label("全屏")
                                    .on_click(|_, window, _| window.toggle_fullscreen()),
                            )
                            .child(Button::new("disconnect").label("断开").danger().on_click(
                                cx.listener(|this, _, _, _| {
                                    if let Some(view) = &this.viewer {
                                        view.stop.send_replace(true);
                                    }
                                }),
                            )),
                    ),
            )
            .child(video)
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
            .child(
                div()
                    .flex()
                    .items_end()
                    .justify_between()
                    .gap_3()
                    .px_3()
                    .py_2()
                    .border_t_1()
                    .border_color(rgb(LINE))
                    .child(
                        div()
                            .flex()
                            .gap_2()
                            .items_end()
                            .child(self.quality_fields(view.quality_pending, cx))
                            .child(
                                Button::new("apply-quality")
                                    .label("应用画质")
                                    .disabled(view.quality_pending)
                                    .on_click(cx.listener(|this, _, _, cx| {
                                        match this.quality(cx) {
                                            Ok(settings) => {
                                                if this.command(ViewCommand::Settings(settings))
                                                    && let Some(view) = &mut this.viewer
                                                {
                                                    view.quality_pending = true;
                                                }
                                            }
                                            Err(error) => {
                                                if let Some(view) = &mut this.viewer {
                                                    view.detail = error.to_string();
                                                }
                                            }
                                        }
                                        cx.notify();
                                    })),
                            ),
                    )
                    .child(note("点击画面聚焦键盘", MUTED)),
            )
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
                        self.render_viewer(view, cx).into_any_element()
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

fn port(text: &str) -> Result<u16> {
    let port: u16 = text
        .trim()
        .parse()
        .map_err(|_| anyhow::anyhow!("UDP 端口须为 1–65535"))?;
    ensure!(port != 0, "UDP 端口须为 1–65535");
    Ok(port)
}

fn card(title: &'static str, state: &'static str, ready: bool) -> gpui::Stateful<gpui::Div> {
    div()
        .id(title)
        .flex_1()
        .min_w_0()
        .flex()
        .flex_col()
        .p_5()
        .gap_3()
        .bg(rgb(PANEL))
        .border_1()
        .border_color(rgb(LINE))
        .rounded_xl()
        .child(
            div()
                .flex()
                .justify_between()
                .items_center()
                .mb_1()
                .child(
                    div()
                        .text_base()
                        .font_weight(gpui::FontWeight::SEMIBOLD)
                        .child(title),
                )
                .child(note(state, if ready { ACCENT } else { MUTED })),
        )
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
