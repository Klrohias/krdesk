use std::{
    fmt, fs,
    io::{ErrorKind, Read, Write},
    path::PathBuf,
    time::Duration,
};

use anyhow::{Result, ensure};
use reqwest::{Method, StatusCode, Url, redirect};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use time::{OffsetDateTime, format_description::well_known::Rfc3339};
use uuid::Uuid;

use crate::preferences;

const MAX_REPLY: usize = 2 * 1024 * 1024;

pub fn endpoint(value: &str) -> Result<Option<Url>> {
    let value = value.trim();
    if value.is_empty() {
        return Ok(None);
    }
    ensure!(value.len() <= 2048, "API URL 过长");
    let mut url = Url::parse(value).map_err(|_| anyhow::anyhow!("请输入有效的云平台 API URL"))?;
    ensure!(
        url.host().is_some()
            && url.port() != Some(0)
            && url.username().is_empty()
            && url.password().is_none()
            && url.query().is_none()
            && url.fragment().is_none(),
        "API URL 应只包含服务地址和路径"
    );
    let local = match url.host() {
        Some(url::Host::Domain("localhost")) => true,
        Some(url::Host::Ipv4(ip)) => ip.is_loopback() || ip.is_private(),
        Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
        _ => false,
    };
    ensure!(
        url.scheme() == "https" || (url.scheme() == "http" && local),
        "请输入 HTTPS 地址。本机或私有 IPv4 测试服务可使用 HTTP。"
    );
    let path = url.path().trim_end_matches('/');
    let path = if path.ends_with("/api/v1") {
        format!("{path}/")
    } else {
        format!("{path}/api/v1/")
    };
    url.set_path(&path);
    Ok(Some(url))
}

pub fn valid_name(name: &str) -> bool {
    (1..=80).contains(&name.chars().count()) && !name.chars().any(char::is_control)
}

fn local_name() -> String {
    let host = std::env::var("COMPUTERNAME").unwrap_or_default();
    let name: String = host
        .chars()
        .filter(|character| !character.is_control())
        .take(80)
        .collect();
    if name.trim().is_empty() {
        "Windows".into()
    } else {
        name.trim().into()
    }
}

#[derive(Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct Account {
    pub username: String,
}

#[derive(Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct Session {
    access_token: String,
    expires_at: String,
    pub account: Account,
}

impl Session {
    pub fn expiration(&self) -> Result<OffsetDateTime> {
        Ok(OffsetDateTime::parse(&self.expires_at, &Rfc3339)?)
    }
    pub fn valid(&self) -> bool {
        !self.access_token.is_empty()
            && self
                .expiration()
                .is_ok_and(|date| date > OffsetDateTime::now_utc())
    }
}

#[derive(Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct Device {
    pub id: Uuid,
    pub installation_id: Uuid,
    pub name: String,
    pub platform: String,
    #[serde(default)]
    pub public_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub p2p_online: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub p2p_available: Option<bool>,
}

impl Device {
    pub fn shareable_id(&self) -> Option<&str> {
        self.public_id.as_deref().filter(|id| valid_public_id(id))
    }

    pub fn online(&self) -> Option<bool> {
        self.p2p_online.or(self.p2p_available)
    }
    pub fn supports_hosting(&self) -> bool {
        matches!(self.platform.as_str(), "macos" | "windows")
    }

    pub fn available(&self) -> bool {
        self.supports_hosting() && self.p2p_available == Some(true)
    }
}

pub fn valid_public_id(value: &str) -> bool {
    value.len() == 9 && !value.starts_with('0') && value.bytes().all(|byte| byte.is_ascii_digit())
}

pub fn supports_assistance(base: &Url) -> bool {
    base.scheme() == "https"
        || match base.host() {
            Some(url::Host::Domain("localhost")) => true,
            Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
            Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
            _ => false,
        }
}

#[derive(Deserialize)]
struct DeviceList {
    devices: Vec<Device>,
}

#[derive(Deserialize)]
struct ErrorEnvelope {
    error: ErrorDetail,
}

#[derive(Deserialize)]
struct ErrorDetail {
    code: String,
}

#[derive(Debug)]
pub struct ApiError {
    status: StatusCode,
    code: Option<String>,
}

impl fmt::Display for ApiError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let text = match self.code.as_deref() {
            Some("invalid_credentials") => "用户名或密码错误",
            Some("invalid_credentials_format") => "请检查用户名和密码格式",
            Some("unauthorized") => "登录已失效，请重新登录",
            Some("rate_limited") => "操作过于频繁，请稍后重试",
            Some("invalid_device_name") => "设备名称须为 1–80 个字符且不能包含控制字符",
            Some("not_found") => "云平台找不到该设备，请刷新列表",
            Some("host_unavailable") => "远程设备当前无法接入",
            Some("p2p_busy") => "远程设备正在处理另一个连接请求",
            Some("p2p_capacity") => "云平台的直连服务已达容量上限，请稍后重试",
            _ => return write!(f, "云平台请求失败（HTTP {}）", self.status.as_u16()),
        };
        f.write_str(text)
    }
}

impl std::error::Error for ApiError {}

pub fn unauthorized(error: &anyhow::Error) -> bool {
    error
        .downcast_ref::<ApiError>()
        .is_some_and(|error| error.status == StatusCode::UNAUTHORIZED)
}

pub fn registration_unavailable(error: &anyhow::Error) -> bool {
    error.downcast_ref::<ApiError>().is_some_and(|error| {
        matches!(
            error.status,
            StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN | StatusCode::NOT_FOUND
        )
    })
}

pub struct Api {
    base: Url,
    client: reqwest::Client,
    secrets: SessionStore,
}

impl Api {
    pub fn new(base: Url) -> Result<Self> {
        let mut builder = reqwest::Client::builder()
            .redirect_policy(redirect::Policy::none())
            .connect_timeout(Duration::from_secs(8))
            .timeout(Duration::from_secs(15));
        // The only HTTP endpoints permitted here are explicit local test addresses.
        if base.scheme() == "http" {
            builder = builder.no_proxy();
        }
        Ok(Self {
            base,
            client: builder.build()?,
            secrets: SessionStore {
                save: save_session,
                clear: clear_session,
            },
        })
    }

    pub async fn login(
        &self,
        username: &str,
        password: &str,
        installation: Uuid,
    ) -> Result<Session> {
        let session: Session = self
            .json(
                Method::POST,
                "sessions",
                None,
                Some(json!({ "username": username, "password": password })),
            )
            .await?;
        ensure!(session.valid(), "云平台返回的登录凭据已失效");
        let path = format!("devices/installations/{installation}");
        let body = json!({ "platform": "windows", "name": local_name(), "preserve_name": true });
        if let Err(error) = self
            .json::<Device>(Method::PUT, &path, Some(&session), Some(body))
            .await
        {
            let _ = self
                .request(Method::DELETE, "sessions/current", Some(&session), None)
                .await;
            return Err(error);
        }
        if let Err(error) = (self.secrets.save)(&self.base, &session) {
            let _ = self
                .request(Method::DELETE, "sessions/current", Some(&session), None)
                .await;
            return Err(error);
        }
        Ok(session)
    }

    pub async fn devices(&self, session: &Session) -> Result<Vec<Device>> {
        Ok(self
            .json::<DeviceList>(Method::GET, "devices", Some(session), None)
            .await?
            .devices)
    }

    pub async fn rename(&self, session: &Session, id: Uuid, name: &str) -> Result<Device> {
        ensure!(
            valid_name(name),
            "设备名称须为 1–80 个字符且不能包含控制字符"
        );
        self.json(
            Method::PUT,
            &format!("devices/{id}/name"),
            Some(session),
            Some(json!({ "name": name })),
        )
        .await
    }

    pub async fn delete(&self, session: &Session, id: Uuid) -> Result<()> {
        self.request(
            Method::DELETE,
            &format!("devices/{id}"),
            Some(session),
            None,
        )
        .await?;
        Ok(())
    }

    pub async fn logout(&self, session: &Session, installation: Uuid) -> Result<()> {
        self.request(
            Method::DELETE,
            &format!("devices/installations/{installation}"),
            Some(session),
            None,
        )
        .await?;
        self.request(Method::DELETE, "sessions/current", Some(session), None)
            .await?;
        (self.secrets.clear)(&self.base)
    }

    pub(crate) async fn json<T: DeserializeOwned>(
        &self,
        method: Method,
        path: &str,
        session: Option<&Session>,
        body: Option<Value>,
    ) -> Result<T> {
        let response = self.request(method, path, session, body).await?;
        serde_json::from_slice(&response)
            .map_err(|_| anyhow::anyhow!("云平台返回了无效的 JSON 数据"))
    }

    pub(crate) async fn request(
        &self,
        method: Method,
        path: &str,
        session: Option<&Session>,
        body: Option<Value>,
    ) -> Result<Vec<u8>> {
        let url = self.base.join(path)?;
        let mut request = self
            .client
            .request(method, url)
            .header("Accept", "application/json");
        if let Some(session) = session {
            request = request.bearer_auth(&session.access_token);
        }
        if let Some(body) = body {
            request = request.json(&body);
        }
        let mut response = request.send().await.map_err(network_error)?;
        let status = response.status();
        ensure!(
            response
                .content_length()
                .is_none_or(|length| length <= MAX_REPLY as u64),
            "云平台响应过大"
        );
        let mut bytes = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(network_error)? {
            ensure!(bytes.len() + chunk.len() <= MAX_REPLY, "云平台响应过大");
            bytes.extend_from_slice(&chunk);
        }
        if !status.is_success() {
            let code = serde_json::from_slice::<ErrorEnvelope>(&bytes)
                .ok()
                .map(|error| error.error.code);
            return Err(ApiError { status, code }.into());
        }
        Ok(bytes)
    }
}

struct SessionStore {
    save: fn(&Url, &Session) -> Result<()>,
    clear: fn(&Url) -> Result<()>,
}

fn network_error(error: reqwest::Error) -> anyhow::Error {
    if error.is_timeout() {
        anyhow::anyhow!("云平台连接超时")
    } else if error.is_connect() {
        anyhow::anyhow!("无法连接云平台，请检查 API URL 和服务状态")
    } else {
        anyhow::anyhow!("云平台网络请求失败")
    }
}

fn session_key(base: &Url) -> String {
    let hash = Sha256::digest(base.as_str().as_bytes());
    format!("cloud-v1-{hash:x}")
}

pub fn restore_session(base: &Url) -> Result<Option<Session>> {
    let Some(bytes) = preferences::read_secret(&session_key(base))? else {
        return Ok(None);
    };
    let saved = serde_json::from_slice::<Session>(&bytes).ok();
    if saved.as_ref().is_some_and(Session::valid) {
        return Ok(saved);
    }
    clear_session(base)?;
    Ok(None)
}

fn save_session(base: &Url, session: &Session) -> Result<()> {
    preferences::write_secret(&session_key(base), &serde_json::to_vec(session)?)
}

pub fn clear_session(base: &Url) -> Result<()> {
    preferences::clear_secret(&session_key(base))
}

fn device_cache_path(base: &Url, session: &Session) -> Result<PathBuf> {
    let key = Sha256::digest(format!("{}\n{}", base.as_str(), session.account.username));
    Ok(crate::transport::Store::local()?
        .directory()
        .join("cloud-devices")
        .join(format!("{key:x}.json")))
}

pub fn cached_devices(base: &Url, session: &Session) -> Result<Option<Vec<Device>>> {
    read_device_cache(&device_cache_path(base, session)?)
}

fn read_device_cache(path: &std::path::Path) -> Result<Option<Vec<Device>>> {
    let file = match fs::File::open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    let mut data = Vec::new();
    file.take(MAX_REPLY as u64 + 1).read_to_end(&mut data)?;
    ensure!(data.len() <= MAX_REPLY, "本地设备列表缓存过大");
    let mut devices: Vec<Device> = serde_json::from_slice(&data)?;
    for device in &mut devices {
        device.p2p_available = None;
        device.p2p_online = None;
    }
    Ok(Some(devices))
}

pub fn cache_devices(base: &Url, session: &Session, devices: &[Device]) -> Result<()> {
    write_device_cache(&device_cache_path(base, session)?, devices)
}

fn write_device_cache(path: &std::path::Path, devices: &[Device]) -> Result<()> {
    let mut registrations = devices.to_vec();
    for device in &mut registrations {
        device.p2p_available = None;
        device.p2p_online = None;
    }
    let data = serde_json::to_vec(&registrations)?;
    ensure!(data.len() <= MAX_REPLY, "本地设备列表缓存过大");
    if read_device_cache(path).is_ok_and(|previous| previous.as_deref() == Some(&registrations)) {
        return Ok(());
    }
    let directory = path.parent().expect("device cache directory");
    fs::create_dir_all(directory)?;
    let mut file = tempfile::NamedTempFile::new_in(directory)?;
    file.write_all(&data)?;
    file.as_file().sync_all()?;
    file.persist(path)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    #[test]
    fn restricts_http_and_canonicalizes_the_service_prefix() {
        use super::endpoint;
        for input in [
            "https://example.com/dev/",
            "https://example.com:443/dev/api/v1",
        ] {
            assert_eq!(
                endpoint(input).unwrap().unwrap().as_str(),
                "https://example.com/dev/api/v1/"
            );
        }
        for input in [
            "http://example.com",
            "http://169.254.1.1",
            "http://172.32.1.1",
            "ftp://localhost",
            "https://user@example.com",
            "https://example.com?token=example",
        ] {
            assert!(endpoint(input).is_err(), "{input}");
        }
        for input in [
            "http://127.0.0.1:8080",
            "http://[::1]:8080",
            "http://localhost:8080",
            "http://172.16.0.1",
        ] {
            assert!(endpoint(input).unwrap().is_some(), "{input}");
        }
    }

    #[tokio::test]
    async fn login_registration_refresh_rename_and_logout_use_cloud_protocol() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = endpoint(&format!("http://{}", listener.local_addr().unwrap()))
            .unwrap()
            .unwrap();
        let installation = Uuid::new_v4();
        let device_id = Uuid::new_v4();
        let device = |name| json!({ "name": name, "id": device_id, "installation_id": installation, "platform": "windows" });
        let mut api = Api::new(base).unwrap();
        api.secrets = SessionStore {
            save: |_, session| {
                assert_eq!(session.account.username, "cloud-test");
                Ok(())
            },
            clear: |_| Ok(()),
        };
        let app = async {
            let session = api
                .login("cloud-test", "test-pass-2026", installation)
                .await
                .unwrap();
            assert_eq!(api.devices(&session).await.unwrap()[0].id, device_id);
            assert_eq!(
                api.rename(&session, device_id, "Office Windows")
                    .await
                    .unwrap()
                    .name,
                "Office Windows"
            );
            api.delete(&session, device_id).await.unwrap();
            api.logout(&session, installation).await.unwrap();
            assert!(
                api.devices(&session)
                    .await
                    .is_err_and(|error| unauthorized(&error))
            );
        };
        let server = async {
            let expires = (OffsetDateTime::now_utc() + time::Duration::hours(1))
                .format(&Rfc3339)
                .unwrap();
            let cases = [
                (
                    "POST",
                    "sessions".to_owned(),
                    "201 Created",
                    Some(
                        json!({"access_token":"test-token", "expires_at":expires, "account":{"username":"cloud-test"}}),
                    ),
                ),
                (
                    "PUT",
                    format!("devices/installations/{installation}"),
                    "200 OK",
                    Some(device("Desktop")),
                ),
                (
                    "GET",
                    "devices".to_owned(),
                    "200 OK",
                    Some(json!({"devices":[device("Desktop")]})),
                ),
                (
                    "PUT",
                    format!("devices/{device_id}/name"),
                    "200 OK",
                    Some(device("Office Windows")),
                ),
                (
                    "DELETE",
                    format!("devices/{device_id}"),
                    "204 No Content",
                    None,
                ),
                (
                    "DELETE",
                    format!("devices/installations/{installation}"),
                    "204 No Content",
                    None,
                ),
                (
                    "DELETE",
                    "sessions/current".to_owned(),
                    "204 No Content",
                    None,
                ),
                (
                    "GET",
                    "devices".to_owned(),
                    "401 Unauthorized",
                    Some(json!({"error":{"code":"unauthorized"}})),
                ),
            ];
            for (index, (method, path, status, response)) in cases.into_iter().enumerate() {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut bytes = Vec::new();
                let (body_offset, body_length) = loop {
                    assert!(socket.read_buf(&mut bytes).await.unwrap() > 0);
                    if let Some(end) = bytes.windows(4).position(|window| window == b"\r\n\r\n") {
                        let headers = String::from_utf8_lossy(&bytes[..end]);
                        assert!(
                            headers.starts_with(&format!("{method} /api/v1/{path} HTTP/1.1\r\n"))
                        );
                        let headers = headers.to_ascii_lowercase();
                        assert_eq!(
                            headers.contains("authorization: bearer test-token"),
                            index != 0
                        );
                        let length = headers
                            .lines()
                            .find_map(|line| line.strip_prefix("content-length: "))
                            .map_or(0, |value| value.parse::<usize>().unwrap());
                        break (end + 4, length);
                    }
                };
                while bytes.len() < body_offset + body_length {
                    assert!(socket.read_buf(&mut bytes).await.unwrap() > 0);
                }
                if body_length > 0 {
                    let body: Value =
                        serde_json::from_slice(&bytes[body_offset..body_offset + body_length])
                            .unwrap();
                    match index {
                        0 => assert_eq!(
                            body,
                            json!({"username":"cloud-test", "password":"test-pass-2026"})
                        ),
                        1 => {
                            assert_eq!(body["platform"], "windows");
                            assert_eq!(body["preserve_name"], true);
                        }
                        3 => assert_eq!(body, json!({"name":"Office Windows"})),
                        _ => panic!("unexpected request body"),
                    }
                }
                let body = response.map_or_else(String::new, |response| response.to_string());
                let reply = format!(
                    "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                socket.write_all(reply.as_bytes()).await.unwrap();
            }
        };
        tokio::time::timeout(Duration::from_secs(10), async {
            tokio::join!(app, server);
        })
        .await
        .unwrap();
    }

    #[test]
    fn cached_registration_does_not_restore_online_presence() -> Result<()> {
        let directory = tempfile::tempdir()?;
        let path = directory.path().join("devices.json");
        assert!(read_device_cache(&path)?.is_none());
        let device = Device {
            id: Uuid::new_v4(),
            installation_id: Uuid::new_v4(),
            name: "Desk".into(),
            platform: "windows".into(),
            p2p_available: Some(true),
            p2p_online: Some(true),
            public_id: Some("123456789".into()),
        };
        write_device_cache(&path, std::slice::from_ref(&device))?;
        assert!(!String::from_utf8(fs::read(&path)?)?.contains("p2p_available"));
        let cached = read_device_cache(&path)?.unwrap();
        assert_eq!(cached[0].id, device.id);
        assert_eq!(cached[0].p2p_available, None);
        assert!(!cached[0].available());
        write_device_cache(&path, &[])?;
        assert!(read_device_cache(&path)?.unwrap().is_empty());
        Ok(())
    }
}
