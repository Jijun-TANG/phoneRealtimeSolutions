// What the browser flows share (web_flow.js, web_signin.js): Chromium, what a person sees on the page, the relay called
// directly. test_web.py starts a flow with the environment ASKRELAY_WEB_FLOW: JSON, with `base`
// (http://localhost:<port>) and `shots` (a folder for pictures, or "").
"use strict";
const { chromium } = require("playwright");
const fs = require("fs");
const path = require("path");

const cfg = JSON.parse(process.env.ASKRELAY_WEB_FLOW);
const BASE = cfg.base;
// RFC 7636, appendix B: the PKCE pair the app's tests use too.
const VERIFIER = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", CHALLENGE = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM";
const steps = [], secrets = [], failures = [];
let browser = null;

/**
 * Ends the run unless this holds.
 *
 * Both flows call it after nearly every action, `returned` for the way back to the app, and `run` for the script errors
 * at the end. The error rises to `run`, which prints it with the name of the step, and `test_web.py` fails with that
 * text.
 *
 * @param {boolean} condition
 * @param {string} what What should have been true.
 */
function check(condition, what) { if (!condition) throw new Error("not true: " + what); }
/**
 * Names what comes next: when the run fails, the last name says where.
 *
 * Every part of a flow begins with it, and `run` prints the names at the end. `test_web.py` shows the last one as the
 * place where a run stopped, and expects a minimum number from a run that went well, so that a flow cut short is no
 * success.
 *
 * @param {string} name
 */
function step(name) { steps.push(name); }
/**
 * Calls the relay directly, as the app would, past the page.
 *
 * It plays the iPhone: the flows trade a one-time code with it at `/v1/auth/exchange`, with the right verifier, a wrong
 * one or none. `web_flow.js` also tries the old password with it after a reset. The request comes from Node and not
 * from the browser, so no route that a step has set for the page is in its way.
 *
 * @param {string} route
 * @param {object=} body Sent as JSON.
 * @param {string=} token
 * @return {Promise<{status: number, body: ?object}>} body is null when the reply is not JSON.
 */
async function post(route, body, token) {
  const response = await fetch(BASE + route, { method: "POST", body: body ? JSON.stringify(body) : undefined, headers: {
    ...(body ? { "Content-Type": "application/json" } : {}), ...(token ? { Authorization: "Bearer " + token } : {}) } });
  return { status: response.status, body: await response.json().catch(() => null) };
}
/**
 * Does this token still work?
 *
 * The flows ask it whether a token still works: after Sign out it must, after Sign out everywhere or a new password the
 * token of before must be dead. The question goes from Node straight to the relay, because only the relay can tell
 * whether it still takes a token.
 *
 * @param {string} token
 * @return {Promise<number>} 200, or 401 when it is refused.
 */
async function me(token) { return (await fetch(BASE + "/v1/me", { headers: { Authorization: "Bearer " + token } })).status; }
/**
 * Opens a page in a context of its own: empty storage, nobody signed in. Its script errors are collected.
 *
 * `run` has started Chromium before. Every person or device of a flow gets a context of its own, a browser profile with
 * empty storage, so two of them share no token. The script errors of the page land in `failures`, which `run` looks at
 * when the flow is over. A question the page asks with `confirm` is answered yes at once.
 *
 * @param {object=} options For newContext: size, dark mode.
 * @return {Promise<Page>}
 */
async function open(options = {}) {
  const context = await browser.newContext({ viewport: { width: 1100, height: 900 }, locale: "en-US", ...options });
  const page = await context.newPage();
  page.on("pageerror", error => failures.push(String(error)));
  page.on("dialog", dialog => dialog.accept());   // the two confirm() questions: remove a passkey, sign out everywhere
  return page;
}
/**
 * Saves the whole page as an image, when test_web.py gives a folder.
 *
 * The flows call it when a screen is complete, for a person to look at afterwards: no check reads the pictures. The
 * folder comes from `ASKRELAY_WEB_SHOTS`; without it, as in an ordinary test run, nothing is saved.
 *
 * @param {Page} page
 * @param {string} name
 */
async function shot(page, name) {
  if (!cfg.shots) return;
  fs.mkdirSync(cfg.shots, { recursive: true });
  await page.screenshot({ path: path.join(cfg.shots, name + ".png"), fullPage: true });
}
/**
 * Waits up to 10 s for an element to show.
 *
 * The page draws only once the relay has answered, so after a click the flows wait here for what has to appear.
 * Playwright, the library that steers Chromium, looks again and again meanwhile; after ten seconds it throws, and `run`
 * names the step that was waiting.
 *
 * @param {Page} page
 * @param {string} selector
 * @return {Promise}
 */
function visible(page, selector) { return page.locator(selector).waitFor({ state: "visible", timeout: 10000 }); }
/**
 * Waits up to 10 s for an element to be gone.
 *
 * It is the opposite of `visible`, for what has to go: the card after a sign-in, the toast once an answer got through,
 * the project's buttons beside the relay's own accounts. Where something must never appear, the flows look once with
 * `check` instead of waiting.
 *
 * @param {Page} page
 * @param {string} selector
 * @return {Promise}
 */
function hidden(page, selector) { return page.locator(selector).waitFor({ state: "hidden", timeout: 10000 }); }
/**
 * Waits up to 10 s for a text inside an element. The error quotes what is there instead.
 *
 * Many texts come a moment after their element, with the reply of the relay, so it waits for the words themselves. Part
 * of the text is enough, and a hidden element counts too, so the flows add `visible` where the place on the screen
 * matters. `returned` uses it for the link back to the app.
 *
 * @param {Page} page
 * @param {string} selector
 * @param {string} text
 */
async function says(page, selector, text) {
  try {
    await page.waitForFunction(([sel, wanted]) => (document.querySelector(sel)?.textContent || "").includes(wanted), [selector, text], { timeout: 10000 });
  } catch { throw new Error(`${selector} never said "${text}": it says "${await page.locator(selector).textContent()}"`); }
}
/**
 * The token this browser keeps.
 *
 * That is where `setToken` on the page keeps it for the next visit; in the app's sheet it stays empty. The relay gives
 * one person the same token until a password changes or every device is signed out, so the flows compare: the same text
 * means the same account, null means that nothing was kept.
 *
 * @param {Page} page
 * @return {Promise<?string>} null when signed out.
 */
function stored(page) { return page.evaluate(() => localStorage.getItem("askrelay.token")); }
/**
 * Checks that the page shows the way back to the app, and only that.
 *
 * A flow calls it once the app's sign-in has gone through: with Continue, a passkey or Google. The test browser has no
 * app for the `askrelay://` link, so the page stays and the link can be read. The flow can hand the code to `post`,
 * which plays the app, and it goes into `secrets`, which `test_web.py` searches for in the logs.
 *
 * @param {Page} page
 * @param {string} state The one the app sent.
 * @return {Promise<string>} The one-time code in the link.
 */
async function returned(page, state) {
  await visible(page, "#return-link");
  const href = await page.getAttribute("#return-link", "href");
  check(new RegExp(`^askrelay://auth\\?code=[A-Za-z0-9_-]{43}&state=${state}$`).test(href), "the way back to the app: " + href);
  await says(page, "#return-link", "Return to AskRelay");
  check(!await page.isVisible("#card-forms") && !await page.isVisible("#tabs"), "only the way back is on the page");
  const code = new URLSearchParams(href.split("?")[1]).get("code");
  secrets.push(code);
  return code;
}
/**
 * Runs a flow in one browser and prints one JSON line: { ok: true, steps, secrets }, or { ok: false, failed_at, error,
 * steps }.
 *
 * Each flow calls it on its last line with its `main`. The relays, and for `web_signin.js` the stand-in for the
 * project, run already beside it: `test_web.py` started them before it started Node. Chromium starts first, with the
 * Mac's name pointed at this computer, then the flow; at the end the browser closes and the script errors from `open`
 * are looked at. `test_web.py` reads the line printed here, and a failure also ends Node with the status 1.
 *
 * @param {function(): Promise} flow Throws at the first thing that is not so.
 */
async function run(flow) {
  try {
    // The Mac's name, as a phone calls it: a page without https, where the browser neither hashes nor knows a passkey.
    browser = await chromium.launch({ args: ["--host-resolver-rules=MAP my-mac.local 127.0.0.1"] });
    await flow();
    await browser.close();
    check(failures.length === 0, "no script error on the page: " + failures.join(" | "));
    console.log(JSON.stringify({ ok: true, steps, secrets }));
  } catch (error) {
    console.log(JSON.stringify({ ok: false, failed_at: steps[steps.length - 1], error: String(error && error.stack || error), steps }));
    process.exit(1);
  }
}

module.exports = { cfg, BASE, VERIFIER, CHALLENGE, secrets, check, step, post, me, open, shot, visible, hidden, says, stored, returned, run };
