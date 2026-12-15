//! One ask in flight: the events of its stream, for the request that started it and for every retry.

use std::{
    collections::VecDeque,
    convert::Infallible,
    sync::{Arc, Mutex},
};

use axum::{
    body::{Body, Bytes},
    http::{header, StatusCode},
    response::Response,
};
use futures_util::{stream, Stream};
use serde_json::Value;
use tokio::sync::Notify;
use uuid::Uuid;

use crate::app::{KeyState, Shared};

/** One ask in flight: its SSE events so far, replayable to any request with the same key from the same user. */
pub(crate) struct Flight {
    pub(super) ask_id: Uuid,
    pub(super) user: Uuid,            // who started it
    state: Mutex<(Vec<Bytes>, bool)>, // events, finished
    wake: Notify,
}

impl Flight {
    /**
     * An ask that has said nothing yet.
     *
     * `decide` makes one for an ask that is going to run, and puts it under its key before it lets go of the lock, so
     * that the next request with that key joins it. `settled` makes one for a replay, which never goes under the key:
     * only the request that asked for it reads it. In both cases `create_ask` then gives one handle to `sse`, which
     * reads the events. The other goes to the task that writes them, `run_ask` or `replay`, which works beside the
     * request.
     *
     * Args:
     * - `ask_id` (`Uuid`): the ask.
     * - `user` (`Uuid`): who starts it.
     *
     * Returns:
     * `Arc<Flight>`: shared by the task that writes the events and every request that reads them.
     */
    pub(super) fn new(ask_id: Uuid, user: Uuid) -> Arc<Flight> {
        Arc::new(Flight { ask_id, user, state: Mutex::new((Vec::new(), false)), wake: Notify::new() })
    }

    /**
     * Adds an event to the stream and wakes every reader.
     *
     * `run_ask` calls this each time the model has said something new, and `replay` calls it for an ask that was
     * answered before. By then `decide` has made the flight and `sse` is already reading it, so the event leaves for
     * the phone at once. The lock is held only while one event is pushed, then every waiting `stream` is woken up:
     * several phones can read the same flight, and none of them slows the writer. On the iPhone the event ends in
     * `AskItem.apply`.
     *
     * Args:
     * - `name` (`&str`): accepted, answer, timeout, review or done.
     * - `data` (`&Value`): its JSON. Written without line breaks: the event is one `data:` line.
     */
    pub(super) fn emit(&self, name: &str, data: &Value) {
        self.state.lock().unwrap().0.push(Bytes::from(format!("event: {name}\ndata: {data}\n\n")));
        self.wake.notify_waiters();
    }

    /**
     * Closes the stream: readers get what is left, then the end.
     *
     * Only `Guard.drop` calls this, as the very last step of an ask. After it no `stream` waits any more: each one
     * sends what is left and the phone sees the end of the reply.
     */
    fn finish(&self) {
        self.state.lock().unwrap().1 = true;
        self.wake.notify_waiters();
    }

    /**
     * Reads every event from the first one, then the live ones, until the flight is finished.
     *
     * `sse` makes the body of the reply from it, so it runs with the connection of one phone, beside the task that
     * writes the events. Every reader keeps its own count of what it has sent: two phones on one flight take nothing
     * away from each other. The lock is held only while the new events are copied out, never while they travel over the
     * network, so a slow phone holds up neither the writer nor the other readers. A phone that hangs up ends its own
     * reader, and the ask goes on.
     *
     * Returns:
     * `impl Stream<Item = Result<Bytes, Infallible>> + Send`: one item per event. A late reader misses nothing.
     */
    fn stream(self: Arc<Self>) -> impl Stream<Item = Result<Bytes, Infallible>> + Send {
        stream::unfold(
            (self, 0usize, VecDeque::<Bytes>::new(), false),
            |(flight, mut sent, mut queue, mut done)| async move {
                loop {
                    if let Some(chunk) = queue.pop_front() {
                        return Some((Ok(chunk), (flight, sent, queue, done)));
                    }
                    if done {
                        return None;
                    }
                    let woken = flight.wake.notified();
                    tokio::pin!(woken);
                    woken.as_mut().enable(); // registered before the state is read: no wake-up can be lost
                    {
                        let state = flight.state.lock().unwrap();
                        queue.extend(state.0[sent..].iter().cloned());
                        sent = state.0.len();
                        done = state.1;
                    }
                    if queue.is_empty() && !done {
                        woken.await;
                    }
                }
            },
        )
    }
}

/**
 * Answers a request with the events of a flight.
 *
 * Every request that `create_ask` lets through ends here: one that joins a running ask, one that gets a replay, and a
 * new one whose task has just been started. The reply begins at once, while the model is still thinking, and it stays
 * open: each event leaves as soon as `emit` has added it. Server-Sent Events are no more than lines of text in a reply
 * that has not ended yet. On the phone `RelayClient.ask` reads them line by line, up to `done`.
 *
 * Args:
 * - `flight` (`Arc<Flight>`): running, or already finished for a replay.
 *
 * Returns:
 * `Response`: 200, a Server-Sent Events stream that caches and proxies are told not to hold back.
 */
pub(super) fn sse(flight: Arc<Flight>) -> Response {
    Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "text/event-stream")
        .header(header::CACHE_CONTROL, "no-cache")
        .header("x-accel-buffering", "no")
        .body(Body::from_stream(flight.stream()))
        .expect("static headers")
}

/** Whatever happens to the ask, its stream ends and its key does not stay "in flight". */
pub(super) struct Guard {
    pub(super) app: Shared,
    pub(super) key: Uuid,
    pub(super) flight: Arc<Flight>,
}

impl Drop for Guard {
    /**
     * Ends the stream. If this flight is still what the key stands for, its task died: the next request runs the ask
     * again, under the same id and for the same user.
     *
     * A key that was recorded as stored meanwhile stays as it is. A replay never was under the key.
     *
     * Nobody calls this by name: Rust runs it when the task of `run_ask` or `replay` ends, also when that task has
     * panicked. First it calls `Flight.finish`, so that no phone waits for ever, then it takes the lock on the keys. In
     * the normal case the key was recorded as stored before, and nothing is left to do.
     */
    fn drop(&mut self) {
        self.flight.finish();
        let mut keys = self.app.keys.lock().unwrap();
        if matches!(keys.get(&self.key), Some(KeyState::InFlight(flight)) if Arc::ptr_eq(flight, &self.flight)) {
            let Flight { ask_id, user, .. } = *self.flight;
            keys.insert(self.key, KeyState::Stored { ask_id, settled: false, user });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{app::App, auth::Users, config::Config};

    /**
     * The task of an ask died before it recorded anything: the key is free for the next run, under the same id, and
     * still belongs to the same user.
     *
     * The test puts a flight under a key by hand, as `decide` would, and then drops the `Guard` without running an ask.
     * The pool points nowhere on purpose: if the code asked the database here, the test would fail.
     */
    #[tokio::test]
    async fn a_task_that_dies_leaves_the_key_to_its_owner() {
        let (key, ask_id, user) = (Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4());
        let flight = Flight::new(ask_id, user);
        let app = Arc::new(App {
            cfg: Config::load(),
            pool: sqlx::PgPool::connect_lazy("postgres://unused").unwrap(),
            users: Users::default(),
            keys: Mutex::new([(key, KeyState::InFlight(flight.clone()))].into()),
            sessions: Default::default(),
            http: reqwest::Client::new(),
        });
        drop(Guard { app: app.clone(), key, flight });
        let keys = app.keys.lock().unwrap();
        let Some(KeyState::Stored { ask_id: kept, settled: false, user: owner }) = keys.get(&key) else {
            panic!("the key is forgotten, or not free for the next run")
        };
        assert_eq!((*kept, *owner), (ask_id, user));
    }
}
