use std::{ffi::OsStr, os::windows::io::AsRawHandle, time::Duration};

use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::windows::named_pipe::{ClientOptions, ServerOptions},
    time::{self, MissedTickBehavior},
};
use uuid::Uuid;
use windows::{
    Win32::{
        Foundation::{ERROR_CANCELLED, HANDLE, HLOCAL, LocalFree, WAIT_OBJECT_0, WAIT_TIMEOUT},
        Security::{Authorization::ConvertSidToStringSidW, *},
        Storage::FileSystem::SECURITY_IDENTIFICATION,
        System::{
            Com::{
                COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE, CoInitializeEx, CoUninitialize,
            },
            Pipes::{GetNamedPipeClientProcessId, GetNamedPipeServerProcessId},
            Threading::{
                GetCurrentProcessId, GetExitCodeProcess, GetProcessId, OpenProcess,
                PROCESS_QUERY_LIMITED_INFORMATION, WaitForSingleObject,
            },
        },
        UI::{
            Shell::{
                SEE_MASK_NOASYNC, SEE_MASK_NOCLOSEPROCESS, SHELLEXECUTEINFOW, ShellExecuteExW,
            },
            WindowsAndMessaging::SW_HIDE,
        },
    },
    core::{PCWSTR, PWSTR, w},
};

use super::{
    Handle, Profile,
    install::{self, SecurityDescriptor},
    wide,
};

const MAX_MESSAGE: usize = 8192;

#[derive(Deserialize, Serialize)]
pub enum Action {
    Provision { profile: Profile, identity: Vec<u8> },
    Suspend,
    Remove,
}

#[derive(Serialize, Deserialize)]
struct Reply {
    error: Option<String>,
}

pub fn elevate(action: Action) -> Result<()> {
    let nonce = Uuid::new_v4();
    let caller = unsafe { GetCurrentProcessId() };
    let executable = std::env::current_exe()?;
    let path = wide(executable.as_os_str());
    let arguments = wide(OsStr::new(&format!("--service-admin {nonce} {caller}")));
    let name = pipe_name(nonce);
    let runtime = runtime()?;
    let server = {
        let _enter = runtime.enter();
        create_channel(&name)?
    };
    let _apartment = Apartment::start()?;
    let mut request = SHELLEXECUTEINFOW {
        cbSize: size_of::<SHELLEXECUTEINFOW>() as u32,
        fMask: SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NOASYNC,
        lpVerb: w!("runas"),
        lpFile: PCWSTR(path.as_ptr()),
        lpParameters: PCWSTR(arguments.as_ptr()),
        nShow: SW_HIDE.0,
        ..Default::default()
    };
    match unsafe { ShellExecuteExW(&mut request) } {
        Err(error) if error.code() == ERROR_CANCELLED.to_hresult() => {
            bail!("已取消 Windows 管理员确认")
        }
        result => result.context("无法启动 krdesk 管理程序")?,
    }
    ensure!(!request.hProcess.is_invalid(), "无法读取 Windows 管理进程");
    let process = Handle(request.hProcess);
    let child = unsafe { GetProcessId(process.0) };
    ensure!(child != 0, "无法获取 Windows 管理进程 ID");
    let mut server = server;
    let reply: Reply = runtime.block_on(async {
        time::timeout(Duration::from_secs(60), async {
            let mut timer = time::interval(Duration::from_millis(100));
            timer.set_missed_tick_behavior(MissedTickBehavior::Skip);
            loop {
                tokio::select! {
                    outcome = server.connect() => {
                        outcome?;
                        let mut peer = 0;
                        unsafe { GetNamedPipeClientProcessId(HANDLE(server.as_raw_handle()), &mut peer)?; }
                        if peer == child { break; }
                        server.disconnect()?;
                    }
                    _ = timer.tick() => {
                        let state = unsafe { WaitForSingleObject(process.0, 0) };
                        if state == WAIT_OBJECT_0 {
                            let mut exit = 0;
                            unsafe { GetExitCodeProcess(process.0, &mut exit)?; }
                            bail!("krdesk 管理程序在连接前退出（退出码 {exit}）");
                        }
                        ensure!(state == WAIT_TIMEOUT, "无法监视 Windows 管理进程");
                    }
                }
            }
            send(&mut server, &action).await?;
            read(&mut server).await
        }).await.context("等待 Windows 服务管理结果超时")?
    })?;
    if let Some(error) = reply.error {
        bail!("{error}");
    }
    Ok(())
}

pub(super) fn serve(nonce: Uuid, caller: u32) -> Result<()> {
    runtime()?.block_on(async {
        let mut pipe = ClientOptions::new()
            .security_qos_flags(SECURITY_IDENTIFICATION.0)
            .open(pipe_name(nonce))?;
        let mut peer = 0;
        unsafe {
            GetNamedPipeServerProcessId(HANDLE(pipe.as_raw_handle()), &mut peer)?;
        }
        ensure!(
            caller != 0 && peer == caller,
            "Windows 服务管理通道进程不匹配"
        );
        let action: Action = time::timeout(Duration::from_secs(5), read(&mut pipe)).await??;
        let result = tokio::task::spawn_blocking(move || {
            let operator = process_user(caller)?;
            install::manage(action, operator)
        })
        .await?;
        let reply = Reply {
            error: result.err().map(|error| format!("{error:#}")),
        };
        time::timeout(Duration::from_secs(5), send(&mut pipe, &reply)).await??;
        Ok(())
    })
}

pub(super) fn process_user(pid: u32) -> Result<String> {
    let process = Handle(unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid)? });
    let token = super::process_token(process.0, TOKEN_QUERY)?;
    let data = super::token_user(&token)?;
    let mut sid = PWSTR::null();
    unsafe {
        ConvertSidToStringSidW((*data.as_ptr().cast::<TOKEN_USER>()).User.Sid, &mut sid)?;
        let result = sid.to_string();
        let _ = LocalFree(Some(HLOCAL(sid.0.cast())));
        Ok(result?)
    }
}

pub(super) fn runtime() -> Result<tokio::runtime::Runtime> {
    Ok(tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?)
}

fn pipe_name(nonce: Uuid) -> String {
    format!(r"\\.\pipe\krdesk.service-admin.{nonce}")
}

fn create_channel(name: &str) -> Result<tokio::net::windows::named_pipe::NamedPipeServer> {
    // The elevated process may run as a different administrator. Only the
    // exact process returned by ShellExecute is accepted by the UI.
    let security = SecurityDescriptor::new(w!("D:P(A;;GA;;;OW)(A;;GA;;;SY)(A;;GA;;;BA)"))?;
    let mut attributes = security.attributes();
    Ok(unsafe {
        ServerOptions::new()
            .first_pipe_instance(true)
            .reject_remote_clients(true)
            .create_with_security_attributes_raw(name, std::ptr::from_mut(&mut attributes).cast())?
    })
}

pub(super) async fn send(
    stream: &mut (impl AsyncWriteExt + Unpin),
    value: &impl Serialize,
) -> Result<()> {
    let data = serde_json::to_vec(value)?;
    ensure!(data.len() <= MAX_MESSAGE, "Windows 服务管理消息过大");
    stream.write_u32(data.len() as u32).await?;
    stream.write_all(&data).await?;
    Ok(())
}

pub(super) async fn read<T: DeserializeOwned>(
    stream: &mut (impl AsyncReadExt + Unpin),
) -> Result<T> {
    let length = stream.read_u32().await? as usize;
    ensure!(
        (1..=MAX_MESSAGE).contains(&length),
        "Windows 服务管理消息长度无效"
    );
    let mut data = vec![0; length];
    stream.read_exact(&mut data).await?;
    Ok(serde_json::from_slice(&data)?)
}

struct Apartment;
impl Apartment {
    fn start() -> Result<Self> {
        unsafe {
            CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE).ok()?;
        }
        Ok(Self)
    }
}
impl Drop for Apartment {
    fn drop(&mut self) {
        unsafe {
            CoUninitialize();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn management_channel_round_trips_without_elevation() -> Result<()> {
        let name = pipe_name(Uuid::new_v4());
        let mut server = create_channel(&name)?;
        let mut client = ClientOptions::new()
            .security_qos_flags(SECURITY_IDENTIFICATION.0)
            .open(&name)?;
        server.connect().await?;
        let mut process = 0;
        unsafe {
            GetNamedPipeClientProcessId(HANDLE(server.as_raw_handle()), &mut process)?;
        }
        assert_eq!(process, std::process::id());
        send(&mut server, &Action::Remove).await?;
        assert!(matches!(read::<Action>(&mut client).await?, Action::Remove));
        send(
            &mut client,
            &Reply {
                error: Some("测试错误".into()),
            },
        )
        .await?;
        assert_eq!(
            read::<Reply>(&mut server).await?.error.as_deref(),
            Some("测试错误")
        );
        Ok(())
    }
}
