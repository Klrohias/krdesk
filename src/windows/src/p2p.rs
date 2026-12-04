mod udp;

use std::time::Duration;

use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use reqwest::{Method, Url};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::time::{self, Instant};
use uuid::Uuid;

use crate::{
    cloud::{self, Api, Session},
    transport::{self, HANDSHAKE, Identity, Peer, Pin},
    wire::pb,
};
use udp::{Candidate, Checks};

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Credentials {
    base: String,
    session: Session,
    installation: Uuid,
    #[serde(default)]
    access: HostAccess,
}

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct HostAccess {
    pub allow_same_account: bool,
    pub allow_assistance: bool,
}

impl Default for HostAccess {
    fn default() -> Self {
        Self {
            allow_same_account: true,
            allow_assistance: false,
        }
    }
}

pub enum Target {
    Device(Uuid),
    Assistance(String),
}

impl Credentials {
    pub fn new(base: Url, session: Session, installation: Uuid) -> Self {
        Self {
            base: base.to_string(),
            session,
            installation,
            access: HostAccess::default(),
        }
    }

    pub fn with_host_access(mut self, access: HostAccess) -> Self {
        self.access = access;
        self
    }

    fn base(&self) -> Result<Url> {
        let base = cloud::endpoint(&self.base)?.context("云平台服务地址无效")?;
        ensure!(base.as_str() == self.base, "云平台服务地址无效");
        Ok(base)
    }

    pub fn validate(&self) -> Result<()> {
        self.base()?;
        ensure!(self.session.valid(), "云平台登录已失效，请重新登录");
        ensure!(self.installation.get_version_num() == 4, "本机设备登记无效");
        Ok(())
    }
}

pub(super) struct Signaling {
    api: Api,
    credentials: Credentials,
    allow_loopback: bool,
}

impl Signaling {
    pub fn new(credentials: Credentials) -> Result<Self> {
        credentials.validate()?;
        let base = credentials.base()?;
        let allow_loopback = match base.host() {
            Some(url::Host::Domain("localhost")) => true,
            Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
            Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
            _ => false,
        };
        Ok(Self {
            api: Api::new(base)?,
            credentials,
            allow_loopback,
        })
    }

    async fn json<T: serde::de::DeserializeOwned>(
        &self,
        method: Method,
        path: &str,
        body: Option<Value>,
    ) -> Result<T> {
        self.api
            .json(
                method,
                &format!("p2p/{path}"),
                Some(&self.credentials.session),
                body,
            )
            .await
    }

    async fn empty(&self, method: Method, path: &str) -> Result<()> {
        self.api
            .request(
                method,
                &format!("p2p/{path}"),
                Some(&self.credentials.session),
                None,
            )
            .await?;
        Ok(())
    }

    pub async fn bind(&self) -> Result<Uuid> {
        #[derive(Deserialize)]
        struct Registration {
            device_id: Uuid,
        }
        let bound: Registration = self
            .json(
                Method::PUT,
                "device",
                Some(json!({
                    "installation_id": self.credentials.installation,
                })),
            )
            .await?;
        ensure!(
            bound.device_id.get_version_num() == 4,
            "云平台返回了无效的本机登记"
        );
        Ok(bound.device_id)
    }

    pub async fn stun(&self) -> Result<Vec<String>> {
        #[derive(Deserialize)]
        struct Config {
            stun_urls: Vec<String>,
        }
        let config: Config = self.json(Method::GET, "config", None).await?;
        Ok(config.stun_urls)
    }

    pub async fn presence(&self, online: bool) -> Result<()> {
        if !online {
            return self.empty(Method::DELETE, "presence").await;
        }
        self.api
            .request(
                Method::PUT,
                "p2p/presence",
                Some(&self.credentials.session),
                Some(json!(self.credentials.access)),
            )
            .await?;
        Ok(())
    }

    async fn offer(&self, target: &Target, offer: &Description) -> Result<Invitation> {
        let body = match target {
            Target::Device(id) => json!({ "target_id": id, "offer": offer }),
            Target::Assistance(id) => json!({ "target_public_id": id, "offer": offer }),
        };
        self.json(Method::POST, "connections", Some(body)).await
    }

    pub async fn pending(&self) -> Result<Vec<Invitation>> {
        #[derive(Deserialize)]
        struct Pending {
            connections: Vec<Invitation>,
        }
        let path = if self.credentials.access.allow_assistance {
            "connections?include_assistance=true"
        } else {
            "connections"
        };
        let pending: Pending = self.json(Method::GET, path, None).await?;
        Ok(pending.connections)
    }

    pub fn permits(&self, invite: &Invitation) -> bool {
        if invite.requires_code {
            self.credentials.access.allow_assistance
        } else {
            self.credentials.access.allow_same_account
        }
    }

    async fn current(&self, id: Uuid) -> Result<Invitation> {
        self.json(Method::GET, &format!("connections/{id}"), None)
            .await
    }

    pub async fn answer(&self, invite: &Invitation, answer: Option<&Description>) -> Result<()> {
        let _: Invitation = self
            .json(
                Method::PUT,
                &format!("connections/{}/answer", invite.id),
                Some(json!({ "accept": answer.is_some(), "answer": answer, "requires_code": invite.requires_code })),
            )
            .await?;
        Ok(())
    }

    async fn consume(&self, id: Uuid) -> Result<()> {
        self.empty(Method::PUT, &format!("connections/{id}/consume"))
            .await
    }

    pub async fn cancel(&self, id: Uuid) {
        let _ = time::timeout(
            Duration::from_secs(1),
            self.empty(Method::DELETE, &format!("connections/{id}")),
        )
        .await;
    }
}

#[derive(Deserialize, Serialize)]
pub struct Description {
    password: String,
    candidates: Vec<Candidate>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pin: Option<String>,
}

impl Description {
    fn new(candidates: Vec<Candidate>, pin: Option<Pin>) -> Self {
        Self {
            password: URL_SAFE_NO_PAD.encode(rand::random::<[u8; 32]>()),
            candidates,
            pin: pin.map(Pin::encoded),
        }
    }

    fn validate(&self) -> Result<()> {
        ensure!(
            self.password.len() == 43
                && URL_SAFE_NO_PAD
                    .decode(&self.password)
                    .is_ok_and(|value| value.len() == 32),
            "云平台返回了无效的邀请凭据"
        );
        ensure!(
            (1..=16).contains(&self.candidates.len()),
            "云平台返回了无效的候选地址列表"
        );
        Ok(())
    }
}

#[derive(Deserialize)]
pub struct Invitation {
    pub id: Uuid,
    source_id: Uuid,
    target_id: Uuid,
    #[serde(with = "::time::serde::rfc3339")]
    expires_at: ::time::OffsetDateTime,
    state: String,
    offer: Description,
    answer: Option<Description>,
    #[serde(default)]
    requires_code: bool,
}

impl Invitation {
    fn remaining(&self) -> Result<Duration> {
        let remaining = Duration::try_from(self.expires_at - ::time::OffsetDateTime::now_utc())?;
        ensure!(
            self.id.get_version_num() == 4 && !remaining.is_zero(),
            "云平台连接邀请无效或已过期"
        );
        Ok(remaining.min(Duration::from_secs(30)))
    }

    pub fn addressed_to(&self, own: Uuid) -> bool {
        self.state == "pending"
            && self.target_id == own
            && self.source_id != own
            && self.remaining().is_ok()
    }
}

pub struct CloudPeer {
    pub connection: quinn::Connection,
    endpoint: quinn::Endpoint,
}

impl Drop for CloudPeer {
    fn drop(&mut self) {
        self.endpoint.close(0u32.into(), b"finished");
    }
}

pub struct CloudAdmission {
    checks: Checks,
    expires: Instant,
    requires_code: bool,
}

impl CloudAdmission {
    fn verify(&self, auth: &pb::Authentication) -> bool {
        Instant::now() < self.expires
            && (self.requires_code || auth.code.is_empty())
            && self.checks.verify(auth)
    }

    pub fn admit(
        self,
        gate: &mut crate::auth::Gate,
        auth: &pb::Authentication,
        source: std::net::IpAddr,
        available: bool,
    ) -> pb::Result {
        if !self.verify(auth) {
            pb::Result::InvalidCode
        } else if self.requires_code {
            gate.admit(&auth.code, source, available, std::time::Instant::now())
        } else {
            gate.admit_verified(available)
        }
    }
}

pub async fn accept(
    api: &Signaling,
    stun: &[String],
    invite: Invitation,
) -> Result<(CloudPeer, CloudAdmission)> {
    invite.offer.validate()?;
    let deadline = Instant::now() + invite.remaining()?;
    time::timeout_at(deadline, async {
        let identity = Identity::temporary()?;
        let socket = udp::bind()?;
        let answer = Description::new(
            udp::gather(&socket, stun, api.allow_loopback).await?,
            Some(identity.pin),
        );
        let checks = Checks::new(invite.id, &invite.offer.password, &answer.password);
        api.answer(&invite, Some(&answer)).await?;
        let remote = checks
            .nominate(&socket, &invite.offer.candidates, true, api.allow_loopback)
            .await?;
        let socket = udp::selected(socket, remote, Some(&checks))?;
        let (endpoint, connection) = time::timeout(HANDSHAKE, identity.accept_cloud(socket))
            .await
            .context("等待远程设备的 QUIC 握手超时")??;
        let peer = CloudPeer {
            connection,
            endpoint,
        };
        api.consume(invite.id).await?;
        Ok((
            peer,
            CloudAdmission {
                checks,
                expires: deadline,
                requires_code: invite.requires_code,
            },
        ))
    })
    .await
    .context("云平台连接邀请已过期")?
}

pub async fn dial(
    credentials: Credentials,
    target: Target,
    progress: impl Fn(&str),
) -> Result<(Peer, pb::Authentication)> {
    let api = Signaling::new(credentials)?;
    let own = api.bind().await?;
    ensure!(
        !matches!(&target, Target::Device(id) if *id == own),
        "请选择另一台设备"
    );
    let requires_code = matches!(&target, Target::Assistance(_));
    if let Target::Assistance(id) = &target {
        ensure!(cloud::valid_public_id(id), "请输入有效的九位设备 ID");
        ensure!(
            cloud::supports_assistance(&api.credentials.base()?),
            "设备 ID 接入需要 HTTPS 云平台"
        );
    }
    let stun = api.stun().await?;
    let socket = udp::bind()?;
    let offer = Description::new(udp::gather(&socket, &stun, api.allow_loopback).await?, None);
    progress("等待远程设备应答");
    let invite = api.offer(&target, &offer).await?;
    let mut cleanup = CancelOnDrop {
        api: Some(api),
        id: invite.id,
    };
    let api = cleanup.api.as_ref().expect("invitation signaling");
    let deadline = Instant::now() + invite.remaining()?;
    ensure!(
        invite.source_id == own
            && invite.target_id != own
            && invite.requires_code == requires_code
            && !matches!(&target, Target::Device(id) if *id != invite.target_id),
        "云平台返回了不匹配的邀请"
    );
    let answer = time::timeout_at(deadline, async {
        loop {
            let received = api.current(invite.id).await?;
            ensure!(
                received.id == invite.id
                    && received.source_id == own
                    && received.target_id == invite.target_id
                    && received.requires_code == requires_code,
                "云平台返回了不匹配的邀请"
            );
            match received.state.as_str() {
                "accepted" => break received.answer.context("云平台缺少连接应答"),
                "pending" => time::sleep(Duration::from_secs(2)).await,
                _ => bail!("远程设备当前无法接入"),
            }
        }
    })
    .await
    .context("等待远程设备应答超时")??;
    answer.validate()?;
    let pin = Pin::from_encoded(answer.pin.as_deref().context("云平台缺少远程设备指纹")?)?;
    let checks = Checks::new(invite.id, &offer.password, &answer.password);
    progress("正在建立 P2P 直连");
    let (peer, auth) = time::timeout_at(deadline, async {
        let remote = checks
            .nominate(&socket, &answer.candidates, false, api.allow_loopback)
            .await?;
        let socket = udp::selected(socket, remote, None)?;
        progress("正在验证远程设备身份");
        let peer = time::timeout(HANDSHAKE, transport::dial_cloud(socket, remote, pin))
            .await
            .context("P2P 路径已建立，但 QUIC 握手超时")??;
        Ok::<_, anyhow::Error>((peer, checks.authentication()))
    })
    .await
    .context("云平台连接邀请已过期")??;
    cleanup.api = None;
    Ok((peer, auth))
}

struct CancelOnDrop {
    api: Option<Signaling>,
    id: Uuid,
}

impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        if let Some(api) = self.api.take() {
            let id = self.id;
            tokio::spawn(async move { api.cancel(id).await });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    #[ignore = "requires a local cloud demo at KRDESK_TEST_CLOUD"]
    async fn windows_cloud_round_trip() -> Result<()> {
        exercise_cloud(false).await
    }

    #[tokio::test]
    #[ignore = "requires a local cloud demo at KRDESK_TEST_CLOUD"]
    async fn windows_assistance_round_trip() -> Result<()> {
        exercise_cloud(true).await
    }

    async fn exercise_cloud(assistance: bool) -> Result<()> {
        let base = cloud::endpoint(&std::env::var("KRDESK_TEST_CLOUD")?)?
            .filter(|base| base.host_str() == Some("127.0.0.1"))
            .context("use a local test cloud")?;
        let api = Api::new(base.clone())?;
        let user = format!("p2p-{}", &Uuid::new_v4().simple().to_string()[..16]);
        let login = json!({ "username": user, "password": "local-only-test-password" });
        api.request(Method::POST, "accounts", None, Some(login.clone()))
            .await?;
        let register = |platform, login: Value| {
            let base = base.clone();
            let api = &api;
            async move {
                let session: Session = api
                    .json(Method::POST, "sessions", None, Some(login))
                    .await?;
                let installation = Uuid::new_v4();
                api.request(
                    Method::PUT,
                    &format!("devices/installations/{installation}"),
                    Some(&session),
                    Some(json!({ "name": platform, "platform": platform })),
                )
                .await?;
                Ok::<_, anyhow::Error>(Credentials::new(base, session, installation))
            }
        };
        let host_auth = register("windows", login.clone()).await?;
        let viewer_login = if assistance {
            let other = json!({ "username": format!("{user}-other"), "password": "local-only-test-password" });
            api.request(Method::POST, "accounts", None, Some(other.clone()))
                .await?;
            other
        } else {
            login
        };
        let viewer_auth = register("android", viewer_login).await?;
        let host_auth = host_auth.with_host_access(HostAccess {
            allow_same_account: !assistance,
            allow_assistance: assistance,
        });
        let host = Signaling::new(host_auth)?;
        let host_id = host.bind().await?;
        host.presence(true).await?;
        let host_device = api
            .devices(&host.credentials.session)
            .await?
            .into_iter()
            .find(|device| device.id == host_id)
            .unwrap();
        assert_eq!(host_device.online(), Some(true));
        assert_eq!(host_device.available(), !assistance);
        let target = if assistance {
            Target::Assistance(
                host_device
                    .public_id
                    .context("demo did not allocate a device ID")?,
            )
        } else {
            Target::Device(host_id)
        };
        let stun = host.stun().await?;
        assert!(
            !stun.is_empty(),
            "start the test cloud with a local STUN listener"
        );
        let incoming = async {
            loop {
                if let Some(invite) = host
                    .pending()
                    .await?
                    .into_iter()
                    .find(|invite| invite.addressed_to(host_id))
                {
                    break accept(&host, &stun, invite).await;
                }
                time::sleep(Duration::from_millis(50)).await;
            }
        };
        let ((peer, admission), (viewer, mut auth)) =
            time::timeout(Duration::from_secs(15), async {
                tokio::try_join!(incoming, dial(viewer_auth, target, |_| {}))
            })
            .await??;
        let invitation = Uuid::parse_str(&auth.cloud_session)?;
        assert_eq!(host.current(invitation).await?.state, "consumed");
        assert!(host.consume(invitation).await.is_err());
        assert!(admission.verify(&auth));
        let mut gate = crate::auth::Gate::new(crate::auth::CodeMode::Temporary, "");
        if assistance {
            auth.code = gate.temporary().unwrap().to_owned();
        }
        let old_code = gate.temporary().unwrap().to_owned();
        assert_eq!(
            admission.admit(
                &mut gate,
                &auth,
                peer.connection.remote_address().ip(),
                true
            ),
            pb::Result::Accepted
        );
        assert_ne!(gate.temporary(), Some(old_code.as_str()));
        viewer
            .connection
            .send_datagram(bytes::Bytes::from_static(b"connected"))?;
        assert_eq!(
            time::timeout(Duration::from_secs(2), peer.connection.read_datagram())
                .await??
                .as_ref(),
            b"connected"
        );
        host.presence(false).await?;
        assert!(
            api.devices(&host.credentials.session)
                .await?
                .iter()
                .all(|device| !device.available())
        );
        Ok(())
    }
}
