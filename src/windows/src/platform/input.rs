use std::{collections::HashSet, fmt};

use anyhow::{Result, ensure};
use windows::Win32::{
    Foundation::{GetLastError, RECT, SetLastError, WIN32_ERROR},
    Graphics::Gdi::{GetMonitorInfoW, MONITOR_DEFAULTTOPRIMARY, MONITORINFO, MonitorFromPoint},
    UI::{
        Input::KeyboardAndMouse::*,
        WindowsAndMessaging::{
            GetSystemMetrics, SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN,
            SM_YVIRTUALSCREEN,
        },
    },
};

use crate::wire::{
    newer,
    pb::{self, input::Event},
};

pub fn primary_display() -> Result<RECT> {
    unsafe {
        let monitor = MonitorFromPoint(Default::default(), MONITOR_DEFAULTTOPRIMARY);
        let mut info = MONITORINFO {
            cbSize: size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        GetMonitorInfoW(monitor, &mut info).ok()?;
        Ok(info.rcMonitor)
    }
}

pub struct Injector {
    display: RECT,
    sequence: Option<u32>,
    keys: HashSet<u32>,
    buttons: HashSet<u32>,
    scroll: [i64; 2],
}

impl Injector {
    pub fn new(display: RECT) -> Self {
        Self {
            display,
            sequence: None,
            keys: HashSet::new(),
            buttons: HashSet::new(),
            scroll: [0; 2],
        }
    }

    pub fn pointer(&mut self, pointer: pb::Pointer) -> Result<bool> {
        if self
            .sequence
            .is_some_and(|seq| !newer(pointer.sequence, seq))
        {
            return Ok(false);
        }
        emit(&[self.location(pointer)])?;
        self.sequence = Some(pointer.sequence);
        Ok(true)
    }

    fn location(&self, pointer: pb::Pointer) -> INPUT {
        unsafe {
            let coordinate = |value: u32, low: i32, high: i32, origin, extent: i32| {
                let pixel = i64::from(low) + i64::from(high - low - 1) * i64::from(value) / 65535;
                (((pixel - i64::from(origin)) * 65536 + 32768) / i64::from(extent.max(1)))
                    .clamp(0, 65535) as i32
            };
            mouse(
                MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
                0,
                coordinate(
                    pointer.x,
                    self.display.left,
                    self.display.right,
                    GetSystemMetrics(SM_XVIRTUALSCREEN),
                    GetSystemMetrics(SM_CXVIRTUALSCREEN),
                ),
                coordinate(
                    pointer.y,
                    self.display.top,
                    self.display.bottom,
                    GetSystemMetrics(SM_YVIRTUALSCREEN),
                    GetSystemMetrics(SM_CYVIRTUALSCREEN),
                ),
            )
        }
    }

    pub fn receive(&mut self, input: pb::Input, text_enabled: bool) -> Result<bool> {
        let Some(event) = input.event else {
            anyhow::bail!("空输入事件")
        };
        match event {
            Event::Key(value) => {
                ensure!(
                    value.usage <= u16::MAX.into() && value.down.is_some(),
                    "无效按键事件"
                );
                let down = value.down == Some(true);
                let Some(event) = key(value.usage, down) else {
                    return Ok(false);
                };
                emit(&[event])?;
                if down {
                    self.keys.insert(value.usage);
                } else {
                    self.keys.remove(&value.usage);
                }
            }
            Event::Button(value) => {
                ensure!(
                    value.button <= 2 && value.down.is_some() && value.clicks.unwrap_or(1) <= 255,
                    "无效鼠标按键事件"
                );
                let pointer = checked_pointer(value.pointer)?;
                let down = value.down == Some(true);
                emit(&[self.location(pointer), button(value.button, down)])?;
                self.note_pointer(pointer.sequence);
                if down {
                    self.buttons.insert(value.button);
                } else {
                    self.buttons.remove(&value.button);
                }
            }
            Event::Scroll(value) => {
                ensure!(
                    i16::try_from(value.dx).is_ok() && i16::try_from(value.dy).is_ok(),
                    "无效滚动事件"
                );
                let pointer = checked_pointer(value.pointer)?;
                let mut events = vec![self.location(pointer)];
                let mut scroll = self.scroll;
                for (index, (delta, flag)) in [
                    (value.dx, MOUSEEVENTF_HWHEEL),
                    (value.dy, MOUSEEVENTF_WHEEL),
                ]
                .into_iter()
                .enumerate()
                {
                    scroll[index] += i64::from(delta) * 3;
                    let wheel = scroll[index] / 120 * 120;
                    scroll[index] %= 120;
                    if wheel != 0 {
                        events.push(mouse(flag, wheel as i32, 0, 0));
                    }
                }
                emit(&events)?;
                self.scroll = scroll;
                self.note_pointer(pointer.sequence);
            }
            Event::ReleaseAll(_) => return self.release_all(),
            Event::Text(text) => {
                ensure!(
                    text_enabled && (1..=900).contains(&text.len()),
                    "无效文本输入"
                );
                let mut events = Vec::with_capacity(text.len() * 2);
                for unit in text.replace("\r\n", "\n").encode_utf16() {
                    let (scan, flags) = match unit {
                        9 => (0x0f, KEYEVENTF_SCANCODE),
                        10 | 13 => (0x1c, KEYEVENTF_SCANCODE),
                        _ => (unit, KEYEVENTF_UNICODE),
                    };
                    events.extend([
                        keyboard(scan, flags),
                        keyboard(scan, flags | KEYEVENTF_KEYUP),
                    ]);
                }
                emit(&events)?;
            }
        }
        Ok(true)
    }

    fn note_pointer(&mut self, sequence: u32) {
        if self
            .sequence
            .is_none_or(|previous| newer(sequence, previous))
        {
            self.sequence = Some(sequence);
        }
    }

    pub fn release_all(&mut self) -> Result<bool> {
        let events: Vec<_> = self
            .keys
            .iter()
            .copied()
            .filter_map(|usage| key(usage, false))
            .chain(self.buttons.iter().map(|&usage| button(usage, false)))
            .collect();
        emit(&events)?;
        self.keys.clear();
        self.buttons.clear();
        self.scroll = [0; 2];
        Ok(!events.is_empty())
    }
}

impl Drop for Injector {
    fn drop(&mut self) {
        let _ = self.release_all();
    }
}

fn checked_pointer(value: Option<pb::Pointer>) -> Result<pb::Pointer> {
    let pointer = value.ok_or_else(|| anyhow::anyhow!("缺少指针坐标"))?;
    ensure!(pointer.x <= 65535 && pointer.y <= 65535, "指针坐标超出范围");
    Ok(pointer)
}

#[derive(Debug)]
pub struct InjectionError {
    sent: u32,
    expected: usize,
    last_error: WIN32_ERROR,
}

impl fmt::Display for InjectionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "Windows 只接收了 {}/{} 个键鼠事件（错误码 {}）",
            self.sent, self.expected, self.last_error.0
        )
    }
}

impl std::error::Error for InjectionError {}

fn emit(events: &[INPUT]) -> Result<()> {
    if events.is_empty() {
        return Ok(());
    }
    unsafe {
        SetLastError(WIN32_ERROR(0));
        let sent = SendInput(events, size_of::<INPUT>() as i32);
        if sent as usize != events.len() {
            return Err(InjectionError {
                sent,
                expected: events.len(),
                last_error: GetLastError(),
            }
            .into());
        }
    }
    Ok(())
}

fn mouse(flags: MOUSE_EVENT_FLAGS, data: i32, dx: i32, dy: i32) -> INPUT {
    INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dx,
                dy,
                mouseData: data as u32,
                dwFlags: flags,
                ..Default::default()
            },
        },
    }
}

fn button(value: u32, down: bool) -> INPUT {
    let flag = match (value, down) {
        (0, true) => MOUSEEVENTF_LEFTDOWN,
        (0, false) => MOUSEEVENTF_LEFTUP,
        (1, true) => MOUSEEVENTF_RIGHTDOWN,
        (1, false) => MOUSEEVENTF_RIGHTUP,
        (_, true) => MOUSEEVENTF_MIDDLEDOWN,
        (_, false) => MOUSEEVENTF_MIDDLEUP,
    };
    mouse(flag, 0, 0, 0)
}

fn keyboard(scan: u16, flags: KEYBD_EVENT_FLAGS) -> INPUT {
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wScan: scan,
                dwFlags: flags,
                ..Default::default()
            },
        },
    }
}

// USB HID uses physical key positions, as do these Set 1 scan codes.
const LETTERS: [u16; 26] = [
    0x1e, 0x30, 0x2e, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, 0x32, 0x31, 0x18, 0x19,
    0x10, 0x13, 0x1f, 0x14, 0x16, 0x2f, 0x11, 0x2d, 0x15, 0x2c,
];
const KEYS: [u16; 62] = [
    0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, // 1–0
    0x1c, 0x01, 0x0e, 0x0f, 0x39, 0x0c, 0x0d, 0x1a, 0x1b, 0x2b, 0x2b, 0x27, 0x28, 0x29, 0x33, 0x34,
    0x35, 0x3a, 0x3b, 0x3c, 0x3d, 0x3e, 0x3f, 0x40, 0x41, 0x42, 0x43, 0x44, 0x57,
    0x58, // F1–F12
    0xe037, 0x46, 0, 0xe052, 0xe047, 0xe049, 0xe053, 0xe04f, 0xe051, 0xe04d, 0xe04b, 0xe050,
    0xe048, 0x45, 0xe035, 0x37, 0x4a, 0x4e, 0xe01c, 0x4f, 0x50, 0x51,
];

fn key(usage: u32, down: bool) -> Option<INPUT> {
    let scan = match usage {
        4..=29 => LETTERS[(usage - 4) as usize],
        30..=91 => KEYS[(usage - 30) as usize],
        92..=99 => [0x4b, 0x4c, 0x4d, 0x47, 0x48, 0x49, 0x52, 0x53][(usage - 92) as usize],
        100 => 0x56,
        101 => 0xe05d,
        104..=115 => [
            0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x6b, 0x6c, 0x6d, 0x6e, 0x76,
        ][(usage - 104) as usize],
        224..=231 => {
            [0x1d, 0x2a, 0x38, 0xe05b, 0xe01d, 0x36, 0xe038, 0xe05c][(usage - 224) as usize]
        }
        _ => return None,
    };
    if usage == 72 {
        return Some(INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: VK_PAUSE,
                    dwFlags: if down {
                        KEYBD_EVENT_FLAGS(0)
                    } else {
                        KEYEVENTF_KEYUP
                    },
                    ..Default::default()
                },
            },
        });
    }
    let mut flags = KEYEVENTF_SCANCODE;
    if scan > 0xff {
        flags |= KEYEVENTF_EXTENDEDKEY;
    }
    if !down {
        flags |= KEYEVENTF_KEYUP;
    }
    Some(keyboard(scan & 0xff, flags))
}
