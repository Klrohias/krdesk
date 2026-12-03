use std::{
    collections::VecDeque,
    net::IpAddr,
    time::{Duration, Instant},
};

use rand::{Rng, rngs::OsRng};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;

use crate::wire::pb;

#[derive(Clone, Copy, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CodeMode {
    #[default]
    Temporary,
    Fixed,
    Either,
}

pub fn valid_code(code: &str) -> bool {
    (8..=64).contains(&code.len()) && !code.chars().any(char::is_control)
}

fn digest(code: &str) -> [u8; 32] {
    Sha256::digest(code.as_bytes()).into()
}

pub struct Gate {
    mode: CodeMode,
    temporary: String,
    fixed: FixedCode,
    failures: VecDeque<(Instant, IpAddr)>,
    active: bool,
}

#[derive(Clone, serde::Deserialize, serde::Serialize)]
pub struct ServiceCode {
    salt: [u8; 16],
    hash: [u8; 32],
}

impl ServiceCode {
    pub fn new(code: &str) -> Self {
        let salt: [u8; 16] = rand::random();
        let mut hash = [0; 32];
        ring::pbkdf2::derive(
            ring::pbkdf2::PBKDF2_HMAC_SHA256,
            Self::iterations(),
            &salt,
            code.as_bytes(),
            &mut hash,
        );
        Self { salt, hash }
    }

    fn iterations() -> std::num::NonZeroU32 {
        std::num::NonZeroU32::new(100_000).expect("nonzero PBKDF2 iterations")
    }

    fn matches(&self, code: &str) -> bool {
        ring::pbkdf2::verify(
            ring::pbkdf2::PBKDF2_HMAC_SHA256,
            Self::iterations(),
            &self.salt,
            code.as_bytes(),
            &self.hash,
        )
        .is_ok()
    }
}

enum FixedCode {
    User([u8; 32]),
    Service(Option<ServiceCode>),
}

impl Gate {
    pub fn new(mode: CodeMode, fixed: &str) -> Self {
        Self::with_fixed(mode, FixedCode::User(digest(fixed)))
    }

    pub fn service(mode: CodeMode, fixed: Option<ServiceCode>) -> Self {
        Self::with_fixed(mode, FixedCode::Service(fixed))
    }

    fn with_fixed(mode: CodeMode, fixed: FixedCode) -> Self {
        let mut gate = Self {
            mode,
            temporary: String::new(),
            fixed,
            failures: VecDeque::new(),
            active: false,
        };
        gate.rotate();
        gate
    }

    fn rotate(&mut self) {
        loop {
            let code = format!("{:08}", OsRng.gen_range(0..100_000_000));
            if code != self.temporary {
                self.temporary = code;
                return;
            }
        }
    }

    pub fn temporary(&self) -> Option<&str> {
        (self.mode != CodeMode::Fixed).then_some(&self.temporary)
    }

    pub fn admit(
        &mut self,
        code: &str,
        source: IpAddr,
        available: bool,
        now: Instant,
    ) -> pb::Result {
        let source = source.to_canonical();
        while self
            .failures
            .front()
            .is_some_and(|(at, _)| now.duration_since(*at) >= Duration::from_secs(60))
        {
            self.failures.pop_front();
        }
        if self.failures.len() >= 30
            || self.failures.iter().filter(|(_, ip)| *ip == source).count() >= 5
        {
            return pb::Result::Throttled;
        }
        let candidate = digest(code);
        let temporary =
            self.mode != CodeMode::Fixed && bool::from(candidate.ct_eq(&digest(&self.temporary)));
        let fixed = self.mode != CodeMode::Temporary
            && !temporary
            && valid_code(code)
            && match &self.fixed {
                FixedCode::User(expected) => bool::from(candidate.ct_eq(expected)),
                FixedCode::Service(expected) => expected
                    .as_ref()
                    .is_some_and(|code_hash| code_hash.matches(code)),
            };
        if !temporary && !fixed {
            self.failures.push_back((now, source));
            return pb::Result::InvalidCode;
        }
        self.admit_verified(available)
    }

    pub fn busy(&self) -> bool {
        self.active
    }

    pub fn admit_verified(&mut self, available: bool) -> pb::Result {
        if self.active {
            return pb::Result::Busy;
        }
        if !available {
            return pb::Result::Unavailable;
        }
        self.active = true;
        if self.mode != CodeMode::Fixed {
            self.rotate();
        }
        pb::Result::Accepted
    }

    pub fn release(&mut self) {
        self.active = false;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn admission_rotates_and_bounds_failures() {
        let mut gate = Gate::new(CodeMode::Either, "固定密码abcd");
        let now = Instant::now();
        let ip = "127.0.0.1".parse().unwrap();
        let mapped = "::ffff:127.0.0.1".parse().unwrap();
        let code = gate.temporary().unwrap().to_owned();
        assert_eq!(gate.admit(&code, ip, false, now), pb::Result::Unavailable);
        assert_eq!(gate.admit(&code, ip, true, now), pb::Result::Accepted);
        assert_ne!(gate.temporary().unwrap(), code);
        assert_eq!(gate.admit("固定密码abcd", ip, true, now), pb::Result::Busy);
        gate.release();
        for _ in 0..5 {
            assert_eq!(gate.admit(&code, ip, true, now), pb::Result::InvalidCode);
        }
        assert_eq!(
            gate.admit("固定密码abcd", mapped, true, now),
            pb::Result::Throttled
        );
        assert_eq!(
            gate.admit("固定密码abcd", ip, true, now + Duration::from_secs(60)),
            pb::Result::Accepted
        );
    }

    #[test]
    fn service_code_is_salted_and_compared_exactly() {
        let code = "fixture-service-密码";
        let first = ServiceCode::new(code);
        let second = ServiceCode::new(code);
        assert_ne!(first.salt, second.salt);
        let encoded = serde_json::to_string(&first).unwrap();
        assert!(!encoded.contains(code));
        let mut gate = Gate::service(CodeMode::Fixed, serde_json::from_str(&encoded).unwrap());
        assert!(gate.temporary().is_none());
        let addr = "127.0.0.1".parse().unwrap();
        let now = Instant::now();
        assert_eq!(
            gate.admit("fixture-service-密码 ", addr, true, now),
            pb::Result::InvalidCode
        );
        assert_eq!(gate.admit(code, addr, true, now), pb::Result::Accepted);

        let mut gate = Gate::service(CodeMode::Either, Some(second));
        let temporary = gate.temporary().unwrap().to_owned();
        assert_eq!(
            gate.admit(&temporary, addr, true, now),
            pb::Result::Accepted
        );
        assert_ne!(gate.temporary().unwrap(), temporary);
        gate.release();
        assert_eq!(gate.admit(code, addr, true, now), pb::Result::Accepted);

        let mut gate = Gate::service(CodeMode::Temporary, None);
        let temporary = gate.temporary().unwrap().to_owned();
        assert_eq!(
            gate.admit(&temporary, addr, true, now),
            pb::Result::Accepted
        );
    }
}
