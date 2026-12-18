//! AnyTLS v2: authenticated TLS sessions, framed streams and idle-session reuse.
//! Wire format and padding follow anytls-go/docs/protocol.md and Session.writeConn.

use std::collections::HashMap;
use std::future::Future;
use std::io;
use std::pin::Pin;
use std::sync::{Arc, Weak};
use parking_lot::{Mutex, RwLock};
use std::task::{Context, Poll};
use std::time::Duration;

use anyhow::{anyhow, bail, Context as _, Result};
use bytes::Bytes;
use md5::Md5;
use rand::Rng;
use sha2::{Digest, Sha256};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf};
use tokio::sync::{mpsc, oneshot, watch};
use tokio::time::Instant;

use crate::transport::Transport;
use crate::udp::{pipe_pair, UdpPipe};
use crate::util::{BoxStream, Target};

const WASTE: u8 = 0;
const SYN: u8 = 1;
const PSH: u8 = 2;
const FIN: u8 = 3;
const SETTINGS: u8 = 4;
const ALERT: u8 = 5;
const UPDATE_PADDING: u8 = 6;
const SYNACK: u8 = 7;
const HEART_REQUEST: u8 = 8;
const HEART_RESPONSE: u8 = 9;
const SERVER_SETTINGS: u8 = 10;
const HEADER: usize = 7;
const IDLE_TIMEOUT: Duration = Duration::from_secs(30);
const IO_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_IDLE: usize = 4;
const WRITE_CHUNK: usize = 16 * 1024;
const MAX_PADDING_SCHEME: usize = u16::MAX as usize;
const MAX_PADDING_SIZES: usize = 128;
const MAX_PADDING_WRITE: usize = 256 * 1024;
const DEFAULT_PADDING: &str = "stop=8\n0=30-30\n1=100-400\n2=400-500,c,500-1000,c,500-1000,c,500-1000,c,500-1000\n3=9-9,500-1000\n4=500-1000\n5=500-1000\n6=500-1000\n7=500-1000";

pub(crate) fn normalize_padding_scheme(raw: &str) -> Result<String> {
    let scheme = raw.replace("\\n", "\n");
    PaddingScheme::parse(scheme.as_bytes())?;
    Ok(scheme)
}

fn frame(cmd: u8, sid: u32, data: &[u8]) -> Vec<u8> {
    assert!(data.len() <= u16::MAX as usize);
    let mut out = Vec::with_capacity(HEADER + data.len());
    out.push(cmd);
    out.extend_from_slice(&sid.to_be_bytes());
    out.extend_from_slice(&(data.len() as u16).to_be_bytes());
    out.extend_from_slice(data);
    out
}

async fn read_frame<R: AsyncRead + Unpin>(r: &mut R) -> io::Result<(u8, u32, Vec<u8>)> {
    let mut h = [0; HEADER];
    r.read_exact(&mut h).await?;
    let sid = u32::from_be_bytes(h[1..5].try_into().unwrap());
    let mut data = vec![0; u16::from_be_bytes([h[5], h[6]]) as usize];
    r.read_exact(&mut data).await?;
    Ok((h[0], sid, data))
}

#[derive(Clone, Debug)]
enum Size {
    Range(u16, u16),
    Check,
}

#[derive(Clone, Debug)]
struct PaddingScheme {
    stop: u32,
    packets: HashMap<u32, Vec<Size>>,
    md5: String,
}

impl PaddingScheme {
    fn parse(raw: &[u8]) -> Result<Self> {
        if raw.len() > MAX_PADDING_SCHEME { bail!("padding scheme too large"); }
        let text = std::str::from_utf8(raw)?;
        let mut stop = None;
        let mut packets = HashMap::new();
        for line in text.lines().filter(|l| !l.is_empty()) {
            let (key, value) = line
                .split_once('=')
                .ok_or_else(|| anyhow!("bad padding scheme line"))?;
            if key == "stop" {
                stop = Some(value.parse()?);
                continue;
            }
            let mut sizes = Vec::new();
            let mut budget = 0usize;
            for part in value.split(',') {
                if sizes.len() >= MAX_PADDING_SIZES { bail!("too many padding sizes"); }
                if part == "c" {
                    sizes.push(Size::Check);
                } else {
                    let (a, b) = part
                        .split_once('-')
                        .ok_or_else(|| anyhow!("bad padding range"))?;
                    let (a, b): (u16, u16) = (a.parse()?, b.parse()?);
                    if a == 0 || b == 0 {
                        bail!("zero padding size");
                    }
                    budget += usize::from(a.max(b)) + HEADER;
                    if budget > MAX_PADDING_WRITE { bail!("padding write budget exceeded"); }
                    sizes.push(Size::Range(a.min(b), a.max(b)));
                }
            }
            packets.insert(key.parse()?, sizes);
        }
        Ok(Self {
            stop: stop.ok_or_else(|| anyhow!("padding scheme needs stop"))?,
            packets,
            md5: hex::encode(Md5::digest(raw)),
        })
    }

    fn sizes(&self, packet: u32) -> Vec<Option<usize>> {
        self.packets
            .get(&packet)
            .into_iter()
            .flatten()
            .map(|size| match *size {
                Size::Check => None,
                // anytls-go uses an exclusive upper bound except for constant ranges.
                Size::Range(a, b) => Some(if a == b {
                    a
                } else {
                    rand::thread_rng().gen_range(a..b)
                } as usize),
            })
            .collect()
    }

    fn padding0(&self) -> usize {
        self.sizes(0).first().copied().flatten().unwrap_or(0)
    }

    fn authentication(&self, hash: &[u8; 32]) -> Vec<u8> {
        let padding = self.padding0();
        let mut auth = hash.to_vec();
        auth.extend_from_slice(&(padding as u16).to_be_bytes());
        auth.resize(auth.len() + padding, 0);
        auth
    }

    /// Each vector is one TLS plaintext write. Frames may span these writes.
    fn apply(&self, packet: u32, mut payload: &[u8]) -> Vec<Vec<u8>> {
        let mut out = Vec::new();
        if packet < self.stop {
            for size in self.sizes(packet) {
                let Some(size) = size else {
                    if payload.is_empty() {
                        break;
                    }
                    continue;
                };
                if payload.len() > size {
                    out.push(payload[..size].to_vec());
                    payload = &payload[size..];
                } else if !payload.is_empty() {
                    let mut tail = payload.to_vec();
                    // Match the reference: a gap <= header size is left unpadded.
                    if size > payload.len() + HEADER {
                        tail.extend(frame(WASTE, 0, &vec![0; size - payload.len() - HEADER]));
                    }
                    out.push(tail);
                    payload = &[];
                } else {
                    // For an entirely padded record the chosen size is the data length.
                    out.push(frame(WASTE, 0, &vec![0; size]));
                }
            }
        }
        if !payload.is_empty() {
            out.push(payload.to_vec());
        }
        out
    }
}

struct Client {
    scheme: RwLock<PaddingScheme>,
    // In creation order; the most recently created idle session is preferred.
    sessions: Mutex<Vec<Arc<Session>>>,
    opening: tokio::sync::Mutex<()>,
}

#[derive(Clone)]
pub struct AnyTlsServer {
    transport: Arc<Transport>,
    hash: [u8; 32],
    udp: bool,
    client: Arc<Client>,
}

impl AnyTlsServer {
    pub fn new(transport: Transport, password: &str, udp: bool) -> Self {
        Self {
            transport: Arc::new(transport),
            hash: Sha256::digest(password.as_bytes()).into(),
            udp,
            client: Arc::new(Client {
                scheme: RwLock::new(PaddingScheme::parse(DEFAULT_PADDING.as_bytes()).unwrap()),
                sessions: Mutex::new(Vec::new()),
                opening: tokio::sync::Mutex::new(()),
            }),
        }
    }

    /// An optional provider-supplied initial scheme. Server updates still replace it.
    pub fn with_padding_scheme(self, scheme: Option<&str>) -> Result<Self> {
        if let Some(scheme) = scheme {
            *self.client.scheme.write() = PaddingScheme::parse(scheme.as_bytes())?;
        }
        Ok(self)
    }

    /// A chained dial must not reuse a session previously opened directly or
    /// through another entry node. Keep the transport parameters, isolate its pool.
    pub fn isolated(&self) -> Self {
        Self { transport: self.transport.clone(), hash: self.hash, udp: self.udp,
            client: Arc::new(Client { scheme: RwLock::new(self.client.scheme.read().clone()),
                sessions: Mutex::new(Vec::new()), opening: tokio::sync::Mutex::new(()) }) }
    }

    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        let mut address = Vec::new();
        target.write_socks_addr(&mut address)?;
        // Serialize idle selection and reservation; new TLS sessions dial outside this lock.
        let opening = self.client.opening.lock().await;
        trim_idle(&self.client);
        let idle = self
            .client
            .sessions
            .lock()
            .iter()
            .rev()
            .find(|s| s.is_idle())
            .cloned();
        let (stream, written) = match idle {
            Some(session) => {
                let opened = session.open(&address)?;
                drop(opening);
                opened
            }
            None => {
                // Independent new TLS sessions can dial concurrently. Reserve a stream
                // before publishing the session, so another caller cannot claim it idle.
                drop(opening);
                let scheme = self.client.scheme.read().clone();
                let mut wire = tokio::time::timeout(IO_TIMEOUT, self.transport.connect())
                    .await
                    .context("AnyTLS TLS connect timeout")?
                    .context("AnyTLS TLS connect")?;
                // Authentication is packet 0, with its own u16 padding length (not
                // a Waste frame). The reference writes it separately from packet 1.
                let auth = scheme.authentication(&self.hash);
                tokio::time::timeout(IO_TIMEOUT, async {
                    wire.write_all(&auth).await?;
                    wire.flush().await
                })
                .await
                .context("AnyTLS authentication write timeout")?
                .context("AnyTLS authentication write")?;
                let session = Session::start(wire, scheme, Arc::downgrade(&self.client));
                let opened = session.open(&address)?;
                self.client.sessions.lock().push(session);
                opened
            }
        };
        written
            .await
            .map_err(|_| anyhow!("AnyTLS session closed"))?
            .context("AnyTLS opening stream write")?;
        Ok(Box::new(stream))
    }

    /// UoT v2 non-connect mode: one stream per UdpPipe, with each packet carrying
    /// its destination or reply source address for full-cone UDP semantics.
    pub async fn open_udp(&self) -> Result<UdpPipe> {
        if !self.udp {
            bail!("AnyTLS UDP is disabled (udp=false)");
        }
        let (app, mut side) = pipe_pair();
        let server = self.clone();
        let closed = side.tx.clone();
        tokio::spawn(async move {
            let run = async move {
                let packet = loop {
                    let packet = tokio::select! {
                        _ = side.tx.closed() => return,
                        packet = side.rx.recv() => match packet { Some(p) => p, None => return },
                    };
                    if packet.data.len() > u16::MAX as usize {
                        continue;
                    }
                    break packet;
                };
                let result = async {
                    let mut stream = server
                        .connect(&Target::new("sp.v2.udp-over-tcp.arpa", 0))
                        .await?;
                    // The request uses SOCKS address tags; subsequent packets use UoT tags.
                    let mut header = vec![0]; // isConnect=false
                    packet.addr.write_socks_addr(&mut header)?;
                    stream.write_all(&header).await?;
                    stream
                        .write_all(&crate::udp::uot_frame(&packet.addr, &packet.data)?)
                        .await?;
                    stream.flush().await?;
                    crate::udp::over_stream(stream, crate::udp::Framing::Uot, side.rx, side.tx, true);
                    Ok::<_, anyhow::Error>(())
                }
                .await;
                if let Err(e) = result {
                    log::debug!("AnyTLS UDP {}: {e:#}", packet.addr);
                }
            };
            tokio::select! { _ = closed.closed() => {}, _ = run => {} }
        });
        Ok(app)
    }

    pub async fn open_udp_over(&self, wire: BoxStream) -> Result<UdpPipe> {
        if !self.udp {
            bail!("AnyTLS UDP is disabled (udp=false)");
        }
        let server = self.isolated();
        let mut stream = crate::transport::through(wire, server.connect(&Target::new("sp.v2.udp-over-tcp.arpa", 0))).await?;
        let (app, mut side) = pipe_pair();
        let closed = side.tx.clone();
        tokio::spawn(async move {
            let run = async move {
                let packet = loop {
                    let packet = tokio::select! {
                        _ = side.tx.closed() => return,
                        packet = side.rx.recv() => match packet { Some(p) => p, None => return },
                    };
                    if packet.data.len() <= u16::MAX as usize { break packet; }
                };
                let result = async {
                    let mut header = vec![0];
                    packet.addr.write_socks_addr(&mut header)?;
                    stream.write_all(&header).await?;
                    stream.write_all(&crate::udp::uot_frame(&packet.addr, &packet.data)?).await?;
                    stream.flush().await?;
                    crate::udp::over_stream(stream, crate::udp::Framing::Uot, side.rx, side.tx, true);
                    Ok::<_, anyhow::Error>(())
                }.await;
                if let Err(e) = result { log::debug!("AnyTLS relay UDP {}: {e:#}", packet.addr); }
            };
            tokio::select! { _ = closed.closed() => {}, _ = run => {} }
        });
        Ok(app)
    }
}

fn trim_idle(client: &Client) {
    let mut sessions = client.sessions.lock();
    let mut idle = 0;
    // Reverse retain keeps the newest idle sessions.
    for session in sessions.iter().rev() {
        if session.is_idle() {
            idle += 1;
            if idle > MAX_IDLE {
                session.close("idle pool full");
            }
        }
    }
    sessions.retain(|s| !s.state.lock().closed);
}

struct StreamStatus {
    closed: bool,
    error: Option<String>,
}

struct Entry {
    tx: mpsc::Sender<Bytes>,
    status: Arc<Mutex<StreamStatus>>,
    opened: Instant,
    acknowledged: bool,
}

struct State {
    streams: HashMap<u32, Entry>,
    next_id: u32,
    idle_since: Instant,
    closed: bool,
    version: u8,
}

struct Write {
    bytes: Vec<u8>,
    done: Option<oneshot::Sender<io::Result<()>>>,
}

struct Session {
    state: Mutex<State>,
    writes: mpsc::Sender<Write>,
    stop: watch::Sender<bool>,
    client: Weak<Client>,
    settings: Vec<u8>,
}

impl Session {
    fn start(wire: BoxStream, scheme: PaddingScheme, client: Weak<Client>) -> Arc<Self> {
        let (writes, mut rx) = mpsc::channel::<Write>(64);
        let (stop, mut stopped) = watch::channel(false);
        let settings = format!(
            "v=2\nclient=sluice/{}\npadding-md5={}",
            env!("SLUICE_VERSION"),
            scheme.md5
        );
        let session = Arc::new(Self {
            state: Mutex::new(State {
                streams: HashMap::new(),
                next_id: 1,
                idle_since: Instant::now(),
                closed: false,
                version: 1,
            }),
            writes,
            stop,
            client,
            settings: frame(SETTINGS, 0, settings.as_bytes()),
        });
        let (mut rd, mut wr) = tokio::io::split(wire);
        let s = session.clone();
        tokio::spawn(async move {
            let writer = async {
                let mut packet = 1;
                while let Some(write) = rx.recv().await {
                    let result = tokio::time::timeout(IO_TIMEOUT, async {
                        for record in scheme.apply(packet, &write.bytes) {
                            wr.write_all(&record).await?;
                            // Flush each plaintext write so TLS record boundaries match padding.
                            wr.flush().await?;
                        }
                        Ok::<_, io::Error>(())
                    })
                    .await
                    .unwrap_or_else(|_| {
                        Err(io::Error::new(
                            io::ErrorKind::TimedOut,
                            "AnyTLS write timeout",
                        ))
                    });
                    packet = packet.saturating_add(1);
                    let failed = result.is_err();
                    if let Some(done) = write.done {
                        let _ = done.send(
                            result
                                .as_ref()
                                .copied()
                                .map_err(|e| io::Error::new(e.kind(), e.to_string())),
                        );
                    }
                    if failed {
                        return result;
                    }
                }
                Ok::<_, io::Error>(())
            };
            let reader = async {
                loop {
                    let (cmd, sid, data) = read_frame(&mut rd).await?;
                    s.receive(cmd, sid, data).await?;
                }
                #[allow(unreachable_code)]
                Ok::<_, io::Error>(())
            };
            let maintenance = async {
                loop {
                    tokio::time::sleep(Duration::from_secs(1)).await;
                    let state = s.state.lock();
                    if state.streams.is_empty() && state.idle_since.elapsed() >= IDLE_TIMEOUT {
                        return "AnyTLS idle session expired";
                    }
                    if state.version >= 2
                        && state
                            .streams
                            .values()
                            .any(|e| !e.acknowledged && e.opened.elapsed() >= IO_TIMEOUT)
                    {
                        return "AnyTLS SYNACK timeout";
                    }
                }
            };
            let reason = tokio::select! {
                r = writer => r.err().map_or_else(|| "AnyTLS writer closed".to_string(), |e| format!("AnyTLS write: {e}")),
                r = reader => r.err().map_or_else(|| "AnyTLS peer closed".to_string(), |e| format!("AnyTLS read: {e}")),
                _ = stopped.changed() => "AnyTLS session closed".to_string(),
                reason = maintenance => reason.to_string(),
            };
            log::debug!("{reason}");
            s.close(&reason);
        });
        session
    }

    fn is_idle(&self) -> bool {
        let state = self.state.lock();
        !state.closed
            && state.next_id != u32::MAX
            && state.streams.is_empty()
            && state.idle_since.elapsed() < IDLE_TIMEOUT
    }

    fn open(
        self: &Arc<Self>,
        address: &[u8],
    ) -> Result<(AnyTlsStream, oneshot::Receiver<io::Result<()>>)> {
        let mut state = self.state.lock();
        if state.closed || state.next_id == u32::MAX {
            bail!("AnyTLS session unavailable");
        }
        let sid = state.next_id;
        state.next_id += 1;
        let (tx, rx) = mpsc::channel(16); // At most 1 MiB of queued data per stream.
        let status = Arc::new(Mutex::new(StreamStatus {
            closed: false,
            error: None,
        }));
        state.streams.insert(
            sid,
            Entry {
                tx,
                status: status.clone(),
                opened: Instant::now(),
                acknowledged: false,
            },
        );
        let mut bytes = if sid == 1 {
            self.settings.clone()
        } else {
            Vec::new()
        };
        bytes.extend(frame(SYN, sid, &[]));
        bytes.extend(frame(PSH, sid, address));
        let (done, written) = oneshot::channel();
        // Queue under the state lock so a concurrent close cannot overtake SYN.
        let queued = self
            .writes
            .try_send(Write {
                bytes,
                done: Some(done),
            })
            .is_ok();
        drop(state);
        if !queued {
            self.close("AnyTLS writer unavailable");
        }
        let stream = AnyTlsStream {
            session: self.clone(),
            sid,
            rx,
            status,
            buffer: Bytes::new(),
            pending: None,
            permit: None,
            shutdown: false,
        };
        if !queued {
            bail!("AnyTLS writer closed");
        }
        Ok((stream, written))
    }

    fn close(&self, error: &str) {
        let mut state = self.state.lock();
        if state.closed {
            return;
        }
        state.closed = true;
        for (_, entry) in state.streams.drain() {
            *entry.status.lock() = StreamStatus {
                closed: true,
                error: Some(error.into()),
            };
        }
        self.stop.send_replace(true);
    }

    fn finish(&self, sid: u32, notify: bool, error: Option<String>) {
        let mut state = self.state.lock();
        let mut writer_failed = false;
        if let Some(entry) = state.streams.remove(&sid) {
            *entry.status.lock() = StreamStatus {
                closed: true,
                error,
            };
            if notify && !state.closed {
                writer_failed = self
                    .writes
                    .try_send(Write {
                        bytes: frame(FIN, sid, &[]),
                        done: None,
                    })
                    .is_err();
            }
            if state.streams.is_empty() {
                state.idle_since = Instant::now();
            }
        }
        drop(state);
        if writer_failed {
            self.close("AnyTLS control queue full");
        }
        if let Some(client) = self.client.upgrade() {
            trim_idle(&client);
        }
    }

    async fn receive(&self, cmd: u8, sid: u32, data: Vec<u8>) -> io::Result<()> {
        match cmd {
            PSH => {
                if data.is_empty() {
                    return Ok(());
                }
                let tx = self
                    .state
                    .lock()
                    .streams
                    .get(&sid)
                    .map(|e| e.tx.clone());
                if let Some(tx) = tx {
                    // AnyTLS has no per-stream flow control. Like anytls-go's pipe writer,
                    // pause session reads rather than dropping data when a consumer is slow.
                    if tx.send(Bytes::from(data)).await.is_err() {
                        self.finish(sid, true, None);
                    }
                }
            }
            FIN => self.finish(sid, false, None),
            SYNACK if self.state.lock().version >= 2 => {
                if !data.is_empty() {
                    self.finish(
                        sid,
                        true,
                        Some(format!("AnyTLS remote: {}", String::from_utf8_lossy(&data))),
                    );
                } else if let Some(entry) = self.state.lock().streams.get_mut(&sid) {
                    entry.acknowledged = true;
                }
            }
            ALERT => {
                let error = format!("AnyTLS alert: {}", String::from_utf8_lossy(&data));
                log::warn!("{error}");
                self.close(&error);
                return Err(io::Error::other(error));
            }
            UPDATE_PADDING => match PaddingScheme::parse(&data) {
                Ok(scheme) => {
                    if let Some(client) = self.client.upgrade() {
                        let mut current = client.scheme.write();
                        if current.md5 != scheme.md5 {
                            log::info!("AnyTLS padding scheme updated: {}", scheme.md5);
                            *current = scheme;
                        }
                    }
                }
                Err(e) => log::warn!("AnyTLS invalid padding update: {e:#}"),
            },
            HEART_REQUEST => {
                self.writes
                    .try_send(Write {
                        bytes: frame(HEART_RESPONSE, sid, &[]),
                        done: None,
                    })
                    .map_err(|_| io::Error::other("AnyTLS writer closed"))?;
            }
            SERVER_SETTINGS => {
                for line in String::from_utf8_lossy(&data).lines() {
                    if let Some(v) = line.strip_prefix("v=").and_then(|v| v.parse().ok()) {
                        self.state.lock().version = v;
                    }
                }
            }
            WASTE | HEART_RESPONSE | SYNACK => {}
            _ => {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "unexpected AnyTLS command",
                ))
            }
        }
        Ok(())
    }
}

type PendingWrite = Pin<Box<dyn Future<Output = io::Result<()>> + Send>>;
type PendingPermit = Pin<Box<dyn Future<Output = io::Result<mpsc::OwnedPermit<Write>>> + Send>>;

struct AnyTlsStream {
    session: Arc<Session>,
    sid: u32,
    rx: mpsc::Receiver<Bytes>,
    status: Arc<Mutex<StreamStatus>>,
    buffer: Bytes,
    pending: Option<PendingWrite>,
    permit: Option<PendingPermit>,
    shutdown: bool,
}

impl AnyTlsStream {
    fn poll_pending(&mut self, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let Some(pending) = self.pending.as_mut() else {
            return Poll::Ready(Ok(()));
        };
        let result = pending.as_mut().poll(cx);
        if result.is_ready() {
            self.pending = None;
        }
        result
    }
}

impl AsyncRead for AnyTlsStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        out: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        if out.remaining() == 0 {
            return Poll::Ready(Ok(()));
        }
        if self.buffer.is_empty() {
            match self.rx.poll_recv(cx) {
                Poll::Pending => return Poll::Pending,
                Poll::Ready(Some(data)) => self.buffer = data,
                Poll::Ready(None) => {
                    let status = self.status.lock();
                    return Poll::Ready(match &status.error {
                        Some(e) => Err(io::Error::other(e.clone())),
                        None => Ok(()),
                    });
                }
            }
        }
        let n = self.buffer.len().min(out.remaining());
        out.put_slice(&self.buffer.split_to(n));
        Poll::Ready(Ok(()))
    }
}

impl AsyncWrite for AnyTlsStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        data: &[u8],
    ) -> Poll<io::Result<usize>> {
        match self.poll_pending(cx) {
            Poll::Pending => return Poll::Pending,
            Poll::Ready(Err(e)) => return Poll::Ready(Err(e)),
            Poll::Ready(Ok(())) => {}
        }
        {
            let status = self.status.lock();
            if status.closed {
                return Poll::Ready(Err(io::Error::new(
                    io::ErrorKind::BrokenPipe,
                    status
                        .error
                        .clone()
                        .unwrap_or_else(|| "AnyTLS stream closed".into()),
                )));
            }
        }
        if data.is_empty() {
            return Poll::Ready(Ok(0));
        }
        // Reserve capacity before accepting bytes. Pending must never enqueue caller data:
        // AsyncWriteExt::write is cancellation safe and may be retried with a different buffer.
        if self.permit.is_none() {
            let writes = self.session.writes.clone();
            self.permit = Some(Box::pin(async move {
                writes
                    .reserve_owned()
                    .await
                    .map_err(|_| io::Error::other("AnyTLS writer closed"))
            }));
        }
        let permit = match self.permit.as_mut().unwrap().as_mut().poll(cx) {
            Poll::Pending => return Poll::Pending,
            Poll::Ready(result) => {
                self.permit = None;
                result?
            }
        };
        let n = data.len().min(WRITE_CHUNK);
        let (done, written) = oneshot::channel();
        permit.send(Write {
            bytes: frame(PSH, self.sid, &data[..n]),
            done: Some(done),
        });
        self.pending = Some(Box::pin(async move {
            written
                .await
                .map_err(|_| io::Error::other("AnyTLS session closed"))?
        }));
        Poll::Ready(Ok(n))
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        self.poll_pending(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        match self.poll_pending(cx) {
            Poll::Pending => return Poll::Pending,
            Poll::Ready(Err(e)) => return Poll::Ready(Err(e)),
            Poll::Ready(Ok(_)) => {}
        }
        if !self.shutdown {
            self.shutdown = true;
            self.session.finish(self.sid, true, None);
            self.rx.close();
        }
        Poll::Ready(Ok(()))
    }
}

impl Drop for AnyTlsStream {
    fn drop(&mut self) {
        self.session.finish(self.sid, true, None);
    }
}

#[cfg(test)]
mod tests;
