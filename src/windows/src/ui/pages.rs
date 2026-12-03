use std::{future::Future, time::Duration};

use gpui::{AnyElement, PathBuilder, Pixels};
use gpui_component::switch::Switch;
use reqwest::Url;
use uuid::Uuid;

use super::*;
use crate::{
    cloud::{self, Api, Device, Session},
    preferences::CloudHostAccount,
};

const SIDEBAR: u32 = 0x171c21;
const SELECTED: u32 = 0x263841;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Destination {
    Assistance,
    Device(Uuid),
    Settings,
}

impl Destination {
    fn title(self) -> &'static str {
        match self {
            Self::Assistance => "远程协助",
            Self::Device(_) => "设备详情",
            Self::Settings => "设置",
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum SettingsTab {
    Remote,
    Advanced,
}

pub(super) struct CloudState {
    pub(super) address: Entity<InputState>,
    username: Entity<InputState>,
    pub(super) password: Entity<InputState>,
    pub(super) name: Entity<InputState>,
    pub(super) account_open: bool,
    renaming: Option<Uuid>,
    session: Option<Session>,
    devices: Vec<Device>,
    busy: bool,
    error: Option<String>,
    expiry: Option<gpui::Task<()>>,
    expanded: bool,
    device_revision: u64,
    service_cloud: Option<Option<Credentials>>,
    service_cloud_error: Option<String>,
}

impl CloudState {
    pub(super) fn new(
        preferences: &Preferences,
        window: &mut Window,
        cx: &mut Context<Desk>,
    ) -> Self {
        Self {
            address: field(
                window,
                cx,
                preferences.cloud_address.clone(),
                "https://cloud.example.com",
                false,
            ),
            username: field(window, cx, "", "用户名", false),
            password: field(window, cx, "", "密码", true),
            name: field(window, cx, "", "设备名称", false),
            account_open: false,
            renaming: None,
            session: None,
            devices: Vec::new(),
            busy: false,
            error: None,
            expiry: None,
            expanded: true,
            device_revision: 0,
            service_cloud: None,
            service_cloud_error: None,
        }
    }
}

impl Desk {
    pub(super) fn shell(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let content = match self.destination {
            Destination::Assistance => self.render_home(cx).into_any_element(),
            Destination::Device(id) => self.device_page(id, cx).into_any_element(),
            Destination::Settings => self.settings_page(cx).into_any_element(),
        };
        div()
            .size_full()
            .relative()
            .flex()
            .bg(rgb(BG))
            .text_color(rgb(TEXT))
            .child(self.sidebar(cx))
            .child(
                div()
                    .id("workspace-scroll")
                    .flex_1()
                    .min_w_0()
                    .h_full()
                    .overflow_y_scroll()
                    .child(
                        div()
                            .w_full()
                            .max_w(px(1030.))
                            .mx_auto()
                            .px_7()
                            .py_6()
                            .child(content),
                    ),
            )
            .when_some(self.cloud_dialog(cx), |shell, dialog| {
                shell.child(gpui::deferred(dialog))
            })
            .when_some(self.trust_dialog(cx), |shell, dialog| {
                shell.child(gpui::deferred(dialog))
            })
    }

    fn sidebar(&self, cx: &mut Context<Self>) -> impl IntoElement {
        div()
            .w(px(190.))
            .flex_none()
            .h_full()
            .flex()
            .flex_col()
            .justify_between()
            .bg(rgb(SIDEBAR))
            .border_r_1()
            .border_color(rgb(LINE))
            .p_3()
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap_2()
                    .child(
                        div()
                            .px_3()
                            .pt_2()
                            .pb_3()
                            .text_xl()
                            .font_weight(gpui::FontWeight::BOLD)
                            .child("krdesk"),
                    )
                    .min_h_0()
                    .child(self.device_navigation(cx))
                    .children(
                        [Destination::Assistance, Destination::Settings]
                            .into_iter()
                            .map(|destination| {
                                let selected = destination == self.destination;
                                div()
                                    .id(destination.title())
                                    .h(px(42.))
                                    .px_3()
                                    .flex()
                                    .gap_3()
                                    .items_center()
                                    .rounded_lg()
                                    .cursor_pointer()
                                    .bg(rgb(if selected { SELECTED } else { SIDEBAR }))
                                    .hover(|style| style.bg(rgb(SELECTED)))
                                    .text_color(rgb(if selected { ACCENT } else { TEXT }))
                                    .child(nav_icon(
                                        destination,
                                        if selected { ACCENT } else { MUTED },
                                    ))
                                    .child(
                                        div()
                                            .text_sm()
                                            .font_weight(if selected {
                                                gpui::FontWeight::SEMIBOLD
                                            } else {
                                                gpui::FontWeight::NORMAL
                                            })
                                            .child(destination.title()),
                                    )
                                    .on_click(cx.listener(move |this, _, _, cx| {
                                        this.destination = destination;
                                        cx.notify();
                                    }))
                            }),
                    ),
            )
            .when(self.cloud_endpoint().is_some(), |sidebar| {
                let name = self
                    .cloud
                    .session
                    .as_ref()
                    .map(|session| session.account.username.clone())
                    .unwrap_or_else(|| "登录".into());
                sidebar.child(
                    div().border_t_1().border_color(rgb(LINE)).pt_2().child(
                        div()
                            .id("cloud-account")
                            .flex()
                            .px_3()
                            .py_2()
                            .gap_3()
                            .items_center()
                            .rounded_lg()
                            .hover(|style| style.bg(rgb(SELECTED)))
                            .cursor_pointer()
                            .child(
                                div()
                                    .size(px(29.))
                                    .rounded_full()
                                    .bg(rgb(SELECTED))
                                    .text_color(rgb(ACCENT))
                                    .flex()
                                    .justify_center()
                                    .items_center()
                                    .text_sm()
                                    .child(
                                        name.chars()
                                            .next()
                                            .map(|ch| ch.to_uppercase().to_string())
                                            .unwrap_or_default(),
                                    ),
                            )
                            .child(
                                div()
                                    .min_w_0()
                                    .flex()
                                    .flex_col()
                                    .overflow_hidden()
                                    .child(div().text_sm().truncate().child(name))
                                    .child(label("云平台")),
                            )
                            .on_click(cx.listener(|this, _, _, cx| {
                                this.cloud.account_open = true;
                                cx.notify();
                            })),
                    ),
                )
            })
    }

    fn device_navigation(&self, cx: &mut Context<Self>) -> impl IntoElement {
        div()
            .flex()
            .flex_col()
            .min_h_0()
            .child(
                div()
                    .id("my-devices")
                    .h(px(42.))
                    .flex_none()
                    .px_3()
                    .flex()
                    .items_center()
                    .justify_between()
                    .rounded_lg()
                    .cursor_pointer()
                    .hover(|style| style.bg(rgb(SELECTED)))
                    .child(
                        div()
                            .text_sm()
                            .font_weight(gpui::FontWeight::SEMIBOLD)
                            .child("我的设备"),
                    )
                    .child(note(if self.cloud.expanded { "▾" } else { "▸" }, MUTED))
                    .on_click(cx.listener(|this, _, _, cx| {
                        this.cloud.expanded = !this.cloud.expanded;
                        if this.cloud.expanded {
                            this.refresh_cloud(cx);
                        }
                        cx.notify();
                    })),
            )
            .when(self.cloud.expanded, |section| {
                section.child(
                    div()
                        .id("my-device-list")
                        .min_h_0()
                        .max_h(px(340.))
                        .overflow_y_scroll()
                        .when(self.cloud.session.is_none(), |list| {
                            let configured = self.cloud_endpoint().is_some();
                            list.child(
                                div()
                                    .id("set-up-devices")
                                    .ml_2()
                                    .px_3()
                                    .py_2()
                                    .text_sm()
                                    .text_color(rgb(MUTED))
                                    .rounded_md()
                                    .cursor_pointer()
                                    .hover(|style| style.bg(rgb(SELECTED)))
                                    .child(if configured {
                                        "登录云平台"
                                    } else {
                                        "设置云平台"
                                    })
                                    .on_click(cx.listener(move |this, _, _, cx| {
                                        if configured {
                                            this.cloud.account_open = true;
                                        } else {
                                            this.destination = Destination::Settings;
                                            this.settings_tab = SettingsTab::Advanced;
                                        }
                                        cx.notify();
                                    })),
                            )
                        })
                        .when(
                            self.cloud.session.is_some() && self.cloud.devices.is_empty(),
                            |list| {
                                list.child(div().ml_2().px_3().py_2().child(note(
                                    if self.cloud.busy {
                                        "正在读取设备"
                                    } else if self.cloud.error.is_some() {
                                        "设备列表暂不可用"
                                    } else {
                                        "暂无设备"
                                    },
                                    MUTED,
                                )))
                            },
                        )
                        .children(self.cloud.devices.iter().map(|device| {
                            let id = device.id;
                            let destination = Destination::Device(id);
                            let selected = self.destination == destination;
                            let local = device.installation_id == self.preferences.installation;
                            div()
                                .id(SharedString::from(format!("cloud-device-{id}")))
                                .ml_2()
                                .px_3()
                                .h(px(36.))
                                .flex()
                                .items_center()
                                .gap_2()
                                .rounded_md()
                                .cursor_pointer()
                                .when(selected, |item| item.bg(rgb(SELECTED)))
                                .hover(|style| style.bg(rgb(SELECTED)))
                                .text_color(rgb(if selected { ACCENT } else { TEXT }))
                                .child(
                                    div()
                                        .flex_none()
                                        .size(px(6.))
                                        .rounded_full()
                                        .bg(rgb(if device.p2p_available { ACCENT } else { MUTED })),
                                )
                                .child(
                                    div()
                                        .min_w_0()
                                        .flex_1()
                                        .text_sm()
                                        .truncate()
                                        .child(device.name.clone()),
                                )
                                .when(local, |item| item.child(note("本机", MUTED)))
                                .on_click(cx.listener(move |this, _, _, cx| {
                                    this.destination = destination;
                                    this.refresh_cloud(cx);
                                    cx.notify();
                                }))
                        })),
                )
            })
    }

    pub(super) fn recent_devices(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let mut recent = self
            .preferences
            .recent
            .iter()
            .filter(|recent| self.visible_recent(&recent.target))
            .peekable();
        section("最近连接")
            .when(recent.peek().is_none(), |card| {
                card.child(note("暂无最近连接", MUTED))
            })
            .children(recent.enumerate().map(|(index, recent)| {
                let target = recent.target.clone();
                let (action, detail) = match &target {
                    RecentTarget::Direct(_) => ("连接", recent.time_label()),
                    RecentTarget::Cloud { .. } => {
                        ("查看设备", format!("云设备 · {}", recent.time_label()))
                    }
                };
                row(index)
                    .child(nav_icon(Destination::Assistance, MUTED))
                    .child(row_label(target.display(), detail))
                    .child(
                        Button::new(("connect-recent", index))
                            .label(action)
                            .disabled(
                                matches!(target, RecentTarget::Direct(_)) && self.viewer.is_some(),
                            )
                            .on_click(cx.listener(move |this, _, window, cx| match &target {
                                RecentTarget::Direct(target) => {
                                    this.prepare_recent(target, window, cx)
                                }
                                RecentTarget::Cloud { device, .. } => {
                                    this.destination = Destination::Device(*device);
                                    this.refresh_cloud(cx);
                                    cx.notify();
                                }
                            })),
                    )
            }))
            .when(!self.preferences_status.is_empty(), |card| {
                card.child(note(self.preferences_status.clone(), MUTED))
            })
    }

    fn visible_recent(&self, target: &RecentTarget) -> bool {
        match target {
            RecentTarget::Direct(_) => true,
            RecentTarget::Cloud { base, account, .. } => {
                self.cloud
                    .session
                    .as_ref()
                    .is_some_and(|session| session.account.username == *account)
                    && self
                        .cloud_endpoint()
                        .is_some_and(|endpoint| endpoint.as_str() == base)
            }
        }
    }

    fn prepare_recent(&mut self, target: &Target, window: &mut Window, cx: &mut Context<Self>) {
        if self.viewer.is_some() {
            return;
        }
        self.address.update(cx, |field, cx| {
            field.set_value(target.host.clone(), window, cx)
        });
        self.view_port.update(cx, |field, cx| {
            field.set_value(target.port.to_string(), window, cx)
        });
        self.view_code
            .update(cx, |field, cx| field.set_value("", window, cx));
        self.view_status.clear();
        self.destination = Destination::Assistance;
        cx.on_next_frame(window, |this, window, cx| {
            this.view_code
                .update(cx, |field, cx| field.focus(window, cx))
        });
        cx.notify();
    }

    fn device_page(&self, id: Uuid, cx: &mut Context<Self>) -> impl IntoElement {
        let device = self.cloud.devices.iter().find(|device| device.id == id);
        let Some(device) = device else {
            return div()
                .flex()
                .flex_col()
                .gap_5()
                .child(heading("设备详情"))
                .child(
                    section("设备不可用")
                        .child(note("请刷新列表以确认设备仍登记在当前账号下。", MUTED))
                        .child(self.refresh_button(cx)),
                )
                .when_some(self.cloud.error.clone(), |page, error| {
                    page.child(note(error, ALERT))
                });
        };
        let name = device.name.clone();
        let local = device.installation_id == self.preferences.installation;
        let view = self.viewer.as_ref().filter(|view| {
            matches!(&view.target,
            RecentTarget::Cloud { device, .. } if *device == id)
        });
        let online = if local {
            self.host_snapshot().cloud_online
        } else {
            device.p2p_available
        };
        let platform = match device.platform.as_str() {
            "windows" => "Windows",
            "macos" => "macOS",
            "ios" => "iOS",
            "ipados" => "iPadOS",
            "android" => "Android",
            "web" => "网页",
            _ => "其他",
        };
        div()
            .flex()
            .flex_col()
            .gap_5()
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .gap_3()
                    .child(heading(name.clone()).min_w_0().truncate())
                    .child(self.refresh_button(cx)),
            )
            .child(
                section(if local { "本机" } else { "云设备" })
                    .child(row(0).child(row_label("平台", platform)))
                    .child(row(1).child(row_label(
                        "云接入状态",
                        if online {
                            "可连接"
                        } else {
                            "当前不可接入"
                        },
                    )))
                    .child(row(2).child(row_label("设备 ID", id.to_string())))
                    .child(
                        div()
                            .flex()
                            .gap_2()
                            .when(!local, |actions| {
                                actions.child(
                                    Button::new("connect-cloud")
                                        .primary()
                                        .label(if view.is_some_and(|view| view.active) {
                                            "返回远程会话"
                                        } else {
                                            "连接"
                                        })
                                        .disabled(if let Some(view) = view {
                                            !view.active
                                        } else {
                                            !online || self.viewer.is_some()
                                        })
                                        .on_click(cx.listener(move |this, _, _, cx| {
                                            this.connect_cloud(id, cx)
                                        })),
                                )
                            })
                            .when_some(view, |actions, view| {
                                let stop = view.stop.clone();
                                actions.child(
                                    Button::new("stop-cloud-view")
                                        .label(if view.active {
                                            "断开"
                                        } else {
                                            "取消连接"
                                        })
                                        .on_click(move |_, _, _| {
                                            stop.send_replace(true);
                                        }),
                                )
                            })
                            .child(
                                Button::new("rename-cloud-device")
                                    .label("重命名")
                                    .disabled(self.cloud.busy)
                                    .on_click(cx.listener(move |this, _, window, cx| {
                                        this.cloud.error = None;
                                        this.cloud.name.update(cx, |field, cx| {
                                            field.set_value(name.clone(), window, cx)
                                        });
                                        this.cloud.renaming = Some(id);
                                        cx.on_next_frame(window, |this, window, cx| {
                                            this.cloud
                                                .name
                                                .update(cx, |field, cx| field.focus(window, cx));
                                        });
                                        cx.notify();
                                    })),
                            ),
                    )
                    .when_some(view.map(|view| view.detail.clone()), |card, detail| {
                        card.child(note(detail, MUTED))
                    })
                    .when_some(
                        self.cloud_view_status
                            .as_ref()
                            .filter(|(device, _)| *device == id),
                        |card, (_, message)| card.child(note(message.clone(), ALERT)),
                    ),
            )
            .when(local, |page| page.child(self.cloud_access(cx)))
            .when_some(self.cloud.error.clone(), |page, error| {
                page.child(note(error, ALERT))
            })
    }

    fn refresh_button(&self, cx: &mut Context<Self>) -> Button {
        Button::new("refresh-cloud")
            .label("刷新")
            .disabled(self.cloud.busy || self.cloud.session.is_none())
            .on_click(cx.listener(|this, _, _, cx| this.refresh_cloud(cx)))
    }

    fn settings_page(&self, cx: &mut Context<Self>) -> impl IntoElement {
        div()
            .flex()
            .flex_col()
            .gap_5()
            .child(heading("设置"))
            .child(
                div().flex().gap_2().children(
                    [
                        (SettingsTab::Remote, "远程设置"),
                        (SettingsTab::Advanced, "高级设置"),
                    ]
                    .into_iter()
                    .map(|(tab, title)| {
                        let button = Button::new(title).label(title);
                        let button = if self.settings_tab == tab {
                            button.primary()
                        } else {
                            button
                        };
                        button.on_click(cx.listener(move |this, _, _, cx| {
                            this.settings_tab = tab;
                            cx.notify();
                        }))
                    }),
                ),
            )
            .child(if self.settings_tab == SettingsTab::Remote {
                self.remote_settings(cx).into_any_element()
            } else {
                self.advanced_settings(cx).into_any_element()
            })
            .when(!self.preferences_status.is_empty(), |page| {
                page.child(note(self.preferences_status.clone(), ACCENT))
            })
    }

    fn remote_settings(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let running = self.host_settings_locked();
        div()
            .flex()
            .gap_4()
            .items_start()
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .gap_4()
                    .child(self.host_mode_settings(cx))
                    .child(
                        section("本机接入")
                            .child(
                                div()
                                    .flex()
                                    .items_end()
                                    .gap_2()
                                    .child(div().flex_1().child(field_row(
                                        "UDP 端口",
                                        Input::new(&self.host_port).disabled(running),
                                    )))
                                    .child(
                                        Button::new("save-host-port")
                                            .label("保存")
                                            .disabled(running)
                                            .on_click(cx.listener(|this, _, _, cx| {
                                                match port(&this.host_port.read(cx).value()) {
                                                    Ok(port) => {
                                                        this.preferences.host_port = port;
                                                        this.persist("接入端口已保存", cx);
                                                    }
                                                    Err(error) => {
                                                        this.preferences_status = error.to_string();
                                                        cx.notify();
                                                    }
                                                }
                                            })),
                                    ),
                            )
                            .child(
                                Switch::new("startup")
                                    .label("登录时启动应用")
                                    .checked(self.startup)
                                    .on_click(cx.listener(|this, enabled: &bool, _, cx| {
                                        match preferences::set_startup(*enabled) {
                                            Ok(()) => {
                                                this.startup = *enabled;
                                                this.preferences_status = if *enabled {
                                                    "已设置登录时启动"
                                                } else {
                                                    "已关闭登录时启动"
                                                }
                                                .into();
                                            }
                                            Err(error) => {
                                                this.preferences_status =
                                                    format!("无法更改启动设置 · {error}")
                                            }
                                        }
                                        cx.notify();
                                    })),
                            ),
                    ),
            )
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .gap_4()
                    .child(
                        section("访问验证")
                            .child(label("访问码模式"))
                            .child(
                                div().flex().gap_2().flex_wrap().children(
                                    [
                                        (CodeMode::Temporary, "临时"),
                                        (CodeMode::Fixed, "固定"),
                                        (CodeMode::Either, "两者均可"),
                                    ]
                                    .into_iter()
                                    .map(|(mode, title)| {
                                        let button =
                                            Button::new(title).label(title).disabled(running);
                                        let button = if self.mode == mode {
                                            button.primary()
                                        } else {
                                            button
                                        };
                                        button.on_click(cx.listener(move |this, _, _, cx| {
                                            this.mode = mode;
                                            this.preferences.code_mode = mode;
                                            this.persist("访问码模式已保存", cx);
                                        }))
                                    }),
                                ),
                            )
                            .child(
                                div()
                                    .flex()
                                    .items_end()
                                    .gap_2()
                                    .child(div().flex_1().child(field_row(
                                        if self.fixed_saved {
                                            "更改固定访问码"
                                        } else {
                                            "设置固定访问码"
                                        },
                                        Input::new(&self.fixed_code).disabled(running),
                                    )))
                                    .child(
                                        Button::new("save-fixed")
                                            .label("保存")
                                            .disabled(running)
                                            .on_click(cx.listener(|this, _, window, cx| {
                                                this.save_fixed(window, cx)
                                            })),
                                    ),
                            ),
                    )
                    .child(
                        section("远程画质")
                            .child(self.quality_fields(self.viewer.is_some(), cx))
                            .child(
                                Button::new("save-quality")
                                    .label("保存")
                                    .disabled(self.viewer.is_some())
                                    .on_click(cx.listener(
                                        |this, _, _, cx| match this.quality(cx) {
                                            Ok(settings) => {
                                                this.preferences.bitrate = settings.bitrate;
                                                this.preferences.fps = settings.fps;
                                                this.persist("远程画质已保存", cx);
                                            }
                                            Err(error) => {
                                                this.preferences_status = error.to_string();
                                                cx.notify();
                                            }
                                        },
                                    )),
                            ),
                    ),
            )
    }

    fn host_mode_settings(&self, cx: &mut Context<Self>) -> impl IntoElement {
        section("接入模式")
            .child(self.host_mode_picker(cx))
            .when(
                self.preferences.host_mode == HostMode::Service && self.service.installed(),
                |panel| {
                    panel.child(
                        div()
                            .flex()
                            .gap_2()
                            .child(
                                Button::new("update-windows-service")
                                    .label("更新服务程序")
                                    .disabled(self.host_settings_locked())
                                    .on_click(cx.listener(|desk, _, _, cx| {
                                        desk.maintain_service(false, cx)
                                    })),
                            )
                            .child(
                                Button::new("remove-windows-service")
                                    .label("卸载服务")
                                    .disabled(self.host_settings_locked())
                                    .on_click(cx.listener(|desk, _, _, cx| {
                                        desk.maintain_service(true, cx)
                                    })),
                            ),
                    )
                },
            )
            .when(!self.host_status.is_empty(), |panel| {
                panel.child(note(self.host_status.clone(), ALERT))
            })
    }

    pub(super) fn host_mode_picker(&self, cx: &mut Context<Self>) -> impl IntoElement {
        div().flex().gap_2().children(
            [
                (HostMode::Normal, "普通模式"),
                (HostMode::Service, "服务模式"),
            ]
            .into_iter()
            .map(|(mode, title)| {
                let button = Button::new(title).label(title).disabled(self.service_busy);
                let button = if self.preferences.host_mode == mode {
                    button.primary()
                } else {
                    button
                };
                button.on_click(cx.listener(move |this, _, _, cx| {
                    this.select_host_mode(mode, cx);
                }))
            }),
        )
    }

    fn advanced_settings(&self, cx: &mut Context<Self>) -> impl IntoElement {
        section_body()
            .child(
                section("云平台")
                    .child(
                        Switch::new("enable-cloud")
                            .label("启用云平台")
                            .checked(self.preferences.cloud_enabled)
                            .disabled(self.cloud.busy)
                            .on_click(cx.listener(|this, enabled: &bool, _, cx| {
                                this.configure_cloud(
                                    *enabled,
                                    this.preferences.cloud_address.clone(),
                                    cx,
                                )
                            })),
                    )
                    .child(
                        div()
                            .flex()
                            .items_end()
                            .gap_2()
                            .child(div().flex_1().child(field_row(
                                "API URL",
                                Input::new(&self.cloud.address).disabled(self.cloud.busy),
                            )))
                            .child(
                                Button::new("save-api-address")
                                    .label("保存")
                                    .disabled(self.cloud.busy)
                                    .on_click(cx.listener(|this, _, _, cx| {
                                        let address =
                                            this.cloud.address.read(cx).value().to_string();
                                        this.configure_cloud(
                                            this.preferences.cloud_enabled,
                                            address,
                                            cx,
                                        );
                                    })),
                            ),
                    )
                    .child(note(
                        "远程服务使用 HTTPS。本机或私有 IPv4 测试服务可使用 HTTP。",
                        MUTED,
                    ))
                    .when_some(self.cloud.error.clone(), |card, error| {
                        card.child(note(error, ALERT))
                    }),
            )
            .when(self.cloud.session.is_some(), |page| {
                page.child(self.cloud_access(cx))
            })
    }

    fn cloud_access(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let host = self.host_snapshot();
        let enabled = self.host_cloud_credentials().is_some();
        let cloud_error = if self.preferences.host_mode == HostMode::Service {
            self.cloud.service_cloud_error.clone().or(host.cloud_error)
        } else {
            host.cloud_error
        };
        section("同账号接入")
            .child(
                Switch::new("enable-cloud-access")
                    .label("允许同账号设备控制本机")
                    .checked(enabled)
                    .disabled(self.cloud.busy || self.service_busy || self.cloud.session.is_none())
                    .on_click(cx.listener(|this, enabled: &bool, _, cx| {
                        let desired = enabled.then(|| this.cloud_host_account()).flatten();
                        let previous =
                            std::mem::replace(&mut this.preferences.cloud_hosting, desired);
                        match this.preferences.save() {
                            Ok(()) => {
                                this.cloud.error = None;
                                this.update_local_cloud();
                            }
                            Err(error) => {
                                this.preferences.cloud_hosting = previous;
                                this.cloud.error =
                                    Some(format!("无法保存同账号接入设置 · {error}"));
                            }
                        }
                        cx.notify();
                    })),
            )
            .child(note(
                "开启本机接入后，登录同一云平台账号的设备可以免访问码连接。",
                MUTED,
            ))
            .when(enabled && cloud_error.is_none(), |card| {
                card.child(note(
                    if host.cloud_online {
                        "云接入已上线"
                    } else if host.enabled {
                        "正在等待云接入上线"
                    } else {
                        "请在远程协助中开启本机接入"
                    },
                    if host.cloud_online { ACCENT } else { MUTED },
                ))
            })
            .when_some(cloud_error, |card, error| card.child(note(error, ALERT)))
    }

    fn cloud_dialog(&self, cx: &mut Context<Self>) -> Option<AnyElement> {
        if self.cloud.renaming.is_some() {
            return Some(
                modal(
                    "重命名设备",
                    410.,
                    section_body()
                        .child(Input::new(&self.cloud.name).disabled(self.cloud.busy))
                        .when_some(self.cloud.error.clone(), |body, error| {
                            body.child(note(error, ALERT))
                        })
                        .child(
                            dialog_buttons()
                                .child(
                                    Button::new("cancel-rename")
                                        .label("取消")
                                        .disabled(self.cloud.busy)
                                        .on_click(cx.listener(|this, _, _, cx| {
                                            this.cloud.renaming = None;
                                            cx.notify();
                                        })),
                                )
                                .child(
                                    Button::new("save-name")
                                        .label(if self.cloud.busy {
                                            "正在保存"
                                        } else {
                                            "保存"
                                        })
                                        .primary()
                                        .disabled(self.cloud.busy)
                                        .on_click(
                                            cx.listener(|this, _, _, cx| this.rename_cloud(cx)),
                                        ),
                                ),
                        ),
                )
                .into_any_element(),
            );
        }
        if !self.cloud.account_open {
            return None;
        }
        let body =
            section_body()
                .child(note(self.preferences.cloud_address.clone(), MUTED))
                .child(if let Some(session) = &self.cloud.session {
                    let local = self
                        .cloud
                        .devices
                        .iter()
                        .find(|device| device.installation_id == self.preferences.installation)
                        .map(|device| device.name.clone())
                        .unwrap_or_else(|| {
                            if self.cloud.busy {
                                "正在读取".into()
                            } else {
                                "未注册".into()
                            }
                        });
                    section_body()
                        .child(row_label(session.account.username.clone(), "用户名"))
                        .child(row_label(local, "本机设备"))
                        .into_any_element()
                } else {
                    section_body()
                        .child(field_row(
                            "用户名",
                            Input::new(&self.cloud.username).disabled(self.cloud.busy),
                        ))
                        .child(field_row(
                            "密码",
                            Input::new(&self.cloud.password).disabled(self.cloud.busy),
                        ))
                        .into_any_element()
                })
                .when_some(self.cloud.error.clone(), |body, error| {
                    body.child(note(error, ALERT))
                })
                .child(
                    dialog_buttons()
                        .child(Button::new("close-cloud-account").label("关闭").on_click(
                            cx.listener(|this, _, window, cx| {
                                this.cloud
                                    .password
                                    .update(cx, |field, cx| field.set_value("", window, cx));
                                this.cloud.account_open = false;
                                cx.notify();
                            }),
                        ))
                        .child(if self.cloud.session.is_some() {
                            Button::new("logout")
                                .label(if self.cloud.busy {
                                    "正在处理"
                                } else {
                                    "退出登录"
                                })
                                .danger()
                                .disabled(self.cloud.busy)
                                .on_click(cx.listener(|this, _, _, cx| this.logout_cloud(cx)))
                        } else {
                            Button::new("login")
                                .label(if self.cloud.busy {
                                    "正在登录"
                                } else {
                                    "登录"
                                })
                                .primary()
                                .disabled(self.cloud.busy)
                                .on_click(
                                    cx.listener(|this, _, window, cx| this.login_cloud(window, cx)),
                                )
                        }),
                );
        Some(
            modal(
                if self.cloud.session.is_some() {
                    "云平台账号"
                } else {
                    "登录云平台"
                },
                440.,
                body,
            )
            .into_any_element(),
        )
    }

    pub(super) fn trust_dialog(&self, cx: &mut Context<Self>) -> Option<AnyElement> {
        let view = self.viewer.as_ref()?;
        let (pin, _) = view.trust.as_ref()?;
        Some(
            modal(
                "核对设备指纹",
                500.,
                section_body()
                    .child(note(
                        format!("请与 {} 的操作者核对以下完整指纹。", view.target.display()),
                        MUTED,
                    ))
                    .child(fingerprint(pin))
                    .child(
                        dialog_buttons()
                            .child(
                                Button::new("trust-cancel")
                                    .label("取消")
                                    .on_click(cx.listener(|this, _, _, cx| this.answer(false, cx))),
                            )
                            .child(
                                Button::new("trust-accept")
                                    .label("指纹一致，信任并连接")
                                    .primary()
                                    .on_click(cx.listener(|this, _, _, cx| this.answer(true, cx))),
                            ),
                    ),
            )
            .into_any_element(),
        )
    }

    pub(super) fn persist(&mut self, message: &str, cx: &mut Context<Self>) {
        self.preferences_status = self.preferences.save().map_or_else(
            |error| format!("无法保存设置 · {error}"),
            |()| message.to_owned(),
        );
        cx.notify();
    }

    pub(super) fn save_fixed(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.host_settings_locked() {
            return;
        }
        let code = self.fixed_code.read(cx).value();
        if !auth::valid_code(&code) {
            self.preferences_status = "固定访问码须为 8–64 个 UTF-8 字节且不能包含控制字符".into();
        } else {
            match preferences::write_secret("fixed-code", code.as_bytes()) {
                Ok(()) => {
                    self.fixed_saved = true;
                    self.fixed_code
                        .update(cx, |field, cx| field.set_value("", window, cx));
                    self.preferences_status = "固定访问码已保存".into();
                }
                Err(error) => self.preferences_status = format!("无法保存固定访问码 · {error}"),
            }
        }
        cx.notify();
    }

    fn cloud_endpoint(&self) -> Option<Url> {
        self.preferences
            .cloud_enabled
            .then(|| {
                cloud::endpoint(&self.preferences.cloud_address)
                    .ok()
                    .flatten()
            })
            .flatten()
    }

    pub(super) fn host_cloud_credentials(&self) -> Option<Credentials> {
        let account = self.cloud_host_account()?;
        if self.preferences.cloud_hosting.as_ref() != Some(&account) {
            return None;
        }
        Some(Credentials::new(
            self.cloud_endpoint()?,
            self.cloud.session.as_ref()?.clone(),
            self.preferences.installation,
        ))
    }

    fn cloud_host_account(&self) -> Option<CloudHostAccount> {
        Some(CloudHostAccount {
            base: self.cloud_endpoint()?.to_string(),
            account: self.cloud.session.as_ref()?.account.username.clone(),
        })
    }

    fn update_local_cloud(&self) {
        let desired = self.host_cloud_credentials();
        if let Some(host) = &self.host {
            host.cloud.send_if_modified(|current| {
                if *current == desired {
                    return false;
                }
                *current = desired;
                true
            });
        }
    }

    fn reset_cloud_context(&mut self) {
        self.cloud.session = None;
        self.cloud.devices.clear();
        self.cloud.renaming = None;
        self.cloud.expiry = None;
        self.cloud_view_status = None;
        if matches!(self.destination, Destination::Device(_)) {
            self.destination = Destination::Assistance;
        }
        if let Some(view) = &self.viewer
            && matches!(view.target, RecentTarget::Cloud { .. })
        {
            view.stop.send_replace(true);
        }
        self.update_local_cloud();
    }

    fn connect_cloud(&mut self, id: Uuid, cx: &mut Context<Self>) {
        if let Some(view) = &mut self.viewer {
            if view.active
                && matches!(&view.target, RecentTarget::Cloud { device, .. } if *device == id)
            {
                view.visible = true;
                cx.notify();
            }
            return;
        }
        let (Some(base), Some(session), Some(device)) = (
            self.cloud_endpoint(),
            self.cloud.session.as_ref(),
            self.cloud.devices.iter().find(|device| device.id == id),
        ) else {
            return;
        };
        if device.installation_id == self.preferences.installation || !device.p2p_available {
            return;
        }
        let settings = match self.quality(cx) {
            Ok(settings) => settings,
            Err(error) => {
                self.cloud_view_status = Some((id, error.to_string()));
                cx.notify();
                return;
            }
        };
        let target = RecentTarget::Cloud {
            base: base.to_string(),
            account: session.account.username.clone(),
            device: id,
            name: device.name.clone(),
        };
        let credentials = Credentials::new(base, session.clone(), self.preferences.installation);
        self.start_viewer(
            ViewerOptions {
                target: ViewerTarget::Cloud {
                    credentials,
                    device: id,
                },
                settings,
            },
            target,
            cx,
        );
    }

    pub(super) fn observe_cloud(cx: &mut Context<Self>) {
        cx.spawn(async move |this, cx| {
            let mut ticks = 0;
            loop {
                cx.background_executor().timer(Duration::from_secs(1)).await;
                let Ok(synchronization) = this.update(cx, |this, cx| {
                    ticks = (ticks + 1) % 8;
                    if ticks == 0 {
                        this.poll_devices(cx);
                    }
                    let configured = match &this.service {
                        ServiceStatus::Ready(state) if !this.service_busy => state.cloud_configured,
                        _ => {
                            this.cloud.service_cloud = None;
                            return None;
                        }
                    };
                    let desired = if this.preferences.host_mode == HostMode::Service {
                        this.host_cloud_credentials()
                    } else {
                        None
                    };
                    if this.cloud.service_cloud.as_ref() == Some(&desired)
                        && configured == desired.is_some()
                    {
                        return None;
                    }
                    if !configured && desired.is_none() {
                        this.cloud.service_cloud = Some(None);
                        if this.cloud.service_cloud_error.take().is_some() { cx.notify(); }
                        return None;
                    }
                    if this.cloud.service_cloud_error.is_some() && ticks != 0 {
                        return None;
                    }
                    Some((this.runtime.clone(), desired, this.service_revision))
                }) else {
                    break;
                };
                let Some((runtime, desired, revision)) = synchronization else {
                    continue;
                };
                let cloud = desired.clone();
                let result = runtime
                    .spawn_blocking(move || service::request(service::Command::SetCloud(cloud)))
                    .await.map_err(anyhow::Error::from).and_then(|value| value);
                if this
                    .update(cx, |this, cx| {
                        if revision != this.service_revision {
                            return;
                        }
                        match result {
                            Ok(state) => {
                                this.cloud.service_cloud = Some(desired);
                                this.cloud.service_cloud_error = None;
                                this.service = ServiceStatus::Ready(state);
                            }
                            Err(error) => {
                                this.cloud.service_cloud_error = Some(format!(
                                    "无法同步服务的云接入设置 · {error:#}。如果已安装旧版服务，请更新服务程序。"
                                ));
                            }
                        }
                        cx.notify();
                    })
                    .is_err()
                {
                    break;
                }
            }
        })
        .detach();
    }

    fn poll_devices(&mut self, cx: &mut Context<Self>) {
        let (Some(base), Some(session)) = (self.cloud_endpoint(), self.cloud.session.clone())
        else {
            return;
        };
        if self.cloud.busy {
            return;
        }
        let endpoint = base.clone();
        let auth = session.clone();
        let revision = self.cloud.device_revision;
        let task = self
            .runtime
            .spawn(async move { Api::new(endpoint)?.devices(&auth).await });
        cx.spawn(async move |this, cx| {
            let Ok(result) = task.await else {
                return;
            };
            let _ = this.update(cx, |this, cx| {
                if this.cloud.device_revision != revision
                    || this.cloud_endpoint().as_ref() != Some(&base)
                    || this.cloud.session.as_ref() != Some(&session)
                {
                    return;
                }
                match result {
                    Ok(devices) => this.cloud.devices = devices,
                    Err(error) if cloud::unauthorized(&error) => {
                        this.clear_cloud(&base, "登录已失效，请重新登录", cx)
                    }
                    Err(_) => return,
                }
                cx.notify();
            });
        })
        .detach();
    }

    pub(super) fn configure_cloud(
        &mut self,
        enabled: bool,
        address: String,
        cx: &mut Context<Self>,
    ) {
        if self.cloud.busy {
            return;
        }
        let address = address.trim().to_owned();
        if let Err(error) = cloud::endpoint(&address) {
            self.cloud.error = Some(error.to_string());
            cx.notify();
            return;
        }
        let before = self.cloud_endpoint();
        let old = (
            self.preferences.cloud_enabled,
            std::mem::replace(&mut self.preferences.cloud_address, address),
        );
        self.preferences.cloud_enabled = enabled;
        if let Err(error) = self.preferences.save() {
            (
                self.preferences.cloud_enabled,
                self.preferences.cloud_address,
            ) = old;
            self.cloud.error = Some(format!("无法保存云平台设置 · {error}"));
        } else {
            self.cloud.error = None;
            self.preferences_status = "云平台设置已保存".into();
            if before != self.cloud_endpoint() {
                self.restore_cloud(cx);
            }
        }
        cx.notify();
    }

    pub(super) fn restore_cloud(&mut self, cx: &mut Context<Self>) {
        self.reset_cloud_context();
        let Some(base) = self.cloud_endpoint() else {
            self.cloud.account_open = false;
            return;
        };
        match cloud::restore_session(&base) {
            Ok(Some(session)) => {
                self.use_session(session, cx);
                self.refresh_cloud(cx);
            }
            Ok(None) => {}
            Err(error) => self.cloud.error = Some(format!("无法读取云平台凭据 · {error}")),
        }
        cx.notify();
    }

    fn use_session(&mut self, session: Session, cx: &mut Context<Self>) {
        self.cloud.expiry = session.expiration().ok().map(|at| {
            let delay =
                Duration::try_from(at - time::OffsetDateTime::now_utc()).unwrap_or_default();
            let timer = cx.background_executor().timer(delay);
            cx.spawn(async move |this, cx| {
                timer.await;
                let _ = this.update(cx, |this, cx| {
                    if let Some(base) = this.cloud_endpoint() {
                        this.clear_cloud(&base, "登录已失效，请重新登录", cx);
                    }
                });
            })
        });
        self.cloud.session = Some(session);
        self.update_local_cloud();
    }

    fn clear_cloud(&mut self, base: &Url, message: &str, cx: &mut Context<Self>) {
        self.reset_cloud_context();
        self.cloud.error = Some(cloud::clear_session(base).map_or_else(
            |error| format!("{message} · 无法清理本机凭据：{error}"),
            |()| message.into(),
        ));
        cx.notify();
    }

    pub(super) fn login_cloud(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.cloud.busy || self.cloud.session.is_some() || !self.cloud.account_open {
            return;
        }
        let username = self.cloud.username.read(cx).value().trim().to_owned();
        let password = self.cloud.password.read(cx).value().to_string();
        if username.is_empty() || password.is_empty() {
            self.cloud.error = Some("请输入用户名和密码".into());
            cx.notify();
            return;
        }
        self.cloud
            .password
            .update(cx, |field, cx| field.set_value("", window, cx));
        let installation = self.preferences.installation;
        if let Err(error) = self.preferences.save() {
            self.cloud.error = Some(format!("无法保存本机登记 ID · {error}"));
            cx.notify();
            return;
        }
        self.cloud_task(
            false,
            move |api| async move { api.login(&username, &password, installation).await },
            |this, session, cx| {
                this.use_session(session, cx);
                this.refresh_cloud(cx);
            },
            cx,
        );
    }

    fn refresh_cloud(&mut self, cx: &mut Context<Self>) {
        let Some(session) = self.cloud.session.clone() else {
            return;
        };
        self.cloud_task(
            true,
            move |api| async move { api.devices(&session).await },
            |this, devices, _| this.cloud.devices = devices,
            cx,
        );
    }

    fn logout_cloud(&mut self, cx: &mut Context<Self>) {
        let Some(session) = self.cloud.session.clone() else {
            return;
        };
        let installation = self.preferences.installation;
        self.cloud_task(
            true,
            move |api| async move { api.logout(&session, installation).await },
            |this, (), _| {
                this.reset_cloud_context();
            },
            cx,
        );
    }

    pub(super) fn rename_cloud(&mut self, cx: &mut Context<Self>) {
        let (Some(session), Some(id)) = (self.cloud.session.clone(), self.cloud.renaming) else {
            return;
        };
        let name = self.cloud.name.read(cx).value().trim().to_owned();
        if !cloud::valid_name(&name) {
            self.cloud.error = Some("设备名称须为 1–80 个字符且不能包含控制字符".into());
            cx.notify();
            return;
        }
        self.cloud_task(
            true,
            move |api| async move { api.rename(&session, id, &name).await },
            |this, device, _| {
                if let Some(row) = this
                    .cloud
                    .devices
                    .iter_mut()
                    .find(|row| row.id == device.id)
                {
                    *row = device;
                }
                this.cloud.renaming = None;
            },
            cx,
        );
    }

    fn cloud_task<T, Work>(
        &mut self,
        authenticated: bool,
        action: impl FnOnce(Api) -> Work + Send + 'static,
        success: impl FnOnce(&mut Self, T, &mut Context<Self>) + 'static,
        cx: &mut Context<Self>,
    ) where
        T: Send + 'static,
        Work: Future<Output = Result<T>> + Send + 'static,
    {
        let Some(base) = self.cloud_endpoint().filter(|_| !self.cloud.busy) else {
            return;
        };
        self.cloud.busy = true;
        self.cloud.device_revision += 1;
        self.cloud.error = None;
        let endpoint = base.clone();
        let task = self
            .runtime
            .spawn(async move { action(Api::new(endpoint)?).await });
        cx.spawn(async move |this, cx| {
            let result = task
                .await
                .map_err(anyhow::Error::from)
                .and_then(|result| result);
            let _ = this.update(cx, |this, cx| {
                this.cloud.busy = false;
                match result {
                    Ok(value) if !authenticated || this.cloud.session.is_some() => {
                        success(this, value, cx)
                    }
                    Ok(_) => {}
                    Err(error) if authenticated && cloud::unauthorized(&error) => {
                        this.clear_cloud(&base, "登录已失效，请重新登录", cx)
                    }
                    Err(error) => this.cloud.error = Some(error.to_string()),
                }
                cx.notify();
            });
        })
        .detach();
        cx.notify();
    }
}

pub(super) fn heading(title: impl Into<SharedString>) -> gpui::Div {
    div()
        .text_2xl()
        .font_weight(gpui::FontWeight::BOLD)
        .child(title.into())
}

fn section(title: &'static str) -> gpui::Div {
    section_body()
        .bg(rgb(PANEL))
        .border_1()
        .border_color(rgb(LINE))
        .rounded_xl()
        .p_5()
        .child(
            div()
                .text_base()
                .font_weight(gpui::FontWeight::SEMIBOLD)
                .child(title),
        )
}

fn section_body() -> gpui::Div {
    div().flex().flex_col().gap_3()
}
fn dialog_buttons() -> gpui::Div {
    div().flex().justify_end().gap_2()
}

fn row(index: usize) -> gpui::Div {
    div()
        .flex()
        .gap_3()
        .items_center()
        .py_2()
        .when(index > 0, |row| row.border_t_1().border_color(rgb(LINE)))
}

fn row_label(title: impl Into<SharedString>, detail: impl Into<SharedString>) -> gpui::Div {
    div()
        .flex_1()
        .min_w_0()
        .flex()
        .flex_col()
        .gap_1()
        .child(
            div()
                .text_sm()
                .truncate()
                .font_weight(gpui::FontWeight::MEDIUM)
                .child(title.into()),
        )
        .child(note(detail, MUTED))
}

fn modal(title: &'static str, width: f32, body: gpui::Div) -> gpui::Div {
    div()
        .absolute()
        .inset_0()
        .bg(gpui::rgba(0x080c10ce))
        .flex()
        .items_center()
        .justify_center()
        .occlude()
        .child(
            div()
                .w(px(width))
                .border_1()
                .border_color(rgb(LINE))
                .bg(rgb(PANEL))
                .rounded_xl()
                .shadow_lg()
                .p_6()
                .flex()
                .flex_col()
                .gap_4()
                .child(
                    div()
                        .text_lg()
                        .font_weight(gpui::FontWeight::SEMIBOLD)
                        .child(title),
                )
                .child(body),
        )
}

fn nav_icon(destination: Destination, color: u32) -> impl IntoElement {
    canvas(
        |bounds, _, _| bounds.origin,
        move |_, origin: Point<Pixels>, window, _| {
            let mut path = PathBuilder::stroke(px(1.35));
            let mut draw = |points: &[(f32, f32)], close| {
                let to = |(x, y)| point(origin.x + px(x), origin.y + px(y));
                path.move_to(to(points[0]));
                for &next in &points[1..] {
                    path.line_to(to(next));
                }
                if close {
                    path.close();
                }
            };
            match destination {
                Destination::Assistance => {
                    draw(&[(2., 3.), (16., 3.), (16., 13.), (2., 13.)], true);
                    draw(&[(6., 16.), (12., 16.)], false);
                    draw(&[(9., 13.), (9., 16.)], false);
                }
                Destination::Device(_) => {}
                Destination::Settings => {
                    for (y, x) in [(4., 6.), (9., 12.), (14., 8.)] {
                        draw(&[(2., y), (16., y)], false);
                        draw(&[(x, y - 2.), (x, y + 2.)], false);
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
