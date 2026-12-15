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
     * `create_ask` calls it as one of its first steps, with the moment that `stamp` has noted. So the first lap covers
     * the upload, which was over before `create_ask` began. Afterwards the stopwatch travels with the ask into the task
     * of `run_ask`. At any time it has one owner only, so no lock is needed.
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
     * `create_ask` ends a lap after each of its steps, `body`, `auth`, `form` and `decide`, and `run_ask` goes on with
     * `start`, `answer`, `review` and `store`. Everything up to `start` lies before the model call. `add_stages` in
     * `burst` finds the stages in the log by these names. Reading the clock takes so little time that this can stay in
     * the relay for good.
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
     * `run_ask` calls it once, directly after the lap `start`, just before it starts the model call and the tasks
     * beside it. The sum is stored as `pre_model_us` with the pending row, and `burst` judges a change by that column.
     * It belongs to the same laps that the log shows, so the two can be held against each other.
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
     * Rust calls it when `run_ask` writes the log line of an ask, its last step of all. `add_stages` in `burst` finds
     * the word in that line and takes it apart at the commas and the colons. The stages stand in the log only: the
     * phone does not get them, and no table keeps them.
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

    /**
     * No time falls between two laps and none is counted twice, the time before `since` included.
     *
     * The test waits 20 milliseconds before the first lap and not at all before the second. The stopwatch is used as
     * `create_ask` uses it, with a start that has been taken before. Then the laps are compared with each other, with
     * `total`, and with a second reading of the clock. `pre_model_us` and the stages in the log rest on exactly this.
     */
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

    /**
     * `burst` splits the log line at its spaces, so the stages hold none. Microseconds are cut, not rounded.
     *
     * The laps are put in by hand, so nothing is measured and the text is the same on every run. It must be exactly
     * what `add_stages` in `burst` can read again, with a comma between two stages and a colon before each time. The
     * first lap holds a fraction of a microsecond, which must be gone in the text.
     */
    #[test]
    fn it_prints_one_word_for_the_log_line() {
        let watch = Stopwatch {
            last: Instant::now(),
            laps: vec![("body", Duration::from_nanos(1_234_900)), ("auth", Duration::from_micros(3))],
        };
        assert_eq!(watch.to_string(), "body:1234,auth:3");
    }
}
