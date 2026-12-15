// Anyone signs in: the relay's page in Chromium with a Supabase project behind it, as a person uses it. Google, an
// account made by the link of a mail, a new password, the app's sign-in sheet, an account of before, a relay that wants
// invite codes, a project that is down. Run by test_web.py; the project is a stand-in (accounts/supabase_project.py),
// whose replies are those of the real one.
//
//   node web_signin.js   with the environment test_web.py sets:
//     ASKRELAY_WEB_FLOW   JSON: { base, invited, plain, project, invites, shots }: three relays on one database. `base`
//                         lets anyone in, `invited` asks for a code, `plain` lets anyone in and has no project.
//                         `invites`: codes, one per use.
"use strict";
const { cfg, BASE, VERIFIER, CHALLENGE, secrets, check, step, post, me, open, shot, visible, hidden, says, stored, returned,
        run } = require("./web_page.js");

const NAMED = BASE.replace("localhost", "my-mac.local");   // as a phone calls the Mac: http, so without crypto.subtle
const PASSWORD = "first-pass-" + Date.now(), NEW_PASSWORD = "second-pass-" + Date.now();
let people = 0;
secrets.push(PASSWORD, NEW_PASSWORD, ...cfg.invites);

/**
 * An address nobody has used.
 *
 * Everybody in this flow gets one: who registers, who sits in front of Google, who had an account before. The test
 * database may still hold accounts of an earlier run, so the time is part of the address. All end in `example.org`,
 * which `test_web.py` looks for in the logs, where no email may stand.
 *
 * @return {string}
 */
function newEmail() { return `web-${Date.now()}-${++people}@example.org`; }
/**
 * Puts somebody in front of Google, or with no argument somebody who says no.
 *
 * Before a click on Continue with Google the flow says here who will be there. The stand-in for the project
 * (`supabase_project.py`) keeps that person until the next call and sends the browser straight back, without a page of
 * Google's: with a code, or with an error for somebody who says no. On the page `boot` then hands either to `cameBack`.
 *
 * @param {{email: string, name: string}=} person
 */
async function atGoogle(person = {}) { await fetch(cfg.project + "/google", { method: "POST", body: JSON.stringify(person) }); }
/**
 * How many sessions the page has ended at the project.
 *
 * The stand-in counts each `/logout` that `leaveProject` on the page sends. Nobody waits for that request, so the step
 * asks again and again for a few seconds before it decides.
 *
 * @return {Promise<number>}
 */
async function ended() { return (await (await fetch(cfg.project + "/ended")).json()).ended; }
/**
 * The link in the last mail to an address.
 *
 * The stand-in sends no mail: it keeps a list, and this takes the last one for the address. `sendLink` on the page must
 * have asked for it before. The flow then opens the link like somebody who reads the mail: in another browser, in the
 * same one, or a second time.
 *
 * @param {string} email
 * @param {string} kind signup, magiclink or recovery.
 * @return {Promise<string>}
 */
async function mailed(email, kind) {
  const mail = (await (await fetch(cfg.project + "/mails")).json()).filter(one => one.to === email).at(-1);
  check(mail && mail.kind === kind, `the last mail to ${email} is of the kind ${kind}: ${mail && mail.kind}`);
  return mail.link;
}
/**
 * What the page keeps in the browser for a sign-in under way.
 *
 * After a sign-in that went through, the flow checks with it that nothing is left: `enter` removes `askrelay.pending`,
 * and `backToApp` removes `askrelay.app`. These are the names under which the page keeps what must survive the way to
 * Google and back.
 *
 * @param {Page} page
 * @return {Promise<string>} "" when nothing.
 */
function leftOver(page) {
  return page.evaluate(() => [localStorage.getItem("askrelay.pending"), sessionStorage.getItem("askrelay.app")].filter(Boolean).join());
}
/**
 * Asks for the link that makes an account.
 *
 * The flow uses it for a new address under Create account, with a project behind the page. On the way it checks that
 * the form asks for the email alone, and it returns once the notice says that the mail is on its way: `sendLink` on the
 * page has asked the project for it. The stand-in keeps the mail for `mailed`.
 *
 * @param {Page} page
 * @param {string} email
 */
async function register(page, email) {
  await page.click("#mode-create"); await visible(page, "#form-create");
  check(!await page.isVisible("#ca-name") && !await page.isVisible("#ca-password"), "only the address: nothing is chosen before the link");
  await page.fill("#ca-email", email); await page.press("#ca-email", "Enter");
  await says(page, "#card-notice", "Open the link in the mail to " + email);
}
/**
 * Opens the link of a mail and chooses the password, the name too for a new account.
 *
 * It plays somebody who opens the mail: `boot` on the page hands the link's session to `cameBack`, which shows the card
 * of `renewPassword`. On the way it checks that the session is out of the address bar and that only a new account is
 * asked for a name. It ends with Enter, and the step waits for what has to follow, usually the Account tab.
 *
 * @param {Page} page
 * @param {string} link
 * @param {string=} name
 */
async function choose(page, link, name = "") {
  await page.goto(link); await visible(page, "#form-renew");
  check(page.url() === page.url().split("#")[0] && !page.url().includes("access_token"), "the session is out of the address bar: " + page.url());
  check(await page.isVisible("#rn-name") === !!name, "a name is asked for a new account only");
  if (name) await page.fill("#rn-name", name);
  await page.fill("#rn-password", PASSWORD); await page.press("#rn-password", "Enter");
}
/**
 * Signs out and waits for the card.
 *
 * It stands between two people or two ways of signing in, because the card shows only to somebody who has signed out.
 * The relay is not told, so the token stays valid, and the next sign-in of the same person brings back the same text.
 *
 * @param {Page} page
 */
async function signOut(page) { await page.click("#tab-account"); await page.click("#sign-out"); await visible(page, "#login"); }

/**
 * Every step, in one browser. Throws at the first thing that is not so.
 *
 * `test_web.py` has started everything before Node: the stand-in for the project, on a thread of the test's own
 * process, and three relays on one database, the first with the Rust relay in front when it is built. The page thus
 * makes two kinds of request: to the project straight from the browser, and to a relay, through the Rust front door
 * where there is one. Helpers such as `atGoogle`, `mailed` and `choose` play the person outside the page, and a plain
 * `fetch` plays a stranger who registered somebody else's address first. Most steps use the people of earlier steps, so
 * the order matters. At the end `test_web.py` reads the log of the first Python relay and searches all of them for
 * every secret of the run.
 */
async function main() {
  // ------------------------------------------------------------------ Google
  step("the card offers what the project has switched on, and asks for no code");
  let page = await open();
  const asked = [];
  page.on("request", request => { if (request.url().includes("/authorize?")) asked.push(new URL(request.url()).searchParams); });
  await page.goto(BASE + "/");
  await visible(page, "#with-google"); await visible(page, "#form-signin");
  check(!await page.isVisible("#with-apple"), "no button for Apple: the project has it switched off");
  check(!await page.isVisible("#invite-part") && !await page.isVisible("#named-note"), "nothing about codes or addresses");
  check(await page.evaluate(() => document.activeElement === document.body), "no field takes the keyboard before the buttons");
  await shot(page, "anyone-signin-light");

  step("Google, the first time: an account, without a code and without a password; the project's session is ended");
  const google = { email: newEmail(), name: "Grace Hopper" }, endedBefore = await ended();
  await atGoogle(google);
  await page.click("#with-google");
  await visible(page, "#account");
  await says(page, "#acc-name", google.name); await says(page, "#acc-email", google.email);
  await says(page, "#acc-methods", "Google, Apple or a confirmed email");
  check(page.url() === BASE + "/", "the code is out of the address bar: " + page.url());
  check(asked[0].get("code_challenge_method") === "s256" && asked[0].get("redirect_to") === BASE + "/", "a hashed secret, and back to this page");
  check(!await page.isVisible("#passkeys-card"), "a passkey belongs to a password of this relay: no card for it");
  check(await leftOver(page) === "", "nothing of the sign-in stays in the browser");
  for (let tries = 0; tries < 30 && await ended() <= endedBefore; tries++) await page.waitForTimeout(100);   // nobody waits for it
  check(await ended() > endedBefore, "the session at the project was ended");
  const first = await stored(page);
  check(/^[0-9a-f]{32}\.[0-9a-f]{64}$/.test(first), "the relay's own token is what the browser keeps");
  secrets.push(first, first.split(".")[1]);
  await shot(page, "anyone-account-light");

  step("Google again: the same account, and the practice tab");
  await page.click("#sign-out"); await visible(page, "#with-google");
  await page.click("#with-google"); await visible(page, "#practice");
  check(await stored(page) === first, "the same token");

  step("somebody who says no at Google is told so, and can try again");
  await signOut(page); await atGoogle();
  await page.click("#with-google");
  await says(page, "#card-notice", "The sign-in was cancelled."); await visible(page, "#with-google");

  step("by the Mac's name over http: the same, with the secret itself, because the browser does not hash there");
  const phone = await open({ viewport: { width: 390, height: 844 }, isMobile: true }), seen = [];
  phone.on("request", request => { if (request.url().includes("/authorize?")) seen.push(new URL(request.url()).searchParams); });
  await atGoogle(google);
  await phone.goto(NAMED + "/"); await visible(phone, "#with-google");
  check(!await phone.evaluate(() => isSecureContext), "a page without https");
  check(!await phone.isVisible("#passkey-part"), "no word about passkeys to somebody who has none");
  await phone.click("#with-google"); await visible(phone, "#practice");
  check(seen[0].get("code_challenge_method") === "plain" && await stored(phone) === first, "signed in to the same account");
  await phone.context().close();

  // ------------------------------------------------------------------ an account made by the link of a mail
  step("create an account: only the address is asked, and nobody gets in before its link was opened");
  const email = newEmail();
  await register(page, email);
  check(await page.inputValue("#si-email") === email && await stored(page) === null, "ready to sign in, not signed in");
  await shot(page, "anyone-mail-light");
  await page.fill("#si-password", PASSWORD); await page.click("#si-submit");
  await says(page, "#si-error", "Wrong email or password.");

  step("the link, on another device: name and password are chosen there, and that device is signed in");
  const link = await mailed(email, "signup"), mailbox = await open();
  await choose(mailbox, link, "Ada Lovelace");
  await visible(mailbox, "#account"); await says(mailbox, "#acc-name", "Ada Lovelace"); await says(mailbox, "#acc-email", email);
  const before = await stored(mailbox);
  secrets.push(before, before.split(".")[1]);
  check(await leftOver(mailbox) === "", "nothing of the sign-in stays in the browser");

  step("the first device signs in with that password; the link again is used up, and says nothing to who is signed in");
  await page.fill("#si-password", PASSWORD); await page.click("#si-submit");
  await visible(page, "#practice");
  check(await stored(page) === before, "the same account");
  await page.goto(link); await visible(page, "#practice");   // signed in: an old link changes nothing
  const stranger = await open();
  await stranger.goto(link);
  await says(stranger, "#card-notice", "This link has expired or was already used."); await visible(stranger, "#form-signin");

  step("somebody registered the address first, with a password of their own: once its owner has the link, that password is dead");
  const victim = newEmail(), taken = "strangers-pass-" + Date.now();
  secrets.push(taken);
  await fetch(cfg.project + "/auth/v1/signup", { method: "POST", headers: { apikey: "sb_publishable_stand-in_0123456789", "Content-Type": "application/json" },
    body: JSON.stringify({ email: victim, password: taken, data: { name: "Stranger" } }) });
  await register(stranger, victim);
  await choose(stranger, await mailed(victim, "signup"), "The Owner");
  await visible(stranger, "#account"); await says(stranger, "#acc-name", "The Owner");
  const thief = await open();
  await thief.goto(BASE + "/"); await visible(thief, "#form-signin");
  await thief.fill("#si-email", victim); await thief.fill("#si-password", taken); await thief.click("#si-submit");
  await says(thief, "#si-error", "Wrong email or password."); await thief.context().close(); await stranger.context().close();

  // ------------------------------------------------------------------ a new password
  step("forgot password: a mail with a link, no code from the Mac");
  await signOut(page);
  await page.fill("#si-email", email); await page.click("#go-forgot"); await visible(page, "#form-forgot");
  check(!await page.isVisible("#fp-code") && !await page.isVisible("#fp-own") && await page.inputValue("#fp-email") === email, "only the email is asked for");
  await page.click("#fp-submit");
  await says(page, "#card-notice", `If ${email} has an account, a mail with a link is on its way.`);

  step("its link asks for a new password, in any browser, for an account it names. The old one is refused, then every earlier sign-in ends");
  const asker = page.context(), resetLink = await mailed(email, "recovery");
  page = await open();   // the mail is read on another device than the one that asked for it
  await page.goto(resetLink); await visible(page, "#form-renew");
  check(page.url() === BASE + "/", "the session is out of the address bar: " + page.url());
  await says(page, "#card-title", "Choose a password"); await says(page, "#rn-email", `For the account ${email}.`);
  check(!await page.isVisible("#card-modes") && !await page.isVisible("#token-details") && !await page.isVisible("#rn-name"), "nothing else to do");
  await shot(page, "anyone-renew-light");
  await page.fill("#rn-password", PASSWORD); await page.press("#rn-password", "Enter");
  await says(page, "#rn-error", "This is the password you have now.");
  let trades = 0;   // the relay is busy the first time: the password is set by then, and is not set twice
  await page.route("**/v1/auth/supabase", route => ++trades === 1 ? route.fulfill({ status: 429, json: { detail: "busy.", code: "busy" } }) : route.continue());
  await page.fill("#rn-password", NEW_PASSWORD); await page.press("#rn-password", "Enter");
  await says(page, "#rn-error", "The relay is busy."); await visible(page, "#rn-left");
  await page.click("#rn-submit"); await visible(page, "#practice");   // the link's session was six minutes old: renewed first
  const after = await stored(page);
  secrets.push(after, after.split(".")[1]);
  check(after !== before && await me(before) === 401 && await me(after) === 200, "the token of before is dead, the new one works");
  await mailbox.click("#tab-account"); await visible(mailbox, "#login");   // the other browser notices
  await mailbox.context().close(); await asker.close();

  step("a link with an error, written by anyone, shows none of its words; a session that the project does not know is not taken");
  const again = await open();
  await again.goto(`${BASE}/?error=access_denied&error_code=otp_expired&error_description=Call%20this%20number`);
  await says(again, "#card-notice", "This link has expired or was already used.");
  check(!(await again.textContent("body")).includes("Call this number"), "the link's own words are not on the page");
  const madeUp = Buffer.from(JSON.stringify({ email: email })).toString("base64url");   // it claims somebody else's address
  await again.goto(`${BASE}/#access_token=a.${madeUp}.c&refresh_token=x&type=magiclink`);
  await says(again, "#card-notice", "This link has expired or was already used."); await visible(again, "#form-signin");
  check(!await again.isVisible("#form-renew") && await stored(again) === null, "nothing has happened");
  await again.context().close();

  step("the practice link of another account asks before it replaces who is signed in here");
  let dialogs = 0;
  page.on("dialog", () => { dialogs += 1; });
  await page.goto(`${BASE}/#t=${first}`); await visible(page, "#practice");
  check(dialogs === 1 && await stored(page) === first, "one question, then the other account");
  await page.goto(`${BASE}/#t=${first}`); await visible(page, "#practice");
  check(dialogs === 1, "the same account asks nothing");

  // ------------------------------------------------------------------ opened by the app
  step("the app's sign-in sheet: to Google and back, then back to the app, and nothing of it stays in the browser");
  const sheet = await open();
  await atGoogle(google);
  await sheet.goto(`${NAMED}/#app_challenge=${CHALLENGE}&app_state=state-7`);
  await visible(sheet, "#with-google"); await says(sheet, "#card-title", "Sign in to continue in AskRelay");
  await sheet.click("#with-google");
  const code = await returned(sheet, "state-7");
  const app = await post("/v1/auth/exchange", { code, verifier: VERIFIER });
  check(app.status === 200 && app.body.account.email === google.email && app.body.account.methods.join() === "supabase", "the app is signed in to this account");
  check(await stored(sheet) === null && await leftOver(sheet) === "", "who signs out of the app is not still signed in here");
  await sheet.context().close();

  step("the app came to a number: the page says which address to open, and what the app sent goes along");
  const numeric = await open();
  await numeric.goto(`${BASE.replace("localhost", "127.0.0.1")}/#app_challenge=${CHALLENGE}&app_state=state-8`);
  await visible(numeric, "#named-note"); await visible(numeric, "#si-email");
  check(!await numeric.isVisible("#with-google") && !await numeric.isVisible("#passkey-part"), "no button that cannot work");
  await numeric.click("#named-note a"); await visible(numeric, "#with-google");
  await numeric.reload(); await visible(numeric, "#with-google");   // a reload in the sheet keeps the app's sign-in
  await says(numeric, "#card-title", "Sign in to continue in AskRelay");
  await numeric.click("#with-google"); await returned(numeric, "state-8");
  await numeric.context().close();

  // ------------------------------------------------------------------ an account of before
  step("an account made on this relay keeps its password, and nobody gets into it by its email");
  const older = newEmail();
  await signOut(page);
  await page.click("#own-toggle"); await says(page, "#si-help", "with a code from the Mac"); await hidden(page, "#providers");
  await page.click("#mode-create"); await visible(page, "#invite-part");
  await page.fill("#ca-name", "Older"); await page.fill("#ca-email", older); await page.fill("#ca-password", PASSWORD);
  await page.fill("#ca-invite", cfg.invites[0]); await page.press("#ca-invite", "Enter");   // the field belongs to the form below it
  await visible(page, "#account"); check(await page.textContent("#acc-methods") === "Password" && await page.isVisible("#passkeys-card"), "a password of this relay");
  await page.click("#sign-out"); await page.click("#own-toggle"); await visible(page, "#with-google");
  await atGoogle({ email: older, name: "Same address" });
  await page.click("#with-google");
  await says(page, "#card-notice", "An account with this email was made on this relay before."); await hidden(page, "#providers");
  await page.fill("#si-email", older); await page.fill("#si-password", PASSWORD); await page.click("#si-submit");
  await visible(page, "#practice"); await signOut(page);
  const endedThen = await ended();   // the link of a mail to that address: the same answer, and the link's session ends
  await page.click("#own-toggle"); await register(page, older);
  await choose(page, await mailed(older, "magiclink"));
  await says(page, "#card-notice", "An account with this email was made on this relay before.");
  for (let tries = 0; tries < 30 && await ended() <= endedThen; tries++) await page.waitForTimeout(100);   // nobody waits for it
  check(await ended() > endedThen, "the session of the link was ended at the project");

  // ------------------------------------------------------------------ a relay that asks for codes
  step("with SIGN_UP=invite the code stands before every way in under Create account, and goes to Google and back");
  const guest = await open(), guestGoogle = { email: newEmail(), name: "Guest" };
  await atGoogle(guestGoogle);
  await guest.goto(cfg.invited + "/"); await visible(guest, "#with-google");
  check(!await guest.isVisible("#invite-part"), "who has an account is not asked for a code");
  await guest.click("#with-google");
  await says(guest, "#card-notice", "a new account needs an invite code"); await visible(guest, "#invite-part");
  await guest.click("#mode-create"); await guest.click("#with-google"); await says(guest, "#provider-error", "a new account needs an invite code");
  await guest.fill("#ca-invite", "AAAAA-AAAAA"); await guest.click("#with-google");
  await says(guest, "#card-notice", "This invite code no longer works");
  await guest.click("#mode-create"); await guest.fill("#ca-invite", cfg.invites[1]); await guest.click("#with-google");
  await visible(guest, "#account"); await says(guest, "#acc-email", guestGoogle.email);
  await guest.click("#sign-out"); await visible(guest, "#with-google");
  check(!await guest.isVisible("#invite-part"), "the code was used, and is not asked for again");
  await guest.goto(`${cfg.invited}/#invite=${cfg.invites[2]}`); await visible(guest, "#form-create");
  check(await guest.inputValue("#ca-invite") === cfg.invites[2], "the invite link fills the code in");
  const invitedEmail = newEmail();
  await guest.fill("#ca-email", invitedEmail); await guest.press("#ca-email", "Enter"); await says(guest, "#card-notice", invitedEmail);
  await choose(guest, await mailed(invitedEmail, "signup"), "Invited");   // the code went with the link, in this browser
  await visible(guest, "#account"); await says(guest, "#acc-email", invitedEmail);
  await guest.context().close();

  // ------------------------------------------------------------------ no project at all
  step("without a project anyone makes an account with an email and a password, without a code");
  const simple = await open(), plainEmail = newEmail();
  await simple.goto(cfg.plain + "/"); await visible(simple, "#form-signin");
  check(!await simple.isVisible("#providers") && !await simple.isVisible("#own-part"), "nothing about Google or other accounts");
  await simple.click("#mode-create"); await visible(simple, "#form-create"); await shot(simple, "create-light-open");
  await simple.fill("#ca-name", "Plain"); await simple.fill("#ca-email", plainEmail); await simple.fill("#ca-password", PASSWORD);
  await simple.press("#ca-password", "Enter"); await visible(simple, "#account");
  await says(simple, "#acc-email", plainEmail); await says(simple, "#acc-methods", "Password");
  await simple.context().close();

  // ------------------------------------------------------------------ the project does not answer
  step("a project that does not answer holds nobody up: the card comes, and says what is wrong when it is used");
  const cut = await open();
  await cut.route(cfg.project + "/**", route => route.abort());
  await cut.goto(BASE + "/"); await visible(cut, "#form-signin");
  check(!await cut.isVisible("#with-google"), "no button for what nobody has confirmed");
  await cut.fill("#si-email", email); await cut.fill("#si-password", NEW_PASSWORD); await cut.click("#si-submit");
  await says(cut, "#si-error", "The sign-in service does not answer.");
  await cut.unroute(cfg.project + "/**");
  await cut.route(cfg.project + "/**", () => {});   // no reply, ever
  const started = Date.now();
  await cut.goto(BASE + "/"); await visible(cut, "#form-signin");
  check(Date.now() - started < 4000, "the card is there after a moment: " + (Date.now() - started) + " ms");
  await cut.context().close();

  // ------------------------------------------------------------------ what a human should look at
  step("French, dark, and a 390-pixel-wide phone");
  for (const [suffix, options] of [["fr", { locale: "fr-FR" }], ["dark", { colorScheme: "dark" }],
                                   ["phone", { viewport: { width: 390, height: 844 }, deviceScaleFactor: 2, isMobile: true, locale: "fr-FR" }]]) {
    const view = await open(options);
    await view.goto(BASE + "/"); await visible(view, "#with-google");
    await says(view, "#with-google", suffix === "dark" ? "Continue with Google" : "Continuer avec Google");
    await view.evaluate(() => { ways.apple = true; renderCard(); });   // as with a project that has both
    await shot(view, "anyone-signin-" + suffix);
    await view.click("#mode-create"); await shot(view, "anyone-create-" + suffix);
    const overflow = await view.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
    check(overflow <= 0, `nothing is wider than the screen (${suffix}: ${overflow}px)`);
    await view.context().close();
  }
}

run(main);
