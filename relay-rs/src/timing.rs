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

const STAGES: usize = 8; // the laps of one ask, see ask/mod.rs and ask/run.rs

/** The laps of one piece of work, and when the last one ended. */
pub(crate) struct Stopwatch {
    last: Instant,
    laps: Vec<(&'static str, Duration)>,
}

impl Stopwatch {
    /**
     * Starts a stopwatch at a moment already taken: for an ask, the one when its headers arrived.
     *
     * Args:
     * - `start` (`Instant`): in the past. The first lap counts from there.
     *
     * Returns:
     * `Stopwatch`: without a lap yet.
     */
    pub(crate) fn since(start: Instant) -> Stopwatch {
        Stopwatch { last: start, laps: Vec::with_capacity(STAGES) }
    }

    /**
     * Ends a stage now. It began where the one before it ended, so no time is missed.
     *
     * Args:
     * - `stage` (`&'static str`): its name in the log line: one word, without a comma or a colon.
     */
    pub(crate) fn lap(&mut self, stage: &'static str) {
        let now = Instant::now();
        self.laps.push((stage, now - self.last));
        self.last = now;
    }

    /**
     * Adds up the laps: from the start to the end of the last one, not to now.
     *
     * Returns:
     * `Duration`: zero before the first lap.
     */
    pub(crate) fn total(&self) -> Duration {
        self.laps.iter().map(|(_, took)| *took).sum()
    }
}

impl fmt::Display for Stopwatch {
    /**
     * Writes `body:1834,auth:3`: whole microseconds, one word, for the log line.
     *
     * Args:
     * - `f` (`&mut fmt::Formatter<'_>`): where to write.
     *
     * Returns:
     * `fmt::Result`: the error of the formatter, if any.
     */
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

    /** No time falls between two laps and none is counted twice, the time before `since` included. */
    #[test]
    fn laps_follow_each_other_and_add_up_to_the_total() {
        let start = Instant::now();
        let mut watch = Stopwatch::since(start);
        std::thread::sleep(Duration::from_millis(20));
        watch.lap("slow");
        watch.lap("fast");
        let elapsed = start.elapsed();
        assert!(
            watch.laps[0].1 >= Duration::from_millis(20),
            "the first lap runs from the start given, not from `since`"
        );
        assert!(watch.laps[1].1 < watch.laps[0].1, "a lap starts where the one before it ended");
        assert_eq!(watch.total(), watch.laps[0].1 + watch.laps[1].1);
        assert!(watch.total() <= elapsed, "no time is counted twice");
    }

    /** `burst` splits the log line at its spaces, so the stages hold none. Microseconds are cut, not rounded. */
    #[test]
    fn it_prints_one_word_for_the_log_line() {
        let watch = Stopwatch {
            last: Instant::now(),
            laps: vec![("body", Duration::from_nanos(1_234_900)), ("auth", Duration::from_micros(3))],
        };
        assert_eq!(watch.to_string(), "body:1234,auth:3");
    }
}
