use std::{future::Future, sync::OnceLock, time::Duration};

use gpui::{AnyElement, StyledImage};
use gpui_component::{popover::Popover, switch::Switch, tooltip::Tooltip};
use reqwest::Url;
use uuid::Uuid;

use super::*;
use crate::{
    cloud::{self, Api, Device, Session},
    preferences::CloudHostAccount,
};

const SIDEBAR: u32 = 0x171c21;
const SELECTED: u32 = 0x263841;

fn desktop_wallpaper() -> Arc<gpui::Image> {
    static WALLPAPER: OnceLock<Arc<gpui::Image>> = OnceLock::new();
    WALLPAPER.get_or_init(|| Arc::new(gpui::Image::from_bytes(gpui::ImageFormat::Jpeg,
        include_bytes!("../../../apple/macOS/Assets.xcassets/DeviceWallpaper.imageset/DeviceWallpaper.jpg").to_vec()
    ))).clone()
}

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
    removing: Option<Uuid>,
    session: Option<Session>,
    devices: Vec<Device>,
    busy: bool,
    error: Option<String>,
    directory_error: Option<String>,
    refreshing: bool,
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
            removing: None,
            session: None,
            devices: Vec::new(),
            busy: false,
            error: None,
            directory_error: None,
            refreshing: false,
            expiry: None,
            expanded: true,
            device_revision: 0,
            service_cloud: None,
            service_cloud_error: None,
        }
    }
}

impl Desk {
    pub(super) fn cloud_mutating(&self) -> bool {
        self.cloud.busy
    }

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
                    .flex_1()
                    .min_w_0()
                    .h_full()
                    .flex()
                    .flex_col()
                    .child(self.page_toolbar(cx))
                    .child(
                        div()
                            .id("workspace-scroll")
                            .flex_1()
                            .min_w_0()
                            .min_h_0()
                            .overflow_y_scroll()
                            .track_scroll(&self.page_scroll)
                            .child(
                                div()
                                    .w_full()
                                    .max_w(px(1044.))
                                    .mx_auto()
                                    .p_8()
                                    .child(content),
                            ),
                    ),
            )
            .when_some(self.cloud_dialog(cx), |shell, dialog| {
                shell.child(gpui::deferred(dialog))
            })
            .when_some(self.trust_dialog(cx), |shell, dialog| {
                shell.child(gpui::deferred(dialog))
            })
            .when_some(self.code_dialog(cx), |shell, dialog| {
                shell.child(gpui::deferred(dialog))
            })
    }

    fn page_toolbar(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let device = match self.destination {
            Destination::Device(id) => self.cloud.devices.iter().find(|device| device.id == id),
            _ => None,
        };
        let title = device
            .map_or(self.destination.title(), |device| device.name.as_str())
            .to_owned();
        div()
            .h(px(50.))
            .flex_none()
            .border_b_1()
            .border_color(rgb(LINE))
            .child(
                div()
                    .mx_auto()
                    .max_w(px(1044.))
                    .px_8()
                    .size_full()
                    .flex()
                    .items_center()
                    .gap_2()
                    .when(
                        device.is_some_and(|device| device.online() == Some(true)),
                        |bar| {
                            bar.child(
                                div()
                                    .px_2()
                                    .py_0p5()
                                    .rounded_full()
                                    .bg(gpui::rgba(0x89e3cb1c))
                                    .child(note("在线", ACCENT)),
                            )
                        },
                    )
                    .child(
                        div()
                            .min_w_0()
                            .overflow_hidden()
                            .truncate()
                            .text_sm()
                            .font_weight(gpui::FontWeight::SEMIBOLD)
                            .child(title),
                    )
                    .when_some(device, |bar, device| {
                        bar.child(self.device_menu(device, cx))
                    }),
            )
    }

    fn device_menu(&self, device: &Device, cx: &mut Context<Self>) -> impl IntoElement {
        let desk = cx.weak_entity();
        let id = device.id;
        let name = device.name.clone();
        let public_id = device.shareable_id().map(str::to_owned);
        let local = device.installation_id == self.preferences.installation;
        let busy = self.cloud.busy;
        let refreshing = self.cloud.refreshing;
        Popover::new("device-menu")
            .trigger(
                Button::new("device-actions")
                    .ghost()
                    .label("⋯")
                    .tooltip("设备操作"),
            )
            .content(move |_, _, cx| {
                let popup = cx.entity();
                let refresh = desk.clone();
                let rename = desk.clone();
                let remove = desk.clone();
                let copy_popup = popup.clone();
                let refresh_popup = popup.clone();
                let rename_popup = popup.clone();
                let name = name.clone();
                let public_id = public_id.clone();
                div()
                    .w(px(152.))
                    .flex()
                    .flex_col()
                    .gap_1()
                    .child(
                        Button::new("refresh-cloud")
                            .ghost()
                            .label("刷新")
                            .disabled(refreshing || busy)
                            .on_click(move |_, _, cx| {
                                refresh_popup.update(cx, |_, cx| cx.emit(gpui::DismissEvent));
                                let _ = refresh.update(cx, |this, cx| this.refresh_cloud(cx));
                            }),
                    )
                    .child(
                        Button::new("rename-cloud-device")
                            .ghost()
                            .label("重命名")
                            .disabled(busy)
                            .on_click(move |_, window, cx| {
                                rename_popup.update(cx, |_, cx| cx.emit(gpui::DismissEvent));
                                let _ = rename.update(cx, |this, cx| {
                                    this.cloud.error = None;
                                    this.cloud.renaming = Some(id);
                                    this.cloud.name.update(cx, |field, cx| {
                                        field.set_value(name.clone(), window, cx)
                                    });
                                    cx.on_next_frame(window, |this, window, cx| {
                                        this.cloud
                                            .name
                                            .update(cx, |field, cx| field.focus(window, cx))
                                    });
                                    cx.notify();
                                });
                            }),
                    )
                    .child(
                        Button::new("copy-cloud-device-id")
                            .ghost()
                            .label(if public_id.is_some() {
                                "复制设备 ID"
                            } else {
                                "复制登记 ID"
                            })
                            .on_click(move |_, _, cx| {
                                cx.write_to_clipboard(ClipboardItem::new_string(
                                    public_id.clone().unwrap_or_else(|| id.to_string()),
                                ));
                                copy_popup.update(cx, |_, cx| cx.emit(gpui::DismissEvent));
                            }),
                    )
                    .when(!local, |menu| {
                        menu.child(
                            Button::new("remove-cloud-device")
                                .ghost()
                                .label("移除设备")
                                .disabled(busy)
                                .on_click(move |_, _, cx| {
                                    popup.update(cx, |_, cx| cx.emit(gpui::DismissEvent));
                                    let _ = remove.update(cx, |this, cx| {
                                        this.cloud.error = None;
                                        this.cloud.removing = Some(id);
                                        cx.notify();
                                    });
                                }),
                        )
                    })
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
                    .when(self.cloud_endpoint().is_some(), |sidebar| {
                        sidebar.child(self.device_navigation(cx))
                    })
                    .children(
                        [Destination::Assistance, Destination::Settings]
                            .into_iter()
                            .map(|destination| {
                                let selected = destination == self.destination;
                                div()
                                    .id(destination.title())
                                    .h(px(36.))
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
                                        this.navigate(destination);
                                        cx.notify();
                                    }))
                            }),
                    ),
            )
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap_2()
                    .when(
                        self.viewer.as_ref().is_some_and(|view| view.active),
                        |footer| {
                            footer.child(
                                Button::new("resume-session-sidebar")
                                    .primary()
                                    .label("返回远程会话")
                                    .on_click(cx.listener(|this, _, _, cx| {
                                        if let Some(view) = &mut this.viewer {
                                            view.visible = true;
                                        }
                                        cx.notify();
                                    })),
                            )
                        },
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
                                    .gap_2()
                                    .items_center()
                                    .rounded_lg()
                                    .hover(|style| style.bg(rgb(SELECTED)))
                                    .cursor_pointer()
                                    .child(symbol(Symbol::Account, MUTED))
                                    .child(
                                        div()
                                            .min_w_0()
                                            .flex()
                                            .flex_col()
                                            .overflow_hidden()
                                            .child(div().text_sm().truncate().child(name)),
                                    )
                                    .on_click(cx.listener(|this, _, _, cx| {
                                        this.cloud.account_open = true;
                                        cx.notify();
                                    })),
                            ),
                        )
                    }),
            )
    }

    fn device_navigation(&self, cx: &mut Context<Self>) -> impl IntoElement {
        div()
            .flex()
            .flex_col()
            .min_h_0()
            .child(
                div()
                    .id("my-devices")
                    .h(px(34.))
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
                    .child(symbol(
                        if self.cloud.expanded {
                            Symbol::Down
                        } else {
                            Symbol::Right
                        },
                        MUTED,
                    ))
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
                                    .child("登录后查看设备")
                                    .on_click(cx.listener(move |this, _, _, cx| {
                                        if configured {
                                            this.cloud.account_open = true;
                                        } else {
                                            this.navigate(Destination::Settings);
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
                                    if self.cloud.refreshing {
                                        "正在读取设备"
                                    } else if self.cloud.directory_error.is_some() {
                                        "设备列表暂不可用"
                                    } else {
                                        "暂无设备"
                                    },
                                    MUTED,
                                )))
                            },
                        )
                        .child(div().w(px(164.)).flex().flex_col().children(
                            self.cloud.devices.iter().map(|device| {
                                let id = device.id;
                                let destination = Destination::Device(id);
                                let selected = self.destination == destination;
                                let local = device.installation_id == self.preferences.installation;
                                let online = if local {
                                    Some(self.host_snapshot().cloud_online)
                                } else {
                                    device.online()
                                };
                                let tooltip = device.name.clone();
                                div()
                                    .id(SharedString::from(format!("cloud-device-{id}")))
                                    .w_full()
                                    .px_2()
                                    .h(px(32.))
                                    .flex()
                                    .items_center()
                                    .gap_1p5()
                                    .rounded_md()
                                    .cursor_pointer()
                                    .when(selected, |item| item.bg(rgb(SELECTED)))
                                    .hover(|style| style.bg(rgb(SELECTED)))
                                    .text_color(rgb(if selected { ACCENT } else { TEXT }))
                                    .child(symbol(
                                        match device.platform.as_str() {
                                            "macos" | "windows" => Symbol::Display,
                                            "android" | "ios" | "ipados" => Symbol::Phone,
                                            _ => Symbol::Network,
                                        },
                                        if selected { ACCENT } else { MUTED },
                                    ))
                                    .child(
                                        div().relative().min_w_0().flex_1().h_full().child(
                                            div()
                                                .absolute()
                                                .inset_0()
                                                .flex()
                                                .items_center()
                                                .overflow_hidden()
                                                .child(
                                                    div()
                                                        .w_full()
                                                        .min_w_0()
                                                        .text_sm()
                                                        .truncate()
                                                        .child(device.name.clone()),
                                                ),
                                        ),
                                    )
                                    .child(
                                        note(
                                            if local {
                                                "本机"
                                            } else {
                                                match online {
                                                    Some(true) => "在线",
                                                    Some(false) => "离线",
                                                    None => "待确认",
                                                }
                                            },
                                            if online == Some(true) { ACCENT } else { MUTED },
                                        )
                                        .flex_none()
                                        .whitespace_nowrap(),
                                    )
                                    .tooltip(move |window, cx| {
                                        Tooltip::new(tooltip.clone()).build(window, cx)
                                    })
                                    .on_click(cx.listener(move |this, _, _, cx| {
                                        this.navigate(destination);
                                        cx.notify();
                                    }))
                            }),
                        )),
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
        panel()
            .child(card_title("最近连接", Symbol::History))
            .when(recent.peek().is_none(), |card| {
                card.child(note("暂无最近连接", MUTED))
            })
            .children(recent.enumerate().map(|(index, recent)| {
                let target = recent.target.clone();
                let removed = target.clone();
                let (action, detail) = match &target {
                    RecentTarget::Direct(_) | RecentTarget::Assistance { .. } => {
                        ("连接", recent.time_label())
                    }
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
                                !matches!(target, RecentTarget::Cloud { .. })
                                    && self.viewer.is_some(),
                            )
                            .on_click(cx.listener(move |this, _, window, cx| match &target {
                                RecentTarget::Direct(target) => {
                                    this.prepare_recent(&target.display(), window, cx)
                                }
                                RecentTarget::Assistance { public_id, .. } => {
                                    this.prepare_recent(public_id, window, cx)
                                }
                                RecentTarget::Cloud { device, .. } => {
                                    this.navigate(Destination::Device(*device));
                                    this.refresh_cloud(cx);
                                    cx.notify();
                                }
                            })),
                    )
                    .child(
                        Button::new(("remove-recent", index))
                            .ghost()
                            .label("移除")
                            .on_click(cx.listener(move |this, _, _, cx| {
                                this.preferences_status = this
                                    .preferences
                                    .remove_recent(&removed)
                                    .err()
                                    .map_or_else(String::new, |error| {
                                        format!("无法移除最近记录 · {error}")
                                    });
                                cx.notify();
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
            RecentTarget::Cloud { base, account, .. }
            | RecentTarget::Assistance { base, account, .. } => {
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

    fn prepare_recent(&mut self, address: &str, window: &mut Window, cx: &mut Context<Self>) {
        if self.viewer.is_some() {
            return;
        }
        self.address.update(cx, |field, cx| {
            field.set_value(address.to_owned(), window, cx)
        });
        self.view_code
            .update(cx, |field, cx| field.set_value("", window, cx));
        self.view_status.clear();
        self.navigate(Destination::Assistance);
        cx.on_next_frame(window, |this, window, cx| {
            if let Some(y) = this.direct_form_y.get() {
                this.page_scroll.set_offset(point(px(0.), y));
            }
            this.address.update(cx, |field, cx| field.focus(window, cx))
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
                .child(
                    section("设备不可用")
                        .child(note("请刷新列表以确认设备仍登记在当前账号下。", MUTED))
                        .child(self.refresh_button(cx)),
                )
                .when_some(self.cloud.directory_error.clone(), |page, error| {
                    page.child(note(error, ALERT))
                });
        };
        let local = device.installation_id == self.preferences.installation;
        let public_id = device.shareable_id().map(str::to_owned);
        let view = self.viewer.as_ref().filter(|view| {
            matches!(&view.target,
            RecentTarget::Cloud { device, .. } if *device == id)
        });
        let availability = if local {
            Some(self.host_snapshot().cloud_online)
        } else {
            device.online()
        };
        let status = match availability {
            _ if !device.supports_hosting() => "仅可发起连接",
            Some(true) if local || device.available() => "可连接",
            Some(true) => "在线 · 未开启同账号接入",
            Some(false) => "当前未开启云接入",
            None => "状态待确认",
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
            .gap_6()
            .child(
                div()
                    .flex()
                    .min_h(px(255.))
                    .overflow_hidden()
                    .rounded(px(17.))
                    .border_1()
                    .border_color(rgb(LINE))
                    .bg(rgb(PANEL))
                    .child(
                        div()
                            .relative()
                            .min_w_0()
                            .min_h(px(255.))
                            .flex_1()
                            .overflow_hidden()
                            .child(
                                gpui::img(desktop_wallpaper())
                                    .absolute()
                                    .inset_0()
                                    .size_full()
                                    .object_fit(gpui::ObjectFit::Cover)
                                    .grayscale(availability != Some(true)),
                            )
                            .child(div().absolute().inset_0().bg(gpui::linear_gradient(
                                180.,
                                gpui::linear_color_stop(gpui::rgba(0x0b111715), 0.2),
                                gpui::linear_color_stop(gpui::rgba(0x080e15e8), 1.),
                            )))
                            .child(
                                div()
                                    .absolute()
                                    .top_3()
                                    .left_3()
                                    .rounded_full()
                                    .px_2()
                                    .py_1()
                                    .bg(gpui::rgba(0x10141bcb))
                                    .child(note("示例壁纸", TEXT)),
                            )
                            .child(
                                div()
                                    .absolute()
                                    .bottom_4()
                                    .right_4()
                                    .left_4()
                                    .flex()
                                    .justify_end()
                                    .items_center()
                                    .gap_2()
                                    .when(local, |actions| {
                                        actions.child(
                                            Button::new("manage-local-access")
                                                .label("本机接入设置")
                                                .on_click(cx.listener(|this, _, _, cx| {
                                                    this.navigate(Destination::Assistance);
                                                    cx.notify();
                                                })),
                                        )
                                    })
                                    .when(!local && device.supports_hosting(), |actions| {
                                        if let Some(view) = view.filter(|view| !view.active) {
                                            let stop = view.stop.clone();
                                            actions.child(note(view.detail.clone(), TEXT)).child(
                                                Button::new("cancel-cloud-view")
                                                    .label("取消")
                                                    .on_click(move |_, _, _| {
                                                        stop.send_replace(true);
                                                    }),
                                            )
                                        } else {
                                            actions.child(
                                                Button::new("connect-cloud")
                                                    .primary()
                                                    .label(if view.is_some() {
                                                        "返回远程会话"
                                                    } else {
                                                        "进入桌面"
                                                    })
                                                    .disabled(
                                                        view.is_none()
                                                            && (device.p2p_available
                                                                == Some(false)
                                                                || self.viewer.is_some()),
                                                    )
                                                    .on_click(cx.listener(
                                                        move |this, _, _, cx| {
                                                            this.connect_cloud(id, cx)
                                                        },
                                                    )),
                                            )
                                        }
                                    }),
                            ),
                    )
                    .child(
                        div()
                            .w(px(208.))
                            .flex_none()
                            .border_l_1()
                            .border_color(rgb(LINE))
                            .p_4()
                            .flex()
                            .flex_col()
                            .gap_4()
                            .child(
                                div()
                                    .text_base()
                                    .font_weight(gpui::FontWeight::SEMIBOLD)
                                    .child("设备信息"),
                            )
                            .child(
                                div()
                                    .flex_none()
                                    .flex()
                                    .flex_col()
                                    .gap_1()
                                    .child(label("平台"))
                                    .child(div().text_sm().child(platform)),
                            )
                            .child(
                                div()
                                    .flex_none()
                                    .flex()
                                    .flex_col()
                                    .gap_1()
                                    .child(label("云接入状态"))
                                    .child(div().text_sm().child(status)),
                            )
                            .child(
                                div()
                                    .flex()
                                    .items_center()
                                    .justify_between()
                                    .gap_2()
                                    .child(note(
                                        public_id.clone().unwrap_or_else(|| "登记 ID".into()),
                                        MUTED,
                                    ))
                                    .child(
                                        Button::new("device-id-copy")
                                            .ghost()
                                            .label("复制")
                                            .tooltip("复制设备 ID")
                                            .on_click(move |_, _, cx| {
                                                cx.write_to_clipboard(ClipboardItem::new_string(
                                                    public_id
                                                        .clone()
                                                        .unwrap_or_else(|| id.to_string()),
                                                ))
                                            }),
                                    ),
                            )
                            .when_some(view.filter(|view| view.active), |tools, view| {
                                let stop = view.stop.clone();
                                tools.child(
                                    Button::new("stop-cloud-view")
                                        .danger()
                                        .label("断开连接")
                                        .on_click(move |_, _, _| {
                                            stop.send_replace(true);
                                        }),
                                )
                            }),
                    ),
            )
            .when(local, |page| page.child(self.cloud_access(cx)))
            .when_some(
                self.cloud_view_status
                    .as_ref()
                    .filter(|(device, _)| *device == id),
                |page, (_, message)| page.child(note(message.clone(), ALERT)),
            )
            .when_some(self.cloud.directory_error.as_ref(), |page, error| {
                page.child(note(format!("设备状态刷新失败 · {error}"), ALERT))
            })
            .when_some(self.cloud.error.clone(), |page, error| {
                page.child(note(error, ALERT))
            })
    }

    fn refresh_button(&self, cx: &mut Context<Self>) -> Button {
        Button::new("refresh-cloud")
            .label(if self.cloud.refreshing {
                "正在刷新"
            } else {
                "刷新"
            })
            .disabled(self.cloud.refreshing || self.cloud.busy || self.cloud.session.is_none())
            .on_click(cx.listener(|this, _, _, cx| this.refresh_cloud(cx)))
    }

    fn settings_page(&self, cx: &mut Context<Self>) -> impl IntoElement {
        div()
            .flex()
            .flex_col()
            .gap_6()
            .child(
                div()
                    .w(px(276.))
                    .bg(rgb(PANEL))
                    .rounded_lg()
                    .border_1()
                    .border_color(rgb(LINE))
                    .p_1()
                    .flex()
                    .gap_1()
                    .children(
                        [
                            (SettingsTab::Remote, "远程设置"),
                            (SettingsTab::Advanced, "高级设置"),
                        ]
                        .into_iter()
                        .map(|(tab, title)| {
                            let button = Button::new(title).label(title).flex_1();
                            let button = if self.settings_tab == tab {
                                button.primary()
                            } else {
                                button.ghost()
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
        if let Some(id) = self.cloud.removing {
            let name = self
                .cloud
                .devices
                .iter()
                .find(|device| device.id == id)
                .map(|device| device.name.as_str())
                .unwrap_or("这台设备");
            return Some(
                modal(
                    "移除云设备？",
                    440.,
                    section_body()
                        .child(note(
                            format!("“{name}”将从此账号的设备列表中移除，重新登录后可再次登记。"),
                            MUTED,
                        ))
                        .when_some(self.cloud.error.clone(), |body, error| {
                            body.child(note(error, ALERT))
                        })
                        .child(
                            dialog_buttons()
                                .child(
                                    Button::new("cancel-remove-device")
                                        .label("取消")
                                        .disabled(self.cloud.busy)
                                        .on_click(cx.listener(|this, _, _, cx| {
                                            this.cloud.removing = None;
                                            this.cloud.error = None;
                                            cx.notify();
                                        })),
                                )
                                .child(
                                    Button::new("confirm-remove-device")
                                        .danger()
                                        .label(if self.cloud.busy {
                                            "正在移除"
                                        } else {
                                            "移除设备"
                                        })
                                        .disabled(self.cloud.busy)
                                        .on_click(cx.listener(move |this, _, _, cx| {
                                            this.remove_cloud_device(id, cx)
                                        })),
                                ),
                        ),
                )
                .into_any_element(),
            );
        }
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

    fn code_dialog(&self, cx: &mut Context<Self>) -> Option<AnyElement> {
        let target = self.code_prompt.as_ref()?;
        Some(
            modal(
                "输入访问验证码",
                410.,
                section_body()
                    .child(note(target.display(), MUTED))
                    .child(Input::new(&self.view_code))
                    .when(!self.view_status.is_empty(), |body| {
                        body.child(note(self.view_status.clone(), ALERT))
                    })
                    .child(
                        dialog_buttons()
                            .child(Button::new("cancel-code").label("取消").on_click(
                                cx.listener(|this, _, window, cx| this.dismiss_code(window, cx)),
                            ))
                            .child(Button::new("submit-code").primary().label("连接").on_click(
                                cx.listener(|this, _, window, cx| this.submit_code(window, cx)),
                            )),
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

    pub(super) fn local_public_id(&self) -> Option<&str> {
        self.cloud
            .devices
            .iter()
            .find(|device| device.installation_id == self.preferences.installation)
            .and_then(Device::shareable_id)
    }

    pub(super) fn can_share_id(&self) -> bool {
        self.cloud.session.is_some()
            && self.local_public_id().is_some()
            && self
                .cloud_endpoint()
                .as_ref()
                .is_some_and(cloud::supports_assistance)
    }

    pub(super) fn public_id_status(&self) -> &'static str {
        if self.cloud.session.is_none() {
            "登录云平台后获取设备 ID"
        } else if self.cloud.refreshing && self.cloud.devices.is_empty() {
            "正在获取设备 ID"
        } else {
            "尚未取得设备 ID"
        }
    }

    pub(super) fn assistance_target(&self, public_id: &str) -> Result<RecentTarget> {
        self.assistance_credentials(public_id)?;
        let account = self
            .cloud_host_account()
            .ok_or_else(|| anyhow::anyhow!("请先登录云平台"))?;
        Ok(RecentTarget::Assistance {
            base: account.base,
            account: account.account,
            public_id: public_id.to_owned(),
        })
    }

    pub(super) fn assistance_credentials(&self, public_id: &str) -> Result<Credentials> {
        ensure!(cloud::valid_public_id(public_id), "请输入有效的九位设备 ID");
        ensure!(
            self.local_public_id() != Some(public_id),
            "请选择另一台设备"
        );
        let base = self
            .cloud_endpoint()
            .filter(cloud::supports_assistance)
            .ok_or_else(|| anyhow::anyhow!("设备 ID 接入需要 HTTPS 云平台"))?;
        let session = self
            .cloud
            .session
            .clone()
            .ok_or_else(|| anyhow::anyhow!("请先登录云平台"))?;
        Ok(Credentials::new(
            base,
            session,
            self.preferences.installation,
        ))
    }

    pub(super) fn set_incoming_mode(&mut self, mode: IncomingMode, cx: &mut Context<Self>) {
        if self.host_settings_locked() || (mode != IncomingMode::Ip && !self.can_share_id()) {
            return;
        }
        let account = if mode == IncomingMode::Ip {
            None
        } else {
            self.cloud_host_account()
        };
        let old_mode = std::mem::replace(&mut self.preferences.incoming_mode, mode);
        let old_account = std::mem::replace(&mut self.preferences.assistance_account, account);
        if let Err(error) = self.preferences.save() {
            self.preferences.incoming_mode = old_mode;
            self.preferences.assistance_account = old_account;
            self.host_status = format!("无法保存连接方式 · {error:#}");
        } else {
            self.host_status.clear();
            self.update_local_cloud();
        }
        cx.notify();
    }

    pub(super) fn assistance_enabled(&self) -> bool {
        self.preferences.incoming_mode != IncomingMode::Ip
            && self.preferences.assistance_account.is_some()
            && self.preferences.assistance_account == self.cloud_host_account()
            && self
                .cloud_endpoint()
                .as_ref()
                .is_some_and(cloud::supports_assistance)
    }

    pub(super) fn host_cloud_credentials(&self) -> Option<Credentials> {
        let account = self.cloud_host_account()?;
        let same_account = self.preferences.cloud_hosting.as_ref() == Some(&account);
        let assistance = self.assistance_enabled();
        if !same_account && !assistance {
            return None;
        }
        Some(
            Credentials::new(
                self.cloud_endpoint()?,
                self.cloud.session.as_ref()?.clone(),
                self.preferences.installation,
            )
            .with_host_access(crate::p2p::HostAccess {
                allow_same_account: same_account,
                allow_assistance: assistance,
            }),
        )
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
        self.cloud.device_revision += 1;
        self.cloud.refreshing = false;
        self.cloud.directory_error = None;
        self.cloud.session = None;
        self.cloud.devices.clear();
        self.cloud.renaming = None;
        self.cloud.removing = None;
        self.cloud.expiry = None;
        self.cloud_view_status = None;
        if matches!(self.destination, Destination::Device(_)) {
            self.navigate(Destination::Assistance);
        }
        if let Some(view) = &self.viewer
            && !matches!(view.target, RecentTarget::Direct(_))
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
        if device.installation_id == self.preferences.installation
            || !device.supports_hosting()
            || device.p2p_available == Some(false)
        {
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
                    target: crate::p2p::Target::Device(id),
                    access_code: String::new(),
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
                        this.refresh_cloud(cx);
                    }
                    let (configured, supports_id) = match &this.service {
                        ServiceStatus::Ready(state) if !this.service_busy => (state.cloud_configured, state.supports_id_access),
                        _ => {
                            this.cloud.service_cloud = None;
                            return None;
                        }
                    };
                    let desired = if this.preferences.host_mode == HostMode::Service
                        && (supports_id || !this.assistance_enabled()) {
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

    fn refresh_cloud(&mut self, cx: &mut Context<Self>) {
        let (Some(base), Some(session)) = (self.cloud_endpoint(), self.cloud.session.clone())
        else {
            return;
        };
        if self.cloud.busy || self.cloud.refreshing {
            return;
        }
        self.cloud.refreshing = true;
        let endpoint = base.clone();
        let auth = session.clone();
        let revision = self.cloud.device_revision;
        let task = self
            .runtime
            .spawn(async move { Api::new(endpoint)?.devices(&auth).await });
        cx.spawn(async move |this, cx| {
            let result = task
                .await
                .map_err(anyhow::Error::from)
                .and_then(|result| result);
            let _ = this.update(cx, |this, cx| {
                if this.cloud.device_revision != revision
                    || this.cloud_endpoint().as_ref() != Some(&base)
                    || this.cloud.session.as_ref() != Some(&session)
                {
                    return;
                }
                this.cloud.refreshing = false;
                match result {
                    Ok(devices) => {
                        this.cloud.devices = devices;
                        this.cloud.directory_error = None;
                        this.cache_cloud_devices();
                    }
                    Err(error) if cloud::unauthorized(&error) => {
                        this.clear_cloud(&base, "登录已失效，请重新登录", cx)
                    }
                    Err(error) => {
                        this.cloud.directory_error = Some(error.to_string());
                        for device in &mut this.cloud.devices {
                            device.p2p_available = None;
                            device.p2p_online = None;
                        }
                    }
                }
                cx.notify();
            });
        })
        .detach();
        cx.notify();
    }

    fn cache_cloud_devices(&self) {
        if let (Some(base), Some(session)) = (self.cloud_endpoint(), self.cloud.session.as_ref())
            && let Err(error) = cloud::cache_devices(&base, session, &self.cloud.devices)
        {
            eprintln!("无法保存云设备列表 · {error:#}");
        }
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
        if let Some(base) = self.cloud_endpoint() {
            match cloud::cached_devices(&base, &session) {
                Ok(Some(devices)) => self.cloud.devices = devices,
                Ok(None) => {}
                Err(error) => eprintln!("无法读取云设备列表 · {error:#}"),
            }
        }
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
            |this, mut device, _| {
                if let Some(row) = this
                    .cloud
                    .devices
                    .iter_mut()
                    .find(|row| row.id == device.id)
                {
                    device.p2p_available = row.p2p_available;
                    device.p2p_online = row.p2p_online;
                    *row = device;
                }
                this.cache_cloud_devices();
                this.cloud.renaming = None;
            },
            cx,
        );
    }

    fn remove_cloud_device(&mut self, id: Uuid, cx: &mut Context<Self>) {
        let Some(session) = self
            .cloud
            .session
            .clone()
            .filter(|_| self.cloud.removing == Some(id))
        else {
            return;
        };
        self.cloud_task(
            true,
            move |api| async move { api.delete(&session, id).await },
            move |this, (), cx| {
                this.cloud.devices.retain(|device| device.id != id);
                this.cache_cloud_devices();
                this.cloud.removing = None;
                if let Some(view) = &this.viewer
                    && matches!(view.target, RecentTarget::Cloud { device, .. } if device == id)
                {
                    view.stop.send_replace(true);
                }
                this.navigate(Destination::Assistance);
                this.refresh_cloud(cx);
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
        self.cloud.refreshing = false;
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

fn section(title: &'static str) -> gpui::Div {
    let icon = match title {
        "本机接入" | "云平台" => Symbol::Network,
        "访问验证" | "同账号接入" => Symbol::Check,
        "接入模式" | "远程画质" => Symbol::Settings,
        _ => Symbol::Info,
    };
    panel().child(card_title(title, icon))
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
    symbol(
        if destination == Destination::Settings {
            Symbol::Settings
        } else {
            Symbol::Display
        },
        color,
    )
}
