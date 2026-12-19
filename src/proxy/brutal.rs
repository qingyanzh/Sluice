//! Brutal congestion control, as Hysteria uses it (apernet/hysteria
//! `core/internal/congestion/brutal`): send at a fixed rate whatever the losses. The
//! window is `rate × smoothed RTT × 2 ÷ ack rate`, where the ack rate is acked ÷ (acked +
//! lost) packets over the last five one-second slots, never below 0.8, and 1 until there
//! are 50 samples. The rate is shared so the client can lower it to what the server
//! agreed to once the handshake has answered.
use std::any::Any;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use quinn::congestion::{Controller, ControllerFactory};
use quinn_proto::RttEstimator;

const SLOTS: usize = 5;
const MIN_SAMPLES: u64 = 50;
const MIN_ACK_RATE: f64 = 0.8;
const WINDOW_MULTIPLIER: f64 = 2.0;
/// The window before any RTT sample.
const INITIAL_WINDOW: u64 = 10240;

/// Builds Brutal controllers that all read one shared rate (bytes per second).
#[derive(Debug, Clone)]
pub struct BrutalConfig {
    pub rate: Arc<AtomicU64>,
}

impl BrutalConfig {
    pub fn new(bytes_per_second: u64) -> Self {
        BrutalConfig { rate: Arc::new(AtomicU64::new(bytes_per_second)) }
    }
}

impl ControllerFactory for BrutalConfig {
    fn build(self: Arc<Self>, now: Instant, current_mtu: u16) -> Box<dyn Controller> {
        Box::new(Brutal { rate: self.rate.clone(), mtu: current_mtu as u64, rtt: Duration::ZERO, slots: [Slot::default(); SLOTS], start: now, ack_rate: 1.0 })
    }
}

#[derive(Debug, Clone, Copy, Default)]
struct Slot {
    second: u64,
    acked: u64,
    lost: u64,
}

#[derive(Debug, Clone)]
pub struct Brutal {
    rate: Arc<AtomicU64>,
    mtu: u64,
    rtt: Duration,
    slots: [Slot; SLOTS],
    start: Instant,
    ack_rate: f64,
}

impl Brutal {
    fn slot(&mut self, now: Instant) -> &mut Slot {
        let second = now.saturating_duration_since(self.start).as_secs();
        let slot = &mut self.slots[(second % SLOTS as u64) as usize];
        if slot.second != second {
            *slot = Slot { second, acked: 0, lost: 0 };
        }
        slot
    }

    fn acked(&mut self, now: Instant, rtt: Duration) {
        self.rtt = rtt;
        self.slot(now).acked += 1;
        self.update_ack_rate(now);
    }

    fn update_ack_rate(&mut self, now: Instant) {
        let second = now.saturating_duration_since(self.start).as_secs();
        let (acked, lost) = self.slots.iter().filter(|s| s.second + SLOTS as u64 > second).fold((0, 0), |(a, l), s| (a + s.acked, l + s.lost));
        self.ack_rate = if acked + lost < MIN_SAMPLES { 1.0 } else { (acked as f64 / (acked + lost) as f64).max(MIN_ACK_RATE) };
    }
}

impl Controller for Brutal {
    fn on_ack(&mut self, now: Instant, _sent: Instant, _bytes: u64, _app_limited: bool, rtt: &RttEstimator) {
        self.acked(now, rtt.get());
    }

    fn on_congestion_event(&mut self, now: Instant, _sent: Instant, _persistent: bool, lost_bytes: u64) {
        let packets = (lost_bytes / self.mtu.max(1)).max(1);
        self.slot(now).lost += packets;
        self.update_ack_rate(now);
    }

    fn on_mtu_update(&mut self, new_mtu: u16) {
        self.mtu = new_mtu as u64;
    }

    fn window(&self) -> u64 {
        if self.rtt.is_zero() {
            return INITIAL_WINDOW;
        }
        let rate = self.rate.load(Ordering::Relaxed) as f64;
        ((rate * self.rtt.as_secs_f64() * WINDOW_MULTIPLIER / self.ack_rate) as u64).max(self.mtu * 2)
    }

    fn clone_box(&self) -> Box<dyn Controller> {
        Box::new(self.clone())
    }

    fn initial_window(&self) -> u64 {
        INITIAL_WINDOW
    }

    fn into_any(self: Box<Self>) -> Box<dyn Any> {
        self
    }
}

/// Hysteria 2 decides after authentication whether uploads use Brutal (the client set an
/// upload rate and the server did not answer `auto`) or BBR. A quinn connection keeps the
/// controller it started with, so this one feeds both and lets the flag pick the window.
#[derive(Debug, Clone)]
pub struct SwitchConfig {
    pub brutal: Arc<BrutalConfig>,
    pub use_brutal: Arc<std::sync::atomic::AtomicBool>,
}

impl SwitchConfig {
    pub fn new(bytes_per_second: u64) -> Self {
        SwitchConfig { brutal: Arc::new(BrutalConfig::new(bytes_per_second)), use_brutal: Arc::default() }
    }
}

impl ControllerFactory for SwitchConfig {
    fn build(self: Arc<Self>, now: Instant, current_mtu: u16) -> Box<dyn Controller> {
        Box::new(Switch {
            bbr: Arc::new(quinn::congestion::BbrConfig::default()).build(now, current_mtu),
            brutal: self.brutal.clone().build(now, current_mtu),
            use_brutal: self.use_brutal.clone(),
        })
    }
}

struct Switch {
    bbr: Box<dyn Controller>,
    brutal: Box<dyn Controller>,
    use_brutal: Arc<std::sync::atomic::AtomicBool>,
}

impl Switch {
    fn active(&self) -> &dyn Controller {
        if self.use_brutal.load(Ordering::Relaxed) {
            self.brutal.as_ref()
        } else {
            self.bbr.as_ref()
        }
    }
}

impl Controller for Switch {
    fn on_sent(&mut self, now: Instant, bytes: u64, last_packet_number: u64) {
        self.bbr.on_sent(now, bytes, last_packet_number);
        self.brutal.on_sent(now, bytes, last_packet_number);
    }
    fn on_ack(&mut self, now: Instant, sent: Instant, bytes: u64, app_limited: bool, rtt: &RttEstimator) {
        self.bbr.on_ack(now, sent, bytes, app_limited, rtt);
        self.brutal.on_ack(now, sent, bytes, app_limited, rtt);
    }
    fn on_end_acks(&mut self, now: Instant, in_flight: u64, app_limited: bool, largest: Option<u64>) {
        self.bbr.on_end_acks(now, in_flight, app_limited, largest);
        self.brutal.on_end_acks(now, in_flight, app_limited, largest);
    }
    fn on_congestion_event(&mut self, now: Instant, sent: Instant, persistent: bool, lost_bytes: u64) {
        self.bbr.on_congestion_event(now, sent, persistent, lost_bytes);
        self.brutal.on_congestion_event(now, sent, persistent, lost_bytes);
    }
    fn on_mtu_update(&mut self, new_mtu: u16) {
        self.bbr.on_mtu_update(new_mtu);
        self.brutal.on_mtu_update(new_mtu);
    }
    fn window(&self) -> u64 {
        self.active().window()
    }
    fn clone_box(&self) -> Box<dyn Controller> {
        Box::new(Switch { bbr: self.bbr.clone_box(), brutal: self.brutal.clone_box(), use_brutal: self.use_brutal.clone() })
    }
    fn initial_window(&self) -> u64 {
        self.active().initial_window()
    }
    fn into_any(self: Box<Self>) -> Box<dyn Any> {
        self
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn controller(rate: u64) -> (Brutal, Instant) {
        let now = Instant::now();
        let built = Arc::new(BrutalConfig::new(rate)).build(now, 1200);
        (*built.into_any().downcast::<Brutal>().unwrap(), now)
    }

    #[test]
    fn the_window_follows_rate_rtt_and_ack_rate_but_not_losses_below_the_floor() {
        let (mut brutal, start) = controller(1_000_000);
        assert_eq!(brutal.window(), INITIAL_WINDOW);
        let rtt = Duration::from_millis(100);
        brutal.acked(start, rtt);
        // 1 MB/s × 0.1 s × 2 = 200 kB while there are too few samples to judge.
        assert_eq!(brutal.window(), 200_000);
        let now = start + Duration::from_millis(500);
        for _ in 0..90 {
            brutal.acked(now, rtt);
        }
        for _ in 0..10 {
            brutal.on_congestion_event(now, now, false, 1200);
        }
        assert!((brutal.ack_rate - 0.91).abs() < 0.01, "{}", brutal.ack_rate);
        assert_eq!(brutal.window(), (200_000.0 / brutal.ack_rate) as u64, "losses widen the window to keep the rate");
        for _ in 0..200 {
            brutal.on_congestion_event(now, now, false, 1200);
        }
        assert_eq!(brutal.ack_rate, MIN_ACK_RATE, "heavy loss stops at the floor");
        // Old slots age out after five seconds.
        let later = start + Duration::from_secs(7);
        brutal.acked(later, rtt);
        assert_eq!(brutal.ack_rate, 1.0);
        brutal.rate.store(500_000, Ordering::Relaxed);
        assert_eq!(brutal.window(), 100_000, "the shared rate can be lowered after the handshake");
    }

    #[test]
    fn the_switch_starts_on_bbr_and_moves_to_brutal_when_told() {
        let config = Arc::new(SwitchConfig::new(1_000_000));
        let switch = config.clone().build(Instant::now(), 1200);
        let bbr = Arc::new(quinn::congestion::BbrConfig::default()).build(Instant::now(), 1200);
        assert_eq!(switch.window(), bbr.window());
        config.use_brutal.store(true, Ordering::Relaxed);
        assert_eq!(switch.window(), INITIAL_WINDOW);
    }
}
