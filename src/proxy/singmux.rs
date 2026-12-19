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
use parking_lot::Mutex as StdMutex;
use std::collections::HashMap;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::Arc;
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
            if protocol.is_some() || padding || only_tcp {
                bail!("smux options need smux=true");
            }
            return Ok(None);
        }
        Ok(Some(MuxOptions { protocol: Protocol::parse(protocol.as_deref().unwrap_or(""))?, padding, only_tcp }))
    }

    pub fn parts(&self) -> Vec<String> {
        let mut parts = vec!["smux=true".to_string()];
        if self.protocol != Protocol::H2Mux {
            parts.push(format!("smux-protocol={}", self.protocol.as_str()));
        }
        if self.padding {
            parts.push("smux-padding=true".into());
        }
        if self.only_tcp {
            parts.push("smux-only-tcp=true".into());
        }
        parts
    }
}

/// The node underneath: its connections to the magic destination carry the session.
pub enum Base {
    Shadowsocks(crate::proxy::ss::SsServer),
    Vmess(crate::proxy::vmess::VmessServer),
    Vless(crate::proxy::vless::VlessServer),
    Trojan(crate::proxy::trojan::TrojanServer),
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
        if self.options.only_tcp {
            return self.base.open_udp(first).await;
        }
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
    if !options.padding {
        return vec![0, options.protocol.number()];
    }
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
                    if let Err(e) = connection.await {
                        debug!("sing-mux h2mux: session ended: {e}");
                    }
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
            Session::H2 { closed, driver, .. } => {
                closed.store(true, Ordering::Relaxed);
                driver.abort();
            }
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
    fn drop(&mut self) {
        self.close();
    }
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
                    let capacity = std::future::poll_fn(|cx| send.poll_capacity(cx)).await.ok_or_else(|| anyhow!("h2mux stream closed"))??;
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
        if let Err(e) = tokio::try_join!(upload, download) {
            debug!("sing-mux h2mux stream: {e:#}");
        }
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
        self.streams.lock().remove(&self.sid);
        if !self.finished.swap(true, Ordering::Relaxed) && self.frames.try_send(smux_frame(CMD_FIN, self.sid, &[])).is_err() {
            // A lost FIN leaves an unreachable server stream on a live session.
            // Bound cleanup by closing that session instead of spawning waiters.
            self.closed.store(true, Ordering::Relaxed);
            for task in &self.session_tasks {
                task.abort();
            }
            self.streams.lock().clear();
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
                if wr.write_all(&frame).await.is_err() || wr.flush().await.is_err() {
                    break;
                }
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
                            let sender = table.lock().get(&sid).cloned();
                            if let Some(sender) = sender {
                                if sender.send(payload).await.is_err() {
                                    table.lock().remove(&sid);
                                }
                            }
                        }
                        // Dropping the sender ends that stream's reads.
                        CMD_FIN => {
                            table.lock().remove(&sid);
                        }
                        CMD_SYN | CMD_NOP | CMD_PSH => {}
                        _ => return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "smux: unknown command")),
                    }
                }
            }
            .await;
            if let Err(e) = result {
                debug!("sing-mux smux: session ended: {e}");
            }
            reader_closed.store(true, Ordering::Relaxed);
            table.lock().clear();
        });
        SmuxSession { frames, streams, next: AtomicU32::new(1), closed, tasks: [writer, reader] }
    }

    fn close(&self) {
        self.closed.store(true, Ordering::Relaxed);
        for task in &self.tasks {
            task.abort();
        }
        self.streams.lock().clear();
    }

    async fn open(&self) -> Result<BoxStream> {
        if self.closed.load(Ordering::Relaxed) {
            bail!("smux session closed");
        }
        // The client's first stream is 3, then 5, 7… (xtaci/smux).
        let sid = self.next.fetch_add(2, Ordering::Relaxed) + 2;
        let (incoming, mut received) = mpsc::channel::<Vec<u8>>(128);
        let permit = self.frames.reserve().await.map_err(|_| anyhow!("smux session closed"))?;
        self.streams.lock().insert(sid, incoming);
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
                        Ok(n) => {
                            if frames.send(smux_frame(CMD_PSH, sid, &buf[..n])).await.is_err() {
                                return;
                            }
                        }
                    }
                }
                if let Ok(permit) = frames.reserve().await {
                    if !closing.swap(true, Ordering::Relaxed) {
                        permit.send(smux_frame(CMD_FIN, sid, &[]));
                    }
                }
            };
            let download = async {
                while let Some(data) = received.recv().await {
                    if output.write_all(&data).await.is_err() {
                        break;
                    }
                }
                let _ = output.shutdown().await;
            };
            tokio::join!(upload, download);
            streams.lock().remove(&sid);
        });
        Ok(crate::util::keep_stream(
            Box::new(app),
            SmuxStreamOwner {
                tasks,
                frames: self.frames.clone(),
                streams: self.streams.clone(),
                sid,
                finished,
                closed: self.closed.clone(),
                session_tasks: self.tasks.each_ref().map(|task| task.abort_handle()),
            },
        ))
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
    fn new(inner: BoxStream) -> Self {
        StatusChecked { inner, state: Status::Pending(Vec::new()) }
    }
}

/// The error message in `buf` after the status byte, once it is complete.
fn error_message(buf: &[u8]) -> Option<String> {
    let (mut len, mut shift, mut at) = (0usize, 0u32, 1usize);
    loop {
        let byte = *buf.get(at)?;
        at += 1;
        len |= ((byte & 0x7f) as usize) << shift;
        if byte & 0x80 == 0 {
            break;
        }
        shift += 7;
        if shift > 28 {
            return Some("malformed error".into());
        }
    }
    if len > 4096 {
        return Some("error message exceeds 4096 bytes".into());
    }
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
                    if let Status::Pending(buf) = &mut this.state {
                        buf.extend_from_slice(read.filled());
                    }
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
                Poll::Ready(Ok(n)) => {
                    self.pending.drain(..n);
                }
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
        if this.drain(cx)?.is_pending() {
            return Poll::Pending;
        }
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
        if self.drain(cx)?.is_pending() {
            return Poll::Pending;
        }
        Pin::new(&mut self.inner).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        if self.drain(cx)?.is_pending() {
            return Poll::Pending;
        }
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
                        if n == 0 {
                            return Poll::Ready(Err(std::io::ErrorKind::UnexpectedEof.into()));
                        }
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
                    Poll::Ready(Ok(())) => {
                        this.pad_left -= buf.filled().len();
                        continue;
                    }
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
mod tests;
