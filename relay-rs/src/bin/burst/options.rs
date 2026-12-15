//! The command line: `burst <burst|retry|dbhop> [options]`.

/** What one run of the load generator does. */
pub(crate) struct Opts {
    pub(crate) mode: String,
    pub(crate) relay: String, // python | rust | none (already running at --base)
    pub(crate) base: String,
    pub(crate) phones: usize,
    pub(crate) rounds: usize,
    pub(crate) runs: usize,
    pub(crate) size: usize, // of the photo, in bytes
    pub(crate) idle_ms: u64,
    pub(crate) taps: usize,
    pub(crate) gap_ms: u64,
    pub(crate) model_ms: u64,
    pub(crate) threads: Option<usize>,
    pub(crate) env: Vec<(String, String)>,
}

/**
 * Reads the command line. A wrong option, or one without its value, stops the program with its name.
 *
 * It is the first thing `main` does. The result is handed to `burst` or `retry`. From there `start_relay` learns which
 * relay to start and with which extra settings, and `fire_rounds` how many phones and rounds there are. A mode that
 * does not exist gets through here, and `main` then prints the usage. Without any option a run plays a class of thirty
 * phones against the Python relay.
 *
 * Returns:
 * `Opts`: the defaults, with what was given in their place. The mode is not checked here.
 */
pub(crate) fn opts() -> Opts {
    let mut o = Opts {
        mode: String::new(),
        relay: "python".into(),
        base: "127.0.0.1:8790".into(),
        phones: 30,
        rounds: 12,
        runs: 3,
        size: 300_000,
        idle_ms: 900,
        taps: 200,
        gap_ms: 300,
        model_ms: 1000,
        threads: None,
        env: Vec::new(),
    };
    let mut args = std::env::args().skip(1);
    o.mode = args.next().unwrap_or_default();
    while let Some(flag) = args.next() {
        let mut value = || args.next().unwrap_or_else(|| panic!("{flag} needs a value"));
        match flag.as_str() {
            "--relay" => o.relay = value(),
            "--base" => o.base = value(),
            "--phones" => o.phones = value().parse().expect("--phones"),
            "--rounds" => o.rounds = value().parse().expect("--rounds"),
            "--runs" => o.runs = value().parse().expect("--runs"),
            "--size" => o.size = value().parse().expect("--size"),
            "--idle-ms" => o.idle_ms = value().parse().expect("--idle-ms"),
            "--taps" => o.taps = value().parse().expect("--taps"),
            "--gap-ms" => o.gap_ms = value().parse().expect("--gap-ms"),
            "--model-ms" => o.model_ms = value().parse().expect("--model-ms"),
            "--threads" => o.threads = Some(value().parse().expect("--threads")),
            "--env" => {
                let pair = value();
                let (k, v) = pair.split_once('=').expect("--env KEY=VALUE");
                o.env.push((k.to_string(), v.to_string()));
            }
            other => panic!("unknown option {other}"),
        }
    }
    o
}
