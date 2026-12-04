use std::{future::Future, time::Duration};

use super::*;
use gpui_component::switch::Switch;
use service::{Command, Profile, Registration, Snapshot};

#[derive(PartialEq, Eq)]
pub(super) enum ServiceStatus {
    Checking,
    Missing,
    Offline,
    Unavailable(String),
    Ready(Snapshot),
}

impl ServiceStatus {
    fn load() -> Self {
        match service::registration() {
            Ok(Registration::Missing) => Self::Missing,
            Ok(Registration::Stopped) => Self::Offline,
            Ok(Registration::Running(_)) => service::request(Command::Status)
                .map_or_else(|error| Self::Unavailable(format!("{error:#}")), Self::Ready),
            Err(error) => Self::Unavailable(format!("{error:#}")),
        }
    }

    pub(super) fn installed(&self) -> bool {
        !matches!(self, Self::Checking | Self::Missing)
    }
}

impl Desk {
    pub(super) fn observe_service(runtime: Arc<Runtime>, cx: &mut Context<Self>) {
        cx.spawn(async move |this, cx| {
            loop {
                let Ok(revision) = this.update(cx, |desk, _| {
                    (!desk.service_busy).then_some(desk.service_revision)
                }) else {
                    break;
                };
                if let Some(revision) = revision
                    && let Ok(status) = runtime.spawn_blocking(ServiceStatus::load).await
                    && this
                        .update(cx, |desk, cx| {
                            if revision == desk.service_revision && desk.service != status {
                                desk.service = status;
                                desk.update_tray();
                                cx.notify();
                            }
                        })
                        .is_err()
                {
                    break;
                }
                cx.background_executor()
                    .timer(Duration::from_millis(750))
                    .await;
            }
        })
        .detach();
    }

    pub(super) fn host_options(&self, require_code: bool) -> Result<HostOptions> {
        let cloud_only = self.preferences.incoming_mode == IncomingMode::Id;
        ensure!(
            !require_code || !cloud_only || self.assistance_enabled(),
            "请登录已授权的云账号，或将连接方式切换为仅 IP"
        );
        let fixed_code = if self.mode == CodeMode::Temporary {
            String::new()
        } else {
            String::from_utf8(preferences::read_secret("fixed-code")?.unwrap_or_default())?
        };
        ensure!(
            !require_code || self.mode == CodeMode::Temporary || auth::valid_code(&fixed_code),
            "请先在远程设置中保存固定访问码"
        );
        Ok(HostOptions {
            port: self.preferences.host_port,
            cloud_only,
            mode: self.mode,
            fixed_code,
        })
    }

    pub(super) fn host_snapshot(&self) -> Snapshot {
        if self.preferences.host_mode == HostMode::Service {
            match &self.service {
                ServiceStatus::Ready(state) => state.clone(),
                ServiceStatus::Unavailable(error) => Snapshot {
                    detail: error.clone(),
                    ..Snapshot::default()
                },
                _ => Snapshot::default(),
            }
        } else {
            self.host
                .as_ref()
                .map_or_else(Snapshot::default, |host| Snapshot {
                    enabled: true,
                    ready: host.fingerprint.is_some(),
                    connected: host.connected,
                    fingerprint: host.fingerprint.clone(),
                    code: host.code.clone(),
                    detail: host.detail.clone(),
                    network_check: None,
                    firewall_error: None,
                    input_error: host.input_error.clone(),
                    cloud_configured: host.cloud.borrow().is_some(),
                    supports_id_access: true,
                    cloud_online: host.cloud_online,
                    cloud_error: host.cloud_error.clone(),
                })
        }
    }

    pub(super) fn host_settings_locked(&self) -> bool {
        self.service_busy || self.host_snapshot().enabled
    }

    pub(super) fn select_host_mode(&mut self, mode: HostMode, cx: &mut Context<Self>) {
        if self.preferences.host_mode == mode || self.service_busy {
            return;
        }
        if mode == HostMode::Normal {
            let authorize = matches!(
                self.service,
                ServiceStatus::Offline | ServiceStatus::Unavailable(_)
            );
            self.run_host_operation(
                Some(mode),
                false,
                authorize,
                async {
                    tokio::task::spawn_blocking(|| {
                        match service::registration()? {
                            Registration::Missing => return Ok(false),
                            Registration::Stopped => {
                                service::elevate(service::Action::Suspend)?;
                                return Ok(false);
                            }
                            Registration::Running(_) => {}
                        }
                        let state = match service::request(Command::Status) {
                            Err(error) if service::requires_provision(&error) => {
                                service::elevate(service::Action::Suspend)?;
                                return Ok(false);
                            }
                            state => state?,
                        };
                        let enabled = state.enabled;
                        if enabled {
                            service::request(Command::Disable)?;
                        }
                        Ok(enabled)
                    })
                    .await?
                },
                cx,
            );
            return;
        }

        let local = self
            .host
            .as_ref()
            .map(|host| (host.stop.clone(), host.finished.clone()));
        let Ok(options) = self.options_or_message(local.is_some(), cx) else {
            return;
        };
        let authorize = !matches!(self.service, ServiceStatus::Ready(_));
        let requires_id_support = self.preferences.incoming_mode != IncomingMode::Ip;
        let cloud = self.host_cloud_credentials();
        self.run_host_operation(
            Some(mode),
            local.is_some(),
            authorize,
            async move {
                let (profile, state) = tokio::task::spawn_blocking(move || {
                    let profile = service_profile(options);
                    let state = ensure_service(&profile)?;
                    ensure!(
                        !requires_id_support || state.supports_id_access,
                        "请先更新 Windows 服务程序以支持设备 ID 接入"
                    );
                    Ok::<_, anyhow::Error>((profile, state))
                })
                .await??;
                if let Some((stop, mut finished)) = local {
                    stop.send_replace(true);
                    finished.wait_for(|finished| *finished).await?;
                    if !state.enabled {
                        tokio::task::spawn_blocking(move || {
                            if requires_id_support {
                                service::request(Command::SetCloud(cloud))?;
                            }
                            service::request(Command::Enable(profile))
                        })
                        .await??;
                    }
                }
                Ok(false)
            },
            cx,
        );
    }

    pub(super) fn toggle_host(&mut self, cx: &mut Context<Self>) {
        if self.service_busy {
            return;
        }
        if self.preferences.host_mode == HostMode::Normal {
            if self.host.is_some() {
                self.stop_host(cx);
            } else if matches!(&self.service, ServiceStatus::Ready(state) if state.enabled) {
                self.host_status = "请切换到服务模式后关闭接入。".into();
                cx.notify();
            } else {
                self.start_host(cx);
            }
        } else if self.host_snapshot().enabled {
            self.service_command(Command::Disable, cx);
        } else if let Ok(options) = self.options_or_message(true, cx) {
            let authorize = !matches!(self.service, ServiceStatus::Ready(_));
            let requires_id_support = self.preferences.incoming_mode != IncomingMode::Ip;
            let cloud = self.host_cloud_credentials();
            self.run_host_operation(
                None,
                false,
                authorize,
                async move {
                    tokio::task::spawn_blocking(move || {
                        let profile = service_profile(options);
                        let state = ensure_service(&profile)?;
                        ensure!(
                            !requires_id_support || state.supports_id_access,
                            "请先更新 Windows 服务程序以支持设备 ID 接入"
                        );
                        if !state.enabled {
                            if requires_id_support {
                                service::request(Command::SetCloud(cloud))?;
                            }
                            service::request(Command::Enable(profile))?;
                        }
                        Ok(false)
                    })
                    .await?
                },
                cx,
            );
        }
    }

    pub(super) fn disconnect_host(&mut self, cx: &mut Context<Self>) {
        if self.service_busy {
            return;
        }
        if self.preferences.host_mode == HostMode::Service {
            self.service_command(Command::Disconnect, cx);
        } else if let Some(disconnect) =
            self.host.as_ref().and_then(|host| host.disconnect.as_ref())
        {
            disconnect.send_replace(true);
        }
    }

    pub(super) fn maintain_service(&mut self, remove: bool, cx: &mut Context<Self>) {
        if self.host_settings_locked() {
            return;
        }
        let options = if remove {
            None
        } else {
            let Ok(options) = self.options_or_message(false, cx) else {
                return;
            };
            Some(options)
        };
        self.run_host_operation(
            remove.then_some(HostMode::Normal),
            false,
            true,
            async move {
                tokio::task::spawn_blocking(move || {
                    match options {
                        Some(options) => provision(service_profile(options))?,
                        None => service::elevate(service::Action::Remove)?,
                    }
                    Ok(false)
                })
                .await?
            },
            cx,
        );
    }

    fn options_or_message(
        &mut self,
        require_code: bool,
        cx: &mut Context<Self>,
    ) -> Result<HostOptions, ()> {
        self.host_options(require_code).map_err(|error| {
            self.host_status = format!("{error:#}");
            cx.notify();
        })
    }

    fn service_command(&mut self, command: Command, cx: &mut Context<Self>) {
        self.run_host_operation(
            None,
            false,
            false,
            async move {
                tokio::task::spawn_blocking(move || service::request(command)).await??;
                Ok(false)
            },
            cx,
        );
    }

    fn run_host_operation(
        &mut self,
        mode: Option<HostMode>,
        resume_local: bool,
        authorize: bool,
        operation: impl Future<Output = Result<bool>> + Send + 'static,
        cx: &mut Context<Self>,
    ) {
        self.service_busy = true;
        self.service_revision += 1;
        self.host_status = if authorize {
            "请在本机完成 Windows 管理员确认。".into()
        } else {
            String::new()
        };
        let runtime = self.runtime.clone();
        let task = runtime.spawn(operation);
        cx.spawn(async move |desk, cx| {
            let result = task
                .await
                .map_err(anyhow::Error::from)
                .and_then(|result| result);
            let state = runtime.spawn_blocking(ServiceStatus::load).await.ok();
            let _ = desk.update(cx, |desk, cx| {
                desk.service_busy = false;
                if let Some(state) = state {
                    desk.service = state;
                }
                match result {
                    Ok(start_local) => {
                        if let Some(mode) = mode {
                            desk.preferences.host_mode = mode;
                            desk.persist("", cx);
                        }
                        desk.host_status.clear();
                        if start_local {
                            desk.start_host(cx);
                        }
                    }
                    Err(error) => {
                        if resume_local && desk.host.is_none() {
                            desk.start_host(cx);
                        }
                        desk.host_status = format!("{error:#}");
                    }
                }
                desk.update_tray();
                if !desk.host_status.is_empty()
                    && let Some(tray) = &desk.tray
                {
                    tray.show();
                }
                cx.notify();
            });
        })
        .detach();
        cx.notify();
    }

    pub(super) fn host_card(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let state = self.host_snapshot();
        let status = if self.service_busy {
            "正在切换"
        } else if state.connected {
            "会话进行中"
        } else if state.ready {
            "等待连接"
        } else if state.enabled {
            "正在启动"
        } else {
            "接入关闭"
        };
        panel()
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .child(card_title("允许远程连接", Symbol::Incoming))
                    .child(
                        Switch::new("toggle-host")
                            .checked(state.enabled)
                            .disabled(self.service_busy)
                            .tooltip("允许远程连接")
                            .on_click(cx.listener(|desk, _, _, cx| desk.toggle_host(cx))),
                    ),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap_3()
                    .child(div().size(px(7.)).rounded_full().bg(rgb(if state.enabled {
                        ACCENT
                    } else {
                        MUTED
                    })))
                    .child(div().text_sm().child(status))
                    .when(self.preferences.incoming_mode != IncomingMode::Id, |row| {
                        row.child(note(format!("UDP {}", self.preferences.host_port), MUTED))
                    })
                    .when(self.assistance_enabled() && state.cloud_online, |row| {
                        row.child(note("ID 在线", ACCENT))
                    })
                    .child(div().flex_1())
                    .child(
                        Button::new("access-settings")
                            .ghost()
                            .label("接入设置")
                            .on_click(cx.listener(|desk, _, _, cx| {
                                desk.navigate(Destination::Settings);
                                desk.settings_tab = SettingsTab::Remote;
                                cx.notify();
                            })),
                    ),
            )
            .when(
                self.preferences.cloud_enabled
                    || self.preferences.incoming_mode != IncomingMode::Ip,
                |card| {
                    let modes_locked = self.host_settings_locked();
                    let id = self.local_public_id().map(str::to_owned);
                    card.child(
                        div()
                            .flex()
                            .items_start()
                            .flex_wrap()
                            .gap_8()
                            .child(
                                div()
                                    .flex()
                                    .flex_col()
                                    .gap_2()
                                    .child(label("连接方式"))
                                    .child(
                                        div().flex().gap_2().children(
                                            [
                                                (IncomingMode::IpAndId, "IP + ID"),
                                                (IncomingMode::Ip, "仅 IP"),
                                                (IncomingMode::Id, "仅 ID"),
                                            ]
                                            .into_iter()
                                            .map(
                                                |(mode, title)| {
                                                    let button =
                                                        Button::new(title).label(title).disabled(
                                                            modes_locked
                                                                || (mode != IncomingMode::Ip
                                                                    && !self.can_share_id()),
                                                        );
                                                    let button =
                                                        if self.preferences.incoming_mode == mode {
                                                            button.primary()
                                                        } else {
                                                            button
                                                        };
                                                    button.on_click(cx.listener(
                                                        move |this, _, _, cx| {
                                                            this.set_incoming_mode(mode, cx)
                                                        },
                                                    ))
                                                },
                                            ),
                                        ),
                                    ),
                            )
                            .child(
                                div()
                                    .flex()
                                    .flex_col()
                                    .gap_2()
                                    .child(label("设备 ID"))
                                    .child(if let Some(id) = id {
                                        div()
                                            .flex()
                                            .items_center()
                                            .gap_2()
                                            .child(
                                                div()
                                                    .font_family("Consolas")
                                                    .text_lg()
                                                    .child(id.clone()),
                                            )
                                            .child(
                                                Button::new("copy-local-public-id")
                                                    .ghost()
                                                    .label("复制")
                                                    .on_click(move |_, _, cx| {
                                                        cx.write_to_clipboard(
                                                            ClipboardItem::new_string(id.clone()),
                                                        )
                                                    }),
                                            )
                                    } else {
                                        note(self.public_id_status(), MUTED)
                                    }),
                            ),
                    )
                    .when(modes_locked && self.can_share_id(), |card| {
                        card.child(note("关闭接入后可更改连接方式。", MUTED))
                    })
                    .when_some(state.cloud_error.clone(), |card, error| {
                        card.child(note(error, ALERT))
                    })
                },
            )
            .child(
                div()
                    .flex()
                    .items_start()
                    .gap_8()
                    .flex_wrap()
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap_2()
                            .child(label("接入模式"))
                            .child(self.host_mode_picker(cx)),
                    )
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap_2()
                            .child(label("验证方式"))
                            .child(div().h(px(32.)).flex().items_center().text_sm().child(
                                match self.mode {
                                    CodeMode::Temporary => "临时验证码",
                                    CodeMode::Fixed => "固定验证码",
                                    CodeMode::Either => "临时 + 固定验证码",
                                },
                            )),
                    )
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap_2()
                            .child(label(if self.mode == CodeMode::Fixed {
                                "固定验证码"
                            } else {
                                "临时验证码"
                            }))
                            .child(if let Some(code) = state.code {
                                let copied = code.clone();
                                div()
                                    .flex()
                                    .items_center()
                                    .gap_2()
                                    .child(
                                        div()
                                            .font_family("Consolas")
                                            .text_lg()
                                            .text_color(rgb(ACCENT))
                                            .child(code),
                                    )
                                    .child(
                                        Button::new("copy-code")
                                            .ghost()
                                            .label("复制")
                                            .tooltip("复制临时验证码")
                                            .on_click(move |_, _, cx| {
                                                cx.write_to_clipboard(ClipboardItem::new_string(
                                                    copied.clone(),
                                                ))
                                            }),
                                    )
                            } else {
                                div()
                                    .h(px(32.))
                                    .flex()
                                    .items_center()
                                    .text_sm()
                                    .text_color(rgb(MUTED))
                                    .child(if self.mode == CodeMode::Fixed {
                                        if self.fixed_saved {
                                            "已设置"
                                        } else {
                                            "未设置"
                                        }
                                    } else {
                                        "开启接入后生成"
                                    })
                            }),
                    ),
            )
            .when(state.connected, |section| {
                section.child(
                    Button::new("disconnect-incoming")
                        .label("断开当前会话")
                        .disabled(self.service_busy)
                        .on_click(cx.listener(|desk, _, _, cx| desk.disconnect_host(cx))),
                )
            })
            .when_some(
                state
                    .fingerprint
                    .filter(|_| self.preferences.incoming_mode != IncomingMode::Id),
                |section, pin| {
                    let copied = pin.clone();
                    section
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .gap_2()
                                .child(
                                    Button::new("show-host-fingerprint")
                                        .ghost()
                                        .label(if self.show_host_fingerprint {
                                            "收起本机设备指纹"
                                        } else {
                                            "查看本机设备指纹"
                                        })
                                        .on_click(cx.listener(|desk, _, _, cx| {
                                            desk.show_host_fingerprint =
                                                !desk.show_host_fingerprint;
                                            cx.notify();
                                        })),
                                )
                                .when(self.show_host_fingerprint, |actions| {
                                    actions.child(
                                        Button::new("copy-pin")
                                            .ghost()
                                            .label("复制")
                                            .tooltip("复制设备指纹")
                                            .on_click(move |_, _, cx| {
                                                cx.write_to_clipboard(ClipboardItem::new_string(
                                                    copied.clone(),
                                                ))
                                            }),
                                    )
                                }),
                        )
                        .when(self.show_host_fingerprint, |section| {
                            section.child(fingerprint(&pin))
                        })
                },
            )
            .when_some(state.network_check, |section, check| {
                let result = |quic, raw| match (quic, raw) {
                    (true, _) => "可达",
                    (false, Some(true)) => "UDP 回环可达，QUIC 监听测试失败",
                    (false, Some(false)) => "原生 UDP 回环失败",
                    (false, None) => "未通过",
                };
                let mut message = format!(
                    "本机 UDP/QUIC 自检 {} · IPv4 {}",
                    check.port,
                    result(check.ipv4, check.raw_ipv4)
                );
                if let Some(ipv6) = check.ipv6 {
                    message.push_str(&format!(" · IPv6 {}", result(ipv6, check.raw_ipv6)));
                }
                section.child(note(
                    message,
                    if check.ipv4 || check.ipv6 == Some(true) {
                        MUTED
                    } else {
                        ALERT
                    },
                ))
            })
            .when_some(state.firewall_error, |section, error| {
                section.child(note(error, ALERT))
            })
            .when_some(state.input_error, |section, error| {
                section.child(note(error, ALERT))
            })
            .when(!state.detail.is_empty(), |section| {
                section.child(note(state.detail, MUTED))
            })
            .when(!self.host_status.is_empty(), |section| {
                section.child(note(self.host_status.clone(), ALERT))
            })
    }
}

fn service_profile(options: HostOptions) -> Profile {
    Profile {
        port: options.port,
        mode: options.mode,
        cloud_only: options.cloud_only,
        code: auth::valid_code(&options.fixed_code)
            .then(|| auth::ServiceCode::new(&options.fixed_code)),
    }
}

fn provision(profile: Profile) -> Result<()> {
    service::elevate(service::Action::Provision {
        profile,
        identity: Store::local()?.identity_key()?,
    })
}

fn ensure_service(profile: &Profile) -> Result<Snapshot> {
    if matches!(service::registration()?, Registration::Running(_)) {
        match service::request(Command::Status) {
            Ok(state) => return Ok(state),
            Err(error) if !service::requires_provision(&error) => return Err(error),
            Err(_) => {}
        }
    }
    provision(profile.clone())?;
    service::request(Command::Status)
}
