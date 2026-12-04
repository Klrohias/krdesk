mod control_pipe;
mod firewall;
mod install;
mod management;

use std::{
    ffi::OsStr,
    fs,
    os::windows::ffi::OsStrExt,
    path::{Path, PathBuf},
    sync::{Mutex, OnceLock},
    time::Duration,
};

use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use tokio::sync::{mpsc, watch};
use uuid::Uuid;
use windows::{
    Win32::{
        Foundation::{
            CloseHandle, ERROR_NOT_ALL_ASSIGNED, GetLastError, HANDLE, NO_ERROR, WAIT_OBJECT_0,
            WAIT_TIMEOUT,
        },
        Security::*,
        System::{
            Com::CoTaskMemFree,
            JobObjects::*,
            RemoteDesktop::{ProcessIdToSessionId, WTSGetActiveConsoleSessionId},
            Services::*,
            Threading::*,
        },
        UI::{
            HiDpi::{DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext},
            Shell::{FOLDERID_ProgramFiles, KNOWN_FOLDER_FLAG, SHGetKnownFolderPath},
        },
    },
    core::{PCWSTR, PWSTR, w},
};

use crate::{
    auth::{CodeMode, Gate, ServiceCode},
    p2p::Credentials,
    platform::desktop::Scope,
    session,
    transport::Store,
};

pub use control_pipe::{Command, Snapshot, request, requires_provision};
pub use install::{Registration, registration};
pub use management::{Action, elevate};

const SERVICE: PCWSTR = w!("KRDeskHost");
const CONFIG: &str = "service.json";
const WORKER_STOP_MS: u32 = 2500;

#[derive(Serialize, Deserialize)]
struct Config {
    #[serde(flatten)]
    profile: Profile,
    operator: String,
    enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    cloud: Option<Credentials>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Profile {
    pub port: u16,
    pub mode: CodeMode,
    pub code: Option<ServiceCode>,
    #[serde(default)]
    pub cloud_only: bool,
}

impl Profile {
    fn validate(&self) -> Result<()> {
        ensure!(self.port != 0, "Windows 服务 UDP 端口无效");
        ensure!(
            self.mode == CodeMode::Temporary || self.code.is_some(),
            "请先保存固定访问码"
        );
        Ok(())
    }
}

impl Config {
    fn read(root: &Path) -> Result<Self> {
        let path = root.join(CONFIG);
        ensure!(
            fs::metadata(&path)?.len() <= 8192,
            "Windows 服务配置文件过大"
        );
        let config: Self = serde_json::from_slice(&fs::read(path)?)?;
        ensure!(config.profile.port != 0, "Windows 服务 UDP 端口无效");
        if config.enabled {
            config.profile.validate()?;
        }
        Ok(config)
    }
}

pub fn dispatch() -> bool {
    let mut arguments = std::env::args_os().skip(1);
    let Some(command) = arguments.next() else {
        return false;
    };
    let result = match command.to_str() {
        Some("--windows-service") => dispatcher(),
        Some("--service-admin") => (|| {
            let nonce =
                Uuid::parse_str(&arguments.next().context("缺少管理通道")?.to_string_lossy())?;
            let caller = arguments
                .next()
                .context("缺少管理进程")?
                .to_string_lossy()
                .parse()?;
            ensure!(arguments.next().is_none(), "多余的服务管理参数");
            management::serve(nonce, caller)
        })(),
        Some("--console-worker") => (|| {
            let session = arguments
                .next()
                .context("缺少控制台会话")?
                .to_string_lossy()
                .parse()?;
            let nonce =
                Uuid::parse_str(&arguments.next().context("缺少停止事件")?.to_string_lossy())?;
            ensure!(arguments.next().is_none(), "多余的服务参数");
            worker(session, nonce)
        })()
        .inspect_err(log_worker_error),
        _ => return false,
    };
    match result {
        Ok(()) => std::process::exit(0),
        Err(error) => {
            eprintln!("krdesk Windows service: {error:#}");
            std::process::exit(1);
        }
    }
}

fn dispatcher() -> Result<()> {
    let table = [
        SERVICE_TABLE_ENTRYW {
            lpServiceName: PWSTR(SERVICE.0.cast_mut()),
            lpServiceProc: Some(service_main),
        },
        SERVICE_TABLE_ENTRYW::default(),
    ];
    unsafe {
        StartServiceCtrlDispatcherW(table.as_ptr())?;
    }
    Ok(())
}

static STOP: OnceLock<Mutex<Option<usize>>> = OnceLock::new();

unsafe extern "system" fn service_main(_: u32, _: *mut PWSTR) {
    let Ok(status) = (unsafe { RegisterServiceCtrlHandlerExW(SERVICE, Some(control), None) })
    else {
        return;
    };
    let result = supervise(status);
    if let Err(error) = &result {
        log_worker_error(error);
    }
    report(status, SERVICE_STOPPED, u32::from(result.is_err()));
}

unsafe extern "system" fn control(
    command: u32,
    _: u32,
    _: *mut std::ffi::c_void,
    _: *mut std::ffi::c_void,
) -> u32 {
    if matches!(command, SERVICE_CONTROL_STOP | SERVICE_CONTROL_SHUTDOWN)
        && let Some(handle) = STOP.get().and_then(|stop| stop.lock().ok())
        && let Some(handle) = *handle
    {
        unsafe {
            let _ = SetEvent(HANDLE(handle as _));
        }
    }
    NO_ERROR.0
}

fn report(handle: SERVICE_STATUS_HANDLE, state: SERVICE_STATUS_CURRENT_STATE, exit: u32) {
    let pending = matches!(state, SERVICE_START_PENDING | SERVICE_STOP_PENDING);
    let status = SERVICE_STATUS {
        dwServiceType: SERVICE_WIN32_OWN_PROCESS,
        dwCurrentState: state,
        dwControlsAccepted: if state == SERVICE_RUNNING {
            SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN
        } else {
            0
        },
        dwWin32ExitCode: if exit == 0 { 0 } else { 1066 },
        dwServiceSpecificExitCode: exit,
        dwCheckPoint: u32::from(pending),
        dwWaitHint: if pending { 5000 } else { 0 },
    };
    unsafe {
        let _ = SetServiceStatus(handle, &status);
    }
}

fn supervise(status: SERVICE_STATUS_HANDLE) -> Result<()> {
    report(status, SERVICE_START_PENDING, 0);
    let root = installed_executable()?
        .parent()
        .context("找不到服务目录")?
        .to_path_buf();
    install::protected_directory(&root)?;
    let mut config = Config::read(&root).context("无法读取 Windows 服务设置")?;
    let token = system_process_token(TOKEN_DUPLICATE | TOKEN_QUERY | TOKEN_ADJUST_PRIVILEGES)?;
    enable_privilege(&token, w!("SeTcbPrivilege"))?;
    enable_privilege(&token, w!("SeAssignPrimaryTokenPrivilege"))?;
    enable_privilege(&token, w!("SeIncreaseQuotaPrivilege"))?;
    let stop = Handle(unsafe { CreateEventW(None, true, false, PCWSTR::null())? });
    let event = STOP.get_or_init(|| Mutex::new(None));
    *event
        .lock()
        .map_err(|_| anyhow::anyhow!("Windows 服务停止状态不可用"))? = Some(stop.0.0 as usize);
    let result = management::runtime()?.block_on(async {
        let mut pipe = control_pipe::listen(control_pipe::PIPE, &config.operator)?;
        let mut firewall_error = sync_access_firewall(&root, &config);
        report(status, SERVICE_RUNNING, 0);
        let mut active = None::<Worker>;
        let mut detail = String::new();
        let mut next_launch = tokio::time::Instant::now();
        let mut tick = tokio::time::interval(Duration::from_millis(150));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            tokio::select! {
                _ = tick.tick() => {
                    if unsafe { WaitForSingleObject(stop.0, 0) } != WAIT_TIMEOUT { break; }
                    let session = unsafe { WTSGetActiveConsoleSessionId() };
                    if active.as_ref().is_some_and(|worker| worker.session != session || !worker.running()) {
                        if let Some(worker) = active.take() {
                            detail = worker.snapshot().detail;
                        }
                    }
                    if config.enabled && session != u32::MAX && session != 0 && active.is_none()
                        && tokio::time::Instant::now() >= next_launch
                    {
                        next_launch = tokio::time::Instant::now() + Duration::from_secs(2);
                        match Worker::launch(&token, session, &root) {
                            Ok(worker) => active = Some(worker),
                            Err(error) => {
                                detail = format!("无法开启接入 · {error:#}");
                                log_worker_error(&error);
                            }
                        }
                    }
                }
                connected = pipe.connect() => {
                    connected?;
                    if let Ok(command) = control_pipe::receive(&mut pipe).await {
                        let result = match command {
                            Command::Status => Ok(()),
                            Command::Enable(profile) => {
                                set_access(&root, &mut config, &mut active, Some(profile))
                                    .map(|()| firewall_error = sync_access_firewall(&root, &config))
                            }
                            Command::Disable => set_access(&root, &mut config, &mut active, None)
                                .map(|()| firewall_error = sync_access_firewall(&root, &config)),
                            Command::Disconnect => active.as_ref().map_or(Ok(()), Worker::disconnect),
                            Command::SetCloud(cloud) => set_cloud(&root, &mut config, cloud),
                        };
                        let mut snapshot = active.as_ref().map(Worker::snapshot).unwrap_or_default();
                        snapshot.enabled = config.enabled;
                        snapshot.cloud_configured = config.cloud.is_some();
                        snapshot.supports_id_access = true;
                        snapshot.firewall_error.clone_from(&firewall_error);
                        if snapshot.detail.is_empty() && !snapshot.ready && snapshot.enabled {
                            snapshot.detail.clone_from(&detail);
                        }
                        control_pipe::reply(&mut pipe, snapshot, result).await;
                    }
                    let _ = pipe.disconnect();
                }
            }
        }
        report(status, SERVICE_STOP_PENDING, 0);
        drop(active);
        if let Err(error) = firewall::sync(&root.join("krdesk.exe"), None) {
            log_worker_error(&error);
        }
        Ok(())
    });
    if let Ok(mut slot) = event.lock() {
        *slot = None;
    }
    result
}

fn sync_access_firewall(root: &Path, config: &Config) -> Option<String> {
    firewall::sync(
        &root.join("krdesk.exe"),
        (config.enabled && !config.profile.cloud_only).then_some(config.profile.port),
    )
    .err()
    .map(|error| format!("Windows 防火墙 · {error:#}"))
}

fn set_access(
    root: &Path,
    config: &mut Config,
    worker: &mut Option<Worker>,
    profile: Option<Profile>,
) -> Result<()> {
    if let Some(profile) = &profile {
        profile.validate()?;
    }
    let next = Config {
        enabled: profile.is_some(),
        profile: profile.unwrap_or_else(|| config.profile.clone()),
        operator: config.operator.clone(),
        cloud: config.cloud.clone(),
    };
    install::write_config(root, &next)?;
    worker.take();
    *config = next;
    Ok(())
}

fn set_cloud(root: &Path, config: &mut Config, cloud: Option<Credentials>) -> Result<()> {
    if let Some(credentials) = &cloud {
        credentials.validate()?;
    }
    if config.cloud != cloud {
        let previous = std::mem::replace(&mut config.cloud, cloud);
        if let Err(error) = install::write_config(root, config) {
            config.cloud = previous;
            return Err(error);
        }
    }
    Ok(())
}

struct Worker {
    session: u32,
    stop: Handle,
    disconnect: Handle,
    process: Handle,
    _job: Handle,
    state: PathBuf,
}

impl Worker {
    fn launch(source: &Handle, session: u32, root: &Path) -> Result<Self> {
        let executable = installed_executable()?;
        let image = wide(executable.as_os_str());
        let directory = wide(executable.parent().context("找不到服务目录")?.as_os_str());
        let nonce = Uuid::new_v4();
        let name = event_name("Stop", nonce);
        let disconnect_name = event_name("Disconnect", nonce);
        let security = install::SecurityDescriptor::new(w!("D:P(A;;GA;;;SY)(A;;GA;;;BA)"))?;
        let stop = Handle(unsafe {
            CreateEventW(
                Some(&security.attributes()),
                true,
                false,
                PCWSTR(name.as_ptr()),
            )?
        });
        let disconnect = Handle(unsafe {
            CreateEventW(
                Some(&security.attributes()),
                false,
                false,
                PCWSTR(disconnect_name.as_ptr()),
            )?
        });
        let mut token = HANDLE::default();
        unsafe {
            DuplicateTokenEx(
                source.0,
                TOKEN_ALL_ACCESS,
                None,
                SecurityImpersonation,
                TokenPrimary,
                &mut token,
            )?;
        }
        let token = Handle(token);
        unsafe {
            SetTokenInformation(
                token.0,
                TokenSessionId,
                (&session as *const u32).cast(),
                size_of::<u32>() as u32,
            )?;
        }
        let job = Handle(unsafe { CreateJobObjectW(None, PCWSTR::null())? });
        let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        unsafe {
            SetInformationJobObject(
                job.0,
                JobObjectExtendedLimitInformation,
                (&limits as *const JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(),
                size_of_val(&limits) as u32,
            )?;
        }
        let mut desktop = wide(OsStr::new("winsta0\\default"));
        let startup = STARTUPINFOW {
            cb: size_of::<STARTUPINFOW>() as u32,
            lpDesktop: PWSTR(desktop.as_mut_ptr()),
            ..Default::default()
        };
        let mut command = wide(OsStr::new(&format!(
            "\"{}\" --console-worker {session} {nonce}",
            executable.display()
        )));
        let mut info = PROCESS_INFORMATION::default();
        unsafe {
            CreateProcessAsUserW(
                Some(token.0),
                PCWSTR(image.as_ptr()),
                Some(PWSTR(command.as_mut_ptr())),
                None,
                None,
                false,
                CREATE_SUSPENDED | CREATE_NO_WINDOW,
                None,
                PCWSTR(directory.as_ptr()),
                &startup,
                &mut info,
            )?;
        }
        let process = Handle(info.hProcess);
        let thread = Handle(info.hThread);
        if let Err(error) = unsafe { AssignProcessToJobObject(job.0, process.0) } {
            unsafe {
                let _ = TerminateProcess(process.0, 1);
            }
            return Err(error.into());
        }
        ensure!(
            unsafe { ResumeThread(thread.0) } != u32::MAX,
            "无法启动控制台进程"
        );
        Ok(Self {
            session,
            stop,
            disconnect,
            process,
            _job: job,
            state: root.join(worker_state_name(nonce)),
        })
    }

    fn running(&self) -> bool {
        (unsafe { WaitForSingleObject(self.process.0, 0) }) == WAIT_TIMEOUT
    }

    fn disconnect(&self) -> Result<()> {
        unsafe {
            SetEvent(self.disconnect.0)?;
        }
        Ok(())
    }

    fn snapshot(&self) -> Snapshot {
        fs::read(&self.state)
            .ok()
            .and_then(|data| serde_json::from_slice(&data).ok())
            .unwrap_or_default()
    }
}

impl Drop for Worker {
    fn drop(&mut self) {
        unsafe {
            let _ = SetEvent(self.stop.0);
            if WaitForSingleObject(self.process.0, WORKER_STOP_MS) == WAIT_TIMEOUT {
                let _ = TerminateProcess(self.process.0, 1);
                let _ = WaitForSingleObject(self.process.0, 1000);
            }
        }
        let _ = fs::remove_file(&self.state);
    }
}

fn worker(session_id: u32, nonce: Uuid) -> Result<()> {
    system_process_token(TOKEN_QUERY)?;
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
    ensure!(
        crate::platform::desktop::is_interactive()?,
        "控制台进程未连接到交互窗口站"
    );
    let mut current = 0;
    unsafe {
        ProcessIdToSessionId(GetCurrentProcessId(), &mut current)?;
    }
    ensure!(
        current != 0
            && current == session_id
            && current == unsafe { WTSGetActiveConsoleSessionId() },
        "该进程只能在活动物理控制台中运行"
    );
    let name = event_name("Stop", nonce);
    let event =
        Handle(unsafe { OpenEventW(SYNCHRONIZATION_SYNCHRONIZE, false, PCWSTR(name.as_ptr()))? });
    let name = event_name("Disconnect", nonce);
    let disconnect_event =
        Handle(unsafe { OpenEventW(SYNCHRONIZATION_SYNCHRONIZE, false, PCWSTR(name.as_ptr()))? });
    let root = installed_executable()?
        .parent()
        .context("找不到服务目录")?
        .to_path_buf();
    let config = Config::read(&root)?;
    let identity = Store::at(root.clone()).identity()?;
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?;
    let (stop, receiver) = watch::channel(false);
    let (cloud, cloud_changes) = watch::channel(config.cloud);
    let (events, mut incoming) = mpsc::unbounded_channel();
    let state_name = worker_state_name(nonce);
    let result = runtime.block_on(async {
        let profile = config.profile;
        let gate = Gate::service(profile.mode, profile.code);
        let mut host = tokio::spawn(session::run_host((!profile.cloud_only).then_some(profile.port), identity, gate, Scope::Console, cloud_changes, events, receiver));
        let mut state = Snapshot::default();
        let mut disconnect = None::<watch::Sender<bool>>;
        let mut clock = tokio::time::interval(Duration::from_millis(100));
        clock.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut next_cloud_read = tokio::time::Instant::now();
        loop {
            tokio::select! {
                result = &mut host => return result?,
                update = incoming.recv() => match update {
                    Some(event) => {
                        match event {
                            session::HostEvent::Ready { fingerprint, code } => {
                                state.ready = true;
                                state.fingerprint = Some(fingerprint);
                                state.code = code;
                            }
                            session::HostEvent::Active { connected, code, disconnect: sender } => {
                                state.connected = connected;
                                state.code = code;
                                disconnect = sender;
                                if !connected {
                                    state.input_error = None;
                                }
                            }
                            session::HostEvent::Detail(detail) => state.detail = detail,
                            session::HostEvent::InputStatus(error) => state.input_error = error,
                            session::HostEvent::NetworkCheck(check) => state.network_check = Some(check),
                            session::HostEvent::CloudStatus { online, error } => {
                                if (state.cloud_online, &state.cloud_error) == (online, &error) {
                                    continue;
                                }
                                state.cloud_online = online;
                                state.cloud_error = error;
                            }
                        }
                        install::write_protected(&root, &state_name, &serde_json::to_vec(&state)?)?;
                    }
                    None => return host.await?,
                },
                _ = clock.tick() => {
                    if unsafe { WaitForSingleObject(disconnect_event.0, 0) } == WAIT_OBJECT_0
                        && let Some(disconnect) = &disconnect {
                        disconnect.send_replace(true);
                    }
                    if unsafe { WaitForSingleObject(event.0, 0) } == WAIT_OBJECT_0 || unsafe { WTSGetActiveConsoleSessionId() } != current {
                        stop.send_replace(true);
                        return host.await?;
                    }
                    if tokio::time::Instant::now() >= next_cloud_read {
                        next_cloud_read = tokio::time::Instant::now() + Duration::from_millis(500);
                        let latest = Config::read(&root).ok().and_then(|config| config.cloud);
                        cloud.send_if_modified(|current| {
                            if *current == latest { return false; }
                            *current = latest;
                            true
                        });
                    }
                }
            }
        }
    });
    if let Err(error) = &result {
        let state = Snapshot {
            detail: format!("{error:#}"),
            ..Snapshot::default()
        };
        if let Ok(data) = serde_json::to_vec(&state) {
            let _ = install::write_protected(&root, &state_name, &data);
        }
    }
    runtime.shutdown_timeout(Duration::from_millis(400));
    result
}

fn installed_executable() -> Result<PathBuf> {
    let expected = root()?.join("krdesk.exe");
    let current = std::env::current_exe()?.canonicalize()?;
    ensure!(
        current == expected.canonicalize()?,
        "Windows 服务必须从已安装的路径启动"
    );
    Ok(expected)
}

fn root() -> Result<PathBuf> {
    unsafe {
        let value = SHGetKnownFolderPath(&FOLDERID_ProgramFiles, KNOWN_FOLDER_FLAG(0), None)?;
        let path = value.to_string();
        CoTaskMemFree(Some(value.0.cast()));
        Ok(PathBuf::from(path?).join("KRDeskHost"))
    }
}

fn system_process_token(access: TOKEN_ACCESS_MASK) -> Result<Handle> {
    let token = process_token(unsafe { GetCurrentProcess() }, access)?;
    let data = token_user(&token)?;
    unsafe {
        let user = &*data.as_ptr().cast::<TOKEN_USER>();
        ensure!(
            IsWellKnownSid(user.User.Sid, WinLocalSystemSid).as_bool(),
            "Windows 服务必须以 LocalSystem 身份运行"
        );
    }
    Ok(token)
}

fn process_token(process: HANDLE, access: TOKEN_ACCESS_MASK) -> Result<Handle> {
    let mut token = HANDLE::default();
    unsafe {
        OpenProcessToken(process, access | TOKEN_QUERY, &mut token)?;
    }
    Ok(Handle(token))
}

fn token_user(token: &Handle) -> Result<Vec<usize>> {
    let mut length = 0;
    unsafe {
        let _ = GetTokenInformation(token.0, TokenUser, None, 0, &mut length);
    }
    ensure!(
        (size_of::<TOKEN_USER>() as u32..=65536).contains(&length),
        "无法读取 Windows 服务身份"
    );
    let mut data = vec![0usize; (length as usize).div_ceil(size_of::<usize>())];
    unsafe {
        GetTokenInformation(
            token.0,
            TokenUser,
            Some(data.as_mut_ptr().cast()),
            length,
            &mut length,
        )?;
    }
    Ok(data)
}

fn enable_privilege(token: &Handle, name: PCWSTR) -> Result<()> {
    unsafe {
        let mut luid = Default::default();
        LookupPrivilegeValueW(PCWSTR::null(), name, &mut luid)?;
        let state = TOKEN_PRIVILEGES {
            PrivilegeCount: 1,
            Privileges: [LUID_AND_ATTRIBUTES {
                Luid: luid,
                Attributes: SE_PRIVILEGE_ENABLED,
            }],
        };
        AdjustTokenPrivileges(token.0, false, Some(&state), 0, None, None)?;
        if GetLastError() == ERROR_NOT_ALL_ASSIGNED {
            bail!("Windows 服务缺少启动控制台进程所需的权限");
        }
        Ok(())
    }
}

fn worker_state_name(nonce: Uuid) -> String {
    format!("worker-{nonce}.json")
}

fn event_name(kind: &str, nonce: Uuid) -> Vec<u16> {
    wide(OsStr::new(&format!("Global\\KRDeskHost.{kind}.{nonce}")))
}
fn wide(value: &OsStr) -> Vec<u16> {
    value.encode_wide().chain([0]).collect()
}

struct Handle(HANDLE);
impl Drop for Handle {
    fn drop(&mut self) {
        unsafe {
            let _ = CloseHandle(self.0);
        }
    }
}

fn log_worker_error(error: &anyhow::Error) {
    let Ok(executable) = installed_executable() else {
        return;
    };
    let Some(root) = executable.parent() else {
        return;
    };
    use std::io::Write;
    if let Ok(mut log) = tempfile::NamedTempFile::new_in(root)
        && writeln!(log, "{error:#}").is_ok()
    {
        let _ = log.persist(root.join("service-error.txt"));
    }
}
