//! What the numbers say: percentiles, and the stages read from the Rust relay's log.

use std::collections::HashSet;

/**
 * Picks a percentile: the measured value nearest to it, nothing in between.
 *
 * `burst` asks it for three percentiles of each run and of each stage, `dbhop` for those of its round trips, and
 * `median` for the middle of a few runs. The 95th percentile is the time within which 95 of 100 asks are done. Unlike
 * an average, it shows what the slow ones had to wait. It is called when the asks are over, so sorting takes no time
 * away from any of them.
 *
 * Args:
 * - `xs` (`&mut [f64]`): the measures, left sorted.
 * - `p` (`f64`): from 0 to 100.
 *
 * Returns:
 * `f64`: NaN when there is no measure.
 */
pub(crate) fn pct(xs: &mut [f64], p: f64) -> f64 {
    if xs.is_empty() {
        return f64::NAN;
    }
    xs.sort_by(|a, b| a.partial_cmp(b).unwrap());
    xs[((p / 100.0) * (xs.len() - 1) as f64).round() as usize]
}

/**
 * The middle one of a few values, here one per run.
 *
 * Once all runs are over, `burst` calls it for each percentile and writes the one line that stands for the whole
 * measurement. It is given a copy, because the same values are printed as a range beside it. One run that was disturbed
 * moves the range, but hardly the middle.
 *
 * Args:
 * - `xs` (`Vec<f64>`): in any order.
 *
 * Returns:
 * `f64`: the 50th percentile, as `pct` picks it.
 */
pub(crate) fn median(mut xs: Vec<f64>) -> f64 {
    pct(&mut xs, 50.0)
}

/**
 * Adds the stages of each measured ask, read from the relay's log, to what is known of them.
 *
 * A log line holds `stages=body:1834,auth:3,…` in microseconds (relay-rs/src/timing.rs). The Python relay
 * logs no stages: nothing is added.
 *
 * After each run of the Rust relay `burst` reads the log and passes it here. `stop` has ended the relay before that, so
 * the log is complete. The lines were written by `run_ask`, whose `Stopwatch` prints all its stages as one word. The
 * list grows with every run, and at the end `burst` prints the percentiles of each stage. A new stage in the relay
 * needs no change here, it simply gets a line of its own.
 *
 * Args:
 * - `log` (`&str`): the whole log of one run.
 * - `asks` (`&HashSet<String>`): the ids of the asks that count: the warm-up rounds are not among them.
 * - `stages` (`&mut Vec<(String, Vec<f64>)>`): each stage by name, with its times in milliseconds.
 */
pub(crate) fn add_stages(log: &str, asks: &HashSet<String>, stages: &mut Vec<(String, Vec<f64>)>) {
    for line in log.lines() {
        let field = |name: &str| line.split(' ').find_map(|word| word.strip_prefix(name));
        let (Some(id), Some(laps)) = (field("ask="), field("stages=")) else { continue };
        if !asks.contains(id) {
            continue; // a warm-up round
        }
        for (name, us) in laps.split(',').filter_map(|lap| lap.split_once(':')) {
            let Ok(us) = us.parse::<f64>() else { continue };
            match stages.iter_mut().find(|(stage, _)| stage == name) {
                Some((_, all)) => all.push(us / 1000.0),
                None => stages.push((name.to_string(), vec![us / 1000.0])),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /**
     * Warm-up asks and the other lines of the log leave no trace in the percentiles.
     *
     * The log is a few lines written in the test: the start of a relay, an ask of the warm-up, two that count, and a
     * note about a photo. `add_stages` gets it together with the ids of those two, as `burst` does after a run. The
     * last check compares the whole list, so a time from the warm-up, a wrong unit or a mixed-up stage would show.
     */
    #[test]
    fn stages_are_read_from_the_log_for_the_measured_asks_only() {
        let log = "relay-rs: single-writer lock held\n\
                   ask user=a ask=warm-up deadline=10s stages=body:9000,auth:9\n\
                   ask user=a ask=one deadline=10s stages=body:1500,auth:2\n\
                   ask one: photo 1 not stored\n\
                   ask user=b ask=two deadline=10s stages=body:500,auth:4\n";
        let mut stages = Vec::new();
        add_stages(log, &HashSet::from(["one".to_string(), "two".to_string()]), &mut stages);
        assert_eq!(stages, vec![("body".to_string(), vec![1.5, 0.5]), ("auth".to_string(), vec![0.002, 0.004])]);
    }
}
