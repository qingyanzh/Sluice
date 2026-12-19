use crate::{router::Router, util::Target};
use anyhow::{anyhow, bail, Result};
use http_body_util::{BodyExt, Empty, Limited};
use hyper_util::rt::TokioIo;
use serde_json::{json, Value};

/// Standalone address checks must not resolve our own fake-IP DNS or re-enter
/// an already running TUN. This only binds probe sockets; it changes no OS state.
pub fn prepare_direct_lookup() {
    let index = crate::sysnet::default_interface().ok().and_then(|name| crate::sysnet::if_index(&name));
    let mut dns = crate::sysnet::system_dns(|ip| matches!(ip, std::net::IpAddr::V4(v) if v.octets()[0] == 198 && (v.octets()[1] == 18 || v.octets()[1] == 19)));
    if dns.is_empty() {
        dns = vec!["223.5.5.5:53".parse().unwrap(), "1.1.1.1:53".parse().unwrap()];
    }
    crate::util::set_egress(crate::util::Egress { if_index: index, dns });
}

pub fn language(value: &str) -> &'static str {
    if value == "zh-CN" || value == "zh-Hans" {
        "zh-CN"
    } else {
        "en"
    }
}

/// Family-specific echo hosts force the remote proxy exit to use that family.
/// DNS/routing rules for the providers cannot silently select a different exit.
pub async fn lookup(router: &Router, policy: &str, family: Option<u8>, lang: &str) -> Result<Value> {
    if family.is_some_and(|f| f != 4 && f != 6) {
        bail!("IP family must be 4 or 6");
    }
    if family == Some(6) && !router.ipv6_enabled() {
        bail!("IPv6 is disabled in the current profile");
    }
    let outbound = router.resolve(policy)?;
    let lang = language(lang);
    tokio::time::timeout(std::time::Duration::from_secs(12), async {
        let detection = if let Some(family) = family { Some(detect_ip(router, &outbound, family).await?) } else { None };
        let ip = detection.as_ref().map(|v| v.0);
        let path = format!(
            "/{}?fields=ip,success,message,country,country_code,region,region_code,city,connection.isp&lang={lang}",
            ip.map(|ip| ip.to_string()).unwrap_or_default()
        );
        let details = tokio::time::timeout(std::time::Duration::from_secs(6), fetch_json(router, &outbound, "ipwho.is", &path))
            .await
            .map_err(|_| anyhow!("Location lookup timed out"))
            .and_then(|result| result);
        match details.and_then(|value| normalize(&value, &outbound)) {
            Ok(info) if ip.is_none_or(|ip| info["ip"].as_str().and_then(|v| v.parse::<std::net::IpAddr>().ok()) == Some(ip)) => Ok(info),
            Ok(_) => bail!("IP lookup returned a different address"),
            // A failed location service must not hide an already detected address.
            Err(error) => match ip {
                Some(ip) => {
                    Ok(json!({"ip":ip.to_string(),"policy":outbound,"provider":detection.map(|v| v.1).unwrap_or("ipwho.is"),"geo_error":error.to_string()}))
                }
                None => Err(error),
            },
        }
    })
    .await
    .map_err(|_| anyhow!("IP lookup timed out"))?
}

async fn fetch_json(router: &Router, policy: &str, host: &str, path: &str) -> Result<Value> {
    Ok(serde_json::from_slice(&fetch_body(router, policy, host, path).await?)?)
}

pub(crate) async fn detect_ip(router: &Router, policy: &str, family: u8) -> Result<(std::net::IpAddr, &'static str)> {
    let ipify = async {
        let host = if family == 4 { "api.ipify.org" } else { "api6.ipify.org" };
        let value = fetch_json(router, policy, host, "/?format=json").await?;
        Ok((validate_family(&value, family)?, "ipify.org"))
    };
    let ident = async {
        let host = if family == 4 { "4.ident.me" } else { "6.ident.me" };
        let bytes = fetch_body(router, policy, host, "/").await?;
        let value = json!({"ip":std::str::from_utf8(&bytes)?.trim()});
        Ok((validate_family(&value, family)?, "ident.me"))
    };
    tokio::time::timeout(std::time::Duration::from_secs(5), first_success(ipify, ident))
        .await
        .map_err(|_| anyhow!("IPv{family} detection timed out on both services"))?
}

async fn first_success<T, A, B>(first: A, second: B) -> Result<T>
where
    A: std::future::Future<Output = Result<T>>,
    B: std::future::Future<Output = Result<T>>,
{
    tokio::pin!(first);
    tokio::pin!(second);
    tokio::select! {
        value = &mut first => match value { Ok(value) => Ok(value), Err(first_error) => second.await.map_err(|other| anyhow!("{first_error:#}; {other:#}")) },
        value = &mut second => match value { Ok(value) => Ok(value), Err(second_error) => first.await.map_err(|other| anyhow!("{second_error:#}; {other:#}")) },
    }
}

async fn fetch_body(router: &Router, policy: &str, host: &str, path: &str) -> Result<bytes::Bytes> {
    fetch_via(router, policy, host, 443, path).await
}

/// GET `https://host:port/path` through one outbound (never the rules), at most 64 KiB.
pub(crate) async fn fetch_via(router: &Router, policy: &str, host: &str, port: u16, path: &str) -> Result<bytes::Bytes> {
    fetch_at(router, policy, &Target::new(host, port), host, path).await
}

/// Like [`fetch_via`], connecting to `connect` while naming `host` in TLS and HTTP.
pub(crate) async fn fetch_at(router: &Router, policy: &str, connect: &Target, host: &str, path: &str) -> Result<bytes::Bytes> {
    fetch_accepting(router, policy, connect, host, path, "application/json").await
}

/// Like [`fetch_at`], asking for `accept` (Cloudflare's DNS answers JSON only to `application/dns-json`).
pub(crate) async fn fetch_accepting(router: &Router, policy: &str, connect: &Target, host: &str, path: &str, accept: &str) -> Result<bytes::Bytes> {
    let wire = router.connect(policy, connect).await?.ok_or_else(|| anyhow!("IP lookup was rejected"))?;
    let (tls, name) = crate::proxy::trojan::tls_client(host, None, false)?;
    let wire = tls.connect(name, wire).await?;
    let (mut sender, connection) = hyper::client::conn::http1::handshake(TokioIo::new(wire)).await?;
    struct Connection(tokio::task::JoinHandle<()>);
    impl Drop for Connection {
        fn drop(&mut self) {
            self.0.abort();
        }
    }
    let _connection = Connection(tokio::spawn(async move {
        let _ = connection.await;
    }));
    let request =
        hyper::Request::builder().uri(path).header("Host", host).header("Accept", accept).header("Connection", "close").body(Empty::<bytes::Bytes>::new())?;
    let response = sender.send_request(request).await?;
    if response.status() != 200 {
        bail!("IP lookup HTTP {}", response.status());
    }
    let bytes = Limited::new(response.into_body(), 65_536).collect().await.map_err(|error| anyhow!(error.to_string()))?.to_bytes();
    Ok(bytes)
}

fn validate_family(value: &Value, family: u8) -> Result<std::net::IpAddr> {
    let ip: std::net::IpAddr = value["ip"].as_str().ok_or_else(|| anyhow!("missing public IP"))?.parse()?;
    if (family == 4) != ip.is_ipv4() {
        bail!("IP service did not return IPv{family}");
    }
    Ok(ip)
}

fn normalize(value: &Value, policy: &str) -> Result<Value> {
    if value["success"] != true {
        bail!("{}", value["message"].as_str().unwrap_or("IP lookup unavailable"));
    }
    let ip = value["ip"].as_str().ok_or_else(|| anyhow!("missing public IP"))?;
    ip.parse::<std::net::IpAddr>()?;
    Ok(
        json!({"ip":ip,"country":value["country"],"country_code":value["country_code"],"region":value["region"],"region_code":value["region_code"],"city":value["city"],
        "isp":value["connection"]["isp"],"policy":policy,"provider":"ipwho.is"}),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn validates_addresses_and_provider_failures() {
        let v = normalize(
            &json!({"success":true,"ip":"2001:db8::1","country":"日本","country_code":"JP","region":"东京","city":"东京","connection":{"isp":"Network"}}),
            "Relay",
        )
        .unwrap();
        assert_eq!(v["policy"], "Relay");
        assert_eq!(v["isp"], "Network");
        assert_eq!(v["country"], "日本");
        assert_eq!(v["country_code"], "JP");
        assert!(normalize(&json!({"success":false,"message":"rate limited"}), "DIRECT").is_err());
        assert!(normalize(&json!({"success":true,"ip":"not an address"}), "DIRECT").is_err());
    }
    #[test]
    fn preserves_region_codes_and_original_provider_names() {
        let value = normalize(&json!({"success":true,"ip":"192.0.2.1","country_code":"US","region_code":"MA","region":"麻薩諸塞州"}), "DIRECT").unwrap();
        assert_eq!(value["region_code"], "MA");
        assert_eq!(value["region"], "麻薩諸塞州");
        let missing = normalize(&json!({"success":true,"ip":"192.0.2.1"}), "DIRECT").unwrap();
        assert!(missing["region_code"].is_null());
    }
    #[tokio::test]
    async fn another_service_succeeds_when_one_fails_or_stalls() {
        let value = first_success(async { Err::<u8, _>(anyhow!("blocked service")) }, async { Ok(4) }).await.unwrap();
        assert_eq!(value, 4);
        let value = tokio::time::timeout(std::time::Duration::from_millis(100), first_success(std::future::pending::<Result<u8>>(), async { Ok(6) }))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(value, 6);
        assert!(first_success(async { Err::<u8, _>(anyhow!("first")) }, async { Err(anyhow!("second")) }).await.is_err());
    }
    #[test]
    fn separates_families_and_whitelists_language() {
        assert!(validate_family(&json!({"ip":"192.0.2.1"}), 4).is_ok());
        assert!(validate_family(&json!({"ip":"2001:db8::1"}), 6).is_ok());
        assert!(validate_family(&json!({"ip":"192.0.2.1"}), 6).is_err());
        assert!(validate_family(&json!({"ip":"2001:db8::1"}), 4).is_err());
        assert_eq!(language("zh-CN"), "zh-CN");
        assert_eq!(language("zh-Hans"), "zh-CN");
        assert_eq!(language("en&fields=anything"), "en");
    }
}
