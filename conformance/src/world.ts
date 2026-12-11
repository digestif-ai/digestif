// The suite's side of a circle: the host, the members each case invites, and the relays they write
// to. Every case builds its own members through a dinner of its own, so cases never share keys and
// a relay that already holds earlier runs is as good a target as a fresh one.
import "./node-crypto.ts"; // installs the node:crypto SuiteCrypto: this module only runs on Node
import { randomBytes } from "node:crypto";
import {
  admissionFor,
  signedBody,
  signersDocument,
  SIGNERS_DOMAIN,
  testReleaseSigners,
} from "./admission.ts";
import {
  deviceBody,
  dinnerBody,
  joinBody,
  INVITE_TTL_MS,
  revokeBody,
  summaryBody,
  type Guest,
} from "./bodies.ts";
import { isoTime, jcs, type Json } from "./encoding.ts";
import {
  Author,
  envelopeHash,
  signEnvelope,
  type Kind,
  type SignedEnvelope,
  type StoredEnvelope,
} from "./envelope.ts";
import { Signer } from "./keys.ts";
import { RelayClient, type HttpResult, type SignOptions } from "./request.ts";
import { TestCircle } from "./circle.ts";

export class Member {
  readonly name: string;
  readonly identity: Signer;
  readonly devices: Author[];
  joinHash = "";

  constructor(name: string, identity: Signer, device: Author) {
    this.name = name;
    this.identity = identity;
    this.devices = [device];
  }

  get device(): Author {
    const device = this.devices[0];
    if (device === undefined) throw new Error(`${this.name} has no device`);
    return device;
  }
}

export interface Invitation {
  name: string;
  invite: Signer;
  dinnerHash: string;
}

export class World {
  readonly circle: TestCircle;
  readonly urls: string[];
  readonly host: Member;
  /**
   * The release signers whose admission every guest entry carries, so a relay that judges admissions
   * (docs/protocol.md, The admission fold) admits the suite's guests: the public test signers a
   * relay under test is configured to trust. A relay that does not judge them ignores the field.
   */
  readonly releaseSigners: Signer[] = testReleaseSigners();
  /** A run-unique tag, so text written by one run is told apart from another's. */
  readonly tag = randomBytes(4).toString("hex");

  constructor(circle: TestCircle, urls: string[]) {
    this.circle = circle;
    this.urls = urls;
    this.host = new Member(
      "host",
      circle.hostIdentity,
      new Author(circle.hostDevice),
    );
  }

  client(url: string, author: Author | Signer): RelayClient {
    return new RelayClient(
      url,
      author instanceof Author ? author.signer : author,
    );
  }

  relay(index: number): string {
    const url = this.urls[index];
    if (url === undefined) throw new Error(`relay ${index} is not configured`);
    return url;
  }

  /** Appends the root dinner everywhere and continues the host's chain from the highest seq any relay holds. */
  async setup(): Promise<void> {
    let last: StoredEnvelope | undefined;
    for (const url of this.urls) {
      const result = await this.client(url, this.host.device).append(
        this.circle.root,
        { unsigned: true },
      );
      if (result.status !== 201 && result.status !== 200) {
        throw new Error(
          `${url} refused the test circle's root dinner (${result.status}): ${result.text}`,
        );
      }
      for (const stored of await this.client(
        url,
        this.host.device,
      ).fetchAll()) {
        if (
          stored.envelope.author === this.host.device.key &&
          (last === undefined || stored.envelope.seq > last.envelope.seq)
        ) {
          last = stored;
        }
      }
    }
    if (last !== undefined) {
      this.host.device.seq = last.envelope.seq;
      this.host.device.prev = envelopeHash(last.envelope);
    }
  }

  async epoch(url: string = this.relay(0)): Promise<number> {
    const result = await this.client(url, this.host.device).circle();
    if (result.status !== 200)
      throw new Error(
        `GET /v0/circle on ${url} answered ${result.status}: ${result.text}`,
      );
    return (result.body as { epoch: number }).epoch;
  }

  async appendTo(
    urls: string[],
    author: Author | Signer,
    signed: SignedEnvelope,
    options: SignOptions = {},
  ): Promise<HttpResult[]> {
    const results: HttpResult[] = [];
    for (const url of urls)
      results.push(await this.client(url, author).append(signed, options));
    return results;
  }

  /** Appends everywhere and fails unless every relay accepted or already held it. */
  async publish(
    urls: string[],
    author: Author | Signer,
    signed: SignedEnvelope,
    options: SignOptions = {},
  ): Promise<string> {
    for (const result of await this.appendTo(urls, author, signed, options)) {
      if (result.status !== 201 && result.status !== 200) {
        throw new Error(
          `setup append of a ${signed.envelope.kind} to ${result.request.url} answered ${result.status}: ${result.text}`,
        );
      }
    }
    return envelopeHash(signed.envelope);
  }

  /** The host writes a dinner naming fresh invite keys. `expired` writes invites already past their expiry. */
  async dinner(
    names: string[],
    urls: string[] = this.urls,
    options: { expired?: boolean } = {},
  ): Promise<Invitation[]> {
    const invites = names.map((name) => ({ name, invite: Signer.random() }));
    const expiresAt = new Date(
      Date.now() + (options.expired ? -3600 * 1000 : INVITE_TTL_MS),
    );
    const guests: Guest[] = invites.map((i) => ({
      name: i.name,
      invite_key: i.invite.key,
      expires_at: isoTime(expiresAt),
      admission: admissionFor(this.releaseSigners, this.circle.rootHash, {
        name: i.name,
        invite_key: i.invite.key,
      }),
    }));
    const body = dinnerBody(
      this.host.identity,
      `conformance ${this.tag} ${names.join(", ")}`,
      guests,
      this.urls,
    );
    const signed = this.host.device.next(
      "dinner",
      body,
      await this.epoch(urls[0]),
    );
    const dinnerHash = await this.publish(urls, this.host.device, signed);
    return invites.map((i) => ({ ...i, dinnerHash }));
  }

  /** The join a guest's app posts, unsigned as a bootstrap append: the invite key's only envelope,
   * seq 1, no prev, epoch 0. Not yet sent. */
  joinFor(
    invitation: Invitation,
    createdAt?: Date,
  ): { member: Member; signed: SignedEnvelope } {
    const identity = Signer.random();
    const device = new Author(Signer.random());
    const signed = signEnvelope(invitation.invite, {
      kind: "join",
      body: joinBody(
        invitation.dinnerHash,
        invitation.invite,
        identity,
        device.signer,
      ),
      seq: 1,
      epoch: 0,
      ...(createdAt === undefined ? {} : { createdAt }),
    });
    const member = new Member(invitation.name, identity, device);
    member.joinHash = envelopeHash(signed.envelope);
    return { member, signed };
  }

  /** The host's withdrawal of an invite, signed by the invite key itself: like the join, its only
   * envelope, seq 1, no prev, epoch 0, unsigned as a bootstrap append. Not yet sent. DIG-876 */
  cancelFor(invitation: Invitation): SignedEnvelope {
    return signEnvelope(invitation.invite, {
      kind: "invite_cancel",
      body: { dinner: invitation.dinnerHash },
      seq: 1,
      epoch: 0,
    });
  }

  /** Invites and joins members in one step, on the given relays. */
  async members(
    names: string[],
    urls: string[] = this.urls,
  ): Promise<Member[]> {
    const members: Member[] = [];
    for (const invitation of await this.dinner(names, urls)) {
      const { member, signed } = this.joinFor(invitation);
      await this.publish(urls, member.device, signed, { unsigned: true });
      members.push(member);
    }
    return members;
  }

  /** Adds a device or mail key to a member, signed by their identity, posted by their first device. */
  async addDevice(
    member: Member,
    role: "device" | "mail",
    urls: string[] = this.urls,
  ): Promise<Author> {
    const key = new Author(Signer.random());
    const signed = member.device.next(
      "device",
      deviceBody(member.identity, key.key, role),
      await this.epoch(urls[0]),
    );
    await this.publish(urls, member.device, signed);
    member.devices.push(key);
    return key;
  }

  /**
   * The device message a member's replacement laptop posts when no device of theirs is left: authored
   * by the new key itself, seq 1, naming the member's identity, its authority the identity signature
   * inside it. `signer` makes that signature: the member's identity unless a case forges it. Not yet
   * sent; a bootstrap append, so unsigned.
   */
  async selfDevice(
    member: Member,
    signer: Signer = member.identity,
    url: string = this.relay(0),
  ): Promise<{ device: Author; signed: SignedEnvelope }> {
    const device = new Author(Signer.random());
    const named = {
      identity_key: member.identity.key,
      key: device.key,
      role: "device",
    };
    const body = { ...named, signature: signer.sign(jcs(named)) };
    const signed = device.next("device", body, await this.epoch(url));
    return { device, signed };
  }

  /**
   * Signs a revoke of `target` by `by`, posted as `author`. Not yet sent. `stops` are the device
   * authors the revoke stops; each one's cutoff is its chain's seq as this world last signed it.
   * `mailRead` maps each mail key it stops to the hashes of that key's envelopes the revoker holds.
   */
  async revoke(
    author: Author,
    by: Signer,
    target: string,
    stops: Author[],
    url: string = this.relay(0),
    createdAt?: Date,
    mailRead: Record<string, string[]> = {},
  ): Promise<SignedEnvelope> {
    const afterSeq = Object.fromEntries(stops.map((s) => [s.key, s.seq]));
    return author.next(
      "revoke",
      revokeBody(by, target, afterSeq, mailRead),
      await this.epoch(url),
      createdAt,
    );
  }

  /**
   * Binds the circle's signer set to the given members (docs/protocol.md, circle): a signer_set the
   * host posts naming the same release keys, each entry's `identity` the member at its index, signed
   * by every key, so the set is unchanged but every key is bound and an admin key can revoke a
   * member (docs/protocol.md, revoke). The keys stay the same, so admissions later cases sign still
   * count, and a later run binds them afresh. Returns each member's admin key, by index.
   */
  async bindAdmins(
    admins: Member[],
    urls: string[] = this.urls,
  ): Promise<Signer[]> {
    const keys = this.releaseSigners;
    if (admins.length !== keys.length)
      throw new Error(
        `bindAdmins binds ${keys.length} admins, one per release signer`,
      );
    const document = JSON.stringify({
      format: "digestif-signers-v0",
      created_at: isoTime(new Date()),
      signers: keys.map((k, i) => ({
        name: admins[i]!.name,
        key: k.key,
        identity: admins[i]!.identity.key,
      })),
    });
    await this.post(
      this.host.device,
      "",
      urls,
      "signer_set",
      signedBody(SIGNERS_DOMAIN, document, keys),
    );
    return keys;
  }

  /**
   * A signer_set body naming each admin's key bound to the member's identity, dated `createdAt`,
   * signed by `signedBy`. Not yet sent.
   */
  adminSet(
    admins: Array<[Member, Signer]>,
    signedBy: Signer[],
    createdAt: Date = new Date(),
  ): Json {
    const document = JSON.stringify({
      format: "digestif-signers-v0",
      created_at: isoTime(createdAt),
      signers: admins.map(([member, key]) => ({
        name: member.name,
        key: key.key,
        identity: member.identity.key,
      })),
    });
    return signedBody(SIGNERS_DOMAIN, document, signedBy);
  }

  /**
   * signer_set bodies naming the same admins as adminSet, signed by the same keys, that are not
   * wholly of their shape (docs/protocol.md, Signed release documents), so no fold adopts either:
   * one whose signature list also holds an entry that is not a key and a signature, and one whose
   * last entry's name is empty.
   */
  malformedAdminSets(
    admins: Array<[Member, Signer]>,
    signedBy: Signer[],
    createdAt: Date = new Date(),
  ): Json[] {
    const good = this.adminSet(admins, signedBy, createdAt) as {
      document: string;
      signatures: Json[];
    };
    const unnamed = JSON.stringify({
      format: "digestif-signers-v0",
      created_at: isoTime(createdAt),
      signers: admins.map(([member, key], i) => ({
        name: i === admins.length - 1 ? "" : member.name,
        key: key.key,
        identity: member.identity.key,
      })),
    });
    return [
      {
        document: good.document,
        signatures: [...good.signatures, { key: 5, signature: "not a key" }],
      },
      signedBody(SIGNERS_DOMAIN, unnamed, signedBy),
    ];
  }

  /** Signs the author's next summary. Not yet sent. */
  async summary(
    author: Author,
    text: string,
    url: string = this.relay(0),
    createdAt?: Date,
  ): Promise<SignedEnvelope> {
    return author.next(
      "summary",
      summaryBody(`${text} (${this.tag})`),
      await this.epoch(url),
      createdAt,
    );
  }

  /** Signs and publishes the author's next message of any kind. */
  async post(
    author: Author,
    text: string,
    urls: string[] = this.urls,
    kind: Kind = "summary",
    body?: Json,
  ): Promise<SignedEnvelope> {
    const signed = author.next(
      kind,
      body ?? summaryBody(`${text} (${this.tag})`),
      await this.epoch(urls[0]),
    );
    await this.publish(urls, author, signed);
    return signed;
  }
}
