pub mod singmux;
pub mod external;
pub mod fdguard;
pub mod juicity;
pub mod brutal;
pub mod mieru;
pub mod module;
pub mod anytls;
pub mod h2_connect;
pub mod h3_tunnel;
pub mod map_local;
pub mod api;
pub mod yaml_nodes;
pub mod singbox_nodes;
pub mod config;
pub mod conns;
pub mod diag;
pub mod dns;
pub mod hysteria;
pub mod hysteria2;
pub mod inbound;
pub mod ip_info;
pub mod upstream;
pub mod live;
pub mod netstate;
pub mod ipv6net;
pub mod mitm;
pub mod process;
pub mod profile_import;
pub mod obfs;
pub mod reload;
pub mod reality;
pub mod direct;
pub mod shadowtls;
pub mod ss2022;
pub mod ssr;
pub mod rewrite;
pub mod router;
pub mod rule;
mod rule_index;
pub mod ruleset;
pub mod resource_cache;
pub mod geosite;
pub mod guard;
pub mod salamander;
pub mod ss;
pub mod stats;
pub mod subscription;
pub mod share_link;
pub mod sysnet;
pub mod transport;
pub mod trojan;
pub mod tun;
pub mod udp;
pub mod udphop;
pub mod util;
pub mod vision;
pub mod vless;
pub mod vmess;

pub mod packet_bridge;
pub mod tunnel_ffi;
pub mod icmp;
pub mod ssh;
pub mod quic_pipe;
pub mod tuic;
pub mod wireguard;

pub mod snell;

pub mod trust_tunnel;

pub mod masque;

pub mod policy;
pub mod sysconfig;
mod balance;

pub(crate) mod tunnel_udp;

mod srs;
mod mrs;

pub mod script;
pub mod capability;
pub mod problem;
pub mod connection_failure;
pub mod privileged;
pub mod fakeip;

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

pub(crate) mod services;
