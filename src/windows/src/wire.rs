use std::{
    collections::VecDeque,
    time::{Duration, Instant},
};

use anyhow::{Result, anyhow, ensure};
use bytes::{Buf, BufMut, Bytes, BytesMut};
use prost::Message;

pub mod pb {
    include!(concat!(env!("OUT_DIR"), "/com.klrotech.krdesk.protocol.rs"));
}

use pb::ControlType;

pub const PREFACE: &[u8; 8] = b"krdesk/1";
pub const DEFAULT_PORT: u16 = 47321;
pub const MAX_DATAGRAM: usize = 1150;
pub const MAX_FRAME: usize = 2 * 1024 * 1024;
pub const FRAME_DEADLINE: Duration = Duration::from_millis(55);
const MAX_CONTROL: usize = 65_536;
const RECOVERY_TIMEOUT: Duration = Duration::from_secs(3);
const SHARD_HEADER: usize = 26;

pub fn default_settings() -> pb::Settings {
    pb::Settings {
        bitrate: 8_000_000,
        fps: 60,
    }
}

pub fn valid_settings(settings: pb::Settings) -> bool {
    (500_000..=50_000_000).contains(&settings.bitrate) && matches!(settings.fps, 30 | 60)
}

pub fn newer(candidate: u32, reference: u32) -> bool {
    (candidate.wrapping_sub(reference) as i32) > 0
}

pub struct Record {
    pub kind: ControlType,
    body: Bytes,
}

impl Record {
    pub fn decode<T: Message + Default>(&self) -> Result<T> {
        if self.kind == ControlType::Input {
            ensure!(self.body.len() <= 1024, "输入记录超过长度限制");
        }
        Ok(T::decode(self.body.clone())?)
    }

    fn take(buffer: &mut BytesMut) -> Result<Option<Self>> {
        if buffer.len() < 5 {
            return Ok(None);
        }
        let kind = ControlType::try_from(i32::from(buffer[0]))?;
        ensure!(kind != ControlType::Unspecified, "无效控制记录类型");
        let length = u32::from_be_bytes(buffer[1..5].try_into()?) as usize;
        ensure!(length <= MAX_CONTROL, "控制记录超过长度限制");
        if buffer.len() < 5 + length {
            return Ok(None);
        }
        buffer.advance(5);
        Ok(Some(Self {
            kind,
            body: buffer.split_to(length).freeze(),
        }))
    }
}

pub fn record(kind: ControlType, payload: &impl Message) -> Result<Bytes> {
    let length = payload.encoded_len();
    ensure!(length <= MAX_CONTROL, "控制记录超过长度限制");
    let mut buffer = BytesMut::with_capacity(5 + length);
    buffer.put_u8(kind as u8);
    buffer.put_u32(length as u32);
    payload.encode(&mut buffer)?;
    Ok(buffer.freeze())
}

pub struct Control {
    stream: quinn::RecvStream,
    buffer: BytesMut,
}

impl Control {
    pub fn new(stream: quinn::RecvStream) -> Self {
        Self {
            stream,
            buffer: BytesMut::with_capacity(4096),
        }
    }

    // read_chunk is cancellation-safe, so a select can interrupt between chunks.
    pub async fn next(&mut self) -> Result<Option<Record>> {
        loop {
            if let Some(record) = Record::take(&mut self.buffer)? {
                return Ok(Some(record));
            }
            let Some(chunk) = self.stream.read_chunk(16_384, true).await? else {
                ensure!(self.buffer.is_empty(), "控制流记录不完整");
                return Ok(None);
            };
            self.buffer.extend_from_slice(&chunk.bytes);
        }
    }

    pub async fn required(&mut self) -> Result<Record> {
        self.next().await?.ok_or_else(|| anyhow!("控制流已关闭"))
    }
}

pub async fn send(
    stream: &mut quinn::SendStream,
    kind: ControlType,
    payload: &impl Message,
) -> Result<()> {
    stream.write_chunk(record(kind, payload)?).await?;
    Ok(())
}

#[derive(Clone, Debug)]
pub struct Frame {
    pub reference: pb::FrameRef,
    pub pts: u64,
    pub key: bool,
    pub bytes: Bytes,
}

impl Frame {
    fn recovery_header(&self) -> Bytes {
        let mut header = BytesMut::with_capacity(21);
        header.put_u8(1);
        header.put_u32(self.reference.generation);
        header.put_u32(self.reference.sequence);
        header.put_u64(self.pts);
        header.put_u32(self.bytes.len() as u32);
        header.freeze()
    }

    #[cfg(test)]
    pub async fn send_recovery(&self, connection: &quinn::Connection) -> Result<()> {
        self.send_recovery_with_timeout(connection, RECOVERY_TIMEOUT)
            .await
    }

    pub async fn send_recovery_with_timeout(
        &self,
        connection: &quinn::Connection,
        timeout: Duration,
    ) -> Result<()> {
        ensure!(
            self.key && (1..=MAX_FRAME).contains(&self.bytes.len()),
            "恢复帧无效"
        );
        let stream = connection.open_uni().await?;
        stream.set_priority(0)?;
        let mut chunks = [self.recovery_header(), self.bytes.clone()];
        let mut transfer = RecoverySend(Some(stream));
        match tokio::time::timeout(
            timeout,
            transfer
                .0
                .as_mut()
                .expect("recovery stream")
                .write_all_chunks(&mut chunks),
        )
        .await
        {
            Ok(Ok(())) => {}
            Ok(Err(error)) => return Err(error.into()),
            Err(error) => return Err(error.into()),
        }
        transfer.0.take().expect("recovery stream").finish()?;
        Ok(())
    }

    pub async fn read_recovery(mut stream: quinn::RecvStream) -> Result<Self> {
        let mut header = [0u8; 21];
        let read = async {
            let mut offset = 0;
            while offset < header.len() {
                offset +=
                    tokio::time::timeout(RECOVERY_TIMEOUT, stream.read(&mut header[offset..]))
                        .await??
                        .ok_or_else(|| anyhow!("恢复流头不完整"))?;
            }
            let mut header = &header[..];
            ensure!(header.get_u8() == 1, "未知恢复流类型");
            let reference = pb::FrameRef {
                generation: header.get_u32(),
                sequence: header.get_u32(),
            };
            let pts = header.get_u64();
            let length = header.get_u32() as usize;
            ensure!((1..=MAX_FRAME).contains(&length), "恢复帧长度无效");
            let mut body = BytesMut::with_capacity(length);
            while let Some(chunk) =
                tokio::time::timeout(RECOVERY_TIMEOUT, stream.read_chunk(64 * 1024, true)).await??
            {
                ensure!(
                    body.len() + chunk.bytes.len() <= length,
                    "恢复帧超过声明长度"
                );
                body.extend_from_slice(&chunk.bytes);
            }
            ensure!(body.len() == length, "恢复帧不完整");
            Ok(Self {
                reference,
                pts,
                key: true,
                bytes: body.freeze(),
            })
        };
        let result = read.await;
        if result.is_err() {
            let _ = stream.stop(1u32.into());
        }
        result
    }

    pub fn packetize(&self, budget: usize, fec: bool, mut send: impl FnMut(Bytes) -> bool) -> bool {
        let shard_bytes = budget.min(MAX_DATAGRAM).saturating_sub(SHARD_HEADER);
        if shard_bytes < 256 || !(1..=MAX_FRAME).contains(&self.bytes.len()) {
            return false;
        }
        let shards = self.bytes.len().div_ceil(shard_bytes);
        let mut parity = vec![0; if fec { shard_bytes } else { 0 }];
        for (index, data) in self.bytes.chunks(shard_bytes).enumerate() {
            if !send(self.shard(1, shard_bytes, index, data)) {
                return false;
            }
            if fec {
                for (accumulator, &byte) in parity.iter_mut().zip(data) {
                    *accumulator ^= byte;
                }
                if index % 8 == 7 || index + 1 == shards {
                    if !send(self.shard(2, shard_bytes, index / 8, &parity)) {
                        return false;
                    }
                    parity.fill(0);
                }
            }
        }
        true
    }

    pub fn packetized_size(&self, budget: usize, fec: bool) -> Option<usize> {
        let packet = budget.min(MAX_DATAGRAM);
        let shard_bytes = packet.checked_sub(SHARD_HEADER)?;
        if shard_bytes < 256 || !(1..=MAX_FRAME).contains(&self.bytes.len()) {
            return None;
        }
        let shards = self.bytes.len().div_ceil(shard_bytes);
        let parity = if fec { shards.div_ceil(8) * packet } else { 0 };
        Some(self.bytes.len() + shards * SHARD_HEADER + parity)
    }

    fn shard(&self, kind: u8, shard_bytes: usize, index: usize, data: &[u8]) -> Bytes {
        let mut buffer = BytesMut::with_capacity(SHARD_HEADER + data.len());
        buffer.put_u8(kind);
        buffer.put_u8(u8::from(self.key));
        buffer.put_u32(self.reference.generation);
        buffer.put_u32(self.reference.sequence);
        buffer.put_u64(self.pts);
        buffer.put_u32(self.bytes.len() as u32);
        buffer.put_u16(shard_bytes as u16);
        buffer.put_u16(index as u16);
        buffer.extend_from_slice(data);
        buffer.freeze()
    }
}

struct RecoverySend(Option<quinn::SendStream>);

impl Drop for RecoverySend {
    fn drop(&mut self) {
        if let Some(mut stream) = self.0.take() {
            let _ = stream.reset(1u32.into());
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct ShardInfo {
    reference: pb::FrameRef,
    pts: u64,
    key: bool,
    length: usize,
    shard_bytes: usize,
}

impl ShardInfo {
    fn count(self) -> usize {
        self.length.div_ceil(self.shard_bytes)
    }
    fn payload_length(self, index: usize) -> usize {
        self.shard_bytes.min(self.length - index * self.shard_bytes)
    }
}

struct PartialFrame {
    info: ShardInfo,
    arrival: Instant,
    data: Vec<Option<Bytes>>,
    parity: Vec<Option<Bytes>>,
    missing: usize,
}

#[derive(Default)]
pub struct Reassembly {
    frames: VecDeque<PartialFrame>,
}

impl Reassembly {
    pub fn expire(&mut self, now: Instant) {
        self.frames
            .retain(|frame| now.duration_since(frame.arrival) < FRAME_DEADLINE);
    }

    pub fn push(
        &mut self,
        mut packet: Bytes,
        generation: u32,
        earliest: u32,
        fec: bool,
        now: Instant,
    ) -> Option<Frame> {
        if !(SHARD_HEADER + 1..=MAX_DATAGRAM).contains(&packet.len()) {
            return None;
        }
        let parity = match packet.get_u8() {
            1 => false,
            2 if fec => true,
            _ => return None,
        };
        let flags = packet.get_u8();
        let info = ShardInfo {
            reference: pb::FrameRef {
                generation: packet.get_u32(),
                sequence: packet.get_u32(),
            },
            pts: packet.get_u64(),
            key: flags & 1 != 0,
            length: packet.get_u32() as usize,
            shard_bytes: packet.get_u16() as usize,
        };
        let index = packet.get_u16() as usize;
        if flags > 1
            || info.reference.generation != generation
            || info.reference.sequence.wrapping_sub(earliest) >= 8
            || !(1..=MAX_FRAME).contains(&info.length)
            || !(256..=MAX_DATAGRAM - SHARD_HEADER).contains(&info.shard_bytes)
        {
            return None;
        }
        let count = info.count();
        let groups = count.div_ceil(8);
        if parity {
            if index >= groups || packet.len() != info.shard_bytes {
                return None;
            }
        } else if index >= count || packet.len() != info.payload_length(index) {
            return None;
        }
        self.expire(now);
        self.frames
            .retain(|frame| frame.info.reference.sequence.wrapping_sub(earliest) < 8);
        let slot = match self
            .frames
            .iter()
            .position(|frame| frame.info.reference == info.reference)
        {
            Some(slot) => slot,
            None => {
                let capacity = |info: ShardInfo| {
                    (info.count() + if fec { info.count().div_ceil(8) } else { 0 })
                        * info.shard_bytes
                };
                while self.frames.len() >= 8
                    || self.frames.iter().map(|f| capacity(f.info)).sum::<usize>() + capacity(info)
                        > 8 * 1024 * 1024
                {
                    self.frames.pop_front();
                }
                self.frames.push_back(PartialFrame {
                    info,
                    arrival: now,
                    data: vec![None; count],
                    parity: vec![None; if fec { groups } else { 0 }],
                    missing: count,
                });
                self.frames.len() - 1
            }
        };
        let frame = &mut self.frames[slot];
        if frame.info != info {
            return None;
        }
        if parity {
            if frame.parity[index].is_some() {
                return None;
            }
            frame.parity[index] = Some(packet);
        } else {
            if frame.data[index].is_some() {
                return None;
            }
            frame.data[index] = Some(packet);
            frame.missing -= 1;
        }
        if fec && frame.missing > 0 {
            let group = if parity { index } else { index / 8 };
            frame.recover_group(group);
        }
        if frame.missing != 0 {
            return None;
        }
        let frame = self.frames.remove(slot)?;
        let mut bytes = BytesMut::with_capacity(info.length);
        for data in frame.data.into_iter().flatten() {
            bytes.extend_from_slice(&data);
        }
        Some(Frame {
            reference: info.reference,
            pts: info.pts,
            key: info.key,
            bytes: bytes.freeze(),
        })
    }
}

impl PartialFrame {
    fn recover_group(&mut self, group: usize) {
        let Some(parity) = &self.parity[group] else {
            return;
        };
        let start = group * 8;
        let end = (start + 8).min(self.data.len());
        let mut missing = (start..end).filter(|&index| self.data[index].is_none());
        let Some(index) = missing.next() else { return };
        if missing.next().is_some() {
            return;
        }
        let mut recovered = BytesMut::from(&parity[..]);
        for shard in self.data[start..end].iter().flatten() {
            for (accumulator, &byte) in recovered.iter_mut().zip(shard) {
                *accumulator ^= byte;
            }
        }
        recovered.truncate(self.info.payload_length(index));
        self.data[index] = Some(recovered.freeze());
        self.missing -= 1;
    }
}

pub fn pointer_packet(pointer: pb::Pointer) -> Bytes {
    let mut buffer = BytesMut::with_capacity(9);
    buffer.put_u8(4);
    buffer.put_u32(pointer.sequence);
    buffer.put_u16(pointer.x as u16);
    buffer.put_u16(pointer.y as u16);
    buffer.freeze()
}

pub fn read_pointer(mut packet: Bytes) -> Option<pb::Pointer> {
    if packet.len() != 9 || packet.get_u8() != 4 {
        return None;
    }
    Some(pb::Pointer {
        sequence: packet.get_u32(),
        x: packet.get_u16().into(),
        y: packet.get_u16().into(),
    })
}

pub struct AudioPacket {
    pub sequence: u32,
    pub pts: u64,
    pub data: Bytes,
}

impl AudioPacket {
    pub fn encode(&self) -> Bytes {
        let mut buffer = BytesMut::with_capacity(13 + self.data.len());
        buffer.put_u8(3);
        buffer.put_u32(self.sequence);
        buffer.put_u64(self.pts);
        buffer.extend_from_slice(&self.data);
        buffer.freeze()
    }

    pub fn decode(mut packet: Bytes) -> Option<Self> {
        if !(14..=MAX_DATAGRAM).contains(&packet.len()) || packet.get_u8() != 3 {
            return None;
        }
        Some(Self {
            sequence: packet.get_u32(),
            pts: packet.get_u64(),
            data: packet,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture(hex: &str) -> Bytes {
        hex.as_bytes()
            .chunks_exact(2)
            .map(|pair| u8::from_str_radix(std::str::from_utf8(pair).unwrap(), 16).unwrap())
            .collect()
    }

    #[test]
    fn control_vectors_survive_each_stream_split() {
        let settings = record(ControlType::Settings, &default_settings()).unwrap();
        assert_eq!(settings, fixture("05000000070880a4e803103c"));
        let request = record(ControlType::KeyframeRequest, &pb::Empty {}).unwrap();
        assert_eq!(request, fixture("0800000000"));
        let key = pb::Input {
            event: Some(pb::input::Event::Key(pb::input::Key {
                usage: 4,
                down: Some(false),
            })),
        };
        let release = record(ControlType::Input, &key).unwrap();
        assert_eq!(release, fixture("0a000000060a0408041000"));
        let scroll = pb::Input {
            event: Some(pb::input::Event::Scroll(pb::input::Scroll {
                pointer: Some(pb::Pointer {
                    sequence: 4,
                    x: 32768,
                    y: 65535,
                }),
                dx: -3,
                dy: 8,
            })),
        };
        let scroll = record(ControlType::Input, &scroll).unwrap();
        assert_eq!(
            scroll,
            fixture("0a000000121a100a0a08041080800218ffff0310051810")
        );
        let all = [settings, request, release, scroll].concat();
        for split in 0..=all.len() {
            let mut buffer = BytesMut::from(&all[..split]);
            let mut kinds = Vec::new();
            while let Some(record) = Record::take(&mut buffer).unwrap() {
                kinds.push(record.kind);
            }
            buffer.extend_from_slice(&all[split..]);
            while let Some(record) = Record::take(&mut buffer).unwrap() {
                kinds.push(record.kind);
            }
            assert!(buffer.is_empty());
            assert_eq!(
                kinds,
                [
                    ControlType::Settings,
                    ControlType::KeyframeRequest,
                    ControlType::Input,
                    ControlType::Input
                ]
            );
        }
    }

    #[test]
    fn datagram_vectors_and_parity() {
        let pointer = pb::Pointer {
            sequence: 4,
            x: 32768,
            y: 65535,
        };
        assert_eq!(pointer_packet(pointer), fixture("04000000048000ffff"));
        assert_eq!(read_pointer(pointer_packet(pointer)), Some(pointer));
        let audio = AudioPacket {
            sequence: 1,
            pts: 10_000,
            data: fixture("fcfffe"),
        };
        assert_eq!(audio.encode(), fixture("03000000010000000000002710fcfffe"));
        let mut frame = Frame {
            reference: pb::FrameRef {
                generation: 1,
                sequence: 3,
            },
            pts: 10_000,
            key: true,
            bytes: fixture("000000026588"),
        };
        assert_eq!(
            [&frame.recovery_header()[..], &frame.bytes].concat(),
            fixture("010000000100000003000000000000271000000006000000026588")
        );
        assert!(frame.packetize(282, false, |packet| {
            assert_eq!(
                packet,
                fixture("0101000000010000000300000000000027100000000601000000000000026588")
            );
            true
        }));
        frame.bytes = (0..950).map(|value| (value % 251) as u8).collect();
        let mut packets = Vec::new();
        assert!(frame.packetize(282, true, |packet| {
            packets.push(packet);
            true
        }));
        for lost in [1, 3] {
            let mut decoder = Reassembly::default();
            let result = packets
                .iter()
                .cloned()
                .enumerate()
                .rev()
                .filter(|(index, _)| *index != lost)
                .find_map(|(_, packet)| decoder.push(packet, 1, 3, true, Instant::now()))
                .unwrap();
            assert_eq!(result.bytes, frame.bytes);
        }
    }
}
