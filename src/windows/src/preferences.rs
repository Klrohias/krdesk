use std::{
    fs,
    io::{ErrorKind, Write},
    ptr, slice,
};

use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use time::OffsetDateTime;
use uuid::Uuid;
use windows::{
    Win32::{Foundation::ERROR_NOT_FOUND, Security::Credentials::*},
    core::{PCWSTR, PWSTR},
};

use crate::{
    auth::CodeMode,
    transport::Store,
    wire::{DEFAULT_PORT, default_settings, pb, valid_settings},
};

const RECENT_LIMIT: usize = 30;
const CREDENTIAL_PREFIX: &str = "com.klrotech.krdesk/rust/";
const STARTUP_KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
const STARTUP_NAME: &str = "com.klrotech.krdesk.rust";

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Target {
    pub host: String,
    pub port: u16,
}

impl Target {
    pub fn display(&self) -> String {
        if self.host.contains(':') {
            format!("[{}]:{}", self.host, self.port)
        } else {
            format!("{}:{}", self.host, self.port)
        }
    }

    fn same_endpoint(&self, other: &Self) -> bool {
        self.port == other.port && self.host.eq_ignore_ascii_case(&other.host)
    }
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(untagged)]
pub enum RecentTarget {
    Direct(Target),
    Cloud {
        base: String,
        account: String,
        device: Uuid,
        name: String,
    },
    Assistance {
        base: String,
        account: String,
        public_id: String,
    },
}

impl RecentTarget {
    pub fn display(&self) -> String {
        match self {
            Self::Direct(target) => target.display(),
            Self::Cloud { name, .. } => name.clone(),
            Self::Assistance { public_id, .. } => public_id.clone(),
        }
    }

    pub fn same_device(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Direct(a), Self::Direct(b)) => a.same_endpoint(b),
            (
                Self::Cloud {
                    base,
                    account,
                    device,
                    ..
                },
                Self::Cloud {
                    base: other_base,
                    account: other_account,
                    device: other_device,
                    ..
                },
            ) => base == other_base && account == other_account && device == other_device,
            (
                Self::Assistance {
                    base,
                    account,
                    public_id,
                },
                Self::Assistance {
                    base: other_base,
                    account: other_account,
                    public_id: other_id,
                },
            ) => base == other_base && account == other_account && public_id == other_id,
            _ => false,
        }
    }
}

#[derive(Deserialize, Serialize)]
pub struct RecentDevice {
    pub target: RecentTarget,
    #[serde(with = "time::serde::rfc3339")]
    pub connected_at: OffsetDateTime,
}

impl RecentDevice {
    pub fn time_label(&self) -> String {
        let now = self.connected_at;
        let local = time::UtcOffset::local_offset_at(now)
            .ok()
            .and_then(|offset| now.checked_to_offset(offset))
            .unwrap_or(now);
        format!(
            "{:04}-{:02}-{:02} {:02}:{:02}",
            local.year(),
            u8::from(local.month()),
            local.day(),
            local.hour(),
            local.minute()
        )
    }
}

#[derive(Deserialize, Serialize)]
#[serde(default)]
pub struct Preferences {
    pub host_mode: HostMode,
    pub host_port: u16,
    pub code_mode: CodeMode,
    pub bitrate: u32,
    pub fps: u32,
    pub cloud_enabled: bool,
    pub cloud_hosting: Option<CloudHostAccount>,
    pub assistance_account: Option<CloudHostAccount>,
    pub incoming_mode: IncomingMode,
    pub cloud_address: String,
    pub installation: Uuid,
    pub recent: Vec<RecentDevice>,
}

#[derive(Deserialize, Serialize, PartialEq, Eq)]
pub struct CloudHostAccount {
    pub base: String,
    pub account: String,
}

#[derive(Clone, Copy, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum IncomingMode {
    #[default]
    Ip,
    IpAndId,
    Id,
}

#[derive(Clone, Copy, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum HostMode {
    #[default]
    Normal,
    Service,
}

impl Default for Preferences {
    fn default() -> Self {
        let quality = default_settings();
        Self {
            host_mode: HostMode::Normal,
            host_port: DEFAULT_PORT,
            code_mode: CodeMode::Temporary,
            bitrate: quality.bitrate,
            fps: quality.fps,
            cloud_enabled: false,
            cloud_hosting: None,
            assistance_account: None,
            incoming_mode: IncomingMode::Ip,
            cloud_address: String::new(),
            installation: Uuid::new_v4(),
            recent: Vec::new(),
        }
    }
}

impl Preferences {
    pub fn load() -> Result<Self> {
        let path = Store::local()?.directory().join("preferences.json");
        match fs::read(&path) {
            Ok(data) => {
                let mut preferences: Self =
                    serde_json::from_slice(&data).context("无法读取本地设置")?;
                preferences.recent.truncate(RECENT_LIMIT);
                if preferences.host_port == 0 {
                    preferences.host_port = DEFAULT_PORT;
                }
                if !valid_settings(pb::Settings {
                    bitrate: preferences.bitrate,
                    fps: preferences.fps,
                }) {
                    let settings = default_settings();
                    preferences.bitrate = settings.bitrate;
                    preferences.fps = settings.fps;
                }
                if preferences.installation.get_version_num() != 4 {
                    preferences.installation = Uuid::new_v4();
                }
                Ok(preferences)
            }
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(Self::default()),
            Err(error) => Err(error.into()),
        }
    }

    pub fn save(&self) -> Result<()> {
        let store = Store::local()?;
        let directory = store.directory();
        fs::create_dir_all(directory)?;
        let mut file = tempfile::NamedTempFile::new_in(directory)?;
        serde_json::to_writer(file.as_file_mut(), self)?;
        file.flush()?;
        file.as_file().sync_all()?;
        file.persist(directory.join("preferences.json"))?;
        Ok(())
    }

    pub fn record(&mut self, target: RecentTarget, at: OffsetDateTime) {
        self.recent
            .retain(|device| !device.target.same_device(&target));
        self.recent.insert(
            0,
            RecentDevice {
                target,
                connected_at: at,
            },
        );
        self.recent.truncate(RECENT_LIMIT);
    }

    pub fn remove_recent(&mut self, target: &RecentTarget) -> Result<()> {
        let Some(index) = self
            .recent
            .iter()
            .position(|item| item.target.same_device(target))
        else {
            return Ok(());
        };
        let item = self.recent.remove(index);
        if let Err(error) = self.save() {
            self.recent.insert(index, item);
            return Err(error);
        }
        Ok(())
    }
}

pub fn startup_enabled() -> bool {
    startup_command().ok().is_some_and(|command| {
        windows_registry::CURRENT_USER
            .open(STARTUP_KEY)
            .and_then(|key| key.get_string(STARTUP_NAME))
            .is_ok_and(|saved| saved == command)
    })
}

pub fn set_startup(enabled: bool) -> Result<()> {
    let key = windows_registry::CURRENT_USER.create(STARTUP_KEY)?;
    if enabled {
        key.set_string(STARTUP_NAME, &startup_command()?)?;
    } else if key
        .get_string(STARTUP_NAME)
        .is_ok_and(|saved| startup_command().is_ok_and(|command| command == saved))
    {
        key.remove_value(STARTUP_NAME)?;
    }
    Ok(())
}

fn startup_command() -> Result<String> {
    Ok(format!("\"{}\"", std::env::current_exe()?.display()))
}

fn target_name(key: &str) -> Vec<u16> {
    format!("{CREDENTIAL_PREFIX}{key}")
        .encode_utf16()
        .chain([0])
        .collect()
}

pub fn read_secret(key: &str) -> Result<Option<Vec<u8>>> {
    let name = target_name(key);
    let mut item = ptr::null_mut();
    unsafe {
        match CredReadW(PCWSTR(name.as_ptr()), CRED_TYPE_GENERIC, None, &mut item) {
            Ok(()) => {
                let blob = &*item;
                let result = if blob.CredentialBlobSize == 0 {
                    Vec::new()
                } else {
                    slice::from_raw_parts(blob.CredentialBlob, blob.CredentialBlobSize as usize)
                        .to_vec()
                };
                CredFree(item.cast());
                Ok(Some(result))
            }
            Err(error) if error.code() == ERROR_NOT_FOUND.to_hresult() => Ok(None),
            Err(error) => Err(error.into()),
        }
    }
}

pub fn write_secret(key: &str, value: &[u8]) -> Result<()> {
    ensure!(
        value.len() <= CRED_MAX_CREDENTIAL_BLOB_SIZE as usize,
        "凭据超出 Windows 凭据管理器的长度限制"
    );
    let mut name = target_name(key);
    let record = CREDENTIALW {
        Type: CRED_TYPE_GENERIC,
        TargetName: PWSTR(name.as_mut_ptr()),
        CredentialBlobSize: value.len() as u32,
        CredentialBlob: value.as_ptr().cast_mut(),
        Persist: CRED_PERSIST_LOCAL_MACHINE,
        ..Default::default()
    };
    unsafe {
        CredWriteW(&record, 0)?;
    }
    Ok(())
}

pub fn clear_secret(key: &str) -> Result<()> {
    let name = target_name(key);
    match unsafe { CredDeleteW(PCWSTR(name.as_ptr()), CRED_TYPE_GENERIC, None) } {
        Ok(()) => Ok(()),
        Err(error) if error.code() == ERROR_NOT_FOUND.to_hresult() => Ok(()),
        Err(error) => Err(error.into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recent_devices_are_deduplicated_and_bounded() {
        let mut preferences = Preferences::default();
        for port in 1..=35 {
            preferences.record(
                RecentTarget::Direct(Target {
                    host: "Demo".into(),
                    port,
                }),
                OffsetDateTime::UNIX_EPOCH,
            );
        }
        preferences.record(
            RecentTarget::Direct(Target {
                host: "demo".into(),
                port: 25,
            }),
            OffsetDateTime::UNIX_EPOCH,
        );
        assert_eq!(preferences.recent.len(), RECENT_LIMIT);
        let restored: Preferences =
            serde_json::from_slice(&serde_json::to_vec(&preferences).unwrap()).unwrap();
        assert_eq!(restored.installation, preferences.installation);
        assert_eq!(restored.recent[0].target.display(), "demo:25");
    }

    #[test]
    fn credential_manager_round_trip_uses_per_user_storage() -> Result<()> {
        let key = format!("test-{}", Uuid::new_v4());
        assert!(read_secret(&key)?.is_none());
        let synthetic = "测试凭据".as_bytes();
        write_secret(&key, synthetic)?;
        let read = read_secret(&key);
        clear_secret(&key)?;
        assert_eq!(read?.as_deref(), Some(synthetic));
        assert!(read_secret(&key)?.is_none());
        Ok(())
    }
}
