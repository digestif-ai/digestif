// Relay cases: run over HTTP against any relay URL configured with the test circle's root.
import {
  keepBody,
  namedItemBody,
  pickBody,
  relayReleaseBody,
  releaseRecallBody,
  releaseRevocationBody,
  retractBody,
  revokeBody,
  summaryBody,
} from "../bodies.ts";
import { jcs, type Json } from "../encoding.ts";
import {
  envelopeHash,
  isCircleState,
  signEnvelope,
  verifyEnvelope,
  type Kind,
  type SignedEnvelope,
  type StoredEnvelope,
} from "../envelope.ts";
import {
  accepted,
  check,
  equal,
  errorCodes,
  ok,
  refused,
  type Case,
} from "../harness.ts";
import { Signer } from "../keys.ts";
import { sendRaw } from "../request.ts";
import type { Member, World } from "../world.ts";
import { LINES } from "./lines.ts";

interface CircleView {
  root: string;
  epoch: number;
  keys: Array<{
    key: string;
    role: string;
    identity: string;
    join_epoch: number;
    revoked_at?: number | null;
    after_seq?: number | null;
  }>;
  limits: {
    max_envelope_bytes: number;
    max_appends_per_device_per_day: number;
    max_page_size: number;
    skew_seconds: number;
  };
  relay_version?: unknown;
}

const RELAY_VERSION = /^\d+\.\d+\.\d+$/;

async function circleOf(
  world: World,
  url: string = world.relay(0),
): Promise<CircleView> {
  const result = await world.client(url, world.host.device).circle();
  ok(result, `GET /v0/circle on ${url}`);
  return result.body as CircleView;
}

function keyOf(view: CircleView, key: string) {
  return view.keys.find((k) => k.key === key);
}

function isRevoked(view: CircleView, key: string): boolean {
  const state = keyOf(view, key);
  return state?.revoked_at !== undefined && state?.revoked_at !== null;
}

async function hashes(
  world: World,
  url: string,
): Promise<Map<string, StoredEnvelope>> {
  const all = await world.client(url, world.host.device).fetchAll();
  return new Map(all.map((s) => [s.hash, s]));
}

const NOT_ADMITTED = [401, 422];

export const relayCases: Case<World>[] = [
  {
    id: "relay.circle.root",
    covers: LINES.bootstrap,
    title:
      "The relay is configured with the test circle's root and reports its limits",
    async run(world) {
      for (const url of world.urls) {
        const view = await circleOf(world, url);
        equal(view.root, world.circle.rootHash, `${url} root`);
        for (const limit of [
          "max_envelope_bytes",
          "max_appends_per_device_per_day",
          "max_page_size",
          "skew_seconds",
        ] as const) {
          check(
            Number.isInteger(view.limits?.[limit]),
            `${url} reports limits.${limit}`,
          );
        }
        check(
          keyOf(view, world.host.device.key)?.role === "device",
          `${url} admits the root dinner's authoring device key`,
        );
        check(
          keyOf(view, world.host.identity.key)?.role === "identity",
          `${url} admits the root dinner's host identity`,
        );
      }
    },
  },
  {
    id: "relay.circle.relay-version",
    covers: LINES.relayVersion,
    title:
      "The relay reports the relay release it was built as, or no relay_version field at all when it was built without one",
    async run(world) {
      for (const url of world.urls) {
        const view = await circleOf(world, url);
        if (!Object.hasOwn(view, "relay_version")) continue;
        const version = view.relay_version;
        check(
          typeof version === "string" && RELAY_VERSION.test(version),
          `${url} reports relay_version as MAJOR.MINOR.PATCH, not ${JSON.stringify(version)}`,
        );
      }
    },
  },
  {
    id: "relay.version.unsigned",
    covers: LINES.relayVersion,
    title:
      "An unsigned GET /v0/version answers the relay_version GET /v0/circle reports, and no field when the circle reports none",
    async run(world) {
      for (const url of world.urls) {
        const view = await circleOf(world, url);
        const result = await sendRaw({
          method: "GET",
          url: `${url.replace(/\/+$/, "")}/v0/version`,
          headers: {},
          body: "",
        });
        equal(result.status, 200, `${url} answers an unsigned GET /v0/version`);
        const body = result.body as { relay_version?: unknown } | undefined;
        check(
          typeof body === "object" && body !== null && !Array.isArray(body),
          `${url} answers GET /v0/version with an object, not ${result.text}`,
        );
        equal(
          Object.hasOwn(body!, "relay_version"),
          Object.hasOwn(view, "relay_version"),
          `${url} reports relay_version on GET /v0/version exactly when GET /v0/circle does`,
        );
        equal(
          body!.relay_version,
          view.relay_version,
          `${url} relay_version on GET /v0/version and GET /v0/circle`,
        );
        if (Object.hasOwn(body!, "relay_version")) {
          const version = body!.relay_version;
          check(
            typeof version === "string" && RELAY_VERSION.test(version),
            `${url} reports relay_version as MAJOR.MINOR.PATCH, not ${JSON.stringify(version)}`,
          );
        }
      }
    },
  },
  {
    id: "relay.divergent.same-fold",
    covers: LINES.divergent,
    title:
      "Two relays receiving the same joins in opposite orders fold to the same admitted set",
    relays: 2,
    async run(world) {
      const [a, b] = [world.relay(0), world.relay(1)];
      const before = [await world.epoch(a), await world.epoch(b)];
      const invitations = await world.dinner(
        ["divergent x", "divergent y"],
        [a, b],
      );
      const [x, y] = invitations.map((i) => world.joinFor(i));
      if (x === undefined || y === undefined)
        throw new Error("two invitations expected");
      for (const signed of [x.signed, y.signed])
        accepted(
          (
            await world.appendTo([a], x.member.device, signed, {
              unsigned: true,
            })
          )[0]!,
          "join on relay A",
        );
      for (const signed of [y.signed, x.signed])
        accepted(
          (
            await world.appendTo([b], x.member.device, signed, {
              unsigned: true,
            })
          )[0]!,
          "join on relay B",
        );
      const note = await world.post(x.member.device, "divergent note", [b, a]);
      const views = [await circleOf(world, a), await circleOf(world, b)];
      equal(views[0]!.epoch - before[0]!, 2, "relay A epoch advance");
      equal(views[1]!.epoch - before[1]!, 2, "relay B epoch advance");
      const ours = [
        x.member.identity.key,
        x.member.device.key,
        y.member.identity.key,
        y.member.device.key,
      ];
      const project = (view: CircleView) =>
        ours.map((k) => {
          const state = keyOf(view, k);
          return state === undefined
            ? null
            : {
                key: k,
                role: state.role,
                identity: state.identity,
                revoked: isRevoked(view, k),
              };
        });
      equal(project(views[0]!), project(views[1]!), "admitted keys on A and B");
      check(
        project(views[0]!).every((k) => k !== null),
        "both relays admit both members",
      );
      const held = [await hashes(world, a), await hashes(world, b)];
      for (const hash of [
        x.member.joinHash,
        y.member.joinHash,
        envelopeHash(note.envelope),
      ]) {
        check(
          held.every((h) => h.has(hash)),
          `both relays serve ${hash}`,
        );
      }
    },
  },
  {
    id: "relay.gap.missing-range-accepted",
    covers: LINES.gap,
    title:
      "A relay that missed part of a chain accepts the author's later seq, so the node can backfill elsewhere",
    async run(world) {
      const [m] = await world.members(["gap"], [world.relay(0)]);
      const device = m!.device;
      accepted(
        (
          await world.appendTo(
            [world.relay(0)],
            device,
            await world.summary(device, "gap 1"),
          )
        )[0]!,
        "seq 1",
      );
      await world.summary(device, "gap 2, never sent here");
      accepted(
        (
          await world.appendTo(
            [world.relay(0)],
            device,
            await world.summary(device, "gap 3"),
          )
        )[0]!,
        "seq 3 after a missing seq 2",
      );
    },
  },
  {
    id: "relay.duplicate.idempotent",
    covers: LINES.duplicate,
    title:
      "Appending the same envelope twice answers 200 duplicate with the same relay_id and hash",
    async run(world) {
      const [m] = await world.members(["duplicate"], [world.relay(0)]);
      const signed = await world.summary(m!.device, "duplicate");
      const client = world.client(world.relay(0), m!.device);
      const first = await client.append(signed);
      accepted(first, "first append");
      const second = await client.append(signed);
      ok(second, "second append");
      const [r1, r2] = [
        first.body as { relay_id: number; hash: string },
        second.body as { status: string; relay_id: number; hash: string },
      ];
      equal(r2.status, "duplicate", "second append status");
      equal(r2.relay_id, r1.relay_id, "relay_id of the duplicate");
      equal(r2.hash, envelopeHash(signed.envelope), "hash of the duplicate");
    },
  },
  {
    id: "relay.fork.refused",
    covers: LINES.duplicate,
    title:
      "A second, different envelope at an author's held seq is refused as a fork and the first is kept",
    async run(world) {
      const [m] = await world.members(["fork"], [world.relay(0)]);
      const device = m!.device;
      const epoch = await world.epoch();
      const first = device.peek(
        "summary",
        summaryBody(`fork first (${world.tag})`),
        epoch,
      );
      const second = device.peek(
        "summary",
        summaryBody(`fork second (${world.tag})`),
        epoch,
      );
      const client = world.client(world.relay(0), device);
      accepted(await client.append(first), "first envelope at seq 1");
      refused(
        await client.append(second),
        [422],
        "fork",
        "second envelope at seq 1",
      );
      const held = await hashes(world, world.relay(0));
      check(
        held.has(envelopeHash(first.envelope)),
        "the relay keeps the first envelope",
      );
      check(
        !held.has(envelopeHash(second.envelope)),
        "the relay does not store the fork",
      );
    },
  },
  {
    id: "relay.seq.chained-regression-refused",
    covers: LINES.sequence,
    title: "A chained key's envelope at a seq below the last held is refused",
    async run(world) {
      const [m] = await world.members(["regression"], [world.relay(0)]);
      const device = m!.device;
      const client = world.client(world.relay(0), device);
      accepted(
        await client.append(await world.summary(device, "regression 1")),
        "seq 1",
      );
      const two = await world.summary(device, "regression 2");
      accepted(
        await client.append(await world.summary(device, "regression 3")),
        "seq 3",
      );
      refused(
        await client.append(two),
        [422],
        "sequence_regression",
        "seq 2 after seq 3",
      );
    },
  },
  {
    id: "relay.seq.mail-regression-allowed",
    covers: LINES.sequence,
    title: "A mail key may append any seq it has not used, lower ones included",
    async run(world) {
      const [m] = await world.members(["mail"], [world.relay(0)]);
      const mail = await world.addDevice(m!, "mail", [world.relay(0)]);
      const choice = await world.post(
        world.host.device,
        "the choice",
        [world.relay(0)],
        "item",
        namedItemBody([m!.identity.key], "choice"),
      );
      const item = envelopeHash(choice.envelope);
      const client = world.client(world.relay(0), mail);
      const epoch = await world.epoch();
      for (const seq of [5, 3, 4]) {
        const pick = signEnvelope(mail.signer, {
          kind: "decision",
          body: pickBody(item, `option ${seq}`),
          seq,
          prev: item,
          epoch,
        });
        accepted(await client.append(pick), `mail key pick at seq ${seq}`);
      }
    },
  },
  {
    id: "relay.revocation.device-refused",
    covers: LINES.revocation,
    title:
      "After its identity revokes a device key, that key's appends are refused and the member's other device still writes",
    async run(world) {
      const url = world.relay(0);
      const [m] = await world.members(["revoked device"], [url]);
      const lost = m!.device;
      const replacement = await world.addDevice(m!, "device", [url]);
      await world.post(lost, "before revoke", [url]);
      const cutoff = lost.seq;
      accepted(
        await world
          .client(url, replacement)
          .append(
            await world.revoke(replacement, m!.identity, lost.key, [lost]),
          ),
        "revoke by the identity",
      );
      refused(
        await world
          .client(url, lost)
          .append(await world.summary(lost, "after revoke")),
        NOT_ADMITTED,
        "not_admitted",
        "append by the revoked device",
      );
      const view = await circleOf(world, url);
      check(
        isRevoked(view, lost.key),
        "GET /v0/circle reports the device revoked",
      );
      equal(
        keyOf(view, lost.key)?.after_seq,
        cutoff,
        "GET /v0/circle reports the revoke's cutoff for the device",
      );
      accepted(
        await world
          .client(url, replacement)
          .append(await world.summary(replacement, "still here")),
        "append by the replacement device",
      );
    },
  },
  {
    id: "relay.revocation.identity-refused",
    covers: LINES.revocation,
    title:
      "After the admitting host revokes an identity, every key under it is refused",
    async run(world) {
      const url = world.relay(0);
      const [m] = await world.members(["revoked identity"], [url]);
      const mail = await world.addDevice(m!, "mail", [url]);
      accepted(
        await world
          .client(url, world.host.device)
          .append(
            await world.revoke(
              world.host.device,
              world.host.identity,
              m!.identity.key,
              [m!.device],
            ),
          ),
        "revoke by the host",
      );
      refused(
        await world
          .client(url, m!.device)
          .append(await world.summary(m!.device, "after revoke")),
        NOT_ADMITTED,
        "not_admitted",
        "append by the revoked identity's device",
      );
      const view = await circleOf(world, url);
      for (const key of [m!.identity.key, m!.device.key, mail.key])
        check(isRevoked(view, key), `GET /v0/circle reports ${key} revoked`);
    },
  },
  {
    id: "relay.revocation.host-device-revokes-joiner",
    covers: LINES.hostDeviceRevoke,
    title:
      "The device key that wrote a dinner revokes, as itself, an identity a join on that dinner admitted; another member's device key may not, and neither may revoke a device key",
    async run(world) {
      const url = world.relay(0);
      const [guest] = await world.members(["host device revoke"], [url]);
      const [other] = await world.members(["host device bystander"], [url]);
      const host = world.host.device;
      const theirs = await world
        .client(url, other!.device)
        .append(
          await world.revoke(
            other!.device,
            other!.device.signer,
            guest!.identity.key,
            [guest!.device],
          ),
        );
      refused(
        theirs,
        NOT_ADMITTED,
        "not_admitted",
        "a revoke by a device key that did not write the joiner's dinner",
      );
      const deviceTarget = await world
        .client(url, host)
        .append(
          await world.revoke(host, host.signer, guest!.device.key, [
            guest!.device,
          ]),
        );
      refused(
        deviceTarget,
        NOT_ADMITTED,
        "not_admitted",
        "a revoke by the dinner's device key of a device key rather than an identity",
      );
      const onBehalf = await world
        .client(url, host)
        .append(
          await world.revoke(host, other!.device.signer, guest!.identity.key, [
            guest!.device,
          ]),
        );
      refused(
        onBehalf,
        NOT_ADMITTED,
        "not_admitted",
        "a revoke by one device key posted by another",
      );
      accepted(
        await world
          .client(url, host)
          .append(
            await world.revoke(host, host.signer, guest!.identity.key, [
              guest!.device,
            ]),
          ),
        "the dinner's device key revokes the joiner's identity",
      );
      refused(
        await world
          .client(url, guest!.device)
          .append(await world.summary(guest!.device, "after revoke")),
        NOT_ADMITTED,
        "not_admitted",
        "append by the revoked identity's device",
      );
      const view = await circleOf(world, url);
      for (const key of [guest!.identity.key, guest!.device.key])
        check(isRevoked(view, key), `GET /v0/circle reports ${key} revoked`);
      check(
        !isRevoked(view, other!.identity.key),
        "the bystander is not revoked",
      );
    },
  },
  {
    id: "relay.revocation.cutoff-required",
    covers: LINES.revocation,
    title:
      "A revoke whose after_seq or mail_read names a key it does not stop or of the wrong role, or that carries no after_seq or no mail_read, is refused as malformed",
    async run(world) {
      const url = world.relay(0);
      const [m, other] = await world.members(
        ["cutoff owner", "cutoff bystander"],
        [url],
      );
      const lost = m!.device;
      const replacement = await world.addDevice(m!, "device", [url]);
      const mail = await world.addDevice(m!, "mail", [url]);
      const client = world.client(url, replacement);
      const epoch = await world.epoch(url);
      const target = lost.key;
      const by = m!.identity;
      const foreign = replacement.peek(
        "revoke",
        revokeBody(by, target, {
          [lost.key]: lost.seq,
          [other!.device.key]: other!.device.seq,
        }),
        epoch,
      );
      refused(
        await client.append(foreign),
        [422],
        "malformed",
        "a revoke whose after_seq names another member's device",
      );
      const bare = replacement.peek(
        "revoke",
        { target, by: by.key, signature: by.sign(jcs({ target, by: by.key })) },
        epoch,
      );
      refused(
        await client.append(bare),
        [422],
        "malformed",
        "a revoke with no after_seq",
      );
      const identity = by.key;
      const deviceAsMail = replacement.peek(
        "revoke",
        revokeBody(by, identity, {}, { [lost.key]: [] }),
        epoch,
      );
      refused(
        await client.append(deviceAsMail),
        [422],
        "malformed",
        "a revoke whose mail_read names a device key",
      );
      const foreignMail = replacement.peek(
        "revoke",
        revokeBody(by, target, { [lost.key]: lost.seq }, { [mail.key]: [] }),
        epoch,
      );
      refused(
        await client.append(foreignMail),
        [422],
        "malformed",
        "a revoke whose mail_read names a mail key it does not stop",
      );
      const noMailRead = {
        target,
        by: by.key,
        after_seq: { [lost.key]: lost.seq },
      };
      const withoutMail = replacement.peek(
        "revoke",
        { ...noMailRead, signature: by.sign(jcs(noMailRead)) },
        epoch,
      );
      refused(
        await client.append(withoutMail),
        [422],
        "malformed",
        "a revoke with no mail_read",
      );
    },
  },
  {
    id: "relay.revocation.admin-revokes-member",
    covers: LINES.adminRevoke,
    title:
      "An admin key of the signer set, every key of it bound, revokes a member, posted by the admin's own device; a key outside the set, or the admin's key posted by another member's device, is refused",
    async run(world) {
      const url = world.relay(0);
      const [first, second, member, bystander] = await world.members(
        [
          "admin revoke first admin",
          "admin revoke second admin",
          "admin revoke member",
          "admin revoke bystander",
        ],
        [url],
      );
      const [firstKey] = await world.bindAdmins([first!, second!], [url]);
      const stranger = Signer.random();
      refused(
        await world
          .client(url, first!.device)
          .append(
            await world.revoke(first!.device, stranger, member!.identity.key, [
              member!.device,
            ]),
          ),
        NOT_ADMITTED,
        "not_admitted",
        "a revoke of a member by a key outside the signer set",
      );
      refused(
        await world
          .client(url, bystander!.device)
          .append(
            await world.revoke(
              bystander!.device,
              firstKey!,
              member!.identity.key,
              [member!.device],
            ),
          ),
        NOT_ADMITTED,
        "not_admitted",
        "an admin key's revoke posted by a device of an identity the key is not bound to",
      );
      accepted(
        await world
          .client(url, first!.device)
          .append(
            await world.revoke(first!.device, firstKey!, member!.identity.key, [
              member!.device,
            ]),
          ),
        "an admin key's revoke of a member, posted by the admin's own device",
      );
      refused(
        await world
          .client(url, member!.device)
          .append(await world.summary(member!.device, "after admin revoke")),
        NOT_ADMITTED,
        "not_admitted",
        "append by the removed member's device",
      );
      const view = await circleOf(world, url);
      for (const key of [member!.identity.key, member!.device.key])
        check(isRevoked(view, key), `GET /v0/circle reports ${key} revoked`);
      check(
        !isRevoked(view, bystander!.identity.key),
        "the bystander is not revoked",
      );
    },
  },
  {
    id: "relay.revocation.admin-may-not-revoke-admin",
    covers: LINES.adminRevoke,
    title:
      "An admin key's revoke of an identity another key of the signer set is bound to, a sitting admin, is refused",
    async run(world) {
      const url = world.relay(0);
      const [first, second] = await world.members(
        ["sitting admin first", "sitting admin second"],
        [url],
      );
      const [firstKey] = await world.bindAdmins([first!, second!], [url]);
      refused(
        await world
          .client(url, first!.device)
          .append(
            await world.revoke(first!.device, firstKey!, second!.identity.key, [
              second!.device,
            ]),
          ),
        NOT_ADMITTED,
        "not_admitted",
        "an admin key's revoke of a sitting admin",
      );
      accepted(
        await world
          .client(url, second!.device)
          .append(await world.summary(second!.device, "still an admin")),
        "the sitting admin still appends",
      );
      check(
        !isRevoked(await circleOf(world, url), second!.identity.key),
        "the sitting admin is not revoked",
      );
    },
  },
  {
    id: "relay.keep.served-to-readers",
    covers: LINES.keep,
    title:
      "A keep from an admitted author is accepted as content and served with its sealed body to a reader admitted before it",
    async run(world) {
      const url = world.relay(0);
      const [admin, member] = await world.members(
        ["keep admin", "kept member"],
        [url],
      );
      const body = keepBody(
        [admin!.identity.key, member!.identity.key],
        world.tag,
      );
      const keep = admin!.device.next("keep", body, await world.epoch(url));
      accepted(await world.client(url, admin!.device).append(keep), "the keep");
      const served = await world.client(url, member!.device).fetchAll();
      const got = served.find((s) => s.hash === envelopeHash(keep.envelope));
      check(got !== undefined, "the kept member is served the keep");
      equal(
        jcs(got.body ?? null),
        jcs(body),
        "the keep body the kept member is served",
      );
    },
  },
  {
    id: "relay.clock.skew-inside-window",
    covers: LINES.clock,
    title:
      "A request whose timestamp is inside the skew window, either side, is served",
    async run(world) {
      const skew = (await circleOf(world)).limits.skew_seconds;
      const client = world.client(world.relay(0), world.host.device);
      for (const offset of [-(skew - 120), skew - 120]) {
        ok(
          await client.circle({
            timestamp: new Date(Date.now() + offset * 1000),
          }),
          `GET /v0/circle skewed ${offset}s`,
        );
      }
    },
  },
  {
    id: "relay.clock.skew-outside-window",
    covers: LINES.clock,
    title:
      "A request whose timestamp is outside the skew window, either side, is refused as stale",
    async run(world) {
      const skew = (await circleOf(world)).limits.skew_seconds;
      const client = world.client(world.relay(0), world.host.device);
      for (const offset of [-(skew + 120), skew + 120]) {
        refused(
          await client.circle({
            timestamp: new Date(Date.now() + offset * 1000),
          }),
          [401],
          "stale_request",
          `GET /v0/circle skewed ${offset}s`,
        );
      }
    },
  },
  {
    id: "relay.clock.replayed-nonce",
    covers: LINES.clock,
    title:
      "A captured request sent again, or a new request reusing its nonce, is refused",
    async run(world) {
      const client = world.client(world.relay(0), world.host.device);
      const first = await client.circle();
      ok(first, "the original request");
      refused(
        await sendRaw(first.request),
        [401],
        "replayed_nonce",
        "the same request replayed byte for byte",
      );
      const nonce = first.request.headers["Digestif-Nonce"];
      refused(
        await client.page(0, 1, { ...(nonce === undefined ? {} : { nonce }) }),
        [401],
        "replayed_nonce",
        "a different request reusing the nonce",
      );
    },
  },
  {
    id: "relay.bootstrap.valid-join",
    covers: LINES.bootstrap,
    title:
      "A join signed by a recorded, unspent, unexpired invite key is accepted and increments the epoch",
    async run(world) {
      const url = world.relay(0);
      const before = await world.epoch(url);
      const [invitation] = await world.dinner(["valid join"], [url]);
      const { member, signed } = world.joinFor(invitation!);
      accepted(
        await world
          .client(url, member.device)
          .append(signed, { unsigned: true }),
        "the join",
      );
      const view = await circleOf(world, url);
      equal(view.epoch, before + 1, "epoch after the join");
      equal(
        keyOf(view, member.identity.key)?.role,
        "identity",
        "the joiner's identity role",
      );
      equal(
        keyOf(view, member.device.key)?.role,
        "device",
        "the joiner's device role",
      );
      equal(
        keyOf(view, member.device.key)?.join_epoch,
        before + 1,
        "the joiner's join_epoch",
      );
    },
  },
  {
    id: "relay.bootstrap.unknown-invite-refused",
    covers: LINES.bootstrap,
    title: "A join signed by an invite key no dinner recorded is refused",
    async run(world) {
      const url = world.relay(0);
      const [real] = await world.dinner(["a real guest"], [url]);
      const { member, signed } = world.joinFor({
        name: "stranger",
        invite: Signer.random(),
        dinnerHash: real!.dinnerHash,
      });
      refused(
        await world
          .client(url, member.device)
          .append(signed, { unsigned: true }),
        NOT_ADMITTED,
        "not_admitted",
        "join from an unknown invite key",
      );
      check(
        keyOf(await circleOf(world, url), member.identity.key) === undefined,
        "the stranger is not admitted",
      );
    },
  },
  {
    id: "relay.bootstrap.spent-invite-refused",
    covers: LINES.bootstrap,
    title: "A second join with an invite key already spent is refused",
    async run(world) {
      const url = world.relay(0);
      const [invitation] = await world.dinner(["spent invite"], [url]);
      const first = world.joinFor(invitation!);
      accepted(
        await world
          .client(url, first.member.device)
          .append(first.signed, { unsigned: true }),
        "the first join",
      );
      const second = world.joinFor(invitation!);
      refused(
        await world
          .client(url, second.member.device)
          .append(second.signed, { unsigned: true }),
        NOT_ADMITTED,
        ["not_admitted", "fork"],
        "the second join on the spent invite",
      );
      check(
        keyOf(await circleOf(world, url), second.member.identity.key) ===
          undefined,
        "the second joiner is not admitted",
      );
    },
  },
  {
    id: "relay.bootstrap.expired-invite-refused",
    covers: LINES.bootstrap,
    title: "A join after its invite's expires_at is refused",
    async run(world) {
      const url = world.relay(0);
      const [invitation] = await world.dinner(["expired invite"], [url], {
        expired: true,
      });
      const { member, signed } = world.joinFor(invitation!);
      refused(
        await world
          .client(url, member.device)
          .append(signed, { unsigned: true }),
        NOT_ADMITTED,
        "not_admitted",
        "join on an expired invite",
      );
      check(
        keyOf(await circleOf(world, url), member.identity.key) === undefined,
        "the late joiner is not admitted",
      );
    },
  },
  {
    id: "relay.bootstrap.pushed-late-join-accepted",
    covers: LINES.pushedJoin,
    title:
      "A join created before its invite expired is refused unsigned after the expiry and accepted when an admitted device pushes it",
    async run(world) {
      const url = world.relay(0);
      const [pusher] = await world.members(["pusher"], [url]);
      const [invitation] = await world.dinner(["late join"], [url], {
        expired: true,
      });
      const { member, signed } = world.joinFor(
        invitation!,
        new Date(Date.now() - 2 * 3600 * 1000),
      );
      refused(
        await world
          .client(url, member.device)
          .append(signed, { unsigned: true }),
        NOT_ADMITTED,
        "not_admitted",
        "the guest's own late join, unsigned",
      );
      accepted(
        await world.client(url, pusher!.device).append(signed),
        "the same join pushed by an admitted device",
      );
      const view = await circleOf(world, url);
      equal(
        keyOf(view, member.identity.key)?.role,
        "identity",
        "the pushed joiner's identity",
      );
      equal(
        keyOf(view, member.device.key)?.role,
        "device",
        "the pushed joiner's device",
      );
    },
  },
  {
    id: "relay.bootstrap.pushed-join-after-expiry-refused",
    covers: LINES.pushedJoin,
    title:
      "A join created after its invite's expires_at is refused even when an admitted device pushes it",
    async run(world) {
      const url = world.relay(0);
      const [pusher] = await world.members(["pusher after expiry"], [url]);
      const [invitation] = await world.dinner(["created late"], [url], {
        expired: true,
      });
      const { member, signed } = world.joinFor(invitation!);
      refused(
        await world.client(url, pusher!.device).append(signed),
        NOT_ADMITTED,
        "not_admitted",
        "a pushed join created after the expiry",
      );
      check(
        keyOf(await circleOf(world, url), member.identity.key) === undefined,
        "the late joiner is not admitted",
      );
    },
  },
  {
    id: "relay.bootstrap.pushed-join-revoked-pusher-refused",
    covers: LINES.pushedJoin,
    title: "A join pushed by a revoked device is refused",
    async run(world) {
      const url = world.relay(0);
      const [pusher] = await world.members(["revoked pusher"], [url]);
      const spare = await world.addDevice(pusher!, "device", [url]);
      accepted(
        await world
          .client(url, pusher!.device)
          .append(
            await world.revoke(
              pusher!.device,
              pusher!.identity,
              spare.key,
              [spare],
              url,
            ),
          ),
        "revoke of the spare device",
      );
      const [invitation] = await world.dinner(["pushed by revoked"], [url], {
        expired: true,
      });
      const { member, signed } = world.joinFor(
        invitation!,
        new Date(Date.now() - 2 * 3600 * 1000),
      );
      refused(
        await world.client(url, spare).append(signed),
        [401],
        "not_admitted",
        "a join pushed by a revoked device",
      );
      check(
        keyOf(await circleOf(world, url), member.identity.key) === undefined,
        "the joiner is not admitted",
      );
    },
  },
  {
    id: "relay.device.self-authored-accepted",
    covers: LINES.lostDevice,
    title:
      "A device message authored by the new key itself, its identity signature valid, admits the key, which then appends",
    async run(world) {
      const url = world.relay(0);
      const [m] = await world.members(["lost laptop"], [url]);
      const { device, signed } = await world.selfDevice(m!);
      accepted(
        await world.client(url, device).append(signed, { unsigned: true }),
        "the replacement laptop's own device message",
      );
      const state = keyOf(await circleOf(world, url), device.key);
      equal(state?.role, "device", "the replacement key's role");
      equal(state?.identity, m!.identity.key, "the replacement key's identity");
      accepted(
        (
          await world.appendTo(
            [url],
            device,
            await world.summary(device, "from the replacement laptop"),
          )
        )[0]!,
        "an append from the replacement key",
      );
    },
  },
  {
    id: "relay.device.self-authored-bad-signature-refused",
    covers: LINES.lostDevice,
    title:
      "A device message authored by the new key itself, its identity signature made by another key, is refused",
    async run(world) {
      const url = world.relay(0);
      const [m] = await world.members(["stolen identity"], [url]);
      const { device, signed } = await world.selfDevice(m!, Signer.random());
      refused(
        await world.client(url, device).append(signed, { unsigned: true }),
        NOT_ADMITTED,
        ["bad_signature", "not_admitted"],
        "a self-authored device message with a forged identity signature",
      );
      check(
        keyOf(await circleOf(world, url), device.key) === undefined,
        "the forged key is not admitted",
      );
    },
  },
  {
    id: "relay.invite-cancel.spends-invite",
    covers: LINES.inviteCancel,
    title:
      "An invite_cancel by an open invite key is accepted unsigned; a join on that invite afterward is refused and its bootstrap read is 404",
    async run(world) {
      const url = world.relay(0);
      const before = await world.epoch(url);
      const [invitation] = await world.dinner(["cancelled guest"], [url]);
      accepted(
        await world
          .client(url, invitation!.invite)
          .append(world.cancelFor(invitation!), { unsigned: true }),
        "the invite_cancel",
      );
      equal(await world.epoch(url), before, "the epoch after the cancel");
      const { member, signed } = world.joinFor(invitation!);
      refused(
        await world
          .client(url, member.device)
          .append(signed, { unsigned: true }),
        NOT_ADMITTED,
        ["not_admitted", "fork"],
        "the join on the cancelled invite",
      );
      check(
        keyOf(await circleOf(world, url), member.identity.key) === undefined,
        "the joiner on the cancelled invite is not admitted",
      );
      equal(
        (
          await world
            .client(url, invitation!.invite)
            .invite(invitation!.invite.key)
        ).status,
        404,
        "the bootstrap read of the cancelled invite",
      );
    },
  },
  {
    id: "relay.invite-cancel.closed-invites-refused",
    covers: LINES.inviteCancel,
    title: "An invite_cancel by an unknown or a spent invite key is refused",
    async run(world) {
      const url = world.relay(0);
      const [real] = await world.dinner(["a real guest to cancel"], [url]);
      const stranger = {
        name: "stranger",
        invite: Signer.random(),
        dinnerHash: real!.dinnerHash,
      };
      refused(
        await world
          .client(url, stranger.invite)
          .append(world.cancelFor(stranger), { unsigned: true }),
        NOT_ADMITTED,
        "not_admitted",
        "a cancel by an unknown invite key",
      );
      const [joined] = await world.dinner(["joined before the cancel"], [url]);
      const join = world.joinFor(joined!);
      accepted(
        await world
          .client(url, join.member.device)
          .append(join.signed, { unsigned: true }),
        "the join that spends the invite",
      );
      refused(
        await world
          .client(url, joined!.invite)
          .append(world.cancelFor(joined!), { unsigned: true }),
        NOT_ADMITTED,
        ["not_admitted", "fork"],
        "a cancel after the join",
      );
      equal(
        keyOf(await circleOf(world, url), join.member.identity.key)?.role,
        "identity",
        "the member who joined stays admitted",
      );
    },
  },
  {
    id: "relay.bootstrap-read.open-invite",
    covers: LINES.bootstrapRead,
    title:
      "An invite key reads the dinner that lists it, body included, signed by itself",
    async run(world) {
      const url = world.relay(0);
      const [invitation] = await world.dinner(["bootstrap reader"], [url]);
      const result = await world
        .client(url, invitation!.invite)
        .invite(invitation!.invite.key);
      ok(result, "GET /v0/invites/:invite_key");
      const stored = result.body as StoredEnvelope;
      equal(stored.hash, invitation!.dinnerHash, "the dinner's hash");
      equal(
        envelopeHash(stored.envelope),
        invitation!.dinnerHash,
        "the served envelope's own hash",
      );
      check(verifyEnvelope(stored.envelope), "the served dinner verifies");
      const guests =
        (stored.body as { guests?: Array<{ invite_key: string }> } | undefined)
          ?.guests ?? [];
      check(
        guests.some((g) => g.invite_key === invitation!.invite.key),
        "the served body lists the invite key",
      );
    },
  },
  {
    id: "relay.bootstrap-read.closed-invites-unanswered",
    covers: LINES.bootstrapRead,
    title:
      "An unknown, spent or expired invite key reads 404, and any other signer reads 401",
    async run(world) {
      const url = world.relay(0);
      const stranger = Signer.random();
      equal(
        (await world.client(url, stranger).invite(stranger.key)).status,
        404,
        "an unknown invite key",
      );
      const [spent] = await world.dinner(["spent reader"], [url]);
      const join = world.joinFor(spent!);
      accepted(
        await world
          .client(url, join.member.device)
          .append(join.signed, { unsigned: true }),
        "the join that spends the invite",
      );
      equal(
        (await world.client(url, spent!.invite).invite(spent!.invite.key))
          .status,
        404,
        "a spent invite key",
      );
      const [expired] = await world.dinner(["expired reader"], [url], {
        expired: true,
      });
      equal(
        (await world.client(url, expired!.invite).invite(expired!.invite.key))
          .status,
        404,
        "an expired invite key",
      );
      const [open] = await world.dinner(["open invite, wrong signer"], [url]);
      equal(
        (await world.client(url, world.host.device).invite(open!.invite.key))
          .status,
        401,
        "an open invite read by another key",
      );
    },
  },
  {
    id: "relay.epoch.newcomer-reads-from-join",
    covers: LINES.epoch,
    title:
      "A newcomer fetches every circle-state envelope and no content from before their join epoch",
    async run(world) {
      const url = world.relay(0);
      const old = await world.post(world.host.device, "before the newcomer", [
        url,
      ]);
      const [newcomer] = await world.members(["newcomer"], [url]);
      const fresh = await world.post(world.host.device, "after the newcomer", [
        url,
      ]);
      const joinEpoch = keyOf(
        await circleOf(world, url),
        newcomer!.device.key,
      )?.join_epoch;
      check(joinEpoch !== undefined, "the newcomer has a join_epoch");
      const theirs = await world.client(url, newcomer!.device).fetchAll();
      const seen = new Set(theirs.map((s) => s.hash));
      for (const stored of (await hashes(world, url)).values()) {
        if (isCircleState(stored.envelope.kind))
          check(
            seen.has(stored.hash),
            `the newcomer fetches circle-state ${stored.envelope.kind} ${stored.hash}`,
          );
      }
      for (const stored of theirs) {
        if (!isCircleState(stored.envelope.kind)) {
          check(
            stored.envelope.epoch >= joinEpoch,
            `the newcomer is served ${stored.envelope.kind} ${stored.hash} from epoch ${stored.envelope.epoch}, before their join epoch ${joinEpoch}`,
          );
        }
      }
      check(
        !seen.has(envelopeHash(old.envelope)),
        "the newcomer is not served the note written before they joined",
      );
      check(
        seen.has(envelopeHash(fresh.envelope)),
        "the newcomer is served the note written after they joined",
      );
    },
  },
  {
    id: "relay.release-revocation.served-to-newcomer",
    covers: LINES.releaseRevocation,
    title:
      "A release_revocation from an admitted device is accepted whoever signed the release key, served in full to a newcomer, and refused as malformed without a document and a signatures list",
    async run(world) {
      const url = world.relay(0);
      const [poster] = await world.members(
        ["release revocation poster"],
        [url],
      );
      const client = world.client(url, poster!.device);
      const epoch = await world.epoch(url);
      const bare = poster!.device.peek(
        "release_revocation",
        { document: "not a list of signatures", signatures: "none" },
        epoch,
      );
      refused(
        await client.append(bare),
        [422],
        "malformed",
        "a release_revocation whose signatures is not a list",
      );
      const body = releaseRevocationBody(
        Signer.random(),
        `{"revoked_key":"conformance (${world.tag})"}`,
      );
      const revocation = poster!.device.next("release_revocation", body, epoch);
      accepted(
        await client.append(revocation),
        "a release_revocation signed by a key no relay knows",
      );
      const hash = envelopeHash(revocation.envelope);
      const [newcomer] = await world.members(
        ["release revocation newcomer"],
        [url],
      );
      const served = (
        await world.client(url, newcomer!.device).fetchAll()
      ).find((s) => s.hash === hash);
      check(
        served !== undefined,
        "the newcomer is served the release_revocation written before they joined",
      );
      equal(
        jcs(served.body ?? null),
        jcs(body),
        "the release_revocation body the newcomer is served",
      );
    },
  },
  {
    id: "relay.release-recall.served-to-newcomer",
    covers: LINES.releaseRecall,
    title:
      "A release_recall from an admitted device is accepted whoever signed it, served in full to a newcomer, and refused as malformed without a document and a signatures list",
    async run(world) {
      const url = world.relay(0);
      const [poster] = await world.members(["release recall poster"], [url]);
      const client = world.client(url, poster!.device);
      const epoch = await world.epoch(url);
      const bare = poster!.device.peek(
        "release_recall",
        { document: "not a list of signatures", signatures: "none" },
        epoch,
      );
      refused(
        await client.append(bare),
        [422],
        "malformed",
        "a release_recall whose signatures is not a list",
      );
      const body = releaseRecallBody(
        Signer.random(),
        `{"version":"0.0.1","reason":"conformance (${world.tag})"}`,
      );
      const recall = poster!.device.next("release_recall", body, epoch);
      accepted(
        await client.append(recall),
        "a release_recall signed by a key no relay knows",
      );
      const hash = envelopeHash(recall.envelope);
      const [newcomer] = await world.members(
        ["release recall newcomer"],
        [url],
      );
      const served = (
        await world.client(url, newcomer!.device).fetchAll()
      ).find((s) => s.hash === hash);
      check(
        served !== undefined,
        "the newcomer is served the release_recall written before they joined",
      );
      equal(
        jcs(served.body ?? null),
        jcs(body),
        "the release_recall body the newcomer is served",
      );
    },
  },
  {
    id: "relay.relay-release.served-to-newcomer",
    covers: LINES.relayRelease,
    title:
      "A relay_release from an admitted device is accepted whoever signed it, served in full to a newcomer, and refused as malformed without a document and a signatures list",
    async run(world) {
      const url = world.relay(0);
      const [poster] = await world.members(["relay release poster"], [url]);
      const client = world.client(url, poster!.device);
      const epoch = await world.epoch(url);
      const bare = poster!.device.peek(
        "relay_release",
        { document: "not a list of signatures", signatures: "none" },
        epoch,
      );
      refused(
        await client.append(bare),
        [422],
        "malformed",
        "a relay_release whose signatures is not a list",
      );
      const unsigned = poster!.device.peek(
        "relay_release",
        { signatures: [] },
        epoch,
      );
      refused(
        await client.append(unsigned),
        [422],
        "malformed",
        "a relay_release with no document",
      );
      const manifest = `{"format":"digestif-relay-release-v1","version":"0.0.1","notes":"conformance (${world.tag})"}`;
      const body = relayReleaseBody(Signer.random(), manifest);
      const announcement = poster!.device.next("relay_release", body, epoch);
      accepted(
        await client.append(announcement),
        "a relay_release signed by a key no relay knows",
      );
      const hash = envelopeHash(announcement.envelope);
      const [newcomer] = await world.members(["relay release newcomer"], [url]);
      const served = (
        await world.client(url, newcomer!.device).fetchAll()
      ).find((s) => s.hash === hash);
      check(
        served !== undefined,
        "the newcomer is served the relay_release written before they joined",
      );
      equal(
        jcs(served.body ?? null),
        jcs(body),
        "the relay_release body the newcomer is served",
      );
    },
  },
  {
    id: "relay.signer-set.malformed-refused",
    covers: LINES.signerSet,
    title:
      "A signer_set from an admitted device is refused as malformed without a document and a signatures list",
    async run(world) {
      const url = world.relay(0);
      const [poster] = await world.members(["signer set poster"], [url]);
      const client = world.client(url, poster!.device);
      const epoch = await world.epoch(url);
      refused(
        await client.append(
          poster!.device.peek(
            "signer_set",
            { document: "not a list of signatures", signatures: "none" },
            epoch,
          ),
        ),
        [422],
        "malformed",
        "a signer_set whose signatures is not a list",
      );
      refused(
        await client.append(
          poster!.device.peek("signer_set", { signatures: [] }, epoch),
        ),
        [422],
        "malformed",
        "a signer_set with no document",
      );
    },
  },
  {
    id: "relay.signer-set.replay-adopts-nothing",
    covers: LINES.signerSetReplay,
    title:
      "A promotion the signer set adopted, posted again after a removal undid it, seats nobody: the removed admin's key, which revoked a member while seated, revokes nobody after the replay",
    async run(world) {
      const url = world.relay(0);
      const [first, second, third, early, member] = await world.members(
        [
          "replay first admin",
          "replay second admin",
          "replay removed admin",
          "replay early member",
          "replay member",
        ],
        [url],
      );
      const [firstKey, secondKey] = await world.bindAdmins(
        [first!, second!],
        [url],
      );
      const thirdKey = Signer.random();
      const all = [firstKey!, secondKey!, thirdKey];
      const sitting: Array<[Member, Signer]> = [
        [first!, firstKey!],
        [second!, secondKey!],
      ];
      const promotion = world.adminSet([...sitting, [third!, thirdKey]], all);
      try {
        await world.post(world.host.device, "", [url], "signer_set", promotion);
        accepted(
          await world
            .client(url, third!.device)
            .append(
              await world.revoke(third!.device, thirdKey, early!.identity.key, [
                early!.device,
              ]),
            ),
          "the promoted admin's revoke of a member while seated",
        );
        await world.post(
          world.host.device,
          "",
          [url],
          "signer_set",
          world.adminSet(sitting, all),
        );
        accepted(
          await world
            .client(url, third!.device)
            .append(
              third!.device.next(
                "signer_set",
                promotion,
                await world.epoch(url),
              ),
            ),
          "the promotion posted again",
        );
        refused(
          await world
            .client(url, third!.device)
            .append(
              await world.revoke(
                third!.device,
                thirdKey,
                member!.identity.key,
                [member!.device],
              ),
            ),
          NOT_ADMITTED,
          "not_admitted",
          "the removed admin's revoke of a member after the promotion was posted again",
        );
        check(
          !isRevoked(await circleOf(world, url), member!.identity.key),
          "the member is not revoked",
        );
      } finally {
        // Leave the set the release signers, bound, whatever the relay folded, for every later case.
        await world.post(
          world.host.device,
          "",
          [url],
          "signer_set",
          world.adminSet(sitting, all, new Date(Date.now() + 1)),
        );
      }
    },
  },
  {
    id: "relay.signer-set.malformed-adopts-nothing",
    covers: LINES.signerSetMalformed,
    title:
      "A promotion every key signed seats nobody when its signature list holds a malformed entry or its document names an entry without a name: the admin it names revokes nobody",
    async run(world) {
      const url = world.relay(0);
      const [first, second, third, member] = await world.members(
        [
          "malformed first admin",
          "malformed second admin",
          "malformed unseated admin",
          "malformed member",
        ],
        [url],
      );
      const [firstKey, secondKey] = await world.bindAdmins(
        [first!, second!],
        [url],
      );
      const thirdKey = Signer.random();
      const sitting: Array<[Member, Signer]> = [
        [first!, firstKey!],
        [second!, secondKey!],
      ];
      try {
        for (const body of world.malformedAdminSets(
          [...sitting, [third!, thirdKey]],
          [firstKey!, secondKey!, thirdKey],
        )) {
          accepted(
            await world
              .client(url, third!.device)
              .append(
                third!.device.next("signer_set", body, await world.epoch(url)),
              ),
            "a malformed promotion, which a relay stores",
          );
        }
        refused(
          await world
            .client(url, third!.device)
            .append(
              await world.revoke(
                third!.device,
                thirdKey,
                member!.identity.key,
                [member!.device],
              ),
            ),
          NOT_ADMITTED,
          "not_admitted",
          "the revoke of a member by the admin only a malformed promotion names",
        );
        check(
          !isRevoked(await circleOf(world, url), member!.identity.key),
          "the member is not revoked",
        );
      } finally {
        // Leave the set the release signers, bound, whatever the relay folded, for every later case.
        await world.post(
          world.host.device,
          "",
          [url],
          "signer_set",
          world.adminSet(
            sitting,
            [firstKey!, secondKey!, thirdKey],
            new Date(Date.now() + 1),
          ),
        );
      }
    },
  },
  {
    id: "relay.prompt.served-to-newcomer",
    covers: LINES.prompt,
    title:
      "A prompt from an admitted device is accepted, served in full to a newcomer, and refused as malformed without a suggestion and a text",
    async run(world) {
      const url = world.relay(0);
      const [poster] = await world.members(["prompt poster"], [url]);
      const client = world.client(url, poster!.device);
      const epoch = await world.epoch(url);
      refused(
        await client.append(
          poster!.device.peek(
            "prompt",
            { suggestion: "sha256:00", text: 7 },
            epoch,
          ),
        ),
        [422],
        "malformed",
        "a prompt whose text is not a string",
      );
      refused(
        await client.append(
          poster!.device.peek(
            "prompt",
            { text: "Write it. {{always_on_rules}}" },
            epoch,
          ),
        ),
        [422],
        "malformed",
        "a prompt with no suggestion",
      );
      // A relay checks only that the prompt's suggestion is a string, so any item stands in for the
      // suggestion choice, which a node seals to its judges.
      const item = poster!.device.next(
        "item",
        {
          to: "circle",
          item: {
            kind: "question",
            voice: "person",
            title: `Which prompt? (${world.tag})`,
            detail: "",
          },
        },
        epoch,
      );
      accepted(await client.append(item), "the item the prompt adopts");
      const body = {
        suggestion: envelopeHash(item.envelope),
        text: "Write it. {{always_on_rules}}",
        change: `conformance (${world.tag})`,
      };
      const prompt = poster!.device.next("prompt", body, epoch);
      accepted(await client.append(prompt), "a prompt adopting the suggestion");
      const [newcomer] = await world.members(["prompt newcomer"], [url]);
      const served = await world.client(url, newcomer!.device).fetchAll();
      const got = served.find((s) => s.hash === envelopeHash(prompt.envelope));
      check(
        got !== undefined,
        "the newcomer is served the prompt written before they joined",
      );
      equal(
        jcs(got.body ?? null),
        jcs(body),
        "the prompt body the newcomer is served",
      );
    },
  },
  {
    id: "relay.items.served-to-readers",
    covers: LINES.items,
    title:
      "An item, an answer to it and its close are accepted from admitted authors and served with their bodies to another member",
    async run(world) {
      const url = world.relay(0);
      const [asker, reader] = await world.members(
        ["item asker", "item reader"],
        [url],
      );
      const epoch = await world.epoch(url);
      const itemBody = {
        to: "circle",
        item: {
          kind: "question",
          voice: "person",
          title: `Who has run evals on a laptop? (${world.tag})`,
          detail: "",
        },
      };
      const item = asker!.device.next("item", itemBody, epoch);
      accepted(
        await world.client(url, asker!.device).append(item),
        "a circle question",
      );
      const answerBody = {
        item: envelopeHash(item.envelope),
        text: "I have, with a small harness.",
        voice: "agent",
      };
      const answer = reader!.device.next("item_answer", answerBody, epoch);
      accepted(
        await world.client(url, reader!.device).append(answer),
        "an answer from another member",
      );
      const closeBody = {
        item: envelopeHash(item.envelope),
        closed: true,
        answer: envelopeHash(answer.envelope),
        voice: "agent",
      };
      const close = asker!.device.next("item_close", closeBody, epoch);
      accepted(
        await world.client(url, asker!.device).append(close),
        "the asker's close naming the answer",
      );
      const served = await world.client(url, reader!.device).fetchAll();
      const sent: Array<[SignedEnvelope, Json, string]> = [
        [item, itemBody, "item"],
        [answer, answerBody, "item_answer"],
        [close, closeBody, "item_close"],
      ];
      for (const [signed, body, what] of sent) {
        const got = served.find(
          (s) => s.hash === envelopeHash(signed.envelope),
        );
        check(got !== undefined, `the reader is served the ${what}`);
        equal(
          jcs(got.body ?? null),
          jcs(body),
          `the ${what} body the reader is served`,
        );
      }
    },
  },
  {
    id: "relay.deny-list.served-to-phone",
    covers: LINES.denyList,
    title:
      "A deny list from the member's laptop is accepted and served with its sealed body to the member's phone",
    async run(world) {
      const url = world.relay(0);
      const [m] = await world.members(["deny list member"], [url]);
      const phone = await world.addDevice(m!, "device", [url]);
      const body = {
        sealed: {
          alg: "x25519-hkdf-sha256-a256gcm",
          recipients: [
            { key: "x25519:AA", ephemeral: "x25519:AA", wrapped: "AA" },
          ],
          nonce: "AA",
          ciphertext: `conformance-${world.tag}`,
        },
      };
      const list = m!.device.next("deny_list", body, await world.epoch(url));
      accepted(
        await world.client(url, m!.device).append(list),
        "the deny list",
      );
      const served = await world.client(url, phone).fetchAll();
      const got = served.find((s) => s.hash === envelopeHash(list.envelope));
      check(got !== undefined, "the phone is served the deny list");
      equal(
        jcs(got.body ?? null),
        jcs(body),
        "the deny list body the phone is served",
      );
    },
  },
  {
    id: "relay.service-health.served-to-circle",
    covers: LINES.serviceHealth,
    title:
      "A node's service reading is accepted as content and served with its plaintext body to another member",
    async run(world) {
      const url = world.relay(0);
      const [m, other] = await world.members(
        ["service health member", "service health reader"],
        [url],
      );
      const body = {
        read_at: "2027-01-15T00:00:00.000Z",
        release: "0.3.26",
        launcher: { read: true, present: true, missing: [] },
        program: {
          read: true,
          is_launcher: true,
          program: "launcher/Digestif",
          inside_data_dir: true,
        },
        last_exit: {
          read: true,
          reason: null,
          code: "0",
          codesigning: false,
          tag: `conformance-${world.tag}`,
        },
      };
      const reading = m!.device.next(
        "service_health",
        body,
        await world.epoch(url),
      );
      accepted(
        await world.client(url, m!.device).append(reading),
        "the service reading",
      );
      const served = await world.client(url, other!.device).fetchAll();
      const got = served.find((s) => s.hash === envelopeHash(reading.envelope));
      check(got !== undefined, "another member is served the service reading");
      equal(
        jcs(got.body ?? null),
        jcs(body),
        "the service reading body the member is served",
      );
    },
  },
  {
    id: "relay.items.replaced-kinds-refused",
    covers: LINES.items,
    title:
      "An envelope of a kind items replace (question, answer, proposal, ask) is refused as malformed, even from an admitted author",
    async run(world) {
      const url = world.relay(0);
      const [m] = await world.members(["replaced kinds"], [url]);
      const epoch = await world.epoch(url);
      const client = world.client(url, m!.device);
      for (const kind of ["question", "answer", "proposal", "ask"]) {
        // peek, so a refused envelope leaves the member's chain where it was.
        const signed = m!.device.peek(
          kind as Kind,
          { sealed: `conformance ${kind}` },
          epoch,
        );
        refused(await client.append(signed), [422], "malformed", `a ${kind}`);
      }
      accepted(
        await client.append(
          m!.device.next(
            "item",
            namedItemBody([m!.identity.key], "after the refusals"),
            epoch,
          ),
        ),
        "an item from the same member",
      );
    },
  },
  {
    id: "relay.retract.author-retracts",
    covers: LINES.retract,
    title:
      "A retract from the author's identity (another of their devices) drops the target's body and the envelope still verifies",
    async run(world) {
      const url = world.relay(0);
      const [m] = await world.members(["retracting author"], [url]);
      const second = await world.addDevice(m!, "device", [url]);
      const note = await world.post(m!.device, "to be retracted", [url]);
      const target = envelopeHash(note.envelope);
      accepted(
        await world
          .client(url, second)
          .append(
            second.next("retract", retractBody(target), await world.epoch(url)),
          ),
        "the retract",
      );
      const stored = (await hashes(world, url)).get(target);
      check(
        stored !== undefined,
        "the relay still serves the retracted envelope",
      );
      check(
        stored.body === undefined || stored.body === null,
        "the retracted body is dropped",
      );
      check(
        verifyEnvelope(stored.envelope),
        "the tombstone envelope still verifies",
      );
      equal(envelopeHash(stored.envelope), target, "the tombstone's hash");
    },
  },
  {
    id: "relay.retract.other-identity-refused",
    covers: LINES.retract,
    title:
      "A retract naming another identity's envelope is refused and the target keeps its body",
    async run(world) {
      const url = world.relay(0);
      const [author, other] = await world.members(
        ["retract target author", "retract interloper"],
        [url],
      );
      const note = await world.post(author!.device, "not yours to retract", [
        url,
      ]);
      const target = envelopeHash(note.envelope);
      const retract = other!.device.next(
        "retract",
        retractBody(target),
        await world.epoch(url),
      );
      refused(
        await world.client(url, other!.device).append(retract),
        [422],
        "retract_not_author",
        "retract by another identity",
      );
      const stored = (await hashes(world, url)).get(target);
      check(
        stored?.body !== undefined && stored.body !== null,
        "the target keeps its body",
      );
    },
  },
  {
    id: "relay.limits.oversized-refused",
    covers: LINES.limits,
    title:
      "An append over max_envelope_bytes is refused as too_large; one well under it is accepted",
    async run(world) {
      const url = world.relay(0);
      const max = (await circleOf(world, url)).limits.max_envelope_bytes;
      const [m] = await world.members(["oversized"], [url]);
      const client = world.client(url, m!.device);
      const epoch = await world.epoch(url);
      const big = m!.device.peek(
        "summary",
        summaryBody(`oversized (${world.tag})`, "x".repeat(max + 1)),
        epoch,
      );
      check(
        Buffer.byteLength(jcs(big)) > max,
        "the oversized append exceeds the cap",
      );
      refused(
        await client.append(big),
        [413, 422],
        "too_large",
        "the oversized append",
      );
      const fits = m!.device.next(
        "summary",
        summaryBody(`fits (${world.tag})`, "x".repeat(Math.floor(max / 2))),
        epoch,
      );
      accepted(await client.append(fits), "an append at half the cap");
    },
  },
  {
    id: "relay.limits.daily-append-cap",
    covers: LINES.limits,
    title:
      "A device's appends past max_appends_per_device_per_day in one UTC day are refused as rate_limited",
    async run(world) {
      const url = world.relay(0);
      const cap = (await circleOf(world, url)).limits
        .max_appends_per_device_per_day;
      const [m] = await world.members(["daily cap"], [url]);
      const client = world.client(url, m!.device);
      const epoch = await world.epoch(url);
      for (let n = 1; n <= cap; n++) {
        const result = await client.append(
          m!.device.next(
            "summary",
            summaryBody(`cap ${n} (${world.tag})`),
            epoch,
          ),
        );
        if (result.status !== 201) {
          throw new Error(
            `append ${n} of ${cap} answered ${result.status} ${errorCodes(result).join(",")}; the cap is ${cap}`,
          );
        }
      }
      refused(
        await client.append(
          m!.device.next(
            "summary",
            summaryBody(`cap over (${world.tag})`),
            epoch,
          ),
        ),
        [429],
        "rate_limited",
        `append ${cap + 1}`,
      );
    },
  },
];
