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
      else if (id === "confirm") {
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
action("signin", () => signIn("signIn"));
action("confirm", () => signIn("confirm"));
action("cancel", async () => {
  await post("login/options", { mode: "cancelSetup" });
  show("normal");
});
if (!window.PublicKeyCredential || !window.SimpleWebAuthnBrowser || !window.isSecureContext) {
  message.textContent = "Open this page in a current browser over HTTPS to use passkeys.";
  for (const item of document.querySelectorAll("button")) item.disabled = true;
}
