use anyhow::{Result, ensure};
use windows::Win32::{
    Foundation::{HANDLE, RECT},
    System::{StationsAndDesktops::*, Threading::GetCurrentThreadId},
};

use super::input;

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Scope {
    User,
    Console,
}

pub struct Desktop {
    handle: HDESK,
    name: Name,
    input_error: Option<String>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Name {
    Default,
    Winlogon,
}

impl Desktop {
    pub fn open(scope: Scope) -> Result<Self> {
        Self::open_with_access(scope, DESKTOP_ACCESS_FLAGS(0))
    }

    pub fn open_for_capture(scope: Scope) -> Result<Self> {
        if scope == Scope::Console {
            // SendInput on an explicitly attached desktop requires playback access.
            return Self::open_with_access(scope, DESKTOP_JOURNALPLAYBACK).or_else(|error| {
                let mut desktop = Self::open(scope)?;
                desktop.input_error = Some(format!("无法取得 Windows 桌面键鼠权限 · {error:#}"));
                Ok(desktop)
            });
        }
        Self::open(scope)
    }

    fn open_with_access(scope: Scope, extra: DESKTOP_ACCESS_FLAGS) -> Result<Self> {
        let access = if scope == Scope::Console {
            DESKTOP_ACCESS_FLAGS(
                DESKTOP_READOBJECTS.0 | DESKTOP_WRITEOBJECTS.0 | DESKTOP_CREATEWINDOW.0 | extra.0,
            )
        } else {
            DESKTOP_READOBJECTS
        };
        let handle = unsafe { OpenInputDesktop(DESKTOP_CONTROL_FLAGS(0), false, access)? };
        let mut desktop = Self {
            handle,
            name: Name::Default,
            input_error: None,
        };
        desktop.name = desktop_name(handle)?;
        ensure!(
            scope == Scope::Console || desktop.name == Name::Default,
            "当前 Windows 桌面不可用"
        );
        Ok(desktop)
    }

    pub fn input_error(&self) -> Option<&str> {
        self.input_error.as_deref()
    }

    pub fn secure(&self) -> bool {
        self.name == Name::Winlogon
    }

    pub fn same(&self, other: &Self) -> bool {
        self.name == other.name
    }

    pub fn attach(&self) -> Result<Attachment<'_>> {
        unsafe {
            let previous = GetThreadDesktop(GetCurrentThreadId())?;
            SetThreadDesktop(self.handle)?;
            Ok(Attachment {
                previous,
                _desktop: self,
            })
        }
    }
}

impl Drop for Desktop {
    fn drop(&mut self) {
        unsafe {
            let _ = CloseDesktop(self.handle);
        }
    }
}

fn desktop_name(handle: HDESK) -> Result<Name> {
    let name = object_name(HANDLE(handle.0))?;
    if name.eq_ignore_ascii_case("Default") {
        return Ok(Name::Default);
    }
    if name.eq_ignore_ascii_case("Winlogon") {
        return Ok(Name::Winlogon);
    }
    anyhow::bail!("当前 Windows 桌面不在远程接入范围内")
}

pub fn is_interactive() -> Result<bool> {
    let station = unsafe { GetProcessWindowStation()? };
    Ok(object_name(HANDLE(station.0))?.eq_ignore_ascii_case("WinSta0"))
}

fn object_name(handle: HANDLE) -> Result<String> {
    let mut name = [0u16; 128];
    unsafe {
        GetUserObjectInformationW(
            handle,
            UOI_NAME,
            Some(name.as_mut_ptr().cast()),
            size_of_val(&name) as u32,
            None,
        )?;
    }
    let length = name
        .iter()
        .position(|&unit| unit == 0)
        .unwrap_or(name.len());
    Ok(String::from_utf16_lossy(&name[..length]))
}

pub struct Attachment<'a> {
    previous: HDESK,
    _desktop: &'a Desktop,
}

impl Drop for Attachment<'_> {
    fn drop(&mut self) {
        unsafe {
            let _ = SetThreadDesktop(self.previous);
        }
    }
}

pub fn available(scope: Scope) -> bool {
    Desktop::open(scope).is_ok()
}

pub fn display() -> Result<RECT> {
    input::primary_display()
}
