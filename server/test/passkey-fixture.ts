import assert from "node:assert/strict";
import {
  generateKeyPairSync,
  randomBytes,
  createHash,
  sign,
} from "node:crypto";
import path from "node:path";
import { writeFile } from "node:fs/promises";
import { isoCBOR } from "@simplewebauthn/server/helpers";
import type { buildApp } from "../src/app.js";
import type { Database } from "../src/db.js";
import { issueEnrollment } from "../src/passkeys.js";

export const origin = "https://example.invalid";
export const proxy = {
  host: new URL(origin).host,
  "x-vokoma-web-ingress": randomBytes(32).toString("base64url"),
};
export async function webConfig(dir: string) {
  const browserIngressFile = path.join(dir, "proof");
  await writeFile(browserIngressFile, proxy["x-vokoma-web-ingress"], {
    mode: 0o600,
  });
  return {
    browserOrigin: origin,
    browserEnabled: true,
    nativeHost: "native.invalid",
    browserIngressFile,
  };
}

type App = Awaited<ReturnType<typeof buildApp>>;
const digest = (input: string | Buffer) =>
  createHash("sha256").update(input).digest();
const b64 = (input: Uint8Array) => Buffer.from(input).toString("base64url");

// Synthetic ES256 authenticator. Run through the actual verifier and DB.
export class TestKey {
  private pair = generateKeyPairSync("ec", { namedCurve: "P-256" });
  id = randomBytes(32);
  handle = "";
  counter = 0;
  clientOrigin = origin;
  response(challenge: string, register = false, flags = 5) {
    const id = b64(this.id);
    const client = Buffer.from(
      JSON.stringify({
        type: register ? "webauthn.create" : "webauthn.get",
        challenge,
        origin: this.clientOrigin,
        crossOrigin: false,
      }),
    );
    const auth = Buffer.concat([
      digest(proxy.host),
      Buffer.from([flags | (register ? 64 : 0), 0, 0, 0, this.counter]),
    ]);
    const base = {
      id,
      rawId: id,
      type: "public-key",
      clientExtensionResults: {},
    };
    if (!register)
      return {
        ...base,
        response: {
          clientDataJSON: b64(client),
          authenticatorData: b64(auth),
          userHandle: this.handle,
          signature: b64(
            sign(
              "sha256",
              Buffer.concat([auth, digest(client)]),
              this.pair.privateKey,
            ),
          ),
        },
      };
    const { x, y } = this.pair.publicKey.export({ format: "jwk" });
    const key = isoCBOR.encode(
      new Map<number, number | Uint8Array>([
        [1, 2],
        [3, -7],
        [-1, 1],
        [-2, new Uint8Array(Buffer.from(x!, "base64url"))],
        [-3, new Uint8Array(Buffer.from(y!, "base64url"))],
      ]),
    );
    const data = Buffer.concat([
      auth,
      Buffer.alloc(17),
      Buffer.from([this.id.length]),
      this.id,
      key,
    ]);
    return {
      ...base,
      response: {
        clientDataJSON: b64(client),
        attestationObject: b64(
          isoCBOR.encode(
            new Map<string, string | Uint8Array | Map<never, never>>([
              ["fmt", "none"],
              ["attStmt", new Map()],
              ["authData", new Uint8Array(data)],
            ]),
          ),
        ),
      },
    };
  }
}

export class Browser {
  jar = new Map<string, string>();
  constructor(
    private app: App,
    previous?: string,
  ) {
    if (previous) this.jar.set("__Host-vokoma", previous.split("=")[1]!);
  }
  async post(route: string, payload: object, code?: string) {
    const res = await this.app.inject({
      url: "/api/auth/passkeys/" + route,
      method: "POST",
      headers: {
        ...proxy,
        origin,
        cookie: [...this.jar].map(([k, v]) => k + "=" + v).join("; "),
        ...(code ? { "x-vokoma-enrollment": code } : {}),
      },
      payload,
    });
    for (const item of res.cookies) {
      if (item.value) this.jar.set(item.name, item.value);
      else this.jar.delete(item.name);
    }
    return res;
  }
  async register(db: Database, key: TestKey) {
    const options = await this.post(
      "register/options",
      {},
      issueEnrollment(db),
    );
    assert.equal(options.statusCode, 200, options.body);
    key.handle = options.json().user.id;
    const verify = await this.post(
      "register/verify",
      key.response(options.json().challenge, true),
    );
    assert.equal(verify.statusCode, 202, verify.body);
  }
  async login(key: TestKey, mode = "signIn", flags = 5) {
    const options = await this.post("login/options", { mode });
    assert.equal(options.statusCode, 200, options.body);
    return this.post(
      "login/verify",
      key.response(options.json().challenge, false, flags),
    );
  }
}
