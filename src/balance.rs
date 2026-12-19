//! Load-balancing strategies imported from Clash profiles.
use crate::{config::BalanceStrategy, util::Target};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    net::IpAddr,
    time::{Duration, Instant},
};

#[derive(Clone, Default)]
pub(crate) struct State {
    next: HashMap<String, usize>,
    sessions: HashMap<(String, Option<IpAddr>, String), (String, Instant)>,
}

fn destination(target: Option<&Target>) -> String {
    let Some(target) = target else { return String::new() };
    let host = target.host_str().trim_end_matches('.').to_ascii_lowercase();
    psl::domain_str(&host).unwrap_or(&host).to_string()
}

fn jump_hash(mut key: u64, count: usize) -> usize {
    let (mut bucket, mut next) = (0, 0);
    while next < count {
        bucket = next;
        key = key.wrapping_mul(2862933555777941757).wrapping_add(1);
        next = ((bucket + 1) as f64 * ((1u64 << 31) as f64 / ((key >> 33) + 1) as f64)) as usize;
    }
    bucket
}

impl State {
    pub(crate) fn choose(
        &mut self,
        strategy: BalanceStrategy,
        group: &str,
        options: &[String],
        healthy: &[bool],
        target: Option<&Target>,
        source: Option<IpAddr>,
    ) -> String {
        if options.is_empty() {
            return "REJECT".into();
        }
        let available = |index: usize| healthy.get(index).copied().unwrap_or(false);
        if target.is_none() {
            return options[options.iter().enumerate().position(|(index, _)| available(index)).unwrap_or(0)].clone();
        }
        if strategy == BalanceStrategy::RoundRobin {
            let next = self.next.entry(group.into()).or_default();
            for offset in 0..options.len() {
                let index = next.wrapping_add(offset) % options.len();
                if available(index) {
                    *next = (index + 1) % options.len();
                    return options[index].clone();
                }
            }
            return options[0].clone();
        }
        let host = destination(target);
        let session_key = (group.to_string(), source, host.clone());
        let now = Instant::now();
        if strategy == BalanceStrategy::StickySessions {
            self.sessions.retain(|_, (_, time)| now.duration_since(*time) < Duration::from_secs(600));
            if let Some((node, _)) = self.sessions.get(&session_key) {
                if options.iter().enumerate().any(|(index, option)| option == node && available(index)) {
                    return node.clone();
                }
            }
        }
        let mut hash = Sha256::new();
        if strategy == BalanceStrategy::StickySessions {
            hash.update(source.map(|ip| ip.to_string()).unwrap_or_default());
            hash.update([0]);
        }
        hash.update(host);
        let key = u64::from_be_bytes(hash.finalize()[..8].try_into().unwrap());
        let index = (0..5)
            .map(|offset| jump_hash(key.wrapping_add(offset), options.len()))
            .find(|index| available(*index))
            .or_else(|| (0..options.len()).find(|index| available(*index)))
            .unwrap_or(0);
        let selected = options[index].clone();
        if strategy == BalanceStrategy::StickySessions {
            if self.sessions.len() >= 1000 {
                let oldest = self.sessions.iter().min_by_key(|(_, (_, time))| time).map(|(key, _)| key.clone());
                if let Some(key) = oldest {
                    self.sessions.remove(&key);
                }
            }
            self.sessions.insert(session_key, (selected.clone(), now));
        }
        selected
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_members_fail_closed_and_short_health_lists_are_safe() {
        let mut state = State::default();
        let target = Target::new("example.com", 443);
        for strategy in [BalanceStrategy::RoundRobin, BalanceStrategy::ConsistentHashing, BalanceStrategy::StickySessions] {
            assert_eq!(state.choose(strategy, "empty", &[], &[], Some(&target), None), "REJECT");
            assert_eq!(state.choose(strategy, "pool", &["A".into()], &[], Some(&target), None), "A");
        }
    }

    #[test]
    fn round_robin_skips_failed_members_and_keeps_order() {
        let mut state = State::default();
        let options = ["A".into(), "B".into(), "C".into()];
        let target = Target::new("example.com", 443);
        let mut choose = || state.choose(BalanceStrategy::RoundRobin, "Pool", &options, &[true, false, true], Some(&target), None);
        assert_eq!([choose(), choose(), choose(), choose()], ["A", "C", "A", "C"]);
    }

    #[test]
    fn consistent_hashing_groups_registered_domains_and_avoids_failed_members() {
        let mut state = State::default();
        let options = ["A".into(), "B".into(), "C".into()];
        let first = Target::new("api.example.co.uk", 443);
        let second = Target::new("www.example.co.uk", 8443);
        let selected = state.choose(BalanceStrategy::ConsistentHashing, "Pool", &options, &[true; 3], Some(&first), None);
        assert_eq!(selected, state.choose(BalanceStrategy::ConsistentHashing, "Pool", &options, &[true; 3], Some(&second), None));
        let healthy = options.each_ref().map(|node| *node != selected);
        assert_ne!(selected, state.choose(BalanceStrategy::ConsistentHashing, "Pool", &options, &healthy, Some(&first), None));
    }

    #[test]
    fn sticky_sessions_reuse_choices_until_the_member_fails() {
        let mut state = State::default();
        let options = ["A".into(), "B".into()];
        let target = Target::new("example.com", 443);
        let source = Some("192.0.2.1".parse().unwrap());
        let first = state.choose(BalanceStrategy::StickySessions, "Pool", &options, &[true; 2], Some(&target), source);
        assert_eq!(first, state.choose(BalanceStrategy::StickySessions, "Pool", &options, &[true; 2], Some(&target), source));
        let healthy = options.each_ref().map(|node| *node != first);
        assert_ne!(first, state.choose(BalanceStrategy::StickySessions, "Pool", &options, &healthy, Some(&target), source));
    }
}
