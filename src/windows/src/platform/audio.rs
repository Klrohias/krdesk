use std::{
    collections::VecDeque,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use anyhow::{Context, Result, bail};
use bytes::Bytes;
use cpal::{
    Device, FromSample, Sample, SampleFormat, SizedSample, Stream, SupportedStreamConfig,
    traits::{DeviceTrait, HostTrait, StreamTrait},
};

use crate::wire::{AudioPacket, newer};

const RATE: u32 = 48_000;
const FRAME: usize = 480;
const CHANNELS: usize = 2;

fn output() -> Result<(Device, SupportedStreamConfig)> {
    let device = cpal::default_host()
        .default_output_device()
        .context("找不到默认音频输出设备")?;
    let config = device.default_output_config()?;
    Ok((device, config))
}

// Linear interpolation keeps sample phase across WASAPI callback boundaries.
struct Resampler {
    input: u64,
    output: u64,
    phase: u64,
    previous: Option<[f32; 2]>,
}

impl Resampler {
    fn new(input: u32, output: u32) -> Self {
        Self {
            input: input.into(),
            output: output.into(),
            phase: 0,
            previous: None,
        }
    }

    fn push(&mut self, current: [f32; 2], mut emit: impl FnMut([f32; 2])) {
        let Some(previous) = self.previous.replace(current) else {
            return;
        };
        while self.phase < self.output {
            let fraction = self.phase as f32 / self.output as f32;
            emit(std::array::from_fn(|channel| {
                previous[channel] + fraction * (current[channel] - previous[channel])
            }));
            self.phase += self.input;
        }
        self.phase -= self.output;
    }
}

pub fn loopback(connection: quinn::Connection, origin: Instant) -> Result<Stream> {
    let (device, config) = output()?;
    let stream = match config.sample_format() {
        SampleFormat::F32 => capture::<f32>(&device, &config, connection, origin),
        SampleFormat::I16 => capture::<i16>(&device, &config, connection, origin),
        SampleFormat::I32 => capture::<i32>(&device, &config, connection, origin),
        format => bail!("不支持的系统音频格式 {format}"),
    }?;
    stream.play()?;
    Ok(stream)
}

fn capture<T: SizedSample>(
    device: &Device,
    config: &SupportedStreamConfig,
    connection: quinn::Connection,
    origin: Instant,
) -> Result<Stream>
where
    f32: FromSample<T>,
{
    let source_channels = config.channels() as usize;
    let source_rate = config.sample_rate().0;
    let mut resample = Resampler::new(source_rate, RATE);
    let mut encoder =
        opus::Encoder::new(RATE, opus::Channels::Stereo, opus::Application::LowDelay)?;
    encoder.set_bitrate(opus::Bitrate::Bits(128_000))?;
    let mut pcm = [0.0; FRAME * CHANNELS];
    let mut packet = [0; 1100];
    let mut filled = 0;
    let mut sequence = 0u32;
    let mut pts = None;
    Ok(device.build_input_stream(
        &config.config(),
        move |samples: &[T], info| {
            let timestamp = info.timestamp();
            let latency = timestamp
                .callback
                .duration_since(&timestamp.capture)
                .unwrap_or_else(|| {
                    Duration::from_secs_f64(
                        (samples.len() / source_channels) as f64 / f64::from(source_rate),
                    )
                });
            let capture_pts = origin.elapsed().saturating_sub(latency).as_micros() as u64;
            let next_pts = pts.get_or_insert(capture_pts);
            // WASAPI may stop calling during silence. Realign after a capture gap.
            if capture_pts > *next_pts + 60_000 {
                sequence = sequence.wrapping_add(((capture_pts - *next_pts) / 10000) as u32);
                *next_pts = capture_pts;
                filled = 0;
                resample = Resampler::new(source_rate, RATE);
            }
            for frame in samples.chunks_exact(source_channels) {
                resample.push(
                    [
                        f32::from_sample(frame[0]),
                        f32::from_sample(frame[1.min(source_channels - 1)]),
                    ],
                    |stereo| {
                        pcm[filled..filled + 2].copy_from_slice(&stereo);
                        filled += 2;
                        if filled == pcm.len() {
                            if let Ok(length) = encoder.encode_float(&pcm, &mut packet) {
                                let audio = AudioPacket {
                                    sequence,
                                    pts: *next_pts,
                                    data: Bytes::copy_from_slice(&packet[..length]),
                                }
                                .encode();
                                if connection
                                    .max_datagram_size()
                                    .is_some_and(|limit| audio.len() <= limit)
                                {
                                    let _ = connection.send_datagram(audio);
                                }
                            }
                            filled = 0;
                            sequence = sequence.wrapping_add(1);
                            *next_pts += 10000;
                        }
                    },
                );
            }
        },
        |error| eprintln!("WASAPI loopback: {error}"),
        None,
    )?)
}

pub struct Player {
    _stream: Stream,
    output: Arc<Mutex<VecDeque<[f32; 2]>>>,
    resampler: Resampler,
    decoder: opus::Decoder,
    pending: Vec<AudioPacket>,
    expected: Option<u32>,
    next_due: Option<Instant>,
    missed: usize,
    rate: u32,
}

impl Player {
    pub fn new() -> Result<Self> {
        let (device, config) = output()?;
        let rate = config.sample_rate().0;
        let output = Arc::new(Mutex::new(VecDeque::with_capacity((rate / 10) as usize)));
        let stream = match config.sample_format() {
            SampleFormat::F32 => playback::<f32>(&device, &config, Arc::clone(&output)),
            SampleFormat::I16 => playback::<i16>(&device, &config, Arc::clone(&output)),
            SampleFormat::I32 => playback::<i32>(&device, &config, Arc::clone(&output)),
            format => bail!("不支持的系统音频格式 {format}"),
        }?;
        stream.play()?;
        Ok(Self {
            _stream: stream,
            output,
            resampler: Resampler::new(RATE, rate),
            decoder: opus::Decoder::new(RATE, opus::Channels::Stereo)?,
            pending: Vec::with_capacity(12),
            expected: None,
            next_due: None,
            missed: 0,
            rate,
        })
    }

    pub fn receive(&mut self, packet: AudioPacket, due: Instant) {
        if let Some(expected) = self.expected {
            if packet.sequence != expected && !newer(packet.sequence, expected) {
                return;
            }
            if packet.sequence.wrapping_sub(expected) >= 12 || self.missed > 4 {
                self.pending.clear();
                self.expected = None;
                self.next_due = None;
            }
        }
        if self
            .pending
            .iter()
            .any(|entry| entry.sequence == packet.sequence)
            || self.pending.len() >= 12
        {
            return;
        }
        self.expected.get_or_insert(packet.sequence);
        self.next_due.get_or_insert(due);
        self.pending.push(packet);
    }

    pub fn tick(&mut self, now: Instant, muted: bool) {
        let (Some(due), Some(expected)) = (self.next_due, self.expected) else {
            return;
        };
        if now < due {
            return;
        }
        let packet = self
            .pending
            .iter()
            .position(|packet| packet.sequence == expected)
            .map(|slot| self.pending.swap_remove(slot));
        self.missed = if packet.is_some() { 0 } else { self.missed + 1 };
        if self.missed > 4 && self.pending.is_empty() {
            self.expected = None;
            self.next_due = None;
            return;
        }
        let delay = if now.duration_since(due) > Duration::from_millis(30) {
            now
        } else {
            due
        };
        self.next_due = Some(delay + Duration::from_millis(10));
        self.expected = Some(expected.wrapping_add(1));
        let encoded = packet.as_ref().map_or(&[][..], |p| &p.data);
        let mut pcm = [0.0; FRAME * CHANNELS];
        let Ok(samples) = self.decoder.decode_float(encoded, &mut pcm, false) else {
            return;
        };
        if let Ok(mut output) = self.output.try_lock() {
            if muted {
                output.clear();
                return;
            }
            if output.len() > self.rate as usize * 40 / 1000 {
                output.clear();
            }
            for stereo in pcm[..samples * 2].chunks_exact(2) {
                self.resampler
                    .push([stereo[0], stereo[1]], |frame| output.push_back(frame));
            }
        }
    }
}

fn playback<T: SizedSample + FromSample<f32>>(
    device: &Device,
    config: &SupportedStreamConfig,
    output: Arc<Mutex<VecDeque<[f32; 2]>>>,
) -> Result<Stream> {
    let channels = config.channels() as usize;
    Ok(device.build_output_stream(
        &config.config(),
        move |samples: &mut [T], _| {
            let mut output = output.try_lock().ok();
            for frame in samples.chunks_exact_mut(channels) {
                let [left, right] = output
                    .as_mut()
                    .and_then(|output| output.pop_front())
                    .unwrap_or([0.0; 2]);
                for (channel, value) in frame.iter_mut().enumerate() {
                    *value = T::from_sample(match channel {
                        0 if channels == 1 => (left + right) * 0.5,
                        0 => left,
                        1 => right,
                        _ => 0.0,
                    });
                }
            }
        },
        |error| eprintln!("WASAPI output: {error}"),
        None,
    )?)
}
