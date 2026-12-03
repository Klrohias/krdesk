use std::{
    ffi::OsStr,
    fs,
    io::{self, Write},
    os::windows::fs::{MetadataExt, OpenOptionsExt},
    path::Path,
    time::{Duration, Instant},
};

use anyhow::{Context, Result, bail, ensure};
use windows::{
    Win32::{
        Foundation::{
            ERROR_ALREADY_EXISTS, ERROR_SERVICE_DOES_NOT_EXIST, ERROR_SERVICE_NOT_ACTIVE, HLOCAL,
            LocalFree,
        },
        Security::{Authorization::*, *},
        Storage::FileSystem::{CreateDirectoryW, FILE_ATTRIBUTE_REPARSE_POINT},
        System::Services::*,
    },
    core::{BOOL, PCWSTR, PWSTR, w},
};

use super::{CONFIG, Config, Profile, SERVICE, management::Action, root, wide};
use crate::transport::Identity;

const DIRECTORY_ACL: PCWSTR = w!("O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)");
const FILE_ACL: PCWSTR = w!("O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)");
const PUBLIC_KEY: &str = r"SOFTWARE\KlroTech\KRDeskHost";

pub struct SecurityDescriptor(PSECURITY_DESCRIPTOR);

impl SecurityDescriptor {
    pub fn new(sddl: PCWSTR) -> Result<Self> {
        let mut descriptor = PSECURITY_DESCRIPTOR::default();
        unsafe {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl, 1, &mut descriptor, None)?;
        }
        Ok(Self(descriptor))
    }

    pub fn attributes(&self) -> SECURITY_ATTRIBUTES {
        SECURITY_ATTRIBUTES {
            nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: self.0.0,
            bInheritHandle: BOOL(0),
        }
    }

    fn sddl(&self) -> Result<String> {
        unsafe {
            let mut text = PWSTR::null();
            ConvertSecurityDescriptorToStringSecurityDescriptorW(
                self.0,
                1,
                DACL_SECURITY_INFORMATION,
                &mut text,
                None,
            )?;
            let result = text.to_string();
            let _ = LocalFree(Some(HLOCAL(text.0.cast())));
            Ok(result?)
        }
    }
}

impl Drop for SecurityDescriptor {
    fn drop(&mut self) {
        unsafe {
            let _ = LocalFree(Some(HLOCAL(self.0.0)));
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Registration {
    Missing,
    Stopped,
    Running(u32),
}

struct ServiceHandle(SC_HANDLE);

impl Drop for ServiceHandle {
    fn drop(&mut self) {
        unsafe {
            let _ = CloseServiceHandle(self.0);
        }
    }
}

fn manager(access: u32) -> Result<ServiceHandle> {
    Ok(ServiceHandle(unsafe {
        OpenSCManagerW(PCWSTR::null(), PCWSTR::null(), SC_MANAGER_CONNECT | access)?
    }))
}

fn open(manager: &ServiceHandle, flags: u32) -> Result<Option<ServiceHandle>> {
    match unsafe { OpenServiceW(manager.0, SERVICE, flags) } {
        Ok(handle) => Ok(Some(ServiceHandle(handle))),
        Err(error) if error.code() == ERROR_SERVICE_DOES_NOT_EXIST.to_hresult() => Ok(None),
        Err(error) => Err(error.into()),
    }
}

pub fn registration() -> Result<Registration> {
    let manager = manager(0)?;
    let Some(service) = open(&manager, SERVICE_QUERY_STATUS)? else {
        return Ok(Registration::Missing);
    };
    let mut status = SERVICE_STATUS_PROCESS::default();
    unsafe {
        QueryServiceStatusEx(
            service.0,
            SC_STATUS_PROCESS_INFO,
            Some(std::slice::from_raw_parts_mut(
                (&mut status as *mut SERVICE_STATUS_PROCESS).cast(),
                size_of::<SERVICE_STATUS_PROCESS>(),
            )),
            &mut 0,
        )?;
    }
    if status.dwCurrentState == SERVICE_RUNNING {
        Ok(Registration::Running(status.dwProcessId))
    } else {
        Ok(Registration::Stopped)
    }
}

pub(super) fn service_process() -> Result<u32> {
    match registration()? {
        Registration::Running(process) => Ok(process),
        _ => bail!("Windows 服务尚未运行"),
    }
}

fn service_status(service: &ServiceHandle) -> Result<SERVICE_STATUS> {
    let mut status = SERVICE_STATUS::default();
    unsafe {
        QueryServiceStatus(service.0, &mut status)?;
    }
    Ok(status)
}

fn wait_state(service: &ServiceHandle, state: SERVICE_STATUS_CURRENT_STATE) -> Result<()> {
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(20) {
        let status = service_status(service)?;
        if status.dwCurrentState == state {
            return Ok(());
        }
        ensure!(
            state != SERVICE_RUNNING || status.dwCurrentState != SERVICE_STOPPED,
            "Windows 服务启动失败（{} / {}）",
            status.dwWin32ExitCode,
            status.dwServiceSpecificExitCode
        );
        std::thread::sleep(Duration::from_millis(150));
    }
    bail!("等待 Windows 服务状态超时")
}

fn stop(service: &ServiceHandle) -> Result<()> {
    let mut status = service_status(service)?;
    if status.dwCurrentState == SERVICE_STOPPED {
        return Ok(());
    }
    if status.dwCurrentState == SERVICE_START_PENDING {
        wait_state(service, SERVICE_RUNNING)?;
        status = service_status(service)?;
    }
    if status.dwCurrentState != SERVICE_STOP_PENDING {
        if let Err(error) = unsafe { ControlService(service.0, SERVICE_CONTROL_STOP, &mut status) }
            && error.code() != ERROR_SERVICE_NOT_ACTIVE.to_hresult()
        {
            return Err(error.into());
        }
    }
    wait_state(service, SERVICE_STOPPED)
}

fn set_auto_start(service: &ServiceHandle, enabled: bool) -> Result<()> {
    let null = PCWSTR::null();
    unsafe {
        ChangeServiceConfigW(
            service.0,
            ENUM_SERVICE_TYPE(SERVICE_NO_CHANGE),
            if enabled {
                SERVICE_AUTO_START
            } else {
                SERVICE_DEMAND_START
            },
            SERVICE_ERROR(SERVICE_NO_CHANGE),
            null,
            null,
            None,
            null,
            null,
            null,
            null,
        )?;
    }
    Ok(())
}

fn start(service: &ServiceHandle) -> Result<()> {
    let state = service_status(service)?.dwCurrentState;
    if state == SERVICE_RUNNING {
        return Ok(());
    }
    if state == SERVICE_STOP_PENDING {
        wait_state(service, SERVICE_STOPPED)?;
    }
    if state != SERVICE_START_PENDING {
        unsafe {
            StartServiceW(service.0, None)?;
        }
    }
    wait_state(service, SERVICE_RUNNING)
}

fn image_command(root: &Path) -> String {
    format!(
        "\"{}\" --windows-service",
        root.join("krdesk.exe").display()
    )
}

fn verify_service(service: &ServiceHandle, root: &Path) -> Result<()> {
    let mut length = 0;
    unsafe {
        let _ = QueryServiceConfigW(service.0, None, 0, &mut length);
    }
    ensure!(
        (size_of::<QUERY_SERVICE_CONFIGW>() as u32..=65536).contains(&length),
        "无法读取 Windows 服务注册信息"
    );
    let mut data = vec![0usize; (length as usize).div_ceil(size_of::<usize>())];
    let config = data.as_mut_ptr().cast::<QUERY_SERVICE_CONFIGW>();
    unsafe {
        QueryServiceConfigW(service.0, Some(config), length, &mut length)?;
        ensure!(
            (*config).lpBinaryPathName.to_string()? == image_command(root)
                && (*config)
                    .lpServiceStartName
                    .to_string()?
                    .eq_ignore_ascii_case("LocalSystem"),
            "现有 Windows 服务注册与 krdesk 不匹配"
        );
    }
    Ok(())
}

pub(super) fn protected_directory(root: &Path) -> Result<()> {
    verify_directory(root)?;
    let file_security = SecurityDescriptor::new(FILE_ACL)?;
    for name in [CONFIG, "krdesk.exe", "host-p256.pk8"] {
        let path = root.join(name);
        verify_file(&path, &file_security).with_context(|| format!("无法验证服务文件 {name}"))?;
    }
    Ok(())
}

fn prepare_directory(root: &Path) -> Result<()> {
    let security = SecurityDescriptor::new(DIRECTORY_ACL)?;
    let path = wide(root.as_os_str());
    match unsafe { CreateDirectoryW(PCWSTR(path.as_ptr()), Some(&security.attributes())) } {
        Ok(()) => {}
        Err(error) if error.code() == ERROR_ALREADY_EXISTS.to_hresult() => {}
        Err(error) => return Err(error.into()),
    }
    verify_directory(root)
}

fn verify_directory(root: &Path) -> Result<()> {
    let meta = fs::symlink_metadata(root)?;
    ensure!(
        meta.is_dir() && meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT.0 == 0,
        "服务目录指向重解析点或普通文件"
    );
    verify_acl(root, &SecurityDescriptor::new(DIRECTORY_ACL)?)
}

fn verify_file(path: &Path, expected: &SecurityDescriptor) -> Result<()> {
    let info = fs::symlink_metadata(path)?;
    ensure!(
        info.is_file() && info.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT.0 == 0,
        "服务文件路径无效"
    );
    verify_acl(path, expected)
}

fn verify_acl(path: &Path, expected: &SecurityDescriptor) -> Result<()> {
    let path = wide(path.as_os_str());
    let mut owner = PSID::default();
    let mut descriptor = PSECURITY_DESCRIPTOR::default();
    unsafe {
        GetNamedSecurityInfoW(
            PCWSTR(path.as_ptr()),
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            Some(&mut owner),
            None,
            None,
            None,
            &mut descriptor,
        )
        .ok()?;
        let descriptor = SecurityDescriptor(descriptor);
        let actual = descriptor.sddl()?;
        let expected = expected.sddl()?;
        ensure!(
            (IsWellKnownSid(owner, WinBuiltinAdministratorsSid).as_bool()
                || IsWellKnownSid(owner, WinLocalSystemSid).as_bool())
                && equivalent_acl(&actual, &expected),
            "krdesk 服务文件或目录的权限不符合要求"
        );
    }
    Ok(())
}

fn equivalent_acl(actual: &str, expected: &str) -> bool {
    let Some((flags, entries)) = actual.split_once('(') else {
        return false;
    };
    let Some((_, expected_entries)) = expected.split_once('(') else {
        return false;
    };
    // Windows may record auto-inheritance flags even on a protected DACL.
    if !matches!(flags, "D:P" | "D:PAI" | "D:PAR" | "D:PARAI") {
        return false;
    }
    let mut entries: Vec<_> = entries.split('(').collect();
    let mut expected: Vec<_> = expected_entries.split('(').collect();
    entries.sort_unstable();
    expected.sort_unstable();
    entries == expected
}

fn protect_file(path: &Path) -> Result<()> {
    let security = SecurityDescriptor::new(FILE_ACL)?;
    let path = wide(path.as_os_str());
    unsafe {
        let mut owner = PSID::default();
        let mut acl = std::ptr::null_mut();
        let mut present = BOOL(0);
        let mut defaulted = BOOL(0);
        GetSecurityDescriptorOwner(security.0, &mut owner, &mut defaulted)?;
        GetSecurityDescriptorDacl(security.0, &mut present, &mut acl, &mut defaulted)?;
        SetNamedSecurityInfoW(
            PCWSTR(path.as_ptr()),
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION
                | DACL_SECURITY_INFORMATION
                | PROTECTED_DACL_SECURITY_INFORMATION,
            Some(owner),
            None,
            Some(acl),
            None,
        )
        .ok()?;
    }
    Ok(())
}

fn replace_executable(root: &Path) -> Result<()> {
    let source = std::env::current_exe()?.canonicalize()?;
    let target = root.join("krdesk.exe");
    if target.canonicalize().ok().as_ref() != Some(&source) {
        let mut binary = tempfile::NamedTempFile::new_in(root)?;
        io::copy(&mut fs::File::open(source)?, binary.as_file_mut())?;
        binary.as_file().sync_all()?;
        protect_file(binary.path())?;
        binary.persist(target)?;
    }
    Ok(())
}

pub(super) fn write_config(root: &Path, config: &Config) -> Result<()> {
    write_protected(root, CONFIG, &serde_json::to_vec(config)?)
}

pub(super) fn write_protected(root: &Path, name: &str, data: &[u8]) -> Result<()> {
    let mut file = tempfile::NamedTempFile::new_in(root)?;
    file.write_all(data)?;
    file.as_file().sync_all()?;
    protect_file(file.path())?;
    file.persist(root.join(name))?;
    Ok(())
}

fn provision(profile: Profile, identity: Vec<u8>, operator: String) -> Result<()> {
    ensure!(profile.port != 0, "Windows 服务 UDP 端口无效");
    ensure!((1..=512).contains(&identity.len()), "设备密钥长度无效");
    Identity::new(identity.clone()).context("设备密钥无效")?;
    let root = root()?;
    let manager = manager(SC_MANAGER_CREATE_SERVICE).context("无法打开 Windows 服务管理器")?;
    prepare_directory(&root).context("无法准备 krdesk 服务目录")?;
    let _lock = install_lock(&root)?;
    let existing = open(&manager, SERVICE_ALL_ACCESS).context("无法打开 krdesk 系统服务")?;
    if let Some(service) = &existing {
        verify_service(service, &root)?;
    }
    if let Some(service) = &existing {
        stop(service).context("无法停止当前 krdesk 服务")?;
    }
    replace_executable(&root).context("无法安装 krdesk 服务程序")?;
    write_protected(&root, "host-p256.pk8", &identity).context("无法保存服务设备密钥")?;
    let config = Config {
        profile,
        operator,
        enabled: false,
        cloud: None,
    };
    write_config(&root, &config).context("无法保存接入设置")?;
    protected_directory(&root)?;

    let command = wide(OsStr::new(&image_command(&root)));
    let null = PCWSTR::null();
    let service = match existing {
        Some(service) => service,
        None => ServiceHandle(
            unsafe {
                CreateServiceW(
                    manager.0,
                    SERVICE,
                    w!("krdesk Remote Desktop Host"),
                    SERVICE_ALL_ACCESS,
                    SERVICE_WIN32_OWN_PROCESS,
                    SERVICE_DEMAND_START,
                    SERVICE_ERROR_NORMAL,
                    PCWSTR(command.as_ptr()),
                    null,
                    None,
                    null,
                    null,
                    null,
                )
            }
            .context("无法注册 krdesk 系统服务")?,
        ),
    };
    start(&service).context("Windows 服务已安装，但启动失败")?;
    set_auto_start(&service, true).context("无法设置 Windows 服务自动启动")?;
    Ok(())
}

fn install_lock(root: &Path) -> Result<fs::File> {
    fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .share_mode(0)
        .open(root.join("install.lock"))
        .context("无法获得 krdesk 服务安装锁")
}

pub(super) fn manage(action: Action, operator: String) -> Result<()> {
    if let Action::Provision { profile, identity } = action {
        return provision(profile, identity, operator);
    }
    let root = root()?;
    let manager = manager(0)?;
    let Some(service) = open(&manager, SERVICE_ALL_ACCESS)? else {
        return Ok(());
    };
    verify_service(&service, &root)?;
    verify_directory(&root)?;
    let _lock = install_lock(&root)?;
    set_auto_start(&service, false)?;
    stop(&service)?;
    let firewall = super::firewall::sync(&root.join("krdesk.exe"), None)
        .context("无法移除 KRDesk 服务入站规则");
    if matches!(action, Action::Suspend) {
        return firewall;
    }
    unsafe {
        DeleteService(service.0)?;
    }
    if let Ok(public) = windows_registry::LOCAL_MACHINE
        .options()
        .write()
        .open(PUBLIC_KEY)
    {
        let _ = public.remove_value("Fingerprint");
        let _ = public.remove_value("Port");
        let _ = public.remove_value("Ready");
    }
    if let Err(error) = fs::remove_file(root.join(CONFIG))
        && error.kind() != io::ErrorKind::NotFound
    {
        return Err(error.into());
    }
    firewall
}
