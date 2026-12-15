//! The way to the Python relay: everything this relay does not answer itself.

use axum::{
    body::{Body, Bytes},
    extract::State,
    http::{HeaderMap, HeaderName, Method, StatusCode, Uri},
    response::Response,
};

use crate::app::{error, Shared};

/**
 * Recognises the headers that belong to one connection, not to the message: a proxy never forwards them.
 *
 * `proxy` asks it about the headers of the request on their way to the Python relay, and about those of the reply on
 * their way back. The phone and the Python relay never share a connection, because this relay stands between them and
 * has one with each. A header about the connection itself would therefore tell the other side something untrue. `Host`
 * and `Content-Length` are left to `proxy`, which drops them from the request only.
 *
 * Args:
 * - `name` (`&HeaderName`): always lower case in this type.
 *
 * Returns:
 * `bool`: true for a header to leave out.
 *
 */
fn hop_by_hop(name: &HeaderName) -> bool {
    matches!(
        name.as_str(),
        "connection"
            | "keep-alive"
            | "proxy-authenticate"
            | "proxy-authorization"
            | "te"
            | "trailer"
            | "transfer-encoding"
            | "upgrade"
    )
}

/**
 * Passes a request this relay does not answer itself to the Python relay, unchanged.
 *
 * The reply comes back as a stream: a proxied ask is a Server-Sent Events stream like any other.
 *
 * `router` sends everything here that has no route in this relay: sign-in, history, search, practice, the web page, and
 * all asks when `ASKS_VIA=python`. The token is not looked at: the Python relay checks it and sends its own 401. The
 * request waits here until its body has arrived, but the reply does not. Every piece of it goes on to the phone as it
 * comes, so even an ask that is passed on shows its answer early. Requests are passed on side by side, and a slow one
 * holds up no other. While the Python relay is down these routes give a 502, but the asks that this relay answers
 * itself go on.
 *
 * Args:
 * - `app` (`State<Shared>`): the HTTP client and the address of the Python relay.
 * - `method` (`Method`): passed on.
 * - `uri` (`Uri`): its path and query are passed on.
 * - `headers` (`HeaderMap`): passed on, without `Host`, `Content-Length` and those of the connection.
 * - `body` (`Bytes`): read whole, within the body limit of this relay, then passed on.
 *
 * Returns:
 * `Response`: what the Python relay answered, without the headers of that connection; 502 when it cannot be reached
 * or its reply cannot be passed on.
 */
pub(crate) async fn proxy(
    State(app): State<Shared>,
    method: Method,
    uri: Uri,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    let path = uri.path_and_query().map_or("/", |path| path.as_str());
    let mut call = app.http.request(method, format!("{}{path}", app.cfg.python_relay)).body(body);
    for (name, value) in &headers {
        if !hop_by_hop(name) && !matches!(name.as_str(), "host" | "content-length") {
            call = call.header(name, value);
        }
    }
    let Ok(upstream) = call.send().await else {
        return error(
            StatusCode::BAD_GATEWAY,
            &format!("the Python relay does not answer at {}", app.cfg.python_relay),
        );
    };
    let mut response = Response::builder().status(upstream.status());
    for (name, value) in upstream.headers() {
        if !hop_by_hop(name) {
            response = response.header(name, value);
        }
    }
    response
        .body(Body::from_stream(upstream.bytes_stream()))
        .unwrap_or_else(|_| error(StatusCode::BAD_GATEWAY, "the Python relay sent a reply that cannot be passed on"))
}
