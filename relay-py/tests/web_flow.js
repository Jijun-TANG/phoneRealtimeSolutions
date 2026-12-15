// The relay's web page in Chromium, as a person uses it: account, passkey, iPhone, the app's
// sign-in sheet, sign out, the practice link, practice while the relay fails, French. Run by test_web.py
// with the fake model, against the Python relay and against the Rust relay in front of it; the passkeys
// come from Chromium's virtual authenticator (CDP).
//
//   node web_flow.js   with the environment test_web.py sets:
//     ASKRELAY_WEB_FLOW   JSON: { base, invite, badInvite, pairToken, pairName, question, python, relayDir, shots }
//
// Every step asserts what is on the screen. Prints one JSON line: { ok: true, steps, secrets }, or
// { ok: false, failed_at, error, steps }.
"use strict";
const { execFileSync } = require("child_process");
const { cfg, BASE, VERIFIER, CHALLENGE, secrets, check, step, post, me, open, shot, visible, hidden, says, stored, returned,
        run } = require("./web_page.js");

const PUBLIC = "http://my-mac.local:8000";   // the relay's PUBLIC_URL in this test
const NAME = "Web Tester", EMAIL = `web-${Date.now()}@example.org`, PASSWORD = "first-pass-" + Date.now(), NEW_PASSWORD = "second-pass-" + Date.now();
secrets.push(PASSWORD, NEW_PASSWORD, cfg.invite, cfg.pairToken, cfg.pairToken.split(".")[1]);

/**
 * Every step, in one browser. Throws at the first thing that is not so.
 *
 * `test_web.py` runs this file in Node twice, once with the Python relay alone and once with the Rust relay in front of
 * it. Before that it has made an invite code with the command line and a paired user with one answered question, and
 * hands all of it over in `ASKRELAY_WEB_FLOW`. The steps build on each other: the account made at the start is signed
 * in and out, given a passkey and a new password until the end. Now and then the flow plays somebody else beside the
 * page: the iPhone with `post`, the owner of the Mac with a command. In the practice part `page.route`, Playwright's
 * way of standing between the page and the relay, makes the relay fail on demand.
 */
async function main() {
  /**
   * Fills in the sign-in form and sends it.
   *
   * Several steps use it: with a wrong password, with the right one whenever this browser has to be signed in again,
   * and in French. It ends with the click, because what has to follow differs: the practice tab, or an error under the
   * form. On the page the click goes through `working` to the relay's own login route, and on to `signedIn` when the
   * password is right.
   *
   * @param {Page} page
   * @param {string=} password
   */
  const signIn = async (page, password = PASSWORD) => {
    await page.fill("#si-email", EMAIL); await page.fill("#si-password", password);
    await page.click("#si-submit");
  };

  const page = await open();
  const cdp = await page.context().newCDPSession(page);
  await cdp.send("WebAuthn.enable");
  const { authenticatorId } = await cdp.send("WebAuthn.addVirtualAuthenticator", { options: {
    protocol: "ctap2", transport: "internal", hasResidentKey: true, hasUserVerification: true,
    isUserVerified: true, automaticPresenceSimulation: true } });

  // ------------------------------------------------------------------ the sign-in card
  step("the sign-in card: email and password first, the token field folded away");
  await page.goto(BASE + "/");
  await visible(page, "#login"); await says(page, "#card-title", "Sign in");
  await visible(page, "#si-email"); await visible(page, "#passkey-signin");
  check(!await page.isVisible("#token-input"), "the token field is not shown until asked for");
  check(!await page.isVisible("#tabs"), "no tabs while signed out");
  check(await page.getAttribute("#si-email", "autocomplete") === "username" && await page.getAttribute("#si-password", "autocomplete") === "current-password", "autocomplete on the sign-in form");
  await shot(page, "signin-light");

  step("the user's old mistake: a password typed in the token field is told what a token is");
  await page.click("#token-details summary");
  await visible(page, "#token-input");
  check((await page.textContent("#token-details")).includes("uv run python -m app.pair --name me"), "the command that prints a token");
  await page.fill("#token-input", "askrelay-secret"); await page.press("#token-input", "Enter");
  await says(page, "#login-error", "This is not a token.");
  await shot(page, "signin-token-mistake");
  check(await stored(page) === null, "nothing was stored");

  step("at the numeric address the passkey button gives way to a link to localhost");
  const numeric = await open();
  await numeric.goto(BASE.replace("localhost", "127.0.0.1") + "/");
  await visible(numeric, "#passkey-why"); await says(numeric, "#passkey-why", "Passkeys don't work at a numeric address.");
  check(!await numeric.isVisible("#passkey-signin"), "no passkey button at 127.0.0.1");
  check(await numeric.getAttribute("#passkey-why a", "href") === BASE + "/", "the link goes to localhost on the same port");
  await numeric.context().close();

  // ------------------------------------------------------------------ create account
  step("the invite link opens Create account with the code filled in, and leaves the address bar clean");
  await page.goto(BASE + "/#invite=" + cfg.invite);
  await visible(page, "#form-create"); await says(page, "#card-title", "Create account");
  check(await page.inputValue("#ca-invite") === cfg.invite, "the invite code is filled in");
  check(page.url() === BASE + "/", "the fragment is gone: " + page.url());
  check((await page.textContent("#invite-part")).includes("uv run python -m app.account invite") &&
        (await page.textContent("#form-create")).includes("No email is ever sent."), "where the code comes from, and no email");
  check(await page.getAttribute("#ca-invite", "autocomplete") === "off" && await page.getAttribute("#ca-password", "autocomplete") === "new-password", "autocomplete on the create form");
  await shot(page, "create-light");

  step("a code that does not work says how to get one");
  await page.fill("#ca-invite", cfg.badInvite);
  await page.fill("#ca-name", NAME); await page.fill("#ca-email", EMAIL); await page.fill("#ca-password", PASSWORD);
  await page.press("#ca-password", "Enter");   // Enter submits
  await says(page, "#ca-error", "This invite code no longer works");
  check(await page.isEnabled("#ca-submit"), "the button is back after the answer");

  step("create account with an invite: lands on the Account panel");
  await page.fill("#ca-invite", cfg.invite);
  await page.press("#ca-password", "Enter");
  await visible(page, "#account"); await visible(page, "#tabs");
  await says(page, "#acc-name", NAME); await says(page, "#acc-email", EMAIL); await says(page, "#acc-methods", "Password");
  await says(page, "#passkey-list", "No passkey yet.");
  const firstToken = await stored(page);
  check(/^[0-9a-f]{32}\.[0-9a-f]{64}$/.test(firstToken), "the relay token is kept in localStorage");
  secrets.push(firstToken, firstToken.split(".")[1]);
  check(await page.inputValue("#ca-password") === "", "the password does not stay in the page");
  await shot(page, "account-light");

  // ------------------------------------------------------------------ sign out, wrong password, sign in
  step("sign out");
  await page.click("#sign-out");
  await visible(page, "#login"); await says(page, "#card-notice", "You are signed out on this browser.");
  check(await stored(page) === null, "the token is forgotten");
  check(await me(firstToken) === 200, "signing out here does not kill the token elsewhere");

  step("wrong password: the error text");
  await signIn(page, "not-the-password");
  await says(page, "#si-error", "Wrong email or password.");
  check(await page.getAttribute("#si-error", "role") === "alert", "the error is announced");
  check(await page.isEnabled("#si-submit") && await page.isVisible("#login"), "still on the card, the button is back");

  step("sign in: the practice tab");
  await signIn(page);
  await visible(page, "#practice"); await hidden(page, "#login");
  check(await page.getAttribute("#tab-practice", "aria-selected") === "true", "the practice tab is selected");
  check(await stored(page) === firstToken, "the same account, its ordinary token");

  // ------------------------------------------------------------------ passkey
  step("add a passkey: the wrong current password is refused, the right one adds it");
  await page.click("#tab-account");
  await visible(page, "#form-passkey");
  const passkeyHelp = await page.textContent("#form-passkey");
  check(passkeyHelp.includes("A passkey made here opens this page on this Mac only.") && passkeyHelp.includes("Save it in Passwords (iCloud Keychain)"), "where a passkey made here works, and where to save it");
  await page.fill("#pk-name", "Virtual key"); await page.fill("#pk-password", "not-the-password");
  await page.click("#pk-submit");
  await says(page, "#pk-add-error", "The current password is wrong.");
  check((await cdp.send("WebAuthn.getCredentials", { authenticatorId })).credentials.length === 0, "no passkey was made");
  await page.fill("#pk-password", PASSWORD);
  await page.press("#pk-password", "Enter");
  await says(page, "#passkey-list", "Virtual key"); await says(page, "#pk-add-done", "was added");
  await says(page, "#acc-methods", "Password, Passkey"); await says(page, "#passkey-list", "never used");
  const made = (await cdp.send("WebAuthn.getCredentials", { authenticatorId })).credentials;
  check(made.length === 1 && made[0].isResidentCredential && made[0].rpId === "localhost", "one discoverable passkey for localhost");
  check(await page.inputValue("#pk-password") === "", "the password does not stay in the page");
  await shot(page, "account-passkey-light");

  step("sign out, then sign in with the passkey alone");
  await page.click("#sign-out");
  await visible(page, "#passkey-signin");
  await page.click("#passkey-signin");
  await visible(page, "#practice");
  check(await stored(page) === firstToken, "the passkey signs in to the same account");
  await page.click("#tab-account");
  await says(page, "#passkey-list", "last used");

  // ------------------------------------------------------------------ connect an iPhone
  step("Connect an iPhone: the QR code, the link, the address the phone will use; the code works once");
  await page.click("#qr-show");
  await visible(page, "#qr-img");
  check((await page.getAttribute("#qr-img", "src")).startsWith("data:image/svg+xml;base64,"), "the QR code is an image");
  await page.waitForFunction(() => document.querySelector("#qr-img").naturalWidth > 0);
  const link = await page.textContent("#qr-link");
  check(link.startsWith("askrelay://account?url=http%3A%2F%2Fmy-mac.local%3A8000&code=") && await page.getAttribute("#qr-link", "href") === link, "the link under the QR code: " + link);
  await says(page, "#qr-where", `The iPhone will connect to ${PUBLIC}.`);
  check(/Valid for 1:5\d|Valid for 2:00/.test(await page.textContent("#qr-clock")), "the countdown starts at two minutes");
  await shot(page, "qr-light");
  const qrCode = new URLSearchParams(link.split("?")[1]).get("code");
  secrets.push(qrCode);
  const phone = await post("/v1/auth/exchange", { code: qrCode });
  check(phone.status === 200 && phone.body.account.email === EMAIL && phone.body.token === firstToken, "the phone is signed in to this account");
  const again = await post("/v1/auth/exchange", { code: qrCode });
  check(again.status === 403 && again.body.code === "code_invalid", "a second exchange fails");

  step("at 0:00 the code is replaced by 'This code has expired.' and a New code button");
  await page.route("**/v1/me/app-code", async route => {   // the same answer, only shorter-lived
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...(await response.json()), expires_in: 2 } });
  });
  await page.reload(); await visible(page, "#practice");
  await page.click("#tab-account"); await page.click("#qr-show");
  await visible(page, "#qr-img");
  await visible(page, "#qr-expired"); await says(page, "#qr-expired", "This code has expired.");
  check(!await page.isVisible("#qr-img") && await page.textContent("#qr-link") === "", "the dead code is off the screen");
  await page.unroute("**/v1/me/app-code");
  await page.click("#qr-new");
  await visible(page, "#qr-img"); await hidden(page, "#qr-expired");

  step("a PUBLIC_URL that points at the Mac itself is refused, not shown as a QR code");
  await page.route("**/v1/me/app-code", route => route.fulfill({ status: 201, json: {
    code: "x".repeat(43), expires_in: 120, link: "askrelay://account?url=http%3A%2F%2Flocalhost%3A8000&code=" + "x".repeat(43), qr_svg: "<svg xmlns='http://www.w3.org/2000/svg'/>" } }));
  await page.reload(); await visible(page, "#practice");
  await page.click("#tab-account"); await page.click("#qr-show");
  await says(page, "#qr-refused", "A phone cannot use this address. Set PUBLIC_URL in .env");
  check(!await page.isVisible("#qr-img"), "no QR code for an address no phone can reach");
  await page.unroute("**/v1/me/app-code");

  // ------------------------------------------------------------------ opened by the app
  /**
   * The address the app opens to sign in.
   *
   * It is made like the address of `PageSignIn` in the app, so the page believes that the app has opened it.
   * `CHALLENGE` belongs to `VERIFIER`, with which `post` later trades the code as the app would. On the page `boot`
   * takes both values out of the address and hands over to `openForApp`.
   *
   * @param {string} state Comes back with the code.
   * @return {string}
   */
  const appLink = state => `${BASE}/#app_challenge=${CHALLENGE}&app_state=${state}`;
  step("the app's sign-in page, already signed in here: Continue, then the askrelay://auth link");
  await page.goto(appLink("state-one"));
  await visible(page, "#continue-as"); await says(page, "#card-title", "Sign in to continue in AskRelay");
  await says(page, "#continue-text", `You are signed in here as ${NAME} (${EMAIL}).`);
  check(page.url() === BASE + "/" && !await page.isVisible("#tabs") && !await page.isVisible("#si-email"), "only the question is on the page");
  await shot(page, "app-continue-light");
  await page.click("#continue-go");
  const sheetCode = await returned(page, "state-one");
  await shot(page, "app-return-light");
  const noVerifier = await post("/v1/auth/exchange", { code: sheetCode });
  check(noVerifier.status === 403 && noVerifier.body.code === "code_invalid", "without the verifier the code opens nothing");
  check((await post("/v1/auth/exchange", { code: sheetCode, verifier: VERIFIER })).status === 403, "and that try used the code up");

  step("the app's sign-in page, signed out: sign in with the passkey, and the code needs the right verifier");
  await page.evaluate(() => localStorage.removeItem("askrelay.token"));
  await page.reload(); await visible(page, "#si-email");
  await page.goto(appLink("state-two"));   // a link opened in a tab that already shows the page
  await visible(page, "#form-signin"); await says(page, "#card-title", "Sign in to continue in AskRelay");
  check(!await page.isVisible("#token-details") && !await page.isVisible("#continue-as"), "no token field for the app, nobody to continue as");
  await page.click("#passkey-signin");
  const passkeyCode = await returned(page, "state-two");
  const wrong = await post("/v1/auth/exchange", { code: passkeyCode, verifier: VERIFIER + "x" });
  check(wrong.status === 403 && wrong.body.code === "code_invalid", "a wrong verifier is refused");
  await page.goto(appLink("state-three"));
  await visible(page, "#continue-as"); await page.click("#continue-go");
  const right = await post("/v1/auth/exchange", { code: await returned(page, "state-three"), verifier: VERIFIER });
  check(right.status === 200 && right.body.account.email === EMAIL && right.body.account.methods.join() === "password,passkey", "the right verifier signs the app in");
  check(await stored(page) === null, "a sign-in made for the app keeps no token in this browser");

  step("an app link that is not whole says so");
  await page.goto(`${BASE}/#app_challenge=short&app_state=x`);
  await says(page, "#card-notice", "This sign-in link is not complete.");

  // ------------------------------------------------------------------ remove the passkey
  step("remove the passkey: it no longer signs in");
  await page.goto(BASE + "/"); await visible(page, "#si-email");   // the sign-in for the app did not stay here
  await signIn(page); await visible(page, "#practice");
  await page.click("#tab-account");
  await page.click("#passkey-list button");
  await says(page, "#passkey-list", "No passkey yet.");
  await page.waitForFunction(() => document.querySelector("#acc-methods").textContent === "Password");
  await page.click("#sign-out"); await visible(page, "#passkey-signin");
  await page.click("#passkey-signin");
  await says(page, "#pk-error", "This passkey was not accepted.");

  // ------------------------------------------------------------------ sign out everywhere
  step("sign out everywhere: the old token is refused");
  await signIn(page); await visible(page, "#practice");
  await page.click("#tab-account"); await visible(page, "#sign-out-all");
  await page.click("#sign-out-all");
  await visible(page, "#login"); await says(page, "#card-notice", "Signed out everywhere");
  check(await stored(page) === null, "this browser is signed out too");
  check(await me(firstToken) === 401, "the old token is refused");

  step("forgot password: a reset code printed on the Mac sets a new one");
  const printed = execFileSync(cfg.python, ["-m", "app.account", "reset", EMAIL], { cwd: cfg.relayDir, encoding: "utf8" });
  const resetCode = /: ([0-9A-Z]{5}-[0-9A-Z]{5})\n/.exec(printed)[1];
  secrets.push(resetCode);
  await page.fill("#si-email", EMAIL);
  await page.click("#go-forgot");
  await visible(page, "#form-forgot"); await says(page, "#card-title", "Reset the password");
  check((await page.textContent("#form-forgot")).includes("uv run python -m app.account reset"), "the command that prints the code");
  check(await page.inputValue("#fp-email") === EMAIL && await page.getAttribute("#fp-code", "autocomplete") === "off", "the email is carried over");
  await page.fill("#fp-code", "AAAAA-AAAAA"); await page.fill("#fp-password", NEW_PASSWORD);
  await page.press("#fp-password", "Enter");
  await says(page, "#fp-error", "This reset code no longer works");
  await page.fill("#fp-code", resetCode.toLowerCase());   // typed in lower case: forgiven
  await page.press("#fp-password", "Enter");
  await visible(page, "#practice");
  const account = await stored(page);
  secrets.push(account, account.split(".")[1]);
  check((await post("/v1/auth/email/login", { email: EMAIL, password: PASSWORD })).status === 401, "the old password is gone");

  // ------------------------------------------------------------------ the practice link of app.pair
  step("the practice link /#t=<token> of a user made by app.pair still works: practice, history, account");
  const paired = await open();
  await paired.goto(`${BASE}/#t=${cfg.pairToken}`);
  await visible(paired, "#practice");
  check(paired.url() === BASE + "/", "the token is out of the address bar");
  check(await stored(paired) === cfg.pairToken, "and kept for the next visit");
  let drawn = 0;
  paired.on("response", response => { if (response.url().includes("/v1/practice/next")) drawn += 1; });
  await paired.evaluate(() => { for (let i = 0; i < 2; i++) document.querySelector("#next").click(); });   // a double click on Start
  await says(paired, "#q-text", cfg.question);
  await paired.waitForTimeout(200);
  check(drawn === 1, "a double click asks for one question: " + drawn);
  check(!await paired.isVisible("#feedback") && !await paired.locator(".correct, .wrong").count(), "no answer and no mark before the person answers");
  await paired.click("#q-choices button");
  await visible(paired, "#feedback");
  /**
   * The seconds on the clock and the state of the deadline bar.
   *
   * The step reads it right after an answer and again a moment later: the same text both times proves that `submit` has
   * stopped the clock. What it reads was written by `drawClock` on the page, whose class gives the bar its colour.
   *
   * @return {Promise<string>} "3.2 s,bar in-time"
   */
  const clock = () => paired.evaluate(() => [document.querySelector("#q-clock").textContent, document.querySelector("#bar").className].join());
  const used = await clock();
  check(/^\d\.\d s,bar in-time$/.test(used), "the clock says the time the answer used: " + used);
  await paired.waitForTimeout(300);
  check(await clock() === used, "the clock stands still after the answer: " + used + " then " + await clock());
  await paired.click("#tab-history");
  await says(paired, "#list", cfg.question);
  await paired.click("#tab-account");
  await says(paired, "#acc-name", cfg.pairName); await says(paired, "#acc-methods", "A pairing token only");
  check(!await paired.isVisible("#passkeys-card") && !await paired.isVisible("#acc-email") && await paired.isVisible("#qr-show"), "a name and Connect an iPhone, no passkeys");
  await shot(paired, "account-paired-light");
  step("a token that the relay refuses goes back to the card, in the token field's words");
  await paired.goto(`${BASE}/#t=${"0".repeat(32)}.${"0".repeat(64)}`);
  await says(paired, "#login-error", "This token was not accepted.");
  check(await paired.isVisible("#token-input"), "the token field is open");
  await paired.context().close();

  // ------------------------------------------------------------------ practice while the relay fails
  let faults = [];     // what happens to the next answers, one entry per request. Then the relay gets them.
  const sent = [];     // every answer the page sent, as JSON text
  /**
   * The relay is not there.
   *
   * It is one of the faults that the route set by `unsteady` applies to an answer, once a step has put it into
   * `faults`. The page sees a request that fails at once, as when no relay runs on the Mac, and `insist` on the page
   * sends the answer again.
   *
   * @param {Route} route
   * @return {Promise}
   */
  const down = route => route.abort();
  /**
   * The front door answers, the Python relay behind it does not.
   *
   * The Rust relay answers this way when the Python relay behind it is stopped (`proxy`). The steps use it for answers
   * and for the question itself, and both times the page has to try again and then open the toast.
   *
   * @param {Route} route
   * @return {Promise}
   */
  const broken = route => route.fulfill({ status: 502, body: "no relay" });
  /**
   * No reply, ever.
   *
   * The request neither gets an answer nor fails, so it stays open until the page gives up after its time limit. One
   * step signs out during such a silence: the page must not send the answer again for whoever comes next.
   */
  const silent = () => {};
  /**
   * The relay stores the answer, but its reply never arrives.
   *
   * The request first reaches the relay, which grades and stores the answer, and only then gets an error in place of
   * the reply. The page cannot tell this from `down` and sends the same answer again. `attempts` then proves that the
   * relay has stored it once, recognised by its id.
   *
   * @param {Route} route
   */
  const lost = async route => { await route.fetch(); await route.abort(); };
  /**
   * One send and the three retries, all with this fault.
   *
   * `answer` gets the list as the faults of one answer. Then no try of `insist` on the page succeeds, and the toast
   * with Try again and Quit has to appear. The pictures of the toast at the end are made this way.
   *
   * @param {function} fault
   * @return {Array<function>}
   */
  const always = fault => Array(4).fill(fault);
  /**
   * Opens the practice tab as a phone does on http://<mac>.local:8000, with a relay that fails on demand. The page
   * waits ten times less between two tries, and 1 s for a reply; `waits` keeps what it asked for.
   *
   * The practice part of `main` calls it once, and the pictures at the end once for each look. The changes reach the
   * page before its own script starts, so the page needs no switch for tests. Every answer then passes the route set
   * here: `sent` notes it, and the first entry of `faults` decides what happens to it. It returns once the practice
   * link of the paired user has been accepted and the tab is open.
   *
   * @param {object=} options For newContext.
   * @return {Promise<Page>}
   */
  const unsteady = async (options) => {
    const view = await open(options);
    await view.addInitScript(() => {
      delete Crypto.prototype.randomUUID;   // what a page without https does not have
      const later = window.setTimeout, patience = AbortSignal.timeout.bind(AbortSignal);
      window.waits = [];
      window.setTimeout = (run, ms) => { window.waits.push(ms); return later(run, ms / 10); };
      AbortSignal.timeout = ms => { window.waits.push(ms); return patience(ms / 5); };
    });
    await view.route("**/v1/practice/attempts", route => { sent.push(route.request().postData()); return (faults.shift() || (r => r.continue()))(route); });
    await view.goto(`${BASE}/#t=${cfg.pairToken}`); await visible(view, "#practice");
    return view;
  };
  /**
   * Asks for a question and answers it with its first choice.
   *
   * It empties `sent` and sets the faults first, so what the step then finds in `sent` belongs to this answer alone.
   * Then it presses Start or Next question and waits until the first choice can be clicked. The mark or the toast that
   * has to follow is for the step to wait for.
   *
   * @param {Page} view
   * @param {Array<function>=} next The faults.
   */
  const answer = async (view, next = []) => {
    sent.length = 0; faults = next;
    await view.click("#next");
    await view.click("#q-choices button:first-child:enabled");
  };
  /**
   * How many answers of this user the relay holds.
   *
   * It asks the relay directly, past the page and its faults, with the token of the paired user. The steps compare the
   * count with `held`, taken before the practice part: an answer sent several times may raise it by one only, and one
   * that was dropped not at all. Asking for a question, as it does, stores nothing.
   *
   * @return {Promise<number>}
   */
  const attempts = async () => (await (await fetch(BASE + "/v1/practice/next", { headers: { Authorization: "Bearer " + cfg.pairToken } })).json()).stats.attempts;
  /**
   * Checks that the page is as before Start.
   *
   * It comes after Quit, after a question that could not be loaded, and after every sign-out in the last part. This is
   * the state that `dropQuestion` on the page has to leave behind; a retry that had survived would bring back the
   * question or the toast.
   *
   * @param {Page} view
   * @param {string} label On the button.
   */
  const atStart = async (view, label = "Start") => {
    await says(view, "#next", label);
    check(await view.isEnabled("#next") && !await view.isVisible("#quiz") && !await view.isVisible("#toast"), "back to the start: Start, no question, no toast");
  };
  let held = await attempts();

  step("an answer that fails is sent again by itself, quietly, and counts once");
  const shaky = await unsteady();
  sent.length = 0; faults = [down, silent];   // the first is refused, the second never answered
  await shaky.click("#next"); await visible(shaky, "#q-choices button:first-child:enabled");
  await shaky.selectOption("#f-deadline", "60");   // for the next question: this one was given 10 s
  await shaky.click("#q-choices button:first-child");
  await says(shaky, "#toast-text", "That did not work. Trying again…");
  check(!await shaky.isVisible("#toast-again") && !await shaky.isVisible("#toast-quit"), "nothing to decide while it retries");
  await shot(shaky, "practice-retrying-light");
  await visible(shaky, "#feedback"); await hidden(shaky, "#toast");
  check(sent.length === 3 && new Set(sent).size === 1, "the same answer three times: " + sent.join(" "));
  const first = JSON.parse(sent[0]);
  check(/^[0-9a-f]{32}$/.test(first.attempt_id) && first.deadline_s === 10, "its own id, and the limit the question was given: " + sent[0]);
  check(await attempts() === held + 1, "one attempt is stored");
  check(await shaky.isEnabled("#next"), "the next question can be asked for");

  step("the reply is lost after the relay stored the answer: still one attempt");
  await answer(shaky, [lost]);
  await visible(shaky, "#feedback");
  check(sent.length === 2 && sent[0] === sent[1] && !sent[0].includes(first.attempt_id), "the same answer twice, under an id of its own");
  check(await attempts() === held + 2, "stored once");

  step("every try fails: the toast says so, in both languages, on the practice tab only");
  await shaky.evaluate(() => { window.waits.length = 0; });
  await answer(shaky, [down, broken, down, broken]);
  await visible(shaky, "#toast-again");
  check(await shaky.textContent("#toast-text") === "Internal errors. Your answer was not sent.", "the sentence");
  check(sent.length === 4 && await attempts() === held + 2, "four tries, nothing stored");
  const waits = await shaky.evaluate(() => window.waits.join());
  check(waits === "5000,5000,500,5000,1000,5000,2000,5000", "5 s for each request (the question's is the first), 0.5, 1 and 2 s between: " + waits);
  check(await shaky.locator("[role=status] #toast").count() === 1 && await shaky.evaluate(() => document.activeElement.id) === "toast-again", "it is announced, and the keyboard is on Try again");
  for (const id of ["#toast-again", "#toast-quit"]) check((await shaky.locator(id).boundingBox()).height >= 44, id + " is tall enough to tap");
  await shot(shaky, "practice-toast-light");
  await shaky.setViewportSize({ width: 320, height: 480 });
  const [sheet, toast] = await shaky.evaluate(() => {
    scrollTo(0, document.body.scrollHeight);
    return [document.querySelector("#quiz").getBoundingClientRect().bottom, document.querySelector("#toast").getBoundingClientRect().top];
  });
  check(sheet <= toast, `on a small screen the end of the sheet can be scrolled clear of the toast: ${sheet}, ${toast}`);
  await shaky.setViewportSize({ width: 1100, height: 900 });
  await shaky.click("#lang-toggle");
  const french = (await shaky.locator("#toast > *").allTextContents()).join(" | ");
  check(french === "Erreurs internes. Votre réponse n'a pas été envoyée. | Réessayer | Quitter", "the open toast in French: " + french);
  await shaky.click("#lang-toggle");
  await shaky.click("#tab-history"); await says(shaky, "#list", cfg.question);
  check(!await shaky.isVisible("#toast"), "not over the history");
  await shaky.click("#tab-practice"); await visible(shaky, "#toast-again");

  step("Try again sends the same answer; Quit drops it, and Start works");
  await shaky.press("#toast-again", "Enter");
  await visible(shaky, "#feedback"); await hidden(shaky, "#toast");
  check(sent.length === 5 && new Set(sent).size === 1 && await attempts() === held + 3, "the same id and time, stored once");
  await answer(shaky, always(broken));
  await shaky.click("#toast-quit");
  await atStart(shaky);
  check(await shaky.evaluate(() => document.activeElement.id) === "next", "the keyboard is on Start");
  await answer(shaky);
  await visible(shaky, "#feedback");
  check(sent.length === 1 && await attempts() === held + 4, "the answer that was dropped is not stored, the next one is");

  step("a refusal that cannot change is not sent again");
  await answer(shaky, [route => route.fulfill({ status: 404, json: { detail: "unknown question" } })]);
  await visible(shaky, "#toast-again");
  check(sent.length === 1, "one request: " + sent.length);
  await shaky.click("#toast-quit");

  step("no question fits the filters: the page says so, and the keyboard stays on the button");
  await shaky.route("**/v1/practice/next?*", route => route.fulfill({ json: { question: null, stats: { attempts: 0, accuracy: null } } }), { times: 1 });
  await shaky.press("#next", "Enter");
  await visible(shaky, "#empty");
  check(await shaky.isEnabled("#next") && await shaky.evaluate(() => document.activeElement.id) === "next", "ready to ask again");

  step("a question that cannot be loaded: the same toast");
  let asked = 0;
  await shaky.route("**/v1/practice/next?*", route => { asked += 1; return asked > 8 ? route.continue() : broken(route); });
  await shaky.click("#next");
  await visible(shaky, "#toast-again"); await says(shaky, "#toast-text", "Internal errors. The question could not be loaded.");
  check(asked === 4 && !await shaky.isEnabled("#next"), "four tries, and the toast is the only way on: " + asked);
  await shaky.click("#toast-quit"); await atStart(shaky);
  await shaky.click("#next"); await visible(shaky, "#toast-again");
  await shaky.click("#toast-again");
  await visible(shaky, "#q-choices button:first-child:enabled"); await hidden(shaky, "#toast");
  check(asked === 9, "asked for again: " + asked);

  step("signing out, by a 401 or by hand, leaves no question, no toast and no retry behind");
  /**
   * Signs in again with the link, and checks that nothing of before comes back.
   *
   * Each way of signing out while an answer or a question is under way ends with it. It waits for the sign-in card
   * first, then opens the practice link again. The pause is longer than the page's shortened wait before another try,
   * so a retry that had survived would show by then; `sent` and `attempts` tell the step what has really gone out.
   */
  const signInAgain = async () => {
    await visible(shaky, "#login");
    await shaky.goto(`${BASE}/#t=${cfg.pairToken}`); await visible(shaky, "#practice");
    await shaky.waitForTimeout(300);   // longer than the wait before a retry
    await atStart(shaky);
  };
  sent.length = 0; faults = [route => route.fulfill({ status: 401, json: { detail: "invalid token" } })];
  await shaky.click("#q-choices button:first-child");
  await says(shaky, "#card-notice", "You were signed out");
  await signInAgain();
  await shaky.evaluate(() => {   // by hand, as soon as the page says that it will try again
    const toast = document.querySelector("#toast");
    new MutationObserver((_, observer) => {
      if (!toast.hidden) { observer.disconnect(); document.querySelector("#sign-out").click(); }
    }).observe(toast, { attributes: true });
  });
  await answer(shaky, [down]);
  await signInAgain();
  check(sent.length === 1 && await attempts() === held + 4, "the answer is not sent for whoever signs in next: " + sent.length);
  await shaky.route("**/v1/practice/next?*", async route => {   // by hand, while a question is on its way
    await shaky.evaluate(() => document.querySelector("#sign-out").click());
    await route.continue();
  }, { times: 1 });
  await shaky.click("#next");
  await signInAgain();
  await answer(shaky, [silent]);                // by hand, before an answer that will fail has failed
  await shaky.click("#tab-account"); await shaky.click("#sign-out");
  await signInAgain();
  await shaky.waitForTimeout(1000);
  await atStart(shaky);
  await shaky.context().close();

  step("a 401 that comes late, for the token of before, does not sign out who signed in meanwhile");
  const shared = await open(), late = [];
  await shared.goto(`${BASE}/#t=${cfg.pairToken}`); await visible(shared, "#practice");
  for (const name of ["practice/attempts", "me"]) await shared.route("**/v1/" + name, route => { late.push(route); });
  await shared.click("#next"); await shared.click("#q-choices button:first-child:enabled");
  await shared.click("#tab-account"); await shared.click("#sign-out"); await visible(shared, "#login");
  await shared.goto(`${BASE}/#t=${account}`); await visible(shared, "#practice");
  check(late.length === 2, "both requests of before are still waiting: " + late.length);
  for (const route of late) {
    await route.fulfill({ status: 401, json: { detail: "invalid token" } });
    await shared.waitForTimeout(200);
    check(await stored(shared) === account && await shared.isVisible("#practice"), "still signed in after " + route.request().url());
  }
  await shared.context().close();

  // ------------------------------------------------------------------ French
  step("French");
  await page.click("#lang-toggle");
  await says(page, "#tab-account", "Compte"); await says(page, "#tab-practice", "Entraînement");
  check(await page.getAttribute("html", "lang") === "fr", "the document says it is French");
  await page.click("#tab-account");
  await says(page, "#acc-methods", "Mot de passe"); await says(page, "#sign-out-all", "Se déconnecter partout");
  await page.click("#qr-show"); await visible(page, "#qr-img");
  await says(page, "#qr-where", `L'iPhone se connectera à ${PUBLIC}.`);
  await shot(page, "qr-fr");
  await page.click("#sign-out");
  await says(page, "#card-title", "Se connecter"); await says(page, "#card-notice", "Vous êtes déconnecté sur ce navigateur.");
  await signIn(page, "pas-le-bon");
  await says(page, "#si-error", "E-mail ou mot de passe incorrect.");
  await shot(page, "signin-fr");
  await page.click("#mode-create");
  await says(page, "#form-create", "Aucun e-mail n'est jamais envoyé.");
  await shot(page, "create-fr");
  check(await page.evaluate(() => localStorage.getItem("askrelay.ui")) === "fr", "the language is remembered");
  await page.click("#mode-signin"); await signIn(page, NEW_PASSWORD);
  await visible(page, "#practice"); await page.click("#tab-account"); await says(page, "#acc-name", NAME);
  await shot(page, "account-fr");

  // ------------------------------------------------------------------ what a human should look at
  step("screenshots: dark, and a 390-pixel-wide phone");
  const phone390 = { viewport: { width: 390, height: 844 }, deviceScaleFactor: 2, isMobile: true };
  for (const [suffix, options] of [["dark", { colorScheme: "dark" }],
                                   ["phone", phone390], ["phone-dark", { ...phone390, colorScheme: "dark" }]]) {
    const view = await open(options);
    await view.goto(BASE + "/"); await visible(view, "#si-email");
    await shot(view, "signin-" + suffix);
    await view.goto(`${BASE}/#t=${account}`); await visible(view, "#practice");   // #t= works for an account's token too
    await view.click("#tab-account"); await says(view, "#acc-email", EMAIL);
    const overflow = await view.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
    check(overflow <= 0, `nothing is wider than the screen (${suffix}: ${overflow}px)`);
    await shot(view, "account-" + suffix);
    await view.click("#qr-show"); await visible(view, "#qr-img");
    await view.locator("#qr-img").scrollIntoViewIfNeeded();
    await shot(view, "qr-" + suffix);
    await view.context().close();
    const failing = await unsteady({ ...options, locale: suffix === "phone" ? "fr-FR" : "en-US" });
    await answer(failing, always(down));
    await visible(failing, "#toast-again");
    const box = await failing.locator("#toast").boundingBox(), { width, height } = failing.viewportSize();
    check(box.x >= 0 && box.x + box.width <= width && box.y + box.height <= height, `the toast fits the screen (${suffix}): ` + JSON.stringify(box));
    await shot(failing, "practice-toast-" + suffix);
    await failing.context().close();
  }
}

run(main);
