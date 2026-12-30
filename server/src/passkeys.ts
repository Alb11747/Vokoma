import { createHash, randomBytes, randomUUID } from "node:crypto";
import type { FastifyRequest, FastifyReply } from "fastify";
import {
  generateRegistrationOptions,
  generateAuthenticationOptions,
  verifyRegistrationResponse,
  verifyAuthenticationResponse,
  type AuthenticationResponseJSON,
  type RegistrationResponseJSON,
} from "@simplewebauthn/server";
import { decodeClientDataJSON } from "@simplewebauthn/server/helpers";
import { transaction, type Database } from "./db.js";
import type { Auth } from "./auth.js";
import { browserToken, sessionCookie } from "./browser.js";
import { HttpError } from "./errors.js";

const minute = 60_000;
const challengeAge = 2 * minute;
const setupAge = 10 * minute;
const setupName = "__Host-vokoma-setup";
const ceremonyName = "__Host-vokoma-ceremony";
const secret = () => randomBytes(32).toString("base64url");
const hash = (value: string) =>
  createHash("sha256").update(value).digest("hex");
const invalid = () =>
  new HttpError(401, "invalid_passkey", "Start sign-in again");
const limited = () => new HttpError(429, "rate_limited", "Try again later");
function cookie(reply: FastifyReply, name: string, value: string, age = 0) {
  reply.header(
    "Set-Cookie",
    name +
      "=" +
      value +
      "; Max-Age=" +
      Math.floor(age / 1000) +
      "; Path=/; HttpOnly; Secure; SameSite=Strict",
  );
}

export function cancelEnrollment(db: Database) {
  db.exec(
    "UPDATE enrollment SET generation=generation+1,invite=NULL,deadline=NULL,setup=NULL,pending=NULL",
  );
}
export function issueEnrollment(
  db: Database,
  deliver?: (code: string) => void,
) {
  // 80 random bits, grouped for phone entry without ambiguous letters.
  const alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
  const code = Array.from(randomBytes(16), (b) => alphabet[b & 31]).join("");
  const grouped = code.match(/.{4}/g)!.join("-");
  transaction(db, () => {
    cancelEnrollment(db);
    db.prepare("UPDATE enrollment SET invite=?,deadline=?").run(
      hash(code),
      Date.now() + 24 * 60 * minute,
    );
    // A failed handoff must leave the previous invitation intact.
    deliver?.(grouped);
  });
  return grouped;
}
export function revokeKey(db: Database, ref: string) {
  transaction(db, () => {
    if (
      !db.prepare("UPDATE passkey SET revoked=1 WHERE ref=?").run(ref).changes
    )
      throw new Error("Unknown passkey reference");
    db.prepare(
      "UPDATE device SET revoked=1 WHERE passkey_id=(SELECT id FROM passkey WHERE ref=?)",
    ).run(ref);
  });
}
type Key = {
  id: string;
  public_key: Uint8Array;
  counter: number;
  transports: string;
  kind: string;
  backed_up: number;
};
type Pending = Omit<Key, "public_key"> & { public_key: string };
type Setup = {
  handle: Uint8Array;
  generation: number;
  deadline: number | null;
  pending: string | null;
  setup: string | null;
};
type Purpose = "register" | "confirm" | "signIn";
type Ceremony = {
  purpose: Purpose;
  challenge: string;
  generation: number;
  expires: number;
  setup: string | null;
};

function topLevel(
  response: RegistrationResponseJSON | AuthenticationResponseJSON,
) {
  // Reject embedded clients even if the browser omitted topOrigin.
  const client = decodeClientDataJSON(response.response.clientDataJSON);
  if (
    client.crossOrigin ||
    client.topOrigin !== undefined ||
    response.id !== response.rawId
  )
    throw invalid();
}
// Never propagate library diagnostics containing submitted credential data.
async function verified<T>(work: () => Promise<T>) {
  try {
    return await work();
  } catch {
    throw invalid();
  }
}

export class Passkeys {
  private rpID: string;
  constructor(
    private db: Database,
    private auth: Auth,
    private origin: string,
  ) {
    this.rpID = new URL(origin).hostname;
  }
  private state() {
    return this.db
      .prepare(
        "SELECT handle,generation,deadline,pending,setup FROM enrollment",
      )
      .get() as Setup;
  }
  private limit(ip: string, register = false) {
    const now = Date.now();
    this.db.prepare("DELETE FROM passkey_limit WHERE reset<=?").run(now);
    const count = this.db.prepare(`INSERT INTO passkey_limit VALUES (?,1,?)
      ON CONFLICT(bucket) DO UPDATE SET attempts=attempts+1 RETURNING attempts`);
    const charge = (bucket: string, max: number) => {
      if (
        (count.get(bucket, now + minute) as { attempts: number }).attempts > max
      )
        throw limited();
    };
    // A throttled peer must not consume another peer's shared allowance.
    charge("peer:" + ip, 60);
    if (register) charge("setup:" + ip, 5);
    if (register) charge("setup", 50);
    charge("total", 300);
  }
  private start(
    req: FastifyRequest,
    reply: FastifyReply,
    purpose: Purpose,
    challenge: string,
    state: Setup,
  ) {
    const now = Date.now(),
      token = secret();
    const old = browserToken(req, ceremonyName);
    this.db
      .prepare("DELETE FROM ceremony WHERE expires<=? OR digest=?")
      .run(now, old ? hash(old) : null);
    this.db
      .prepare("INSERT INTO ceremony VALUES (?,?,?,?,?,?,?)")
      .run(
        hash(token),
        purpose,
        challenge,
        this.origin,
        now + challengeAge,
        state.generation,
        state.setup,
      );
    cookie(reply, ceremonyName, token, challengeAge);
  }
  private consume(req: FastifyRequest, register: boolean) {
    this.limit(req.ip);
    const token = browserToken(req, ceremonyName);
    if (!token) throw invalid();
    // Consume before awaiting verification, even when verification fails.
    const c = this.db
      .prepare(
        "DELETE FROM ceremony WHERE digest=? AND origin=? AND expires>? RETURNING *",
      )
      .get(hash(token), this.origin, Date.now()) as Ceremony | undefined;
    if (!c || (c.purpose === "register") !== register) throw invalid();
    return c;
  }
  private check(c: Ceremony) {
    if (c.expires <= Date.now()) throw invalid();
    if (c.purpose !== "signIn") {
      const s = this.state();
      if (
        s.generation !== c.generation ||
        !s.deadline ||
        s.deadline <= Date.now() ||
        s.setup !== c.setup
      )
        throw invalid();
    }
  }
  private pending(req: FastifyRequest, state: Setup) {
    const setup = browserToken(req, setupName);
    if (
      !setup ||
      state.setup !== hash(setup) ||
      !state.pending ||
      !state.deadline ||
      state.deadline <= Date.now()
    )
      throw invalid();
    const key = JSON.parse(state.pending) as Pending;
    return { ...key, public_key: Buffer.from(key.public_key, "base64url") };
  }
  async registerOptions(req: FastifyRequest, reply: FastifyReply) {
    this.limit(req.ip, true);
    const input = req.headers["x-vokoma-enrollment"];
    if (typeof input !== "string") throw invalid();
    const code = input.toUpperCase().replace(/[ -]/g, "");
    const state = this.db
      .prepare(
        "UPDATE enrollment SET invite=NULL WHERE invite=? AND deadline>? RETURNING *",
      )
      .get(hash(code), Date.now()) as Setup | undefined;
    if (!state) throw invalid();
    const options = await generateRegistrationOptions({
      rpID: this.rpID,
      rpName: "Vokoma",
      userName: "Vokoma",
      userID: new Uint8Array(state.handle),
      timeout: challengeAge,
      attestationType: "none",
      excludeCredentials: this.db
        .prepare("SELECT id FROM passkey WHERE revoked=0")
        .all() as { id: string }[],
      authenticatorSelection: {
        residentKey: "required",
        userVerification: "required",
      },
    });
    this.start(req, reply, "register", options.challenge, state);
    return options;
  }
  async register(req: FastifyRequest, reply: FastifyReply) {
    const c = this.consume(req, true);
    const response = req.body as RegistrationResponseJSON;
    const result = await verified(() => {
      topLevel(response);
      return verifyRegistrationResponse({
        response,
        expectedOrigin: this.origin,
        expectedRPID: this.rpID,
        expectedChallenge: c.challenge,
        requireUserVerification: true,
        requireUserPresence: true,
      });
    });
    if (!result.verified) throw invalid();
    const { credential, credentialDeviceType, credentialBackedUp } =
      result.registrationInfo;
    const pending: Pending = {
      id: credential.id,
      public_key: Buffer.from(credential.publicKey).toString("base64url"),
      counter: credential.counter,
      transports: JSON.stringify(credential.transports ?? []),
      kind: credentialDeviceType,
      backed_up: Number(credentialBackedUp),
    };
    const setup = secret();
    transaction(this.db, () => {
      this.check(c);
      if (
        this.db.prepare("SELECT 1 FROM passkey WHERE id=?").get(credential.id)
      )
        throw invalid();
      this.db
        .prepare(
          "UPDATE enrollment SET pending=?,setup=?,deadline=min(deadline,?)",
        )
        .run(JSON.stringify(pending), hash(setup), Date.now() + setupAge);
    });
    cookie(reply, setupName, setup, setupAge);
    cookie(reply, ceremonyName, "");
  }
  async loginOptions(
    req: FastifyRequest,
    reply: FastifyReply,
    mode: "signIn" | "confirm" | "cancelSetup",
  ) {
    this.limit(req.ip);
    const state = this.state();
    const setup = browserToken(req, setupName);
    if (mode === "cancelSetup") {
      if (setup && state.setup === hash(setup))
        this.db
          .prepare(
            "UPDATE enrollment SET generation=generation+1,setup=NULL,pending=NULL,deadline=NULL WHERE setup=?",
          )
          .run(hash(setup));
      cookie(reply, setupName, "");
      cookie(reply, ceremonyName, "");
      return;
    }
    if (
      mode === "signIn" &&
      setup &&
      state.setup === hash(setup) &&
      state.deadline &&
      state.deadline > Date.now()
    )
      throw invalid();
    const options = await generateAuthenticationOptions({
      rpID: this.rpID,
      userVerification: "required",
      timeout: challengeAge,
      allowCredentials:
        mode === "confirm" ? [{ id: this.pending(req, state).id }] : [],
    });
    this.start(req, reply, mode, options.challenge, state);
    return options;
  }
  async login(req: FastifyRequest, reply: FastifyReply) {
    const c = this.consume(req, false);
    this.check(c);
    const state = this.state();
    const response = req.body as AuthenticationResponseJSON;
    const confirming = c.purpose === "confirm";
    const key = confirming
      ? this.pending(req, state)
      : (this.db
          .prepare("SELECT * FROM passkey WHERE id=? AND revoked=0")
          .get(response.id) as Key | undefined);
    if (!key || response.id !== key.id) throw invalid();
    const result = await verified(() => {
      topLevel(response);
      const handle = response.response.userHandle;
      if (
        (!confirming || handle != null) &&
        handle !== Buffer.from(state.handle).toString("base64url")
      )
        throw invalid();
      return verifyAuthenticationResponse({
        response,
        expectedOrigin: this.origin,
        expectedRPID: this.rpID,
        expectedChallenge: c.challenge,
        requireUserVerification: true,
        credential: {
          id: key.id,
          publicKey: new Uint8Array(key.public_key),
          counter: key.counter,
        },
      });
    });
    if (!result.verified) throw invalid();
    const { newCounter, credentialDeviceType, credentialBackedUp } =
      result.authenticationInfo;
    const previous = browserToken(req);
    const issued = transaction(this.db, () => {
      this.check(c);
      if (confirming) {
        this.db
          .prepare("INSERT INTO passkey VALUES (?,?,?,?,?,?,?,0)")
          .run(
            key.id,
            randomUUID(),
            key.public_key,
            newCounter,
            key.transports,
            credentialDeviceType,
            Number(credentialBackedUp),
          );
        cancelEnrollment(this.db);
      } else if (
        !this.db
          .prepare(
            "UPDATE passkey SET counter=?,kind=?,backed_up=? WHERE id=? AND counter=? AND revoked=0",
          )
          .run(
            newCounter,
            credentialDeviceType,
            Number(credentialBackedUp),
            key.id,
            key.counter,
          ).changes
      )
        throw invalid();
      return this.auth.issueBrowser(key.id, previous);
    });
    cookie(reply, ceremonyName, "");
    if (confirming) cookie(reply, setupName, "");
    reply.header("Set-Cookie", sessionCookie(issued.token));
    return issued.replaced;
  }
}
