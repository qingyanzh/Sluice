//! Reads the messages of a WebSocket connection as its bytes are relayed, for the inspector.
//!
//! The relay does not wait for this and sends what it was given: a stream this cannot follow is
//! no longer read here, and goes on.

use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use parking_lot::Mutex;

use crate::conns::{BodyCapture, BODY_PREVIEW};

/// Messages listed for one connection; a feed open all day has millions.
const MAX_MESSAGES: usize = 5_000;

#[derive(Clone, Debug, PartialEq, serde::Serialize)]
pub struct Message {
    pub ms: u64,
    /// From the client (true) or from the server.
    pub client: bool,
    /// 1 text, 2 binary, 8 close, 9 ping, 10 pong.
    pub op: u8,
    /// Where its content starts among this direction's kept bytes, and how much of it is there.
    pub offset: usize,
    pub kept: usize,
    /// The content's whole length, decompressed when it could be.
    pub size: u64,
    /// Compressed in a way that could not be read; the kept bytes are as they passed.
    pub compressed: bool,
}

#[derive(Default, Debug)]
pub struct Log {
    pub messages: Vec<Message>,
    /// Messages that passed after the list was full.
    pub more: u64,
}

/// The messages of both directions in the order they passed.
#[derive(Clone, Default, Debug)]
pub struct Messages(Arc<Mutex<Log>>);

impl PartialEq for Messages {
    fn eq(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.0, &other.0) || self.0.lock().messages == other.0.lock().messages
    }
}

impl Messages {
    pub fn json(&self) -> serde_json::Value {
        let log = self.0.lock();
        serde_json::json!({ "list": log.messages, "more": log.more })
    }

    fn add(&self, message: Message) {
        let mut log = self.0.lock();
        if log.messages.len() < MAX_MESSAGES {
            log.messages.push(message);
        } else {
            log.more += 1;
        }
    }
}

/// How `permessage-deflate` was agreed for one direction (RFC 7692).
#[derive(Clone, Copy, Default)]
pub struct Deflate {
    pub on: bool,
    /// Each message is compressed on its own.
    pub fresh: bool,
}

impl Deflate {
    /// From the response's `Sec-WebSocket-Extensions`: the client's side, then the server's.
    pub fn agreed(extensions: &str) -> [Deflate; 2] {
        let Some(chosen) = extensions.split(',').find(|part| part.split(';').next().is_some_and(|name| name.trim().eq_ignore_ascii_case("permessage-deflate")))
        else {
            return Default::default();
        };
        ["client_no_context_takeover", "server_no_context_takeover"]
            .map(|name| Deflate { on: true, fresh: chosen.split(';').any(|parameter| parameter.trim().eq_ignore_ascii_case(name)) })
    }
}

/// One direction of a connection.
pub struct Reader {
    client: bool,
    messages: Messages,
    capture: BodyCapture,
    deflate: Deflate,
    inflate: flate2::Decompress,
    /// A frame's head until it is whole (14 bytes at most).
    head: Vec<u8>,
    /// What is left of the frame being read, its mask, and how far into the mask it is.
    left: u64,
    mask: Option<[u8; 4]>,
    at: usize,
    /// The frame being read: its opcode, whether it ends the message.
    frame: (u8, bool),
    /// The message its frames build: opcode, compressed, content kept so far, whole length.
    message: Option<Building>,
    control: Option<Building>,
    lost: bool,
}

struct Building {
    op: u8,
    compressed: bool,
    bytes: Vec<u8>,
    size: u64,
}

impl Reader {
    pub fn new(client: bool, messages: Messages, capture: BodyCapture, deflate: Deflate) -> Self {
        Reader {
            client,
            messages,
            capture,
            deflate,
            inflate: flate2::Decompress::new(false),
            head: Vec::new(),
            left: 0,
            mask: None,
            at: 0,
            frame: (0, true),
            message: None,
            control: None,
            lost: false,
        }
    }

    pub fn push(&mut self, mut data: &[u8]) {
        while !data.is_empty() && !self.lost {
            if self.left == 0 {
                self.head.push(data[0]);
                data = &data[1..];
                self.begin();
                continue;
            }
            let taken = usize::try_from(self.left).unwrap_or(usize::MAX).min(data.len());
            let (now, rest) = data.split_at(taken);
            self.content(now);
            self.left -= taken as u64;
            data = rest;
            if self.left == 0 {
                self.end();
            }
        }
    }

    /// Starts a frame once its head is whole.
    fn begin(&mut self) {
        let head = &self.head;
        if head.len() < 2 {
            return;
        }
        let short = head[1] & 0x7f;
        let extended = match short {
            126 => 2,
            127 => 8,
            _ => 0,
        };
        let masked = head[1] & 0x80 != 0;
        if head.len() < 2 + extended + if masked { 4 } else { 0 } {
            return;
        }
        self.left = if extended == 0 { u64::from(short) } else { head[2..2 + extended].iter().fold(0, |length, byte| length << 8 | u64::from(*byte)) };
        self.mask = masked.then(|| [head[2 + extended], head[3 + extended], head[4 + extended], head[5 + extended]]);
        self.at = 0;
        let (op, last, compressed) = (head[0] & 0x0f, head[0] & 0x80 != 0, head[0] & 0x40 != 0);
        self.frame = (op, last);
        self.head.clear();
        let new = Building { op, compressed, bytes: Vec::new(), size: 0 };
        match op {
            8..=10 if last && self.left <= 125 => self.control = Some(new),
            1 | 2 if self.message.is_none() => self.message = Some(new),
            0 if self.message.is_some() => {}
            // Not what the protocol allows here: what follows cannot be told apart.
            _ => self.lost = true,
        }
        if self.left == 0 && !self.lost {
            self.end();
        }
    }

    fn content(&mut self, data: &[u8]) {
        let building = if self.frame.0 >= 8 { &mut self.control } else { &mut self.message };
        let Some(building) = building else { return };
        building.size += data.len() as u64;
        let room = BODY_PREVIEW.saturating_sub(building.bytes.len());
        for (index, byte) in data.iter().take(room).enumerate() {
            building.bytes.push(self.mask.map_or(*byte, |mask| byte ^ mask[(self.at + index) % 4]));
        }
        self.at = (self.at + data.len()) % 4;
    }

    fn end(&mut self) {
        let (op, last) = self.frame;
        let Some(building) = (if op >= 8 {
            self.control.take()
        } else if last {
            self.message.take()
        } else {
            None
        }) else {
            return;
        };
        let (bytes, size, compressed) = self.plain(building.bytes, building.size, building.compressed);
        // The close code is a number, its reason text: both are the content as it passed.
        let offset = self.capture.kept();
        self.capture.push(&bytes);
        let ms = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |since| since.as_millis() as u64);
        self.messages.add(Message { ms, client: self.client, op: building.op, offset, kept: self.capture.kept().saturating_sub(offset), size, compressed });
    }

    /// The content decompressed: its bytes, its length, and whether it is still compressed.
    fn plain(&mut self, mut bytes: Vec<u8>, size: u64, compressed: bool) -> (Vec<u8>, u64, bool) {
        if !compressed {
            return (bytes, size, false);
        }
        // Once one was not read whole, what later ones refer back to is missing.
        if !self.deflate.on || (bytes.len() as u64) < size {
            self.deflate.on = false;
            return (bytes, size, true);
        }
        let raw = bytes.len();
        bytes.extend_from_slice(&[0, 0, 0xff, 0xff]);
        let mut out = Vec::new();
        let start = self.inflate.total_in();
        loop {
            let read = (self.inflate.total_in() - start) as usize;
            out.reserve(out.len().max(4096));
            let before = out.len();
            let result = self.inflate.decompress_vec(&bytes[read..], &mut out, flate2::FlushDecompress::Sync);
            let done = (self.inflate.total_in() - start) as usize == bytes.len() && out.len() < out.capacity();
            let stuck = out.len() == before && (self.inflate.total_in() - start) as usize == read;
            // A small message may unpack to gigabytes.
            if result.is_err() || out.len() > BODY_PREVIEW || (stuck && !done) {
                self.deflate.on = false;
                bytes.truncate(raw);
                return (bytes, size, true);
            }
            if done {
                break;
            }
        }
        if self.deflate.fresh {
            self.inflate.reset(false);
        }
        let size = out.len() as u64;
        (out, size, false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn frame(first: u8, content: &[u8], mask: Option<[u8; 4]>) -> Vec<u8> {
        let mut out = vec![first];
        let bit = if mask.is_some() { 0x80 } else { 0 };
        match content.len() {
            length @ 0..=125 => out.push(bit | length as u8),
            length @ 126..=0xffff => {
                out.push(bit | 126);
                out.extend((length as u16).to_be_bytes());
            }
            length => {
                out.push(bit | 127);
                out.extend((length as u64).to_be_bytes());
            }
        }
        out.extend(mask.iter().flatten());
        out.extend(content.iter().enumerate().map(|(index, byte)| mask.map_or(*byte, |mask| byte ^ mask[index % 4])));
        out
    }

    /// The messages in `bytes`, given in pieces of `step`: opcode, content, whether still compressed.
    fn read(bytes: &[u8], step: usize, deflate: Deflate) -> Vec<(u8, String, bool)> {
        let (messages, capture) = (Messages::default(), BodyCapture::default());
        let mut reader = Reader::new(true, messages.clone(), capture.clone(), deflate);
        for piece in bytes.chunks(step) {
            reader.push(piece);
        }
        let kept = capture.snapshot().bytes;
        let log = messages.0.lock();
        log.messages.iter().map(|m| (m.op, String::from_utf8_lossy(&kept[m.offset..m.offset + m.kept]).into_owned(), m.compressed)).collect()
    }

    fn whole(op: u8, text: &str) -> (u8, String, bool) {
        (op, text.to_string(), false)
    }

    #[test]
    fn messages_are_read_whatever_pieces_they_arrive_in() {
        let long = "x".repeat(70_000);
        let mut bytes = frame(0x81, b"hello", Some([1, 2, 3, 4]));
        // One message in two frames with a ping between them.
        bytes.extend(frame(0x01, b"one ", Some([9, 8, 7, 6])));
        bytes.extend(frame(0x89, b"p", None));
        bytes.extend(frame(0x80, b"two", None));
        bytes.extend(frame(0x82, b"", None));
        bytes.extend(frame(0x81, &long.as_bytes()[..300], None));
        bytes.extend(frame(0x81, long.as_bytes(), Some([5, 5, 0, 5])));
        let wanted = vec![whole(1, "hello"), whole(9, "p"), whole(1, "one two"), whole(2, ""), whole(1, &long[..300]), whole(1, &long)];
        for step in [1, 3, 1000, bytes.len()] {
            assert_eq!(read(&bytes, step, Deflate::default()), wanted, "in pieces of {step}");
        }
    }

    #[test]
    fn compressed_messages_are_read_with_what_the_earlier_ones_left() {
        for fresh in [false, true] {
            let mut deflate = flate2::Compress::new(flate2::Compression::default(), false);
            let mut bytes = Vec::new();
            for text in ["the same words", "the same words", "the same words again"] {
                let mut out = Vec::with_capacity(1024);
                deflate.compress_vec(text.as_bytes(), &mut out, flate2::FlushCompress::Sync).unwrap();
                assert!(out.ends_with(&[0, 0, 0xff, 0xff]));
                out.truncate(out.len() - 4);
                bytes.extend(frame(0xc1, &out, None));
                if fresh {
                    deflate.reset();
                }
            }
            let wanted = vec![whole(1, "the same words"), whole(1, "the same words"), whole(1, "the same words again")];
            assert_eq!(read(&bytes, 5, Deflate { on: true, fresh }), wanted);
            assert!(read(&bytes, 5, Deflate::default()).iter().all(|m| m.2), "not agreed on: kept as it passed");
        }
    }

    #[test]
    fn a_stream_that_is_no_websocket_is_let_go() {
        assert_eq!(read(b"\x80\x05hello", 1, Deflate::default()), vec![], "a continuation of nothing");
        assert_eq!(read(&[0xc1, 0x02, 0xff, 0xff], 1, Deflate { on: true, fresh: false }), vec![(1, "\u{fffd}\u{fffd}".into(), true)]);
    }

    #[test]
    fn the_agreed_compression_is_read_from_the_answer() {
        let [client, server] = Deflate::agreed("foo, permessage-deflate; server_no_context_takeover; client_max_window_bits=15");
        assert!(client.on && !client.fresh && server.on && server.fresh);
        assert!(!Deflate::agreed("")[0].on);
    }
}
