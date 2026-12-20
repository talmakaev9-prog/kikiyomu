//! Spaces requests to one provider so they stay under its limit instead of failing with "too many requests".
//! One limiter is shared by all workers of a provider.
use std::collections::VecDeque;
use std::sync::Mutex;
use std::time::{Duration, Instant};

pub struct RateLimiter {
    per_window: usize,
    window: Duration,
    state: Mutex<(VecDeque<Instant>, Option<Instant>)>, // (send times, blocked until)
}

impl RateLimiter {
    /// `per_minute` of 0 means no limit (only a back-off after the provider said "too many requests").
    pub fn per_minute(n: usize) -> Self { Self::new(n, Duration::from_secs(60)) }
    pub fn new(per_window: usize, window: Duration) -> Self { RateLimiter { per_window, window, state: Mutex::new((VecDeque::new(), None)) } }

    /// Waits until one more request may go out.
    pub fn acquire(&self) {
        loop {
            let wait = {
                let mut s = self.state.lock().unwrap();
                let now = Instant::now();
                if let Some(until) = s.1.filter(|u| *u > now) { until - now }
                else if self.per_window == 0 { return }
                else {
                    while s.0.front().is_some_and(|t| now.duration_since(*t) >= self.window) { s.0.pop_front(); }
                    if s.0.len() < self.per_window { s.0.push_back(now); return }
                    self.window - now.duration_since(*s.0.front().unwrap())
                }
            };
            std::thread::sleep(wait + Duration::from_millis(5));
        }
    }

    /// The provider said "too many requests": nobody sends until `d` has passed.
    pub fn backoff(&self, d: Duration) {
        let until = Instant::now() + d;
        let mut s = self.state.lock().unwrap();
        if s.1.is_none_or(|u| until > u) { s.1 = Some(until); }
    }
}

/// `Retry-After` as seconds; anything else (a date, nothing) gives None.
pub fn parse_retry_after(v: Option<&str>) -> Option<Duration> {
    v?.trim().parse::<u64>().ok().map(|s| Duration::from_secs(s.min(3600)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn holds_back_requests_over_the_limit_until_the_window_passes() {
        let l = RateLimiter::new(2, Duration::from_millis(120));
        let t = Instant::now();
        for _ in 0..3 { l.acquire(); }
        assert!(t.elapsed() >= Duration::from_millis(110), "third request went out after {:?}", t.elapsed());
    }

    #[test]
    fn no_limit_means_no_waiting_and_backoff_blocks_everyone() {
        let l = RateLimiter::per_minute(0);
        let t = Instant::now();
        for _ in 0..50 { l.acquire(); }
        assert!(t.elapsed() < Duration::from_millis(50));
        l.backoff(Duration::from_millis(80));
        let t = Instant::now();
        l.acquire();
        assert!(t.elapsed() >= Duration::from_millis(70));
        assert_eq!(parse_retry_after(Some(" 7 ")), Some(Duration::from_secs(7)));
        assert_eq!(parse_retry_after(Some("Wed, 21 Oct 2026")), None);
    }
}
