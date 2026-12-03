use std::{mem::ManuallyDrop, ptr, slice};

use anyhow::{Context, Result, bail, ensure};
use bytes::{Buf, BufMut, Bytes, BytesMut};
use image::RgbaImage;
use windows::{
    Win32::{
        Foundation::{HMODULE, RECT},
        Graphics::{
            Direct3D::D3D_DRIVER_TYPE_UNKNOWN,
            Direct3D11::*,
            Dxgi::{Common::*, *},
            Gdi::{self, BITMAPINFO, BITMAPINFOHEADER, HBITMAP, HDC, HGDIOBJ},
        },
        Media::MediaFoundation::*,
        System::Com::{
            CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx,
            CoTaskMemFree, CoUninitialize,
        },
    },
    core::{GUID, Interface},
};
use yuv::{
    BufferStoreMut, YuvBiPlanarImage, YuvBiPlanarImageMut, YuvConversionMode, YuvRange,
    YuvStandardMatrix,
};

use crate::wire::{MAX_FRAME, pb};

pub struct MediaFoundation;

impl MediaFoundation {
    pub fn start() -> Result<Self> {
        unsafe {
            CoInitializeEx(None, COINIT_MULTITHREADED).ok()?;
            if let Err(error) = MFStartup(MF_VERSION, MFSTARTUP_FULL) {
                CoUninitialize();
                return Err(error.into());
            }
        }
        Ok(Self)
    }
}

impl Drop for MediaFoundation {
    fn drop(&mut self) {
        unsafe {
            let _ = MFShutdown();
            CoUninitialize();
        }
    }
}

pub struct Capture {
    backend: Backend,
    pub width: u32,
    pub height: u32,
}

enum Backend {
    Dxgi(Duplication),
    Gdi(DesktopBitmap),
}

impl Capture {
    #[cfg(test)]
    pub fn new(display: RECT) -> Result<Self> {
        Self::open_desktop_backend(display, false, false)
    }

    pub fn open_desktop_backend(display: RECT, secure: bool, prefer_bitmap: bool) -> Result<Self> {
        if secure && prefer_bitmap {
            return Self::bitmap(display);
        }
        match Duplication::new(display) {
            Ok(capture) => Ok(Self {
                width: capture.width,
                height: capture.height,
                backend: Backend::Dxgi(capture),
            }),
            Err(error) if secure => Self::bitmap(display)
                .with_context(|| format!("安全桌面 DXGI 采集不可用: {error:#}")),
            Err(error) => Err(error),
        }
    }

    fn bitmap(display: RECT) -> Result<Self> {
        let bitmap = DesktopBitmap::new(display)?;
        Ok(Self {
            width: bitmap.width,
            height: bitmap.height,
            backend: Backend::Gdi(bitmap),
        })
    }

    pub fn read(&mut self, nv12: &mut [u8]) -> Result<bool> {
        match &mut self.backend {
            Backend::Dxgi(capture) => capture.read(nv12),
            Backend::Gdi(capture) => capture.read(nv12),
        }
    }

    pub fn uses_bitmap(&self) -> bool {
        matches!(self.backend, Backend::Gdi(_))
    }
}

struct Duplication {
    desktop: IDXGIOutputDuplication,
    context: ID3D11DeviceContext,
    staging: ID3D11Texture2D,
    rotation: DXGI_MODE_ROTATION,
    source_width: u32,
    source_height: u32,
    rotated: Vec<u8>,
    pub width: u32,
    pub height: u32,
}

impl Duplication {
    pub fn new(display: RECT) -> Result<Self> {
        unsafe {
            let factory: IDXGIFactory1 = CreateDXGIFactory1()?;
            for adapter_index in 0.. {
                let adapter = match factory.EnumAdapters1(adapter_index) {
                    Ok(adapter) => adapter,
                    Err(error) if error.code() == DXGI_ERROR_NOT_FOUND => break,
                    Err(error) => return Err(error.into()),
                };
                for output_index in 0.. {
                    let output = match adapter.EnumOutputs(output_index) {
                        Ok(output) => output,
                        Err(error) if error.code() == DXGI_ERROR_NOT_FOUND => break,
                        Err(error) => return Err(error.into()),
                    };
                    let info = output.GetDesc()?;
                    if info.AttachedToDesktop.as_bool() && info.DesktopCoordinates == display {
                        return Self::open(&adapter, output.cast()?);
                    }
                }
            }
        }
        bail!("DXGI 未找到主显示器")
    }

    fn open(adapter: &IDXGIAdapter1, output: IDXGIOutput1) -> Result<Self> {
        unsafe {
            let mut device = None;
            let mut context = None;
            D3D11CreateDevice(
                adapter,
                D3D_DRIVER_TYPE_UNKNOWN,
                HMODULE::default(),
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                None,
                D3D11_SDK_VERSION,
                Some(&mut device),
                None,
                Some(&mut context),
            )?;
            let device = device.context("D3D11 设备未初始化")?;
            let context = context.context("D3D11 上下文未初始化")?;
            let desktop = output
                .DuplicateOutput(&device)
                .context("无法启动 DXGI 桌面复制")?;
            let desc = desktop.GetDesc();
            let source_width = desc.ModeDesc.Width;
            let source_height = desc.ModeDesc.Height;
            let rotated = matches!(
                desc.Rotation,
                DXGI_MODE_ROTATION_ROTATE90 | DXGI_MODE_ROTATION_ROTATE270
            );
            let (width, height) = if rotated {
                (source_height & !1, source_width & !1)
            } else {
                (source_width & !1, source_height & !1)
            };
            validate_size(width, height)?;
            let mut staging = None;
            device.CreateTexture2D(
                &D3D11_TEXTURE2D_DESC {
                    Width: source_width,
                    Height: source_height,
                    MipLevels: 1,
                    ArraySize: 1,
                    Format: DXGI_FORMAT_B8G8R8A8_UNORM,
                    SampleDesc: DXGI_SAMPLE_DESC {
                        Count: 1,
                        Quality: 0,
                    },
                    Usage: D3D11_USAGE_STAGING,
                    CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
                    ..Default::default()
                },
                None,
                Some(&mut staging),
            )?;
            let staging = staging.context("DXGI 暂存纹理未初始化")?;
            Ok(Self {
                desktop,
                context,
                staging,
                rotation: desc.Rotation,
                source_width,
                source_height,
                rotated: Vec::new(),
                width,
                height,
            })
        }
    }

    pub fn read(&mut self, nv12: &mut [u8]) -> Result<bool> {
        unsafe {
            let mut info = DXGI_OUTDUPL_FRAME_INFO::default();
            let mut resource = None;
            match self.desktop.AcquireNextFrame(0, &mut info, &mut resource) {
                Ok(()) => {}
                Err(error) if error.code() == DXGI_ERROR_WAIT_TIMEOUT => return Ok(false),
                Err(error) => return Err(error.into()),
            }
            let copied = (|| -> Result<bool> {
                if info.LastPresentTime == 0 {
                    return Ok(false);
                }
                let texture: ID3D11Texture2D = resource.context("DXGI 未返回桌面纹理")?.cast()?;
                let mut desc = D3D11_TEXTURE2D_DESC::default();
                texture.GetDesc(&mut desc);
                ensure!(
                    (desc.Width, desc.Height) == (self.source_width, self.source_height),
                    "显示分辨率已变化"
                );
                self.context.CopyResource(&self.staging, &texture);
                Ok(true)
            })();
            let released = self.desktop.ReleaseFrame();
            let copied = copied?;
            released?;
            if !copied {
                return Ok(false);
            }
            let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
            self.context
                .Map(&self.staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped))?;
            let raw = slice::from_raw_parts(
                mapped.pData.cast::<u8>(),
                mapped.RowPitch as usize * self.source_height as usize,
            );
            let converted = self.convert_capture(raw, mapped.RowPitch, nv12);
            self.context.Unmap(&self.staging, 0);
            converted?;
        }
        Ok(true)
    }

    fn convert_capture(&mut self, bgra: &[u8], stride: u32, nv12: &mut [u8]) -> Result<()> {
        let (bgra, stride) = if matches!(
            self.rotation,
            DXGI_MODE_ROTATION_IDENTITY | DXGI_MODE_ROTATION_UNSPECIFIED
        ) {
            (bgra, stride)
        } else {
            self.rotated
                .resize((self.width * self.height * 4) as usize, 0);
            for y in 0..self.height {
                for x in 0..self.width {
                    let (sx, sy) = match self.rotation {
                        DXGI_MODE_ROTATION_ROTATE90 => (y, self.source_height - 1 - x),
                        DXGI_MODE_ROTATION_ROTATE180 => {
                            (self.source_width - 1 - x, self.source_height - 1 - y)
                        }
                        _ => (self.source_width - 1 - y, x),
                    };
                    let from = (sy * stride + sx * 4) as usize;
                    let to = ((y * self.width + x) * 4) as usize;
                    self.rotated[to..to + 4].copy_from_slice(&bgra[from..from + 4]);
                }
            }
            (&self.rotated[..], self.width * 4)
        };
        convert_bgra(bgra, stride, self.width, self.height, nv12)
    }
}

fn convert_bgra(bgra: &[u8], stride: u32, width: u32, height: u32, nv12: &mut [u8]) -> Result<()> {
    let (y, uv) = nv12.split_at_mut((width * height) as usize);
    let mut target = YuvBiPlanarImageMut {
        y_plane: BufferStoreMut::Borrowed(y),
        y_stride: width,
        uv_plane: BufferStoreMut::Borrowed(uv),
        uv_stride: width,
        width,
        height,
    };
    yuv::bgra_to_yuv_nv12(
        &mut target,
        bgra,
        stride,
        YuvRange::Limited,
        YuvStandardMatrix::Bt709,
        YuvConversionMode::Balanced,
    )?;
    Ok(())
}

struct DesktopBitmap {
    display: RECT,
    screen: HDC,
    memory: HDC,
    bitmap: HBITMAP,
    previous: HGDIOBJ,
    pixels: *mut u8,
    width: u32,
    height: u32,
}

impl DesktopBitmap {
    fn new(display: RECT) -> Result<Self> {
        let width = (display.right - display.left).max(0) as u32 & !1;
        let height = (display.bottom - display.top).max(0) as u32 & !1;
        validate_size(width, height)?;
        let mut frame = Self {
            display,
            screen: HDC::default(),
            memory: HDC::default(),
            bitmap: HBITMAP::default(),
            previous: HGDIOBJ::default(),
            pixels: ptr::null_mut(),
            width,
            height,
        };
        unsafe {
            frame.screen = Gdi::GetDC(None);
            ensure!(!frame.screen.is_invalid(), "无法获取安全桌面的显示设备");
            frame.memory = Gdi::CreateCompatibleDC(Some(frame.screen));
            ensure!(!frame.memory.is_invalid(), "无法创建设备上下文");
            let bitmap = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER {
                    biSize: size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: width as i32,
                    biHeight: -(height as i32),
                    biPlanes: 1,
                    biBitCount: 32,
                    biCompression: Gdi::BI_RGB.0,
                    ..Default::default()
                },
                ..Default::default()
            };
            let mut pixels = ptr::null_mut();
            frame.bitmap = Gdi::CreateDIBSection(
                Some(frame.screen),
                &bitmap,
                Gdi::DIB_RGB_COLORS,
                &mut pixels,
                None,
                0,
            )?;
            frame.pixels = pixels.cast();
            frame.previous = Gdi::SelectObject(frame.memory, frame.bitmap.into());
            ensure!(
                !frame.previous.is_invalid() && !frame.pixels.is_null(),
                "无法选取安全桌面位图"
            );
        }
        Ok(frame)
    }

    fn read(&mut self, nv12: &mut [u8]) -> Result<bool> {
        unsafe {
            Gdi::BitBlt(
                self.memory,
                0,
                0,
                self.width as i32,
                self.height as i32,
                Some(self.screen),
                self.display.left,
                self.display.top,
                Gdi::SRCCOPY | Gdi::CAPTUREBLT,
            )?;
            Gdi::GdiFlush().ok()?;
            let bgra = slice::from_raw_parts(self.pixels, (self.width * self.height * 4) as usize);
            convert_bgra(bgra, self.width * 4, self.width, self.height, nv12)?;
        }
        Ok(true)
    }
}

impl Drop for DesktopBitmap {
    fn drop(&mut self) {
        unsafe {
            if !self.previous.is_invalid() {
                let _ = Gdi::SelectObject(self.memory, self.previous);
            }
            if !self.bitmap.is_invalid() {
                let _ = Gdi::DeleteObject(self.bitmap.into());
            }
            if !self.memory.is_invalid() {
                let _ = Gdi::DeleteDC(self.memory);
            }
            if !self.screen.is_invalid() {
                let _ = Gdi::ReleaseDC(None, self.screen);
            }
        }
    }
}

fn validate_size(width: u32, height: u32) -> Result<()> {
    ensure!(
        (2..=8192).contains(&width)
            && (2..=8192).contains(&height)
            && u64::from(width) * u64::from(height) <= 8192 * 4320,
        "视频分辨率不受支持"
    );
    Ok(())
}

struct Transform {
    mft: IMFTransform,
    events: Option<IMFMediaEventGenerator>,
    input_ready: bool,
    output_ready: bool,
    input_id: u32,
    output_id: u32,
}

impl Transform {
    fn new(mft: IMFTransform) -> Result<Self> {
        unsafe {
            let (mut input_id, mut output_id) = (0, 0);
            let _ = mft.GetStreamIDs(
                slice::from_mut(&mut input_id),
                slice::from_mut(&mut output_id),
            );
            let events = if let Ok(attributes) = mft.GetAttributes() {
                let asynchronous = attributes.GetUINT32(&MF_TRANSFORM_ASYNC).unwrap_or(0) != 0;
                let _ = attributes.SetUINT32(&MF_LOW_LATENCY, 1);
                if asynchronous {
                    attributes.SetUINT32(&MF_TRANSFORM_ASYNC_UNLOCK, 1)?;
                    Some(mft.cast()?)
                } else {
                    None
                }
            } else {
                None
            };
            Ok(Self {
                mft,
                events,
                input_ready: false,
                output_ready: false,
                input_id,
                output_id,
            })
        }
    }

    fn begin(&self) -> Result<()> {
        unsafe {
            self.mft
                .ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)?;
            self.mft
                .ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)?;
        }
        Ok(())
    }

    fn set(&self, key: &GUID, value: impl Into<windows::Win32::System::Variant::VARIANT>) {
        if let Ok(api) = self.mft.cast::<ICodecAPI>() {
            unsafe {
                let _ = api.SetValue(key, &value.into());
            }
        }
    }

    fn event(&mut self) -> Result<()> {
        let Some(events) = &self.events else {
            return Ok(());
        };
        while !self.input_ready || !self.output_ready {
            let event = match unsafe { events.GetEvent(MF_EVENT_FLAG_NO_WAIT) } {
                Ok(event) => event,
                Err(error) if error.code() == MF_E_NO_EVENTS_AVAILABLE => break,
                Err(error) => return Err(error.into()),
            };
            unsafe {
                event.GetStatus()?.ok()?;
                let kind = MF_EVENT_TYPE(event.GetType()? as i32);
                if kind == METransformNeedInput {
                    self.input_ready = true;
                    break;
                }
                if kind == METransformHaveOutput {
                    self.output_ready = true;
                    break;
                }
            }
        }
        Ok(())
    }

    fn input(&mut self, sample: &IMFSample) -> Result<bool> {
        if self.events.is_some() && !self.input_ready {
            return Ok(false);
        }
        match unsafe { self.mft.ProcessInput(self.input_id, sample, 0) } {
            Ok(()) => {
                self.input_ready = false;
                Ok(true)
            }
            Err(error) if error.code() == MF_E_NOTACCEPTING => Ok(false),
            Err(error) => Err(error.into()),
        }
    }

    fn output(&mut self, fallback_size: u32) -> windows::core::Result<Option<IMFSample>> {
        if self.events.is_some() && !self.output_ready {
            return Ok(None);
        }
        self.output_ready = false;
        unsafe {
            let info = self.mft.GetOutputStreamInfo(self.output_id)?;
            let flags =
                MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0 | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES.0;
            let sample = if info.dwFlags & flags as u32 == 0 {
                let sample = MFCreateSample()?;
                let buffer = MFCreateAlignedMemoryBuffer(
                    info.cbSize.max(fallback_size).max(1),
                    info.cbAlignment.saturating_sub(1),
                )?;
                sample.AddBuffer(&buffer)?;
                Some(sample)
            } else {
                None
            };
            let mut output = [MFT_OUTPUT_DATA_BUFFER {
                dwStreamID: self.output_id,
                pSample: ManuallyDrop::new(sample),
                ..Default::default()
            }];
            let mut status = 0;
            let result = self.mft.ProcessOutput(0, &mut output, &mut status);
            let sample = ManuallyDrop::take(&mut output[0].pSample);
            ManuallyDrop::drop(&mut output[0].pEvents);
            match result {
                Ok(()) => Ok(sample),
                Err(error) if error.code() == MF_E_TRANSFORM_NEED_MORE_INPUT => Ok(None),
                Err(error) => Err(error),
            }
        }
    }
}

impl Drop for Transform {
    fn drop(&mut self) {
        unsafe {
            let _ = self.mft.ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
            let _ = self.mft.ProcessMessage(MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
        }
    }
}

fn media_type(subtype: GUID, width: u32, height: u32) -> Result<IMFMediaType> {
    unsafe {
        let media = MFCreateMediaType()?;
        media.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
        media.SetGUID(&MF_MT_SUBTYPE, &subtype)?;
        media.SetUINT64(
            &MF_MT_FRAME_SIZE,
            (u64::from(width) << 32) | u64::from(height),
        )?;
        media.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, (1u64 << 32) | 1)?;
        media.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
        Ok(media)
    }
}

fn sample(bytes: &[u8], pts: u64, duration: u32) -> Result<IMFSample> {
    unsafe {
        let buffer = MFCreateMemoryBuffer(bytes.len() as u32)?;
        let mut data = ptr::null_mut();
        buffer.Lock(&mut data, None, None)?;
        ptr::copy_nonoverlapping(bytes.as_ptr(), data, bytes.len());
        buffer.Unlock()?;
        buffer.SetCurrentLength(bytes.len() as u32)?;
        let sample = MFCreateSample()?;
        sample.AddBuffer(&buffer)?;
        sample.SetSampleTime(pts.saturating_mul(10).min(i64::MAX as u64) as i64)?;
        sample.SetSampleDuration(i64::from(duration))?;
        Ok(sample)
    }
}

struct Lock<'a> {
    buffer: &'a IMFMediaBuffer,
    data: *mut u8,
    length: u32,
}

impl<'a> Lock<'a> {
    fn new(buffer: &'a IMFMediaBuffer) -> Result<Self> {
        let mut lock = Self {
            buffer,
            data: ptr::null_mut(),
            length: 0,
        };
        unsafe {
            buffer.Lock(&mut lock.data, None, Some(&mut lock.length))?;
        }
        Ok(lock)
    }

    fn bytes(&self) -> &[u8] {
        if self.length == 0 {
            return &[];
        }
        unsafe { slice::from_raw_parts(self.data, self.length as usize) }
    }
}

impl Drop for Lock<'_> {
    fn drop(&mut self) {
        if !self.data.is_null() {
            unsafe {
                let _ = self.buffer.Unlock();
            }
        }
    }
}

pub struct Encoder {
    transform: Transform,
    output: IMFMediaType,
    pub hardware: bool,
    fps: u32,
    pub parameters: Vec<Vec<u8>>,
}

pub struct Encoded {
    pub bytes: Bytes,
    pub key: bool,
    pub pts: u64,
}

impl Encoder {
    pub fn new(width: u32, height: u32, settings: pb::Settings) -> Result<Self> {
        for mft in hardware_encoders()? {
            if let Ok(encoder) = Self::configure(mft, width, height, settings, true) {
                return Ok(encoder);
            }
        }
        Self::software(width, height, settings)
    }

    pub fn software(width: u32, height: u32, settings: pb::Settings) -> Result<Self> {
        let mft = unsafe { CoCreateInstance(&CMSH264EncoderMFT, None, CLSCTX_INPROC_SERVER)? };
        Self::configure(mft, width, height, settings, false)
            .context("无法初始化 Windows H.264 编码器")
    }

    fn configure(
        mft: IMFTransform,
        width: u32,
        height: u32,
        settings: pb::Settings,
        hardware: bool,
    ) -> Result<Self> {
        let transform = Transform::new(mft)?;
        let output = media_type(MFVideoFormat_H264, width, height)?;
        let input = media_type(MFVideoFormat_NV12, width, height)?;
        transform.set(&CODECAPI_AVLowLatencyMode, true);
        transform.set(
            &CODECAPI_AVEncCommonRateControlMode,
            eAVEncCommonRateControlMode_CBR.0 as u32,
        );
        transform.set(&CODECAPI_AVEncMPVDefaultBPictureCount, 0u32);
        transform.set(&CODECAPI_AVEncMPVGOPSize, settings.fps * 2);
        unsafe {
            for media in [&output, &input] {
                media.SetUINT64(&MF_MT_FRAME_RATE, (u64::from(settings.fps) << 32) | 1)?;
                media.SetUINT32(&MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709.0 as u32)?;
                media.SetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235.0 as u32)?;
            }
            output.SetUINT32(&MF_MT_AVG_BITRATE, settings.bitrate)?;
            output.SetUINT32(&MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Main.0 as u32)?;
            input.SetUINT32(&MF_MT_DEFAULT_STRIDE, width)?;
            transform
                .mft
                .SetOutputType(transform.output_id, &output, 0)?;
            transform.mft.SetInputType(transform.input_id, &input, 0)?;
        }
        transform.begin()?;
        Ok(Self {
            transform,
            output,
            hardware,
            fps: settings.fps,
            parameters: Vec::new(),
        })
    }

    pub fn push(&mut self, nv12: &[u8], pts: u64, key: bool) -> Result<bool> {
        self.transform.event()?;
        if self.transform.events.is_some() && !self.transform.input_ready {
            return Ok(false);
        }
        if key {
            self.transform.set(&CODECAPI_AVEncVideoForceKeyFrame, 1u32);
        }
        let sample = sample(nv12, pts, 10_000_000 / self.fps)?;
        self.transform.input(&sample)
    }

    pub fn poll(&mut self) -> Result<Option<Encoded>> {
        self.transform.event()?;
        let sample = match self.transform.output(0) {
            Err(error) if error.code() == MF_E_TRANSFORM_STREAM_CHANGE => {
                self.refresh_output_type()?;
                return Ok(None);
            }
            result => result?,
        };
        let Some(sample) = sample else {
            return Ok(None);
        };
        let buffer = unsafe { sample.ConvertToContiguousBuffer()? };
        let lock = Lock::new(&buffer)?;
        if self.parameters.len() < 2 {
            let current = unsafe {
                self.transform
                    .mft
                    .GetOutputCurrentType(self.transform.output_id)
            }
            .unwrap_or_else(|_| self.output.clone());
            if let Ok(length) = unsafe { current.GetBlobSize(&MF_MT_MPEG_SEQUENCE_HEADER) }
                && (1..=65536).contains(&length)
            {
                let mut header = vec![0; length as usize];
                if unsafe { current.GetBlob(&MF_MT_MPEG_SEQUENCE_HEADER, &mut header, None) }
                    .is_ok()
                {
                    for nal in parameter_sets(&header) {
                        self.add_parameter(nal);
                    }
                }
            }
        }
        let mut encoded = BytesMut::with_capacity(lock.bytes().len());
        let mut key = false;
        let mut vcl = false;
        for nal in nals(lock.bytes())? {
            match nal[0] & 0x1f {
                7 | 8 => self.add_parameter(nal),
                5 => {
                    key = true;
                    vcl = true;
                }
                1..=4 => vcl = true,
                _ => {}
            }
            put_nal(&mut encoded, nal, false);
        }
        if !vcl {
            return Ok(None);
        }
        let pts = unsafe { sample.GetSampleTime()? }.max(0) as u64 / 10;
        Ok(Some(Encoded {
            bytes: encoded.freeze(),
            key,
            pts,
        }))
    }

    fn refresh_output_type(&mut self) -> Result<()> {
        unsafe {
            for index in 0.. {
                let output = self
                    .transform
                    .mft
                    .GetOutputAvailableType(self.transform.output_id, index)?;
                if output.GetGUID(&MF_MT_SUBTYPE)? == MFVideoFormat_H264 {
                    self.transform
                        .mft
                        .SetOutputType(self.transform.output_id, &output, 0)?;
                    self.output = output;
                    return Ok(());
                }
            }
        }
        unreachable!()
    }

    fn add_parameter(&mut self, nal: &[u8]) {
        let kind = nal[0] & 0x1f;
        if matches!(kind, 7 | 8)
            && !self
                .parameters
                .iter()
                .any(|parameter| parameter[0] & 0x1f == kind)
        {
            self.parameters.push(nal.to_vec());
            self.parameters.sort_by_key(|parameter| parameter[0] & 0x1f);
        }
    }
}

fn hardware_encoders() -> Result<Vec<IMFTransform>> {
    unsafe {
        let mut array = ptr::null_mut();
        let mut count = 0;
        let input = MFT_REGISTER_TYPE_INFO {
            guidMajorType: MFMediaType_Video,
            guidSubtype: MFVideoFormat_NV12,
        };
        let output = MFT_REGISTER_TYPE_INFO {
            guidMajorType: MFMediaType_Video,
            guidSubtype: MFVideoFormat_H264,
        };
        MFTEnumEx(
            MFT_CATEGORY_VIDEO_ENCODER,
            MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER,
            Some(&input),
            Some(&output),
            &mut array,
            &mut count,
        )?;
        let mut transforms = Vec::new();
        if !array.is_null() {
            for activation in slice::from_raw_parts_mut(array, count as usize)
                .iter_mut()
                .filter_map(Option::take)
            {
                if let Ok(transform) = activation.ActivateObject() {
                    transforms.push(transform);
                }
            }
            CoTaskMemFree(Some(array.cast()));
        }
        Ok(transforms)
    }
}

fn put_nal(target: &mut BytesMut, nal: &[u8], annex_b: bool) {
    target.put_u32(if annex_b { 1 } else { nal.len() as u32 });
    target.extend_from_slice(nal);
}

fn length_prefixed(mut bytes: &[u8]) -> Result<Vec<&[u8]>> {
    let mut nals = Vec::new();
    while !bytes.is_empty() {
        ensure!(bytes.len() >= 5, "H.264 NAL 不完整");
        let length = bytes.get_u32() as usize;
        ensure!(
            (1..=bytes.len()).contains(&length) && bytes[0] & 0x80 == 0,
            "H.264 NAL 长度无效"
        );
        let (nal, remaining) = bytes.split_at(length);
        nals.push(nal);
        bytes = remaining;
    }
    Ok(nals)
}

fn nals(bytes: &[u8]) -> Result<Vec<&[u8]>> {
    if let Ok(units) = length_prefixed(bytes) {
        return Ok(units);
    }
    let delimiter = |bytes: &[u8]| bytes.windows(3).position(|window| window == [0, 0, 1]);
    let Some(start) = delimiter(bytes) else {
        bail!("无法读取 H.264 访问单元")
    };
    ensure!(
        bytes[..start].iter().all(|byte| *byte == 0),
        "H.264 起始码无效"
    );
    let mut rest = &bytes[start + 3..];
    let mut result = Vec::new();
    while !rest.is_empty() {
        let next = delimiter(rest);
        let mut unit = &rest[..next.unwrap_or(rest.len())];
        while unit.last() == Some(&0) {
            unit = &unit[..unit.len() - 1];
        }
        if !unit.is_empty() {
            result.push(unit);
        }
        let Some(next) = next else { break };
        rest = &rest[next + 3..];
    }
    Ok(result)
}

fn parameter_sets(header: &[u8]) -> Vec<&[u8]> {
    if header.len() < 7 || header[0] != 1 {
        return nals(header).unwrap_or_default();
    }
    let mut list = Vec::new();
    let mut remaining = &header[5..];
    for mask in [31, 255] {
        if remaining.is_empty() {
            break;
        }
        let count = remaining.get_u8() & mask;
        for _ in 0..count {
            if remaining.len() < 2 {
                return list;
            }
            let length = remaining.get_u16() as usize;
            if !(1..=remaining.len()).contains(&length) {
                return list;
            }
            let (nal, rest) = remaining.split_at(length);
            list.push(nal);
            remaining = rest;
        }
    }
    list
}

pub struct Decoder {
    config: pb::VideoConfig,
    transform: Transform,
    matrix: YuvStandardMatrix,
    range: YuvRange,
    coded_width: u32,
    coded_height: u32,
    stride: u32,
    x: u32,
    y: u32,
}

impl Decoder {
    pub fn new(config: pb::VideoConfig) -> Result<Self> {
        validate_size(config.width, config.height)?;
        ensure!(
            config.width % 2 == 0 && config.height % 2 == 0,
            "H.264 画面尺寸无效"
        );
        ensure!(
            config.codec == pb::Codec::H264 as i32
                && config.parameter_sets.len() >= 2
                && config
                    .parameter_sets
                    .iter()
                    .all(|nal| nal.first().is_some_and(|byte| matches!(byte & 0x1f, 7 | 8))),
            "H.264 配置无效"
        );
        let mft = unsafe { CoCreateInstance(&CMSH264DecoderMFT, None, CLSCTX_INPROC_SERVER)? };
        let transform = Transform::new(mft)?;
        transform.set(&CODECAPI_AVLowLatencyMode, true);
        let input = media_type(MFVideoFormat_H264, config.width, config.height)?;
        let mut parameters = BytesMut::new();
        for nal in &config.parameter_sets {
            put_nal(&mut parameters, nal, true);
        }
        unsafe {
            input.SetBlob(&MF_MT_MPEG_SEQUENCE_HEADER, &parameters)?;
            transform.mft.SetInputType(transform.input_id, &input, 0)?;
        }
        let mut decoder = Self {
            coded_width: config.width,
            coded_height: config.height,
            stride: config.width,
            config,
            transform,
            matrix: YuvStandardMatrix::Bt709,
            range: YuvRange::Limited,
            x: 0,
            y: 0,
        };
        decoder.choose_output()?;
        decoder.transform.begin()?;
        Ok(decoder)
    }

    fn choose_output(&mut self) -> Result<()> {
        unsafe {
            for index in 0.. {
                let media = self
                    .transform
                    .mft
                    .GetOutputAvailableType(self.transform.output_id, index)?;
                if media.GetGUID(&MF_MT_SUBTYPE)? != MFVideoFormat_NV12 {
                    continue;
                }
                let size = media.GetUINT64(&MF_MT_FRAME_SIZE).unwrap_or(
                    (u64::from(self.config.width) << 32) | u64::from(self.config.height),
                );
                self.coded_width = (size >> 32) as u32;
                self.coded_height = size as u32;
                validate_size(self.coded_width, self.coded_height)?;
                self.stride = media
                    .GetUINT32(&MF_MT_DEFAULT_STRIDE)
                    .unwrap_or(self.coded_width);
                ensure!(
                    (self.coded_width..=16384).contains(&self.stride),
                    "解码行宽无效"
                );
                self.x = 0;
                self.y = 0;
                let mut aperture = [0u8; size_of::<MFVideoArea>()];
                if media
                    .GetBlob(&MF_MT_MINIMUM_DISPLAY_APERTURE, &mut aperture, None)
                    .is_ok()
                {
                    let region = ptr::read_unaligned(aperture.as_ptr().cast::<MFVideoArea>());
                    self.x = region.OffsetX.value.max(0) as u32;
                    self.y = region.OffsetY.value.max(0) as u32;
                }
                ensure!(
                    self.x + self.config.width <= self.coded_width
                        && self.y + self.config.height <= self.coded_height,
                    "视频裁剪区域无效"
                );
                self.range = if media.GetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE)
                    == Ok(MFNominalRange_0_255.0 as u32)
                {
                    YuvRange::Full
                } else {
                    YuvRange::Limited
                };
                self.matrix = match media.GetUINT32(&MF_MT_YUV_MATRIX).unwrap_or(0) as i32 {
                    value if value == MFVideoTransferMatrix_BT601.0 => YuvStandardMatrix::Bt601,
                    _ => YuvStandardMatrix::Bt709,
                };
                self.transform
                    .mft
                    .SetOutputType(self.transform.output_id, &media, 0)?;
                return Ok(());
            }
        }
        unreachable!()
    }

    pub fn decode(&mut self, frame: &crate::wire::Frame) -> Result<Option<RgbaImage>> {
        ensure!(
            (1..=MAX_FRAME).contains(&frame.bytes.len()),
            "视频帧长度无效"
        );
        let units = length_prefixed(&frame.bytes)?;
        ensure!(
            !frame.key || units.iter().any(|nal| nal[0] & 0x1f == 5),
            "恢复帧缺少 IDR"
        );
        let mut annex = BytesMut::with_capacity(frame.bytes.len());
        if frame.key {
            for nal in &self.config.parameter_sets {
                put_nal(&mut annex, nal, true);
            }
        }
        for nal in units {
            put_nal(&mut annex, nal, true);
        }
        let sample = sample(&annex, frame.pts, 0)?;
        ensure!(self.transform.input(&sample)?, "解码器无法接收视频帧");
        let mut latest = None;
        loop {
            let required = self.stride * (self.coded_height + self.coded_height.div_ceil(2));
            match self.transform.output(required) {
                Ok(Some(output)) => latest = Some(self.image(output)?),
                Ok(None) => return Ok(latest),
                Err(error) if error.code() == MF_E_TRANSFORM_STREAM_CHANGE => {
                    self.choose_output()?
                }
                Err(error) => return Err(error.into()),
            }
        }
    }

    fn image(&self, sample: IMFSample) -> Result<RgbaImage> {
        unsafe {
            let buffer = sample.ConvertToContiguousBuffer()?;
            let lock = Lock::new(&buffer)?;
            let bytes = lock.bytes();
            let y_size = (self.stride * self.coded_height) as usize;
            let width = self.config.width;
            let height = self.config.height;
            let y_start = (self.y * self.stride + self.x) as usize;
            let uv_start = y_size + (self.y / 2 * self.stride + (self.x & !1)) as usize;
            ensure!(
                bytes.len() >= uv_start + (self.stride * (height / 2 - 1) + width) as usize,
                "解码后的像素缓冲区不完整"
            );
            let source = YuvBiPlanarImage {
                y_plane: &bytes[y_start..y_size],
                y_stride: self.stride,
                uv_plane: &bytes[uv_start..],
                uv_stride: self.stride,
                width,
                height,
            };
            let mut bgra = RgbaImage::new(width, height);
            yuv::yuv_nv12_to_bgra(
                &source,
                bgra.as_mut(),
                width * 4,
                self.range,
                self.matrix,
                YuvConversionMode::Balanced,
            )?;
            Ok(bgra)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::wire::{Frame, default_settings};
    use std::{
        thread,
        time::{Duration, Instant},
    };

    #[test]
    fn h264_media_foundation_round_trip() -> Result<()> {
        let _mf = MediaFoundation::start()?;
        let (width, height) = (320, 240);
        let mut encoder = Encoder::software(width, height, default_settings())?;
        let pixels = vec![128; (width * height * 3 / 2) as usize];
        let deadline = Instant::now() + Duration::from_secs(4);
        let mut decoder = None;
        let mut sequence = 0;
        while Instant::now() < deadline {
            encoder.push(&pixels, sequence as u64 * 16667, sequence == 0)?;
            if let Some(encoded) = encoder.poll()? {
                if encoded.key && decoder.is_none() {
                    decoder = Some(Decoder::new(pb::VideoConfig {
                        generation: 1,
                        codec: 1,
                        width,
                        height,
                        parameter_sets: encoder.parameters.clone(),
                    })?);
                }
                if let Some(decoder) = &mut decoder
                    && let Some(image) = decoder.decode(&Frame {
                        reference: pb::FrameRef {
                            generation: 1,
                            sequence,
                        },
                        pts: encoded.pts,
                        key: encoded.key,
                        bytes: encoded.bytes,
                    })?
                {
                    assert_eq!(image.dimensions(), (width, height));
                    return Ok(());
                }
            }
            sequence += 1;
            thread::sleep(Duration::from_millis(2));
        }
        bail!("H.264 编解码未产生画面")
    }

    #[test]
    #[ignore = "requires an unlocked desktop and a D3D11 display"]
    fn desktop_capture_encodes_primary_display() -> Result<()> {
        let _mf = MediaFoundation::start()?;
        ensure!(
            crate::platform::desktop::available(crate::platform::desktop::Scope::User),
            "当前桌面不可用"
        );
        let mut capture = Capture::new(crate::platform::input::primary_display()?)?;
        let mut pixels = vec![0; (capture.width * capture.height * 3 / 2) as usize];
        let origin = Instant::now();
        while !capture.read(&mut pixels)? {
            ensure!(
                origin.elapsed() < Duration::from_secs(3),
                "DXGI 没有返回桌面画面"
            );
            thread::sleep(Duration::from_millis(8));
        }
        let settings = default_settings();
        let mut encoder = Encoder::new(capture.width, capture.height, settings)?;
        eprintln!(
            "DXGI {}x{}, H.264 hardware={}",
            capture.width, capture.height, encoder.hardware
        );
        let mut frame = 0;
        while origin.elapsed() < Duration::from_secs(6) {
            if encoder.push(&pixels, frame * 16_667, frame == 0)? {
                frame += 1;
            }
            if let Some(output) = encoder.poll()?
                && output.key
            {
                ensure!(
                    encoder.parameters.len() == 2 && output.bytes.len() <= MAX_FRAME,
                    "H.264 关键帧或参数集无效"
                );
                return Ok(());
            }
            thread::sleep(Duration::from_millis(8));
        }
        bail!("桌面编码没有产生关键帧")
    }
}
