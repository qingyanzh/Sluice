// The control API's nested futures sit at the default depth of 128; whether they fit depended on
// the order of the modules below.
#![recursion_limit = "256"]

pub mod api;
mod balance;
pub mod breakpoint;
pub mod capability;
pub mod conditions;
pub mod config;
pub mod connection_failure;
pub mod conns;
pub mod diag;
pub mod direct;
pub mod dns;
pub mod external;
pub mod fakeip;
pub mod fdguard;
pub mod geosite;
pub mod guard;
pub mod icmp;
pub mod inbound;
pub mod ip_info;
pub mod ipv6net;
pub mod live;
pub mod local_files;
pub mod map_local;
pub mod mitm;
pub mod module;
mod mrs;
pub mod netstate;
pub mod packet_bridge;
pub mod policy;
pub mod privileged;
pub mod problem;
pub mod process;
pub mod profile_import;
pub mod proxy;
pub mod quic_pipe;
pub mod reload;
pub mod resource_cache;
pub mod rewrite;
pub mod router;
pub mod rule;
mod rule_index;
pub mod ruleset;
pub mod script;
mod self_dial;
pub(crate) mod services;
pub mod share_link;
pub mod singbox_nodes;
mod srs;
pub mod stats;
pub mod subscription;
pub mod sysconfig;
pub mod sysnet;
pub mod transport;
pub mod tun;
pub mod tunnel_ffi;
pub(crate) mod tunnel_udp;
pub mod udp;
pub mod upstream;
pub mod util;
pub mod websocket;
pub mod yaml_nodes;

/// Entry points for the fuzz targets in `fuzz/` (built with `--cfg fuzzing`) into parsers
/// that are not public.
#[cfg(fuzzing)]
#[doc(hidden)]
pub mod fuzzing {
    pub fn rule_sets(bytes: &[u8]) {
        let _ = crate::mrs::parse(bytes);
        let _ = crate::srs::parse(bytes);
    }
}
