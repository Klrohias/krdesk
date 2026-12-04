use std::{os::windows::io::AsRawHandle, time::Duration};

use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::windows::named_pipe::*,
    time,
};
use windows::{
    Win32::{
        Foundation::{ERROR_ACCESS_DENIED, ERROR_FILE_NOT_FOUND, ERROR_PIPE_BUSY, HANDLE},
        Storage::FileSystem::{
            CreateFileW, FILE_APPEND_DATA, FILE_FLAG_OVERLAPPED, FILE_GENERIC_READ,
            FILE_GENERIC_WRITE, FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_EXISTING,
            SECURITY_IDENTIFICATION, SECURITY_SQOS_PRESENT,
        },
        System::Pipes::GetNamedPipeServerProcessId,
    },
    core::PCWSTR,
};

use super::{Profile, install, management};

pub(super) const PIPE: &str = r"\\.\pipe\krdesk.host-control.v1";
const TIMEOUT: Duration = Duration::from_secs(12);
const CLIENT_ACCESS: u32 = (FILE_GENERIC_READ.0 | FILE_GENERIC_WRITE.0) & !FILE_APPEND_DATA.0;

#[derive(Serialize, Deserialize)]
pub enum Command {
    Status,
    Enable(Profile),
    Disable,
    Disconnect,
    SetCloud(Option<crate::p2p::Credentials>),
}

#[derive(Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Snapshot {
    pub enabled: bool,
    pub ready: bool,
    pub connected: bool,
    pub fingerprint: Option<String>,
    pub code: Option<String>,
    pub detail: String,
    #[serde(default)]
    pub network_check: Option<crate::transport::LoopbackCheck>,
    #[serde(default)]
    pub firewall_error: Option<String>,
    #[serde(default)]
    pub input_error: Option<String>,
    #[serde(default)]
    pub cloud_configured: bool,
    #[serde(default)]
    pub supports_id_access: bool,
    #[serde(default)]
    pub cloud_online: bool,
    #[serde(default)]
    pub cloud_error: Option<String>,
}

#[derive(Serialize, Deserialize)]
struct Reply {
    state: Snapshot,
    error: Option<String>,
}

pub fn request(command: Command) -> Result<Snapshot> {
    let expected = install::service_process()?;
    management::runtime()?.block_on(exchange(PIPE, expected, command))
}

pub fn requires_provision(error: &anyhow::Error) -> bool {
    error
        .downcast_ref::<windows::core::Error>()
        .is_some_and(|error| {
            [ERROR_FILE_NOT_FOUND, ERROR_ACCESS_DENIED]
                .iter()
                .any(|code| code.to_hresult() == error.code())
        })
}

async fn exchange(name: &str, expected: u32, command: Command) -> Result<Snapshot> {
    let name = super::wide(name.as_ref());
    let open = || unsafe {
        CreateFileW(
            PCWSTR(name.as_ptr()),
            CLIENT_ACCESS,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            None,
            OPEN_EXISTING,
            FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION,
            None,
        )
    };
    let raw = time::timeout(Duration::from_secs(2), async {
        loop {
            match open() {
                Err(error) if error.code() == ERROR_PIPE_BUSY.to_hresult() => {
                    time::sleep(Duration::from_millis(30)).await;
                }
                result => break result,
            }
        }
    })
    .await
    .context("Windows 服务控制通道忙")?
    .context("无法连接 Windows 服务，可能需要为当前账户安装或更新服务")?;
    let mut pipe = unsafe { NamedPipeClient::from_raw_handle(raw.0)? };
    let mut peer = 0;
    unsafe {
        GetNamedPipeServerProcessId(HANDLE(pipe.as_raw_handle()), &mut peer)?;
    }
    ensure!(
        expected != 0 && expected == peer,
        "Windows 服务控制通道进程不匹配"
    );
    let reply: Reply = time::timeout(TIMEOUT, async {
        management::send(&mut pipe, &command).await?;
        let reply = management::read(&mut pipe).await?;
        let _ = pipe.write_u8(1).await;
        Ok::<_, anyhow::Error>(reply)
    })
    .await
    .context("等待 Windows 服务控制结果超时")??;
    if let Some(error) = reply.error {
        bail!("{error}");
    }
    Ok(reply.state)
}

pub(super) fn listen(name: &str, operator: &str) -> Result<NamedPipeServer> {
    ensure!(
        operator.starts_with("S-1-")
            && operator[4..]
                .split('-')
                .all(|part| { !part.is_empty() && part.bytes().all(|byte| byte.is_ascii_digit()) }),
        "服务账户 SID 无效"
    );
    // Grant the operator data access without FILE_CREATE_PIPE_INSTANCE.
    let acl = format!("D:P(A;;GA;;;SY)(A;;0x{CLIENT_ACCESS:x};;;{operator})");
    let acl = super::wide(acl.as_ref());
    let security = install::SecurityDescriptor::new(PCWSTR(acl.as_ptr()))?;
    let mut attributes = security.attributes();
    Ok(unsafe {
        ServerOptions::new()
            .first_pipe_instance(true)
            .max_instances(1)
            .reject_remote_clients(true)
            .create_with_security_attributes_raw(name, std::ptr::from_mut(&mut attributes).cast())?
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn operator_pipe_round_trips_temporary_code_with_restricted_access() -> Result<()> {
        let name = format!(r"\\.\pipe\krdesk.test.{}", uuid::Uuid::new_v4());
        let pid = std::process::id();
        let operator = management::process_user(pid)?;
        let mut server = listen(&name, &operator)?;
        let serving = async {
            for _ in 0..2 {
                server.connect().await?;
                if let Ok(Command::Status) = receive(&mut server).await {
                    reply(
                        &mut server,
                        Snapshot {
                            enabled: true,
                            code: Some("12345678".into()),
                            ..Snapshot::default()
                        },
                        Ok(()),
                    )
                    .await;
                }
                server.disconnect()?;
            }
            Ok::<_, anyhow::Error>(())
        };
        let checking = async {
            assert!(
                exchange(&name, pid.wrapping_add(1), Command::Status)
                    .await
                    .is_err()
            );
            let status = exchange(&name, pid, Command::Status).await?;
            assert!(status.enabled);
            assert_eq!(status.code.as_deref(), Some("12345678"));
            Ok::<_, anyhow::Error>(())
        };
        time::timeout(Duration::from_secs(6), async {
            tokio::try_join!(serving, checking)
        })
        .await??;
        Ok(())
    }
}

pub(super) async fn receive(pipe: &mut NamedPipeServer) -> Result<Command> {
    time::timeout(Duration::from_secs(1), management::read(pipe)).await?
}

pub(super) async fn reply(pipe: &mut NamedPipeServer, state: Snapshot, result: Result<()>) {
    let reply = Reply {
        state,
        error: result.err().map(|error| format!("{error:#}")),
    };
    let _ = time::timeout(Duration::from_secs(1), async {
        management::send(pipe, &reply).await?;
        pipe.read_u8().await?;
        Ok::<_, anyhow::Error>(())
    })
    .await;
}
