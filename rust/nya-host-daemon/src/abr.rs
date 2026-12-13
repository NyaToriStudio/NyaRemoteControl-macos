//! Adaptive bitrate controller for macOS host, aligned with Windows `host/src/abr.rs`.

use std::time::{Duration, Instant};

use nya_proto::pb::{BitratePolicy, StreamMode};

#[derive(Debug, Clone, Copy)]
pub struct Sample {
    pub now: Instant,
    pub rtt: Duration,
    pub lost_packets: u64,
    pub sent_packets: u64,
    pub sent_bytes: u64,
    pub backlog_bytes: u64,
    pub throttled_ms: u64,
}

#[derive(Debug, Clone, Copy)]
struct Params {
    backlog_ms: u64,
    queue: Option<(Duration, f64)>,
    loss: Option<f64>,
    sustained: u32,
    floor: f64,
}

pub fn resolve(policy: i32, mode: i32) -> BitratePolicy {
    match BitratePolicy::try_from(policy).unwrap_or(BitratePolicy::Unspecified) {
        BitratePolicy::Unspecified if mode == StreamMode::Game as i32 => BitratePolicy::Balanced,
        BitratePolicy::Unspecified => BitratePolicy::Quality,
        p => p,
    }
}

pub fn policy_name(p: BitratePolicy) -> &'static str {
    match p {
        BitratePolicy::Quality => "清晰优先",
        BitratePolicy::Balanced => "均衡",
        BitratePolicy::Smooth => "流畅优先",
        BitratePolicy::Fixed => "固定码率",
        BitratePolicy::Unspecified => "自动",
    }
}

fn params(p: BitratePolicy) -> Params {
    match p {
        BitratePolicy::Smooth => Params {
            backlog_ms: 150,
            queue: Some((Duration::from_millis(80), 1.0)),
            loss: Some(0.05),
            sustained: 1,
            floor: 0.15,
        },
        BitratePolicy::Balanced => Params {
            backlog_ms: 220,
            queue: Some((Duration::from_millis(150), 1.5)),
            loss: None,
            sustained: 1,
            floor: 0.20,
        },
        // Note: macOS ABR samples at 1 Hz (vs 4 Hz on Windows), so `sustained: 1` = 1 second.
        _ => Params {
            backlog_ms: 250,
            queue: None,
            loss: None,
            sustained: 1,
            floor: 0.20,
        },
    }
}

pub struct Abr {
    policy: BitratePolicy,
    p: Params,
    max: u32,
    min: u32,
    target: u32,
    reported: u32,
    min_rtt: Option<Duration>,
    min_rtt_at: Instant,
    prev: Option<Sample>,
    rate_kbps: f64,
    rate_at: Instant,
    bad_streak: u32,
    last_bad: Instant,
    last_decrease: Instant,
    last_increase: Instant,
    pub note: String,
    note_at: Option<Instant>,
    backlog_now_ms: u64,
}

const DECREASE_GAP: Duration = Duration::from_secs(1);
const CLEAR_BEFORE_INCREASE: Duration = Duration::from_millis(1500);
const INCREASE_GAP: Duration = Duration::from_secs(2);
const INCREASE: f64 = 1.4;
const MIN_STEP: f64 = 0.1;
const MIN_RTT_WINDOW: Duration = Duration::from_secs(30);
const RATE_FRESH: Duration = Duration::from_secs(2);

impl Abr {
    pub fn new(max_kbps: u32, policy: BitratePolicy, now: Instant) -> Option<Self> {
        if policy == BitratePolicy::Fixed {
            return None;
        }
        let p = params(policy);
        let max = max_kbps.max(500);
        Some(Self {
            policy,
            p,
            max,
            min: ((max as f64 * p.floor) as u32).max(500).min(max),
            target: max,
            reported: max,
            min_rtt: None,
            min_rtt_at: now,
            prev: None,
            rate_kbps: 0.0,
            rate_at: now,
            bad_streak: 0,
            last_bad: now - Duration::from_secs(60),
            last_decrease: now - Duration::from_secs(60),
            last_increase: now,
            note: String::new(),
            note_at: None,
            backlog_now_ms: 0,
        })
    }

    pub fn current_target(&self) -> u32 {
        self.target
    }

    pub fn summary(&self, now: Instant) -> String {
        let mut out = format!(
            "{}，目标 {:.1} Mbps，当前积压 {} ms",
            policy_name(self.policy),
            self.target as f64 / 1000.0,
            self.backlog_now_ms
        );
        if let Some(at) = self.note_at {
            out += &format!("；{} 秒前：{}", (now - at).as_secs(), self.note);
        }
        out
    }

    fn congestion(&mut self, s: &Sample) -> Option<String> {
        if self.min_rtt.is_none_or(|m| s.rtt < m) || s.now - self.min_rtt_at > MIN_RTT_WINDOW {
            self.min_rtt = Some(s.rtt);
            self.min_rtt_at = s.now;
        }
        let min_rtt = self.min_rtt.unwrap();
        let prev = self.prev.replace(*s);
        if let Some(prev) = prev {
            let dt = (s.now - prev.now).as_secs_f64();
            if dt > 0.0 && (prev.backlog_bytes > 0 || s.backlog_bytes > 0 || s.throttled_ms > 0) {
                let kbps = s.sent_bytes.saturating_sub(prev.sent_bytes) as f64 * 8.0 / 1000.0 / dt;
                let fresh = self.rate_kbps > 0.0 && s.now - self.rate_at < RATE_FRESH;
                self.rate_kbps = if fresh {
                    self.rate_kbps * 0.7 + kbps * 0.3
                } else {
                    kbps
                };
                self.rate_at = s.now;
            }
        }
        let wire_backlog_ms = s.backlog_bytes * 8 / self.target.max(1) as u64;
        let effective_backlog_ms = wire_backlog_ms.max(s.throttled_ms);
        self.backlog_now_ms = wire_backlog_ms;
        if effective_backlog_ms > self.p.backlog_ms {
            return Some(format!("发送积压 {effective_backlog_ms} ms"));
        }
        if let Some((fixed, factor)) = self.p.queue {
            let queue = s.rtt.saturating_sub(min_rtt);
            if queue > fixed.max(min_rtt.mul_f64(factor)) {
                return Some(format!("排队延迟 {} ms", queue.as_millis()));
            }
        }
        if let (Some(limit), Some(prev)) = (self.p.loss, prev) {
            let lost = s.lost_packets.saturating_sub(prev.lost_packets);
            let sent = s.sent_packets.saturating_sub(prev.sent_packets).max(1);
            let rate = lost as f64 / sent as f64;
            if lost >= 5 && rate > limit {
                return Some(format!("丢包 {:.0}%", rate * 100.0));
            }
        }
        None
    }

    pub fn update(&mut self, s: Sample) -> Option<u32> {
        match self.congestion(&s) {
            Some(why) => {
                self.bad_streak += 1;
                self.last_bad = s.now;
                if self.bad_streak >= self.p.sustained && s.now - self.last_decrease >= DECREASE_GAP {
                    let measured = if self.rate_kbps > 0.0 && s.now - self.rate_at < RATE_FRESH {
                        self.rate_kbps * 0.9
                    } else {
                        self.target as f64 * 0.85
                    };
                    let next = measured
                        .min(self.target as f64 * (1.0 - MIN_STEP))
                        .max(self.target as f64 * 0.7);
                    let next = (next as u32).clamp(self.min, self.max);
                    if next < self.target {
                        self.target = next;
                        self.note = format!(
                            "{why}，实际 {:.1} Mbps → 降到 {:.1} Mbps",
                            self.rate_kbps / 1000.0,
                            self.target as f64 / 1000.0
                        );
                        self.note_at = Some(s.now);
                    }
                    self.last_decrease = s.now;
                    self.bad_streak = 0;
                }
            }
            None => {
                self.bad_streak = 0;
                if self.target < self.max
                    && s.now - self.last_bad >= CLEAR_BEFORE_INCREASE
                    && s.now - self.last_increase >= INCREASE_GAP
                {
                    let next = self.target as f64 * INCREASE;
                    self.target = if next >= self.max as f64 * (1.0 - MIN_STEP) {
                        self.max
                    } else {
                        next as u32
                    };
                    self.last_increase = s.now;
                    self.note = format!("网络恢复 → 升到 {:.1} Mbps", self.target as f64 / 1000.0);
                    self.note_at = Some(s.now);
                }
            }
        }
        let diff = (self.target as i64 - self.reported as i64).unsigned_abs() as f64;
        if diff >= self.reported as f64 * 0.05 || (self.target == self.max && self.reported != self.max) {
            self.reported = self.target;
            Some(self.target)
        } else {
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn quality_adapts_on_throttled_wire_down_to_20_pct_and_recovers_to_full() {
        let t0 = Instant::now();
        let mut a = Abr::new(20_000, BitratePolicy::Quality, t0).unwrap();
        let mut sent_bytes = 0u64;

        // 15 seconds on a 3.5 Mbps constrained P2P link where wire pacing throttles >300 ms/s:
        // steps smoothly down to the 20% floor (4_000 kbps).
        for sec in 1..=15 {
            sent_bytes += 3_500 * 1000 / 8;
            a.update(Sample {
                now: t0 + Duration::from_secs(sec),
                rtt: Duration::from_millis(35),
                lost_packets: sec * 2,
                sent_packets: sec * 350,
                sent_bytes,
                backlog_bytes: 150_000,
                throttled_ms: 350,
            });
        }
        assert_eq!(a.current_target(), 4_000);

        // Congestion clears: climbs right back to 100% max clarity (20_000 kbps).
        for sec in 16..=30 {
            sent_bytes += 20_000 * 1000 / 8;
            a.update(Sample {
                now: t0 + Duration::from_secs(sec),
                rtt: Duration::from_millis(35),
                lost_packets: 30,
                sent_packets: sec * 1000,
                sent_bytes,
                backlog_bytes: 0,
                throttled_ms: 0,
            });
        }
        assert_eq!(a.current_target(), 20_000);
    }
}
