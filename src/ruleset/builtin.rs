//! `RULE-SET,LAN` and `RULE-SET,SYSTEM`: the two lists profiles and modules written for Surge
//! name without shipping. A file of that name beside the profile is used instead.

/// Private and special-purpose addresses, and `.local`.
const LAN: &str = "\
DOMAIN-SUFFIX,local
IP-CIDR,0.0.0.0/8
IP-CIDR,10.0.0.0/8
IP-CIDR,100.64.0.0/10
IP-CIDR,127.0.0.0/8
IP-CIDR,169.254.0.0/16
IP-CIDR,172.16.0.0/12
IP-CIDR,192.0.0.0/24
IP-CIDR,192.0.2.0/24
IP-CIDR,192.168.0.0/16
IP-CIDR,224.0.0.0/4
IP-CIDR6,::1/128
IP-CIDR6,fc00::/7
IP-CIDR6,fe80::/10
";

/// What macOS itself asks for: push, activation, updates, location, time zone; not the stores.
const SYSTEM: &str = "\
DOMAIN,aod.itunes.apple.com
DOMAIN,api.smoot.apple.cn
DOMAIN,api.smoot.apple.com
DOMAIN,captive.apple.com
DOMAIN,configuration.apple.com
DOMAIN,gs-loc.apple.com
DOMAIN,guzzoni.apple.com
DOMAIN,mesu.apple.com
DOMAIN,mvod.itunes.apple.com
DOMAIN,smp-device-content.apple.com
DOMAIN,streamingaudio.itunes.apple.com
DOMAIN,xp.apple.com
DOMAIN-SUFFIX,ess.apple.com
DOMAIN-SUFFIX,lcdn-locator.apple.com
DOMAIN-SUFFIX,lcdn-registration.apple.com
DOMAIN-SUFFIX,ls.apple.com
DOMAIN-SUFFIX,push-apple.com.akadns.net
DOMAIN-SUFFIX,push.apple.com
PROCESS-NAME,netbiosd
PROCESS-NAME,trustd
";

pub(super) fn list(name: &str) -> Option<&'static str> {
    match name {
        "LAN" => Some(LAN),
        "SYSTEM" => Some(SYSTEM),
        _ => None,
    }
}
