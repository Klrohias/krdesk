use std::{future::Future, time::Duration};

use super::*;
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
        self.run_host_operation(
            Some(mode),
            local.is_some(),
            authorize,
            async move {
                let (profile, state) = tokio::task::spawn_blocking(move || {
                    let profile = service_profile(options);
                    let state = ensure_service(&profile)?;
                    Ok::<_, anyhow::Error>((profile, state))
                })
                .await??;
                if let Some((stop, mut finished)) = local {
                    stop.send_replace(true);
                    finished.wait_for(|finished| *finished).await?;
                    if !state.enabled {
                        tokio::task::spawn_blocking(move || {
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
            self.run_host_operation(
                None,
                false,
                authorize,
                async move {
                    tokio::task::spawn_blocking(move || {
                        let profile = service_profile(options);
                        if !ensure_service(&profile)?.enabled {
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
        card("允许控制本机", status, state.enabled)
            .child(self.host_mode_picker(cx))
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .gap_2()
                    .child(note(format!("UDP {}", self.preferences.host_port), MUTED))
                    .child(
                        Button::new("access-settings")
                            .ghost()
                            .label("接入设置")
                            .on_click(cx.listener(|desk, _, _, cx| {
                                desk.destination = Destination::Settings;
                                desk.settings_tab = SettingsTab::Remote;
                                cx.notify();
                            })),
                    ),
            )
            .when(self.mode == CodeMode::Fixed, |section| {
                section.child(note("使用设置中保存的固定访问码。", MUTED))
            })
            .child(
                Button::new("toggle-host")
                    .primary()
                    .label(if state.enabled {
                        "关闭接入"
                    } else {
                        "开启接入"
                    })
                    .disabled(self.service_busy)
                    .on_click(cx.listener(|desk, _, _, cx| desk.toggle_host(cx))),
            )
            .when(state.connected, |section| {
                section.child(
                    Button::new("disconnect-incoming")
                        .label("断开当前会话")
                        .disabled(self.service_busy)
                        .on_click(cx.listener(|desk, _, _, cx| desk.disconnect_host(cx))),
                )
            })
            .when_some(state.code, |section, code| {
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
                        .child(
                            Button::new("copy-code")
                                .label("复制")
                                .on_click(move |_, _, cx| {
                                    cx.write_to_clipboard(ClipboardItem::new_string(
                                        copied.clone(),
                                    ));
                                }),
                        ),
                )
            })
            .when_some(state.fingerprint, |section, pin| {
                let copied = pin.clone();
                section
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_between()
                            .child(label("本机设备指纹"))
                            .child(Button::new("copy-pin").label("复制").on_click(
                                move |_, _, cx| {
                                    cx.write_to_clipboard(ClipboardItem::new_string(
                                        copied.clone(),
                                    ));
                                },
                            )),
                    )
                    .child(fingerprint(&pin))
            })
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
