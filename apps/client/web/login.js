"use strict";
const element = id => document.getElementById(id);
const code = element("code");
const message = element("message");
function show(id) {
  message.textContent = "";
  for (const section of document.querySelectorAll("section")) section.hidden = section.id !== id;
}
async function post(path, body, headers = {}) {
  const result = await fetch("/api/auth/passkeys/" + path, {
    method: "POST", credentials: "same-origin", cache: "no-store", redirect: "error",
    headers: { "Content-Type": "application/json", ...headers }, body: JSON.stringify(body),
  });
  if (!result.ok) throw result.status;
  if (result.status === 200) return result.json();
}
function action(id, run) {
  element(id).onclick = async () => {
    message.textContent = "";
    const controls = document.querySelectorAll("button,input");
    for (const item of controls) item.disabled = true;
    try {
      await run();
    } catch (error) {
      if (error === 429) message.textContent = "Too many attempts. Wait a minute and try again.";
      else if (error === 403) message.textContent = "Open Vokoma directly in your browser and try again.";
      else if (id === "create") message.textContent = "Setup didn’t finish. Check your code. If you already started creating a passkey, request a new code.";
      else if (id === "proceed" && nextMode === "confirm") {
        element(id).textContent = "Try confirmation again";
        message.textContent = "Choose the new passkey. If setup expired, cancel and request a new code.";
      } else if (id === "cancel") message.textContent = "Couldn’t cancel setup. Check your connection and try again.";
      else {
        element(id).textContent = "Choose another passkey";
        message.textContent = "Couldn’t sign in. Try again or choose another passkey.";
      }
    } finally {
      for (const item of controls) item.disabled = false;
    }
  };
}
async function signIn(mode) {
  const optionsJSON = await post("login/options", { mode });
  const assertion = await SimpleWebAuthnBrowser.startAuthentication({ optionsJSON });
  await post("login/verify", assertion);
  location.replace("/");
}
element("setup").onclick = () => { show("enroll"); code.focus(); };
element("resume").onclick = () => { code.value = ""; show("pending"); };
element("back").onclick = () => { code.value = ""; show("normal"); };
code.onkeydown = event => { if (event.key === "Enter") element("create").click(); };
action("create", async () => {
  const value = code.value.replace(/[ -]/g, "").toUpperCase();
  code.value = "";
  if (!/^[0-9A-HJKMNP-TV-Z]{16}$/.test(value)) throw 400;
  const optionsJSON = await post("register/options", {}, { "X-Vokoma-Enrollment": value });
  const registration = await SimpleWebAuthnBrowser.startRegistration({ optionsJSON });
  await post("register/verify", registration);
  show("pending");
});
// These flags are advisory. Missing or blocked storage cannot prove that
// an earlier device synced. Never read its database or send its changes.
function historyRisk() {
  try {
    for (let i = 0; i < localStorage.length; i++) {
      const key = localStorage.key(i);
      if (key?.startsWith("vokoma-history-") && localStorage.getItem(key) === "pending") {
        return "This browser has watch changes that haven’t synced.";
      }
    }
  } catch {
    return "This browser won’t let us check for unsynced changes.";
  }
  return "We can’t verify that all earlier watch changes synced.";
}
let nextMode;
async function reviewHistory(mode) {
  nextMode = mode;
  let status;
  try {
    const response = await fetch("/api/auth/session", {
      method: "HEAD", cache: "no-store", redirect: "error", signal: AbortSignal.timeout(4000),
    });
    status = response.status;
  } catch {
    // Allow an explicit decision when the session check is unavailable.
  }
  const ended = status === 401;
  const state = ended ? "There’s no active session. An expired session can’t sync again."
    : status === 200 ? "Continuing will replace your current sign-in."
    : "We couldn’t check whether your previous session is still active.";
  element("status").textContent = state + " " + historyRisk();
  element("syncHelp").hidden = element("syncFirst").hidden = ended;
  element("proceed").textContent = mode === "confirm" ? "Continue and confirm passkey" : "Continue and sign in";
  element("proceed").className = ended ? "" : "secondary";
  show("history");
}
element("notice").textContent = historyRisk() + " Changes that didn’t sync before a session ended or the player was upgraded won’t carry over.";
action("signin", () => reviewHistory("signIn"));
action("confirm", () => reviewHistory("confirm"));
element("syncFirst").onclick = () => location.replace("/");
element("stay").onclick = () => show(nextMode === "confirm" ? "pending" : "normal");
action("proceed", () => signIn(nextMode));
action("cancel", async () => {
  await post("login/options", { mode: "cancelSetup" });
  show("normal");
});
if (!window.PublicKeyCredential || !window.SimpleWebAuthnBrowser || !window.isSecureContext) {
  message.textContent = "Open this page in a current browser over HTTPS to use passkeys.";
  for (const item of document.querySelectorAll("button")) item.disabled = true;
}
