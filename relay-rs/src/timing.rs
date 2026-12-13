//! Where the time of a piece of work goes: a stopwatch with named stages.
//!
//! `std::time` is Rust's `std::chrono`: `Instant` is `steady_clock` (monotonic, the only clock to
//! measure with), `Duration` is `duration`, `SystemTime` is `system_clock` (it can jump: s3.rs
//! dates its signatures with it, nothing is measured with it). No crate, no lock, one
//! allocation: an ask owns its stopwatch and carries it from the route to its own task.

use std::{
    fmt,
    time::{Duration, Instant},
};

const STAGES: usize = 8; // the laps of one ask, see ask.rs

pub struct Stopwatch {
    last: Instant,
    laps: Vec<(&'static str, Duration)>,
}

impl Stopwatch {
    /// Started at a moment already taken: the one when a request's headers arrived, for an ask.
    pub fn since(start: Instant) -> Stopwatch {
        Stopwatch { last: start, laps: Vec::with_capacity(STAGES) }
    }

    /// The stage that ends now. It began where the one before it ended, so no time is missed.
    pub fn lap(&mut self, stage: &'static str) {
        let now = Instant::now();
        self.laps.push((stage, now - self.last));
        self.last = now;
    }

    /// From the start to the last lap.
    pub fn total(&self) -> Duration {
        self.laps.iter().map(|(_, took)| *took).sum()
    }
}

/// `body:1834,auth:3`: whole microseconds, one word, for the log line.
impl fmt::Display for Stopwatch {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for (i, (stage, took)) in self.laps.iter().enumerate() {
            write!(f, "{}{stage}:{}", if i == 0 { "" } else { "," }, took.as_micros())?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn laps_follow_each_other_and_add_up_to_the_total() {
        let start = Instant::now();
        let mut watch = Stopwatch::since(start);
        std::thread::sleep(Duration::from_millis(20));
        watch.lap("slow");
        watch.lap("fast");
        let elapsed = start.elapsed();
        assert!(watch.laps[0].1 >= Duration::from_millis(20), "the first lap runs from the start given, not from `since`");
        assert!(watch.laps[1].1 < watch.laps[0].1, "a lap starts where the one before it ended");
        assert_eq!(watch.total(), watch.laps[0].1 + watch.laps[1].1);
        assert!(watch.total() <= elapsed, "no time is counted twice");
    }

    #[test]
    fn it_prints_one_word_for_the_log_line() {
        let watch = Stopwatch { last: Instant::now(), laps: vec![("body", Duration::from_nanos(1_234_900)), ("auth", Duration::from_micros(3))] };
        assert_eq!(watch.to_string(), "body:1234,auth:3");
    }
}
