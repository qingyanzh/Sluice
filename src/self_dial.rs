//! A node whose server is one of this core's own proxy ports sends every connection back in. When
//! the rules then choose the same node again, one request becomes an endless chain of connections
//! (measured: 28,000 a minute and 1 GB of memory within eight minutes).
//!
//! Going round once is allowed: a loopback node whose traffic then leaves by another policy works.
//! A connection that already came from this core may not dial the core's own ports again.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::time::{Duration, Instant};

use parking_lot::{Mutex, RwLock};

/// The proxy listeners' addresses, as bound.
static LISTENERS: RwLock<Vec<SocketAddr>> = RwLock::new(Vec::new());
/// Local addresses of the connections this core opened to its own listeners. The accepting side
/// looks its peer up within the same connection setup, so an entry is needed only briefly.
static DIALED: Mutex<Option<HashMap<SocketAddr, Instant>>> = Mutex::new(None);
const KEEP: Duration = Duration::from_secs(60);

tokio::task_local! {
    /// The connection being opened serves a client that is this core.
    static RETURNED: ();
}

pub(crate) fn listening(addr: SocketAddr) {
    let mut listeners = LISTENERS.write();
    if !listeners.contains(&addr) {
        listeners.push(addr);
    }
}

/// Whether `addr` reaches one of the proxy listeners: its port, on the bound address, or on any
/// loopback address of a listener bound to every interface.
pub(crate) fn is_own(addr: &SocketAddr) -> bool {
    LISTENERS
        .read()
        .iter()
        .any(|own| own.port() == addr.port() && (own.ip() == addr.ip().to_canonical() || own.ip().is_unspecified() && addr.ip().to_canonical().is_loopback()))
}

/// Whether the connection being opened would go round a second time.
pub(crate) fn loops(addr: &SocketAddr) -> bool {
    RETURNED.try_with(|()| ()).is_ok() && is_own(addr)
}

/// Remembers a socket about to connect to an own listener, by its local address.
pub(crate) fn dialing(local: SocketAddr) {
    let now = Instant::now();
    let mut dialed = DIALED.lock();
    let dialed = dialed.get_or_insert_with(HashMap::new);
    dialed.retain(|_, at| now.duration_since(*at) < KEEP);
    dialed.insert(local, now);
}

/// Runs `opening` for the client at `src`, marked when that client is this core itself.
pub(crate) async fn serving<F: std::future::Future>(src: Option<SocketAddr>, opening: F) -> F::Output {
    let returned = src.is_some_and(|src| DIALED.lock().as_ref().is_some_and(|dialed| dialed.contains_key(&src)));
    if returned {
        RETURNED.scope((), opening).await
    } else {
        opening.await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn a_connection_goes_round_once_and_not_twice() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let own = listener.local_addr().unwrap();
        let port = own.port();
        listening(own);
        let first = crate::util::connect_proxy_tcp("127.0.0.1", port).await.expect("the first round is allowed");
        let (_accepted, peer) = listener.accept().await.unwrap();
        assert_eq!(peer, first.local_addr().unwrap());
        let error = serving(Some(peer), crate::util::connect_proxy_tcp("127.0.0.1", port)).await.unwrap_err();
        assert!(format!("{error:#}").contains("loops back"), "{error:#}");
        // The dual-stack race spawns its attempts, outside the task that carries the mark.
        assert!(serving(Some(peer), crate::util::connect_proxy_tcp("localhost", port)).await.is_err());
        // Another client, and another port, are not concerned.
        serving(Some("127.0.0.1:1".parse().unwrap()), crate::util::connect_proxy_tcp("127.0.0.1", port)).await.unwrap();
        let elsewhere = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        serving(Some(peer), crate::util::connect_proxy_tcp("127.0.0.1", elsewhere.local_addr().unwrap().port())).await.unwrap();
    }
}
