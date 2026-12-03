use anyhow::{Result, ensure};
use raw_window_handle::{HasWindowHandle, RawWindowHandle};
use tokio::sync::mpsc;
use windows::{
    Win32::{
        Foundation::{HWND, LPARAM, LRESULT, POINT, WPARAM},
        UI::{Shell::*, WindowsAndMessaging::*},
    },
    core::{PCWSTR, w},
};

const MESSAGE: u32 = WM_APP + 91;
const SUBCLASS: usize = 7021;

#[derive(Clone, Copy)]
pub enum Action {
    Show,
    ToggleHost,
    Disconnect,
    Quit,
}

pub struct Tray {
    hwnd: HWND,
    context: Box<Callback>,
}

// Keep the callback state reachable until the subclass is detached, including
// when Explorer recreates the notification area while the window is hidden.

struct Callback {
    actions: mpsc::UnboundedSender<Action>,
    taskbar_created: u32,
    icon: NOTIFYICONDATAW,
    listening: bool,
    connected: bool,
}

impl Tray {
    pub fn new(window: &gpui::Window, actions: mpsc::UnboundedSender<Action>) -> Result<Self> {
        let raw = HasWindowHandle::window_handle(window)
            .map_err(|error| anyhow::anyhow!("无法读取 Windows 窗口句柄: {error:?}"))?;
        let RawWindowHandle::Win32(handle) = raw.as_raw() else {
            anyhow::bail!("找不到 Windows 窗口句柄")
        };
        let hwnd = HWND(handle.hwnd.get() as _);
        let mut context = Box::new(Callback {
            actions,
            taskbar_created: unsafe { RegisterWindowMessageW(w!("TaskbarCreated")) },
            icon: NOTIFYICONDATAW {
                cbSize: size_of::<NOTIFYICONDATAW>() as u32,
                hWnd: hwnd,
                uID: 1,
                uFlags: NIF_MESSAGE | NIF_ICON | NIF_TIP,
                uCallbackMessage: MESSAGE,
                hIcon: unsafe { LoadIconW(None, IDI_APPLICATION)? },
                ..Default::default()
            },
            listening: false,
            connected: false,
        });
        context.set_status(false, false);
        unsafe {
            ensure!(
                SetWindowSubclass(
                    hwnd,
                    Some(window_proc),
                    SUBCLASS,
                    (&mut *context as *mut Callback) as usize
                )
                .as_bool(),
                "无法注册系统托盘回调"
            );
            if !Shell_NotifyIconW(NIM_ADD, &context.icon).as_bool() {
                let _ = RemoveWindowSubclass(hwnd, Some(window_proc), SUBCLASS);
                anyhow::bail!("无法添加系统托盘图标");
            }
        }
        Ok(Self { hwnd, context })
    }

    pub fn update(&mut self, listening: bool, connected: bool) {
        self.context.set_status(listening, connected);
        unsafe {
            let _ = Shell_NotifyIconW(NIM_MODIFY, &self.context.icon);
        }
    }

    pub fn hide(&self) {
        unsafe {
            let _ = ShowWindow(self.hwnd, SW_HIDE);
        }
    }

    pub fn show(&self) {
        unsafe {
            let _ = ShowWindow(self.hwnd, SW_RESTORE);
            let _ = SetForegroundWindow(self.hwnd);
        }
    }
}

impl Callback {
    fn set_status(&mut self, listening: bool, connected: bool) {
        self.listening = listening;
        self.connected = connected;
        let tip = if connected {
            "krdesk · 远程会话进行中"
        } else if listening {
            "krdesk · 等待远程连接"
        } else {
            "krdesk · 接入已关闭"
        };
        self.icon.szTip.fill(0);
        for (slot, unit) in self.icon.szTip.iter_mut().zip(tip.encode_utf16()) {
            *slot = unit;
        }
    }
}

impl Drop for Tray {
    fn drop(&mut self) {
        unsafe {
            let _ = Shell_NotifyIconW(NIM_DELETE, &self.context.icon);
            let _ = RemoveWindowSubclass(self.hwnd, Some(window_proc), SUBCLASS);
        }
    }
}

unsafe extern "system" fn window_proc(
    hwnd: HWND,
    message: u32,
    wparam: WPARAM,
    lparam: LPARAM,
    _: usize,
    context: usize,
) -> LRESULT {
    let callback = unsafe { &*(context as *const Callback) };
    if message == MESSAGE {
        let action = match lparam.0 as u32 {
            WM_LBUTTONUP | WM_LBUTTONDBLCLK => Some(Action::Show),
            WM_RBUTTONUP | WM_CONTEXTMENU => {
                // The menu runs a nested Windows message loop. Copy the values it needs first.
                let actions = callback.actions.clone();
                let (listening, connected) = (callback.listening, callback.connected);
                if let Some(action) = menu(hwnd, listening, connected) {
                    let _ = actions.send(action);
                }
                return LRESULT(0);
            }
            _ => None,
        };
        if let Some(action) = action {
            let _ = callback.actions.send(action);
        }
        return LRESULT(0);
    }
    if message != 0 && message == callback.taskbar_created {
        unsafe {
            let _ = Shell_NotifyIconW(NIM_ADD, &callback.icon);
        }
    }
    if message == WM_NCDESTROY {
        unsafe {
            let _ = Shell_NotifyIconW(NIM_DELETE, &callback.icon);
            let _ = RemoveWindowSubclass(hwnd, Some(window_proc), SUBCLASS);
        }
    }
    unsafe { DefSubclassProc(hwnd, message, wparam, lparam) }
}

fn menu(hwnd: HWND, listening: bool, connected: bool) -> Option<Action> {
    unsafe {
        let mut point = POINT::default();
        GetCursorPos(&mut point).ok()?;
        let menu = CreatePopupMenu().ok()?;
        let _ = AppendMenuW(menu, MF_STRING, 1, w!("打开 krdesk"));
        let _ = AppendMenuW(
            menu,
            MF_STRING,
            2,
            if listening {
                w!("关闭接入")
            } else {
                w!("开启接入")
            },
        );
        let _ = AppendMenuW(
            menu,
            if connected {
                MF_STRING
            } else {
                MF_STRING | MF_GRAYED
            },
            3,
            w!("断开当前会话"),
        );
        let _ = AppendMenuW(menu, MF_SEPARATOR, 0, PCWSTR::null());
        let _ = AppendMenuW(menu, MF_STRING, 4, w!("退出"));
        let _ = SetForegroundWindow(hwnd);
        let selected = TrackPopupMenu(
            menu,
            TPM_RETURNCMD | TPM_RIGHTBUTTON,
            point.x,
            point.y,
            None,
            hwnd,
            None,
        )
        .0;
        let _ = DestroyMenu(menu);
        let _ = PostMessageW(Some(hwnd), WM_NULL, WPARAM(0), LPARAM(0));
        match selected {
            1 => Some(Action::Show),
            2 => Some(Action::ToggleHost),
            3 => Some(Action::Disconnect),
            4 => Some(Action::Quit),
            _ => None,
        }
    }
}
