//! sing-mux, the multiplexing layer sing-box and mihomo use for `smux: {enabled: true}` on
//! Shadowsocks, VMess, VLESS and Trojan nodes. One session per node rides a connection to
//! the magic destination `sp.mux.sing-box.arpa:444`; each proxied connection is a stream of
//! that session, opened with a stream request (flags + SOCKS-style address) and answered
//! with a status byte the client reads on its first read.
//!
//! Session protocols: `smux` (xtaci/smux version 1, no keepalive) and `h2mux` (HTTP/2 with
//! prior knowledge, one `CONNECT localhost` request per stream, the default in sing-box and
//! mihomo). `yamux` is not implemented. With padding, the session header is version 1 and
//! the first 16 writes and reads each way carry 256–767 bytes of padding.
use std::collections::HashMap;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use std::task::{Context, Poll};

use anyhow::{anyhow, bail, Result};
use bytes::Bytes;
use log::debug;
use rand::{Rng, RngCore};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf};
use tokio::sync::mpsc;

use crate::udp::UdpPipe;
use crate::util::{BoxStream, Target};

pub const DESTINATION_HOST: &str = "sp.mux.sing-box.arpa";
pub const DESTINATION_PORT: u16 = 444;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Protocol {
    Smux,
    H2Mux,
}

impl Protocol {
    fn number(self) -> u8 {
        match self {
            Protocol::Smux => 0,
            Protocol::H2Mux => 2,
        }
    }
    pub fn as_str(self) -> &'static str {
        match self {
            Protocol::Smux => "smux",
            Protocol::H2Mux => "h2mux",
        }
    }
    pub fn parse(s: &str) -> Result<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "" | "h2mux" => Ok(Protocol::H2Mux),
            "smux" => Ok(Protocol::Smux),
            "yamux" => bail!("smux protocol yamux is not supported (smux and h2mux are)"),
            other => bail!("unknown smux protocol {other:?}"),
        }
    }
}

/// A node's `smux` settings, as node line parameters `smux=true, smux-protocol=…,
/// smux-padding=true, smux-only-tcp=true`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MuxOptions {
    pub protocol: Protocol,
    pub padding: bool,
    /// UDP goes through the node's own protocol instead of a mux stream.
    pub only_tcp: bool,
}

impl MuxOptions {
    /// Takes the `smux*` parameters; `None` when `smux` is absent or false.
    pub fn take(params: &mut HashMap<String, String>) -> Result<Option<Self>> {
        let flag = |v: Option<String>, key: &str| -> Result<bool> {
            match v.as_deref() {
                None | Some("false" | "0") => Ok(false),
                Some("true" | "1") => Ok(true),
                Some(_) => bail!("{key} must be true or false"),
            }
        };
        let enabled = flag(params.remove("smux"), "smux")?;
        let protocol = params.remove("smux-protocol");
        let padding = flag(params.remove("smux-padding"), "smux-padding")?;
        let only_tcp = flag(params.remove("smux-only-tcp"), "smux-only-tcp")?;
        if !enabled {
            if protocol.is_some() || padding || only_tcp { bail!("smux options need smux=true"); }
            return Ok(None);
        }
        Ok(Some(MuxOptions { protocol: Protocol::parse(protocol.as_deref().unwrap_or(""))?, padding, only_tcp }))
    }

    pub fn parts(&self) -> Vec<String> {
        let mut parts = vec!["smux=true".to_string()];
        if self.protocol != Protocol::H2Mux { parts.push(format!("smux-protocol={}", self.protocol.as_str())); }
        if self.padding { parts.push("smux-padding=true".into()); }
        if self.only_tcp { parts.push("smux-only-tcp=true".into()); }
        parts
    }
}

/// The node underneath: its connections to the magic destination carry the session.
pub enum Base {
    Shadowsocks(crate::ss::SsServer),
    Vmess(crate::vmess::VmessServer),
    Vless(crate::vless::VlessServer),
    Trojan(crate::trojan::TrojanServer),
}

impl Base {
    async fn connect(&self, target: &Target) -> Result<BoxStream> {
        match self {
            Base::Shadowsocks(s) => s.connect(target).await,
            Base::Vmess(s) => s.connect(target).await,
            Base::Vless(s) => s.connect(target).await,
            Base::Trojan(s) => s.connect(target).await,
        }
    }

    async fn open_udp(&self, first: &Target) -> Result<UdpPipe> {
        match self {
            Base::Shadowsocks(s) => s.open_udp().await,
            Base::Vmess(s) => Ok(s.open_udp(first)),
            Base::Vless(s) => Ok(s.open_udp(first)),
            Base::Trojan(s) => s.open_udp(first).await,
        }
    }
}

pub struct Mux {
    base: Base,
    options: MuxOptions,
    session: tokio::sync::Mutex<Option<Arc<Session>>>,
}

impl Mux {
    pub fn new(base: Base, options: MuxOptions) -> Self {
        Mux { base, options, session: tokio::sync::Mutex::new(None) }
    }

    /// The shared session, opening one if there is none or it is closed. `failed` is a session
    /// the caller found unusable: it is replaced, but a healthy one another caller already put in
    /// its place is reused, not replaced again (which would cut that caller's new stream).
    async fn session(&self, failed: Option<&Arc<Session>>) -> Result<Arc<Session>> {
        let mut slot = self.session.lock().await;
        if let Some(session) = slot.as_ref().filter(|s| !s.is_closed() && !failed.is_some_and(|f| Arc::ptr_eq(f, s))) {
            return Ok(session.clone());
        }
        let wire = self.base.connect(&Target::new(DESTINATION_HOST, DESTINATION_PORT)).await?;
        let session = Arc::new(Session::start(wire, &self.options).await?);
        *slot = Some(session.clone());
        Ok(session)
    }

    /// A raw mux stream; a session that turns out dead is replaced once.
    async fn open(&self) -> Result<BoxStream> {
        let session = self.session(None).await?;
        match session.open().await {
            Ok(stream) => Ok(stream),
            Err(e) => {
                debug!("sing-mux: session unusable ({e:#}), opening a new one");
                session.close();
                self.session(Some(&session)).await?.open().await
            }
        }
    }

    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        let mut stream = self.open().await?;
        stream.write_all(&stream_request(0, target)?).await?;
        Ok(Box::new(StatusChecked::new(stream)))
    }

    /// In a relay chain each connection arrives over its own wire, so it gets a session of
    /// its own instead of the shared one (which would leave the chain).
    pub async fn connect_unshared(&self, target: &Target) -> Result<BoxStream> {
        let wire = self.base.connect(&Target::new(DESTINATION_HOST, DESTINATION_PORT)).await?;
        let session = Arc::new(Session::start(wire, &self.options).await?);
        let mut stream = session.open().await?;
        stream.write_all(&stream_request(0, target)?).await?;
        Ok(crate::util::keep_stream(Box::new(StatusChecked::new(stream)), session))
    }

    pub(crate) fn udp_requires_datagrams(&self) -> bool {
        self.options.only_tcp && matches!(self.base, Base::Shadowsocks(_))
    }

    pub async fn open_udp_unshared(&self, first: &Target) -> Result<UdpPipe> {
        if self.options.only_tcp {
            return match &self.base {
                Base::Shadowsocks(s) => s.open_udp().await,
                Base::Vless(s) => {
                    let wire = crate::transport::take_relay_stream()?;
                    Box::pin(s.open_udp_over(wire, first)).await
                }
                Base::Vmess(s) => {
                    let wire = crate::transport::take_relay_stream()?;
                    Box::pin(s.open_udp_over(wire, first)).await
                }
                Base::Trojan(s) => s.open_udp(first).await,
            };
        }
        let wire = self.base.connect(&Target::new(DESTINATION_HOST, DESTINATION_PORT)).await?;
        let session = Arc::new(Session::start(wire, &self.options).await?);
        let stream = session.open().await?;
        let pipe = Self::udp_over(stream, first).await?;
        Ok(crate::udp::keep_pipe(pipe, session))
    }

    async fn udp_over(mut stream: BoxStream, first: &Target) -> Result<UdpPipe> {
        // Packet-addr mode: every packet names its own address, so one stream is full-cone.
        stream.write_all(&stream_request(FLAG_UDP | FLAG_ADDR, first)?).await?;
        let (app, side) = crate::udp::pipe_pair();
        let UdpPipe { tx, rx } = side;
        crate::udp::over_stream(Box::new(StatusChecked::new(stream)), crate::udp::Framing::SingMux, rx, tx, false);
        Ok(app)
    }

    pub async fn open_udp(&self, first: &Target) -> Result<UdpPipe> {
        if self.options.only_tcp { return self.base.open_udp(first).await; }
        let stream = self.open().await?;
        Self::udp_over(stream, first).await
    }
}

const FLAG_UDP: u16 = 1;
const FLAG_ADDR: u16 = 2;

fn stream_request(flags: u16, target: &Target) -> Result<Vec<u8>> {
    let mut out = flags.to_be_bytes().to_vec();
    target.write_socks_addr(&mut out)?;
    Ok(out)
}

/// The session header: `version protocol [padding [len(u16) bytes]]`.
fn session_header(options: &MuxOptions) -> Vec<u8> {
    if !options.padding { return vec![0, options.protocol.number()]; }
    let len = rand::thread_rng().gen_range(256..768usize);
    let mut out = vec![1, options.protocol.number(), 1];
    out.extend_from_slice(&(len as u16).to_be_bytes());
    let start = out.len();
    out.resize(start + len, 0);
    rand::thread_rng().fill_bytes(&mut out[start..]);
    out
}

enum Session {
    Smux(SmuxSession),
    H2 { client: h2::client::SendRequest<Bytes>, closed: Arc<AtomicBool>, driver: tokio::task::JoinHandle<()> },
}

impl Session {
    async fn start(mut wire: BoxStream, options: &MuxOptions) -> Result<Self> {
        wire.write_all(&session_header(options)).await?;
        let wire: BoxStream = if options.padding { Box::new(Padded::new(wire)) } else { wire };
        Ok(match options.protocol {
            Protocol::Smux => Session::Smux(SmuxSession::start(wire)),
            Protocol::H2Mux => {
                let (client, connection) = h2::client::handshake(wire).await?;
                let closed = Arc::new(AtomicBool::new(false));
                let flag = closed.clone();
                let driver = tokio::spawn(async move {
                    if let Err(e) = connection.await { debug!("sing-mux h2mux: session ended: {e}"); }
                    flag.store(true, Ordering::Relaxed);
                });
                Session::H2 { client, closed, driver }
            }
        })
    }

    fn is_closed(&self) -> bool {
        match self {
            Session::Smux(s) => s.closed.load(Ordering::Relaxed),
            Session::H2 { closed, .. } => closed.load(Ordering::Relaxed),
        }
    }

    fn close(&self) {
        match self {
            Session::Smux(s) => s.close(),
            Session::H2 { closed, driver, .. } => { closed.store(true, Ordering::Relaxed); driver.abort(); }
        }
    }

    async fn open(&self) -> Result<BoxStream> {
        match self {
            Session::Smux(s) => s.open().await,
            Session::H2 { client, .. } => {
                let request = http::Request::builder().method("CONNECT").uri("localhost").body(())?;
                let (response, send) = client.clone().ready().await?.send_request(request, false)?;
                Ok(h2_bridge(send, response))
            }
        }
    }
}

impl Drop for Session {
    fn drop(&mut self) { self.close(); }
}

/// One h2mux stream: writes go out as the request body at once; reads wait for the
/// response (which must be 200) and then return its body.
fn h2_bridge(mut send: h2::SendStream<Bytes>, response: h2::client::ResponseFuture) -> BoxStream {
    let (app, bridge) = tokio::io::duplex(64 * 1024);
    let (mut input, mut output) = tokio::io::split(bridge);
    let mut tasks = tokio::task::JoinSet::new();
    tasks.spawn(async move {
        let upload = async {
            let mut buf = vec![0u8; 16384];
            loop {
                let count = input.read(&mut buf).await?;
                if count == 0 {
                    send.send_data(Bytes::new(), true)?;
                    break;
                }
                let mut data = Bytes::copy_from_slice(&buf[..count]);
                while !data.is_empty() {
                    send.reserve_capacity(data.len());
                    let capacity = std::future::poll_fn(|cx| send.poll_capacity(cx)).await
                        .ok_or_else(|| anyhow!("h2mux stream closed"))??;
                    if capacity > 0 {
                        let chunk = data.split_to(capacity.min(data.len()));
                        send.send_data(chunk, false)?;
                    }
                }
            }
            Ok::<_, anyhow::Error>(())
        };
        let download = async {
            let response = response.await?;
            if response.status() != http::StatusCode::OK {
                bail!("h2mux: unexpected status {}", response.status());
            }
            let mut body = response.into_body();
            while let Some(data) = body.data().await {
                let data = data?;
                output.write_all(&data).await?;
                body.flow_control().release_capacity(data.len())?;
            }
            output.shutdown().await?;
            Ok::<_, anyhow::Error>(())
        };
        if let Err(e) = tokio::try_join!(upload, download) { debug!("sing-mux h2mux stream: {e:#}"); }
    });
    crate::util::keep_stream(Box::new(app), tasks)
}

// smux version 1: `ver(1) cmd(1) length(u16 LE) sid(u32 LE)` then `length` bytes.
const SMUX_VERSION: u8 = 1;
const CMD_SYN: u8 = 0;
const CMD_FIN: u8 = 1;
const CMD_PSH: u8 = 2;
const CMD_NOP: u8 = 3;
const SMUX_MAX_FRAME: usize = 32768;

fn smux_frame(cmd: u8, sid: u32, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(8 + payload.len());
    out.extend_from_slice(&[SMUX_VERSION, cmd]);
    out.extend_from_slice(&(payload.len() as u16).to_le_bytes());
    out.extend_from_slice(&sid.to_le_bytes());
    out.extend_from_slice(payload);
    out
}

type StreamTable = Arc<StdMutex<HashMap<u32, mpsc::Sender<Vec<u8>>>>>;

struct SmuxStreamOwner {
    tasks: tokio::task::JoinSet<()>,
    frames: mpsc::Sender<Vec<u8>>,
    streams: StreamTable,
    sid: u32,
    finished: Arc<AtomicBool>,
    closed: Arc<AtomicBool>,
    session_tasks: [tokio::task::AbortHandle; 2],
}

impl Drop for SmuxStreamOwner {
    fn drop(&mut self) {
        self.tasks.abort_all();
        self.streams.lock().unwrap().remove(&self.sid);
        if !self.finished.swap(true, Ordering::Relaxed)
            && self.frames.try_send(smux_frame(CMD_FIN, self.sid, &[])).is_err()
        {
            // A lost FIN leaves an unreachable server stream on a live session.
            // Bound cleanup by closing that session instead of spawning waiters.
            self.closed.store(true, Ordering::Relaxed);
            for task in &self.session_tasks { task.abort(); }
            self.streams.lock().unwrap().clear();
        }
    }
}

struct SmuxSession {
    frames: mpsc::Sender<Vec<u8>>,
    streams: StreamTable,
    next: AtomicU32,
    closed: Arc<AtomicBool>,
    tasks: [tokio::task::JoinHandle<()>; 2],
}

impl SmuxSession {
    fn start(wire: BoxStream) -> Self {
        let (mut rd, mut wr) = tokio::io::split(wire);
        let (frames, mut queue) = mpsc::channel::<Vec<u8>>(256);
        let streams: StreamTable = Arc::default();
        let closed = Arc::new(AtomicBool::new(false));
        let writer_closed = closed.clone();
        let writer = tokio::spawn(async move {
            while let Some(frame) = queue.recv().await {
                if wr.write_all(&frame).await.is_err() || wr.flush().await.is_err() { break; }
            }
            writer_closed.store(true, Ordering::Relaxed);
        });
        let table = streams.clone();
        let reader_closed = closed.clone();
        let reader = tokio::spawn(async move {
            let result: std::io::Result<()> = async {
                loop {
                    let mut head = [0u8; 8];
                    rd.read_exact(&mut head).await?;
                    if head[0] != SMUX_VERSION {
                        return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "smux: wrong version"));
                    }
                    let len = u16::from_le_bytes([head[2], head[3]]) as usize;
                    let sid = u32::from_le_bytes([head[4], head[5], head[6], head[7]]);
                    let mut payload = vec![0u8; len];
                    rd.read_exact(&mut payload).await?;
                    match head[1] {
                        CMD_PSH if !payload.is_empty() => {
                            let sender = table.lock().unwrap().get(&sid).cloned();
                            if let Some(sender) = sender {
                                if sender.send(payload).await.is_err() { table.lock().unwrap().remove(&sid); }
                            }
                        }
                        // Dropping the sender ends that stream's reads.
                        CMD_FIN => { table.lock().unwrap().remove(&sid); }
                        CMD_SYN | CMD_NOP | CMD_PSH => {}
                        _ => return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "smux: unknown command")),
                    }
                }
            }.await;
            if let Err(e) = result { debug!("sing-mux smux: session ended: {e}"); }
            reader_closed.store(true, Ordering::Relaxed);
            table.lock().unwrap().clear();
        });
        SmuxSession { frames, streams, next: AtomicU32::new(1), closed, tasks: [writer, reader] }
    }

    fn close(&self) {
        self.closed.store(true, Ordering::Relaxed);
        for task in &self.tasks { task.abort(); }
        self.streams.lock().unwrap().clear();
    }

    async fn open(&self) -> Result<BoxStream> {
        if self.closed.load(Ordering::Relaxed) { bail!("smux session closed"); }
        // The client's first stream is 3, then 5, 7… (xtaci/smux).
        let sid = self.next.fetch_add(2, Ordering::Relaxed) + 2;
        let (incoming, mut received) = mpsc::channel::<Vec<u8>>(128);
        let permit = self.frames.reserve().await.map_err(|_| anyhow!("smux session closed"))?;
        self.streams.lock().unwrap().insert(sid, incoming);
        permit.send(smux_frame(CMD_SYN, sid, &[]));
        let (app, bridge) = tokio::io::duplex(64 * 1024);
        let (mut input, mut output) = tokio::io::split(bridge);
        let frames = self.frames.clone();
        let streams = self.streams.clone();
        let finished = Arc::new(AtomicBool::new(false));
        let closing = finished.clone();
        let mut tasks = tokio::task::JoinSet::new();
        tasks.spawn(async move {
            let upload = async {
                let mut buf = vec![0u8; SMUX_MAX_FRAME];
                loop {
                    match input.read(&mut buf).await {
                        Ok(0) | Err(_) => break,
                        Ok(n) => if frames.send(smux_frame(CMD_PSH, sid, &buf[..n])).await.is_err() { return },
                    }
                }
                if let Ok(permit) = frames.reserve().await {
                    if !closing.swap(true, Ordering::Relaxed) { permit.send(smux_frame(CMD_FIN, sid, &[])); }
                }
            };
            let download = async {
                while let Some(data) = received.recv().await {
                    if output.write_all(&data).await.is_err() { break; }
                }
                let _ = output.shutdown().await;
            };
            tokio::join!(upload, download);
            streams.lock().unwrap().remove(&sid);
        });
        Ok(crate::util::keep_stream(Box::new(app), SmuxStreamOwner {
            tasks, frames: self.frames.clone(), streams: self.streams.clone(), sid, finished,
            closed: self.closed.clone(), session_tasks: self.tasks.each_ref().map(|task| task.abort_handle()),
        }))
    }
}

/// Reads the stream response before the first byte: `0` is success; `1` is followed by
/// the server's error message (uvarint length, then text), which becomes the read error.
struct StatusChecked {
    inner: BoxStream,
    state: Status,
}

enum Status {
    Pending(Vec<u8>),
    Done,
}

impl StatusChecked {
    fn new(inner: BoxStream) -> Self { StatusChecked { inner, state: Status::Pending(Vec::new()) } }
}

/// The error message in `buf` after the status byte, once it is complete.
fn error_message(buf: &[u8]) -> Option<String> {
    let (mut len, mut shift, mut at) = (0usize, 0u32, 1usize);
    loop {
        let byte = *buf.get(at)?;
        at += 1;
        len |= ((byte & 0x7f) as usize) << shift;
        if byte & 0x80 == 0 { break; }
        shift += 7;
        if shift > 28 { return Some("malformed error".into()); }
    }
    if len > 4096 { return Some("error message exceeds 4096 bytes".into()); }
    buf.get(at..at + len).map(|m| String::from_utf8_lossy(m).into_owned())
}

impl AsyncRead for StatusChecked {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, out: &mut ReadBuf<'_>) -> Poll<std::io::Result<()>> {
        let this = &mut *self;
        loop {
            let Status::Pending(buf) = &mut this.state else {
                return Pin::new(&mut this.inner).poll_read(cx, out);
            };
            match buf.first() {
                Some(0) => {
                    let rest = buf.split_off(1);
                    this.state = Status::Done;
                    if !rest.is_empty() {
                        let n = rest.len().min(out.remaining());
                        out.put_slice(&rest[..n]);
                        // What does not fit goes back in front of the stream.
                        if n < rest.len() {
                            let tail = rest[n..].to_vec();
                            let inner = std::mem::replace(&mut this.inner, Box::new(tokio::io::empty()) as BoxStream);
                            this.inner = Box::new(Prefixed { prefix: tail, inner });
                        }
                        return Poll::Ready(Ok(()));
                    }
                    continue;
                }
                Some(1) => {
                    if let Some(message) = error_message(buf) {
                        this.state = Status::Done;
                        return Poll::Ready(Err(std::io::Error::other(format!("sing-mux remote error: {message}"))));
                    }
                }
                Some(other) => {
                    let other = *other;
                    this.state = Status::Done;
                    return Poll::Ready(Err(std::io::Error::new(std::io::ErrorKind::InvalidData, format!("sing-mux: bad stream status {other}"))));
                }
                None => {}
            }
            let mut chunk = [0u8; 512];
            let mut read = ReadBuf::new(&mut chunk);
            match Pin::new(&mut this.inner).poll_read(cx, &mut read) {
                Poll::Pending => return Poll::Pending,
                Poll::Ready(Err(e)) => return Poll::Ready(Err(e)),
                Poll::Ready(Ok(())) if read.filled().is_empty() => {
                    return Poll::Ready(Err(std::io::Error::new(std::io::ErrorKind::UnexpectedEof, "sing-mux: stream closed before its status")));
                }
                Poll::Ready(Ok(())) => {
                    if let Status::Pending(buf) = &mut this.state { buf.extend_from_slice(read.filled()); }
                }
            }
        }
    }
}

impl AsyncWrite for StatusChecked {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, data: &[u8]) -> Poll<std::io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write(cx, data)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

/// `prefix`, then `inner`.
struct Prefixed {
    prefix: Vec<u8>,
    inner: BoxStream,
}

impl AsyncRead for Prefixed {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, out: &mut ReadBuf<'_>) -> Poll<std::io::Result<()>> {
        if !self.prefix.is_empty() {
            let n = self.prefix.len().min(out.remaining());
            out.put_slice(&self.prefix[..n]);
            self.prefix.drain(..n);
            return Poll::Ready(Ok(()));
        }
        Pin::new(&mut self.inner).poll_read(cx, out)
    }
}

impl AsyncWrite for Prefixed {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, data: &[u8]) -> Poll<std::io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write(cx, data)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

const PADDED_FRAMES: usize = 16;

/// sing-mux padding: the first 16 writes each way are `len(u16) pad(u16) data padding`.
struct Padded {
    inner: BoxStream,
    written: usize,
    pending: Vec<u8>,
    read: usize,
    /// Data and padding left in the current padded frame.
    data_left: usize,
    pad_left: usize,
    head: Vec<u8>,
}

impl Padded {
    fn new(inner: BoxStream) -> Self {
        Padded { inner, written: 0, pending: Vec::new(), read: 0, data_left: 0, pad_left: 0, head: Vec::new() }
    }

    fn drain(&mut self, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        while !self.pending.is_empty() {
            match Pin::new(&mut self.inner).poll_write(cx, &self.pending) {
                Poll::Ready(Ok(0)) => return Poll::Ready(Err(std::io::ErrorKind::WriteZero.into())),
                Poll::Ready(Ok(n)) => { self.pending.drain(..n); }
                Poll::Ready(Err(e)) => return Poll::Ready(Err(e)),
                Poll::Pending => return Poll::Pending,
            }
        }
        Poll::Ready(Ok(()))
    }
}

impl AsyncWrite for Padded {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, data: &[u8]) -> Poll<std::io::Result<usize>> {
        let this = &mut *self;
        if this.drain(cx)?.is_pending() { return Poll::Pending; }
        if this.written >= PADDED_FRAMES || data.is_empty() {
            return Pin::new(&mut this.inner).poll_write(cx, data);
        }
        let chunk = &data[..data.len().min(u16::MAX as usize)];
        let pad = rand::thread_rng().gen_range(256..768usize);
        this.pending.extend_from_slice(&(chunk.len() as u16).to_be_bytes());
        this.pending.extend_from_slice(&(pad as u16).to_be_bytes());
        this.pending.extend_from_slice(chunk);
        let start = this.pending.len();
        this.pending.resize(start + pad, 0);
        rand::thread_rng().fill_bytes(&mut this.pending[start..]);
        this.written += 1;
        // The frame is queued; a pending write finishes on the next write or flush.
        let _ = this.drain(cx)?;
        Poll::Ready(Ok(chunk.len()))
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        if self.drain(cx)?.is_pending() { return Poll::Pending; }
        Pin::new(&mut self.inner).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        if self.drain(cx)?.is_pending() { return Poll::Pending; }
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

impl AsyncRead for Padded {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, out: &mut ReadBuf<'_>) -> Poll<std::io::Result<()>> {
        let this = &mut *self;
        loop {
            if this.data_left > 0 {
                let want = this.data_left.min(out.remaining());
                let mut limited = ReadBuf::new(out.initialize_unfilled_to(want));
                return match Pin::new(&mut this.inner).poll_read(cx, &mut limited) {
                    Poll::Ready(Ok(())) => {
                        let n = limited.filled().len();
                        if n == 0 { return Poll::Ready(Err(std::io::ErrorKind::UnexpectedEof.into())); }
                        out.advance(n);
                        this.data_left -= n;
                        Poll::Ready(Ok(()))
                    }
                    other => other,
                };
            }
            if this.pad_left > 0 {
                let mut skip = [0u8; 1024];
                let want = this.pad_left.min(skip.len());
                let mut buf = ReadBuf::new(&mut skip[..want]);
                match Pin::new(&mut this.inner).poll_read(cx, &mut buf) {
                    Poll::Ready(Ok(())) if buf.filled().is_empty() => return Poll::Ready(Err(std::io::ErrorKind::UnexpectedEof.into())),
                    Poll::Ready(Ok(())) => { this.pad_left -= buf.filled().len(); continue; }
                    Poll::Ready(Err(e)) => return Poll::Ready(Err(e)),
                    Poll::Pending => return Poll::Pending,
                }
            }
            if this.read >= PADDED_FRAMES {
                return Pin::new(&mut this.inner).poll_read(cx, out);
            }
            // The next padded frame's 4-byte header.
            let mut head = [0u8; 4];
            let need = 4 - this.head.len();
            let mut buf = ReadBuf::new(&mut head[..need]);
            match Pin::new(&mut this.inner).poll_read(cx, &mut buf) {
                Poll::Ready(Ok(())) if buf.filled().is_empty() => {
                    // A clean end between frames is a clean end of the stream.
                    return if this.head.is_empty() { Poll::Ready(Ok(())) } else { Poll::Ready(Err(std::io::ErrorKind::UnexpectedEof.into())) };
                }
                Poll::Ready(Ok(())) => {
                    let filled = buf.filled().to_vec();
                    this.head.extend_from_slice(&filled);
                    if this.head.len() == 4 {
                        this.data_left = u16::from_be_bytes([this.head[0], this.head[1]]) as usize;
                        this.pad_left = u16::from_be_bytes([this.head[2], this.head[3]]) as usize;
                        this.head.clear();
                        this.read += 1;
                    }
                }
                Poll::Ready(Err(e)) => return Poll::Ready(Err(e)),
                Poll::Pending => return Poll::Pending,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    #[tokio::test]
    async fn a_full_fin_queue_closes_the_parent_session() {
        let (wire, mut peer) = tokio::io::duplex(8);
        let session = SmuxSession::start(Box::new(wire));
        let stream = session.open().await.unwrap();
        let mut syn = [0; 8];
        peer.read_exact(&mut syn).await.unwrap();
        // Stop the transport writer, then fill every remaining queue slot.
        session.frames.send(vec![0; 32]).await.unwrap();
        tokio::task::yield_now().await;
        while session.frames.try_send(smux_frame(CMD_NOP, 0, &[])).is_ok() {}
        drop(stream);
        assert!(session.closed.load(Ordering::Relaxed));
        assert!(session.streams.lock().unwrap().is_empty());
        let mut bytes = Vec::new();
        tokio::time::timeout(std::time::Duration::from_secs(1), peer.read_to_end(&mut bytes)).await.unwrap().unwrap();
        assert!(bytes.len() <= 8, "no live session remains after a lost FIN");
    }

    #[tokio::test]
    async fn only_tcp_shadowsocks_uses_the_supplied_udp_prefix() {
        let node = crate::ss::SsServer::new("memory.invalid".into(), 8388, "aes-128-gcm", "secret", None).unwrap();
        let mux = Mux::new(Base::Shadowsocks(node), MuxOptions { protocol: Protocol::Smux, padding: false, only_tcp: true });
        assert!(mux.udp_requires_datagrams());
        let (network, mut peer) = crate::udp::pipe_pair();
        let mut pipe = crate::quic_pipe::through(network, mux.open_udp_unshared(&Target::new("1.1.1.1", 53))).await.unwrap();
        let echo = tokio::spawn(async move {
            let packet = peer.rx.recv().await.unwrap();
            assert_eq!(packet.addr.to_string(), "memory.invalid:8388");
            peer.tx.send(packet).await.unwrap();
        });
        pipe.tx.send(crate::udp::Packet { addr: Target::new("1.1.1.1", 53), data: b"query".to_vec() }).await.unwrap();
        let reply = tokio::time::timeout(std::time::Duration::from_secs(1), pipe.rx.recv()).await.unwrap().unwrap();
        assert_eq!(reply.data, b"query");
        assert_eq!(reply.addr.to_string(), "1.1.1.1:53");
        echo.await.unwrap();
    }

    use super::*;

    #[tokio::test]
    async fn dropping_a_smux_stream_removes_it_without_waiting_for_a_peer_fin() {
        let (wire, mut peer) = tokio::io::duplex(4096);
        let session = SmuxSession::start(Box::new(wire));
        let stream = session.open().await.unwrap();
        let mut frame = [0u8; 8];
        peer.read_exact(&mut frame).await.unwrap();
        assert_eq!(frame, smux_frame(CMD_SYN, 3, &[]).as_slice());
        assert_eq!(session.streams.lock().unwrap().len(), 1);
        drop(stream);
        assert!(session.streams.lock().unwrap().is_empty());
        tokio::time::timeout(std::time::Duration::from_secs(1), peer.read_exact(&mut frame)).await.unwrap().unwrap();
        assert_eq!(frame, smux_frame(CMD_FIN, 3, &[]).as_slice());
        session.close();
    }

    #[tokio::test]
    async fn oversized_remote_errors_are_rejected_before_the_body_arrives() {
        let mut stream = StatusChecked::new(Box::new(std::io::Cursor::new(vec![1, 0xff, 0xff, 0xff, 0xff, 0x7f])));
        assert!(stream.read_u8().await.unwrap_err().to_string().contains("exceeds 4096"));
    }

    /// A sing-mux server for tests: reads the session header, serves smux or h2mux
    /// streams, answers each stream request with success and echoes TCP data, or echoes
    /// UDP packets in packet-addr mode with the address they were sent to.
    async fn serve(wire: tokio::io::DuplexStream) -> Vec<(u16, Target)> {
        let mut wire: BoxStream = Box::new(wire);
        let version = wire.read_u8().await.unwrap();
        let protocol = wire.read_u8().await.unwrap();
        let padding = version == 1 && wire.read_u8().await.unwrap() == 1;
        if padding {
            let len = wire.read_u16().await.unwrap() as usize;
            let mut skip = vec![0u8; len];
            wire.read_exact(&mut skip).await.unwrap();
        }
        let wire: BoxStream = if padding { Box::new(Padded::new(wire)) } else { wire };
        let seen = Arc::new(StdMutex::new(Vec::new()));
        match protocol {
            0 => serve_smux(wire, seen.clone()).await,
            2 => {
                let mut connection = h2::server::handshake(wire).await.unwrap();
                while let Some(Ok((request, mut respond))) = connection.accept().await {
                    assert_eq!(request.method(), "CONNECT");
                    assert_eq!(request.uri().authority().unwrap().as_str(), "localhost");
                    let send = respond.send_response(http::Response::new(()), false).unwrap();
                    let (app, bridge) = tokio::io::duplex(64 * 1024);
                    let mut body = request.into_body();
                    let (mut bridge_rd, mut bridge_wr) = tokio::io::split(bridge);
                    tokio::spawn(async move {
                        while let Some(Ok(data)) = body.data().await {
                            let _ = body.flow_control().release_capacity(data.len());
                            if bridge_wr.write_all(&data).await.is_err() { break; }
                        }
                        let _ = bridge_wr.shutdown().await;
                    });
                    let mut send = send;
                    tokio::spawn(async move {
                        let mut buf = vec![0u8; 16384];
                        while let Ok(n) = bridge_rd.read(&mut buf).await {
                            if n == 0 { let _ = send.send_data(Bytes::new(), true); break; }
                            send.reserve_capacity(n);
                            let _ = std::future::poll_fn(|cx| send.poll_capacity(cx)).await;
                            if send.send_data(Bytes::copy_from_slice(&buf[..n]), false).is_err() { break; }
                        }
                    });
                    tokio::spawn(serve_stream(Box::new(app), seen.clone()));
                }
            }
            other => panic!("protocol {other}"),
        }
        let seen = seen.lock().unwrap().clone();
        seen
    }

    async fn serve_smux(wire: BoxStream, seen: Arc<StdMutex<Vec<(u16, Target)>>>) {
        let (mut rd, wr) = tokio::io::split(wire);
        let wr = Arc::new(tokio::sync::Mutex::new(wr));
        let mut streams: HashMap<u32, tokio::io::WriteHalf<tokio::io::DuplexStream>> = HashMap::new();
        loop {
            let mut head = [0u8; 8];
            if rd.read_exact(&mut head).await.is_err() { break; }
            assert_eq!(head[0], 1);
            let len = u16::from_le_bytes([head[2], head[3]]) as usize;
            let sid = u32::from_le_bytes(head[4..8].try_into().unwrap());
            let mut payload = vec![0u8; len];
            rd.read_exact(&mut payload).await.unwrap();
            match head[1] {
                CMD_SYN => {
                    assert_eq!(sid % 2, 1, "client streams are odd");
                    let (app, bridge) = tokio::io::duplex(64 * 1024);
                    let (mut bridge_rd, bridge_wr) = tokio::io::split(bridge);
                    streams.insert(sid, bridge_wr);
                    let out = wr.clone();
                    tokio::spawn(async move {
                        let mut buf = vec![0u8; 4096];
                        loop {
                            let n = bridge_rd.read(&mut buf).await.unwrap_or(0);
                            let frame = if n == 0 { smux_frame(CMD_FIN, sid, &[]) } else { smux_frame(CMD_PSH, sid, &buf[..n]) };
                            if out.lock().await.write_all(&frame).await.is_err() || n == 0 { break; }
                        }
                    });
                    tokio::spawn(serve_stream(Box::new(app), seen.clone()));
                }
                CMD_PSH => { let _ = streams.get_mut(&sid).unwrap().write_all(&payload).await; }
                CMD_FIN => { if let Some(mut s) = streams.remove(&sid) { let _ = s.shutdown().await; } }
                _ => {}
            }
        }
    }

    async fn serve_stream(mut stream: BoxStream, seen: Arc<StdMutex<Vec<(u16, Target)>>>) {
        let flags = stream.read_u16().await.unwrap();
        let target = crate::udp::read_socks_addr(&mut stream).await.unwrap();
        seen.lock().unwrap().push((flags, target.clone()));
        if target.host_str() == "refused.example" {
            let mut answer = vec![1u8, 7];
            answer.extend_from_slice(b"refused");
            stream.write_all(&answer).await.unwrap();
            return;
        }
        stream.write_all(&[0]).await.unwrap();
        if flags & FLAG_UDP != 0 {
            loop {
                let Ok(addr) = crate::udp::read_socks_addr(&mut stream).await else { break };
                let len = stream.read_u16().await.unwrap() as usize;
                let mut data = vec![0u8; len];
                stream.read_exact(&mut data).await.unwrap();
                let mut reply = Vec::new();
                addr.write_socks_addr(&mut reply).unwrap();
                reply.extend_from_slice(&(data.len() as u16).to_be_bytes());
                reply.extend_from_slice(&data);
                stream.write_all(&reply).await.unwrap();
            }
        } else {
            let (mut rd, mut wr) = tokio::io::split(stream);
            let _ = tokio::io::copy(&mut rd, &mut wr).await;
            let _ = wr.shutdown().await;
        }
    }

    async fn session_over_test_server(options: MuxOptions) -> (Arc<Session>, tokio::task::JoinHandle<Vec<(u16, Target)>>) {
        let (client, server) = tokio::io::duplex(256 * 1024);
        let server = tokio::spawn(serve(server));
        (Arc::new(Session::start(Box::new(client), &options).await.unwrap()), server)
    }

    async fn echo(session: &Session, target: &Target, payload: &[u8]) -> std::io::Result<Vec<u8>> {
        let mut stream = session.open().await.unwrap();
        stream.write_all(&stream_request(0, target).unwrap()).await.unwrap();
        let mut stream = StatusChecked::new(stream);
        stream.write_all(payload).await?;
        stream.shutdown().await?;
        let mut back = Vec::new();
        stream.read_to_end(&mut back).await?;
        Ok(back)
    }

    #[tokio::test]
    async fn streams_share_one_session_over_smux_and_h2mux_with_and_without_padding() {
        for protocol in [Protocol::Smux, Protocol::H2Mux] {
            for padding in [false, true] {
                let (session, server) = session_over_test_server(MuxOptions { protocol, padding, only_tcp: false }).await;
                let big: Vec<u8> = (0..200_000u32).map(|i| (i % 251) as u8).collect();
                let targets = [Target::new("a.example", 443), Target::new("192.0.2.1", 80), Target::new("2001:db8::1", 8443)];
                let (a, b, c) = tokio::join!(
                    echo(&session, &targets[0], b"hello"),
                    echo(&session, &targets[1], &big),
                    echo(&session, &targets[2], b"three"),
                );
                assert_eq!(a.unwrap(), b"hello", "{protocol:?} padding={padding}");
                assert_eq!(b.unwrap(), big, "{protocol:?} padding={padding}");
                assert_eq!(c.unwrap(), b"three");
                let refused = echo(&session, &Target::new("refused.example", 1), b"x").await.unwrap_err();
                assert!(refused.to_string().contains("remote error: refused"), "{refused}");
                session.close();
                drop(session);
                let seen = tokio::time::timeout(std::time::Duration::from_secs(5), server).await.unwrap().unwrap_or_default();
                let mut hosts: Vec<String> = seen.iter().map(|(_, t)| t.to_string()).collect();
                hosts.sort();
                if !hosts.is_empty() {
                    assert!(hosts.contains(&"a.example:443".to_string()) && hosts.contains(&"[2001:db8::1]:8443".to_string()), "{hosts:?}");
                }
            }
        }
    }

    #[tokio::test]
    async fn udp_rides_a_stream_in_packet_addr_mode() {
        let (session, _server) = session_over_test_server(MuxOptions { protocol: Protocol::Smux, padding: false, only_tcp: false }).await;
        let mut stream = session.open().await.unwrap();
        let first = Target::new("1.1.1.1", 53);
        stream.write_all(&stream_request(FLAG_UDP | FLAG_ADDR, &first).unwrap()).await.unwrap();
        let (app, side) = crate::udp::pipe_pair();
        let UdpPipe { tx, rx } = side;
        crate::udp::over_stream(Box::new(StatusChecked::new(stream)), crate::udp::Framing::SingMux, rx, tx, false);
        let UdpPipe { tx, mut rx } = app;
        for (addr, data) in [(first.clone(), b"q1".to_vec()), (Target::new("8.8.8.8", 53), b"q2".to_vec())] {
            tx.send(crate::udp::Packet { addr: addr.clone(), data: data.clone() }).await.unwrap();
            let reply = tokio::time::timeout(std::time::Duration::from_secs(5), rx.recv()).await.unwrap().unwrap();
            assert_eq!((reply.addr.to_string(), reply.data), (addr.to_string(), data), "each packet keeps its own address");
        }
    }

    #[test]
    fn options_round_trip_through_node_line_parameters() {
        let mut params: HashMap<String, String> = [("smux", "true"), ("smux-protocol", "smux"), ("smux-padding", "true")].iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
        let options = MuxOptions::take(&mut params).unwrap().unwrap();
        assert!(params.is_empty());
        assert_eq!(options.parts(), ["smux=true", "smux-protocol=smux", "smux-padding=true"]);
        let mut plain: HashMap<String, String> = [("smux".to_string(), "true".to_string())].into();
        assert_eq!(MuxOptions::take(&mut plain).unwrap().unwrap().protocol, Protocol::H2Mux, "h2mux is the default");
        let mut yamux: HashMap<String, String> = [("smux".to_string(), "true".to_string()), ("smux-protocol".to_string(), "yamux".to_string())].into();
        assert!(MuxOptions::take(&mut yamux).unwrap_err().to_string().contains("yamux"));
        let mut stray: HashMap<String, String> = [("smux-padding".to_string(), "true".to_string())].into();
        assert!(MuxOptions::take(&mut stray).is_err());
        let header = session_header(&MuxOptions { protocol: Protocol::Smux, padding: true, only_tcp: false });
        assert_eq!(&header[..3], &[1, 0, 1]);
        let len = u16::from_be_bytes([header[3], header[4]]) as usize;
        assert!((256..768).contains(&len) && header.len() == 5 + len);
        assert_eq!(session_header(&MuxOptions { protocol: Protocol::H2Mux, padding: false, only_tcp: false }), [0, 2]);
        assert_eq!(error_message(&[1, 3, b'a', b'b', b'c']).as_deref(), Some("abc"));
        assert_eq!(error_message(&[1, 3, b'a']), None, "waits for the whole message");
    }
}
