mod host;
mod viewer;

use std::time::Duration;

use anyhow::{Result, ensure};
use prost::Message;

use crate::wire::{
    self,
    pb::{self, ControlType},
};

pub use host::run_host;
pub use host::{HostEvent, HostOptions, host};
pub use viewer::{ViewCommand, ViewEvent, ViewStats, ViewerOptions, ViewerTarget, viewer};

const FEATURES: [&str; 4] = [
    "xor8",
    "text-input",
    "recovery-followup",
    "desktop-transition",
];
const CONTROL_TIMEOUT: Duration = Duration::from_secs(3);

async fn send(
    stream: &mut quinn::SendStream,
    kind: ControlType,
    payload: &impl Message,
) -> Result<()> {
    tokio::time::timeout(CONTROL_TIMEOUT, wire::send(stream, kind, payload)).await??;
    Ok(())
}

async fn close(stream: &mut quinn::SendStream) {
    let _ = send(stream, ControlType::Close, &pb::Empty {}).await;
    crate::transport::finish(stream).await;
}

fn settings_from(reply: &pb::Reply) -> Result<pb::Settings> {
    let settings = reply.settings.unwrap_or_default();
    ensure!(wire::valid_settings(settings), "对端返回的画质参数无效");
    Ok(settings)
}

fn result_name(result: pb::Result) -> &'static str {
    match result {
        pb::Result::Accepted => "已接受",
        pb::Result::InvalidCode => "访问码错误",
        pb::Result::Throttled => "访问码尝试过多，请稍后再试",
        pb::Result::Busy => "主机当前正忙",
        pb::Result::Unavailable => "主机桌面不可用",
        pb::Result::Unsupported => "主机和主控没有共同的视频编码格式",
        pb::Result::InvalidSettings => "主机不支持所请求的画质设置",
        pb::Result::Unspecified => "主机返回了未知结果",
    }
}
