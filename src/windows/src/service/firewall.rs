use std::path::Path;

use anyhow::{Context, Result, bail};
use windows::{
    Win32::{
        Foundation::{VARIANT_FALSE, VARIANT_TRUE},
        NetworkManagement::WindowsFirewall::*,
        System::Com::{
            CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx,
            CoUninitialize,
        },
    },
    core::BSTR,
};

const RULE_NAME: &str = "KRDeskHost Remote Access (UDP)";

pub(super) fn sync(executable: &Path, port: Option<u16>) -> Result<()> {
    let _apartment = Apartment::start()?;
    unsafe {
        let policy: INetFwPolicy2 = CoCreateInstance(&NetFwPolicy2, None, CLSCTX_INPROC_SERVER)
            .context("无法读取 Windows 防火墙策略")?;
        let rules = policy.Rules()?;
        let name = BSTR::from(RULE_NAME);
        let Some(port) = port else {
            return Ok(rules.Remove(&name)?);
        };
        let rule = access_rule(executable, port)?;
        rules.Remove(&name)?;
        rules.Add(&rule)?;
        match policy.LocalPolicyModifyState()? {
            NET_FW_MODIFY_STATE_GP_OVERRIDE => bail!("Windows 组策略可能覆盖本机入站规则"),
            NET_FW_MODIFY_STATE_INBOUND_BLOCKED => bail!("当前 Windows 防火墙策略阻止入站规则生效"),
            _ => Ok(()),
        }
    }
}

fn access_rule(executable: &Path, port: u16) -> Result<INetFwRule> {
    let path = executable.to_str().context("Windows 服务程序路径无效")?;
    unsafe {
        let rule: INetFwRule = CoCreateInstance(&NetFwRule, None, CLSCTX_INPROC_SERVER)?;
        rule.SetName(&BSTR::from(RULE_NAME))?;
        rule.SetApplicationName(&BSTR::from(path))?;
        rule.SetProtocol(NET_FW_IP_PROTOCOL_UDP.0)?;
        rule.SetLocalPorts(&BSTR::from(port.to_string()))?;
        rule.SetDirection(NET_FW_RULE_DIR_IN)?;
        rule.SetAction(NET_FW_ACTION_ALLOW)?;
        rule.SetProfiles(NET_FW_PROFILE2_ALL.0)?;
        rule.SetEdgeTraversal(VARIANT_FALSE)?;
        rule.SetEnabled(VARIANT_TRUE)?;
        Ok(rule)
    }
}

struct Apartment;

impl Apartment {
    fn start() -> Result<Self> {
        unsafe {
            CoInitializeEx(None, COINIT_MULTITHREADED).ok()?;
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

    #[test]
    fn inbound_rule_targets_the_installed_application_and_selected_udp_port() -> Result<()> {
        let _apartment = Apartment::start()?;
        let path = r"C:\Program Files\KRDeskHost\krdesk.exe";
        let rule = access_rule(Path::new(path), 47932)?;
        unsafe {
            assert_eq!(rule.Name()?.to_string(), RULE_NAME);
            assert_eq!(rule.ApplicationName()?.to_string(), path);
            assert_eq!(rule.Protocol()?, NET_FW_IP_PROTOCOL_UDP.0);
            assert_eq!(rule.LocalPorts()?.to_string(), "47932");
            assert_eq!(rule.Direction()?, NET_FW_RULE_DIR_IN);
            assert_eq!(rule.Action()?, NET_FW_ACTION_ALLOW);
            assert_eq!(rule.Enabled()?, VARIANT_TRUE);
            assert_eq!(rule.EdgeTraversal()?, VARIANT_FALSE);
        }
        Ok(())
    }
}
