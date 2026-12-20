import { randomUUID } from "node:crypto";

import { sandboxNodeSources } from "../services/run-execution-defaults";
import { command } from "ccstate";
import {
  and,
  eq,
  exists,
  gt,
  isNull,
  lte,
  inArray,
  isNotNull,
  ne,
  or,
} from "drizzle-orm";
import { alias } from "drizzle-orm/pg-core";
import { chatEvents } from "@okouai/db/schema/chat-event";
import { nodeTunnelContract } from "@okouai/api-contracts/contracts/node-tunnel";
import { activeAgentRuns as runs } from "@okouai/db/schema/active-agent-run";
import {
  sandboxNodes as nodes,
  sandboxPorts as ports,
} from "@okouai/db/schema/sandbox-node";
import { notFound } from "../../lib/error";
import { now } from "../../lib/time";
import { organizationAuthContext$ } from "../auth/auth-context";
import { authRoute } from "../auth/auth-route";
import { setResHeader$ } from "../context/hono";
import { bodyResultOf } from "../context/request";
import { db$, writeDb$ } from "../external/db";
import type { RouteEntry } from "../route-entry";
import { nodeTicketPublicKeys, signNodeTicket } from "../services/node-ticket";
import {
  resolveIrohRelaySession$,
  verifySandboxIrohTransport,
} from "../services/iroh-transport";

const SANDBOX_TICKET_SECONDS = 60;
const offerBody$ = bodyResultOf(nodeTunnelContract.offerSandbox);
const releaseBody$ = bodyResultOf(nodeTunnelContract.releaseSandbox);
const unavailable = () => {
  return notFound("No matching published Sandbox service");
};
const occupied = {
  status: 409,
  body: {
    error: {
      code: "SANDBOX_NODE_BUSY",
      message: "This service already has a publisher.",
    },
  },
} as const;

function ownedRun(auth: { orgId: string; userId: string }, runId: string) {
  return and(
    eq(runs.runId, runId),
    eq(runs.orgId, auth.orgId),
    eq(runs.userId, auth.userId),
    eq(runs.status, "running"),
    inArray(runs.triggerSource, [...sandboxNodeSources]),
    isNotNull(runs.chatThreadId),
    isNotNull(runs.runnerId),
    isNotNull(runs.runnerHeartbeatGeneration),
  );
}

const invalidSandboxIroh = {
  status: 400,
  body: {
    error: {
      code: "INVALID_IROH_TRANSPORT",
      message: "Invalid iroh sandbox endpoint proof or untrusted relay URL.",
    },
  },
} as const;

const irohRelayUnavailable = {
  status: 503,
  body: {
    error: {
      code: "IROH_RELAY_UNAVAILABLE",
      message:
        "Unable to resolve Okou iroh relays or issue a relay auth token.",
    },
  },
} as const;

type StoredSandboxIroh = NonNullable<
  ReturnType<typeof verifySandboxIrohTransport>
>;

type Principal = { readonly userId: string; readonly orgId: string };

const authorizeSandbox$ = command(
  async (
    { set },
    auth: Principal,
    offer: {
      nodeId: string;
      exp: number | null;
      irohTransport: StoredSandboxIroh | null;
    },
    scope: readonly ["svc:agent"] | readonly [`tcp://127.0.0.1:${number}`],
    signal: AbortSignal,
  ) => {
    const { nodeId, irohTransport: transport } = offer;
    if (!transport) {
      return unavailable();
    }
    const relay = await set(
      resolveIrohRelaySession$,
      {
        userId: auth.userId,
        orgId: auth.orgId,
        targetRelayUrls: transport.relayUrls,
      },
      signal,
    );
    signal.throwIfAborted();
    if (!relay) {
      return irohRelayUnavailable;
    }
    const issuedAt = Math.floor(now() / 1000);
    if (offer.exp !== null && offer.exp <= issuedAt) {
      return unavailable();
    }
    const ticket = signNodeTicket(
      {
        nodeId,
        orgId: auth.orgId,
        userId: auth.userId,
        maxTtlSeconds:
          offer.exp === null
            ? SANDBOX_TICKET_SECONDS
            : Math.min(SANDBOX_TICKET_SECONDS, offer.exp - issuedAt),
        scope,
        endpointId: transport.endpointId,
      },
      issuedAt,
    );
    return {
      status: 200 as const,
      body: {
        authorization: { ...ticket, nodeId },
        v3: {
          target: {
            nodeId,
            endpointId: transport.endpointId,
            relayUrls: [...relay.relayUrls],
            relayToken: relay.relayToken,
            directAddrs: [...transport.directAddrs],
          },
        },
      },
    };
  },
);

function offeredPort(targets: readonly string[]) {
  const tcpTarget =
    targets.length === 1 && targets[0]?.startsWith("tcp://")
      ? targets[0]
      : undefined;
  return tcpTarget ? Number(tcpTarget.split(":").at(-1)) : undefined;
}

// Remove after the pre-registration Guest and rollback images have drained.
function outgoingGuestFields(
  registration: "run" | undefined,
  instant: number,
  agent: boolean,
) {
  if (registration === "run") {
    return {
      leaseId: null,
      expiresAtSeconds: null,
      leaseUntil: null,
      claimed: null,
    };
  }
  return {
    leaseId: randomUUID(),
    expiresAtSeconds: Math.floor(instant / 1000) + 60,
    leaseUntil: new Date(instant + 60_000),
    claimed: agent,
  };
}

function matchesAssignment(
  auth: Principal,
  runId: string,
  owner:
    | { runnerId: string; runnerGeneration: number }
    | typeof nodes
    | typeof ports,
) {
  return and(
    ownedRun(auth, runId),
    eq(runs.runnerId, owner.runnerId),
    eq(runs.runnerHeartbeatGeneration, owner.runnerGeneration),
  );
}

const offer$ = command(async ({ get, set }, signal: AbortSignal) => {
  set(setResHeader$, "Cache-Control", "private, no-store");
  const auth = get(organizationAuthContext$);
  const body = await get(offerBody$);
  signal.throwIfAborted();
  if (!body.ok) {
    return body.response;
  }
  if (auth.tokenType !== "agent" || !auth.runId) {
    return unavailable();
  }
  const {
    nodeId,
    targets,
    registration,
    previousLeaseId: previous,
    irohTransport,
  } = body.data;
  const db = set(writeDb$);
  const runId = auth.runId;
  const instant = now();
  const verified = verifySandboxIrohTransport(
    irohTransport,
    `sandbox:${runId.toLowerCase()}:${nodeId.toLowerCase()}`,
    Math.floor(instant / 1000),
  );
  if (!verified) {
    return invalidSandboxIroh;
  }
  const [assignment] = await db
    .select({
      runnerId: runs.runnerId,
      generation: runs.runnerHeartbeatGeneration,
    })
    .from(runs)
    .where(ownedRun(auth, runId));
  signal.throwIfAborted();
  if (!assignment?.runnerId || assignment.generation === null) {
    return unavailable();
  }
  const tcpPort = offeredPort(targets);
  if (registration && previous) {
    return occupied;
  }
  const session = await set(resolveIrohRelaySession$, auth, signal);
  signal.throwIfAborted();
  if (!session) {
    return irohRelayUnavailable;
  }
  const values = {
    nodeId,
    runnerId: assignment.runnerId,
    runnerGeneration: assignment.generation,
    irohTransport: verified,
    ...outgoingGuestFields(registration, instant, tcpPort === undefined),
  };
  const table = tcpPort === undefined ? nodes : ports;
  // An old assignment may still have a row. Never let a late request for
  // that assignment replace the current publisher.
  const replaceable = and(
    or(
      lte(table.leaseUntil, new Date(instant)),
      ne(table.runnerId, assignment.runnerId),
      ne(table.runnerGeneration, assignment.generation),
    ),
    exists(
      db
        .select({ id: runs.runId })
        .from(runs)
        .where(matchesAssignment(auth, runId, values)),
    ),
  );
  const result = previous
    ? await db
        .update(table)
        .set({ ...values, ...(tcpPort === undefined ? { targets } : {}) })
        .where(
          and(
            eq(table.runId, runId),
            tcpPort === undefined ? undefined : eq(ports.port, tcpPort),
            eq(table.nodeId, nodeId),
            eq(table.leaseId, previous),
            eq(table.runnerId, assignment.runnerId),
            eq(table.runnerGeneration, assignment.generation),
            gt(table.leaseUntil, new Date(instant)),
          ),
        )
    : tcpPort === undefined
      ? await db
          .insert(nodes)
          .values({ ...values, runId, targets })
          .onConflictDoUpdate({
            target: nodes.runId,
            set: { ...values, targets },
            setWhere: replaceable,
          })
      : await db
          .insert(ports)
          .values({ ...values, runId, port: tcpPort })
          .onConflictDoUpdate({
            target: [ports.runId, ports.port],
            set: values,
            setWhere: replaceable,
          });
  signal.throwIfAborted();
  if (!result.rowCount) {
    return occupied;
  }
  return {
    status: 200 as const,
    body: {
      runId,
      nodeId,
      ...(values.leaseId && {
        leaseSeconds: 60,
        leaseId: values.leaseId,
      }),
      keys: nodeTicketPublicKeys(),
      subject: auth.orgId + ":" + auth.userId,
      irohRelays: [...session.relayUrls],
      irohRelayToken: session.relayToken,
    },
  };
});

const release$ = command(async ({ get, set }, signal: AbortSignal) => {
  const auth = get(organizationAuthContext$);
  const body = await get(releaseBody$);
  signal.throwIfAborted();
  if (!body.ok) {
    return body.response;
  }
  if (auth.tokenType !== "agent" || !auth.runId) {
    return unavailable();
  }
  const db = set(writeDb$);
  await db
    .delete(ports)
    .where(
      and(eq(ports.runId, auth.runId), eq(ports.nodeId, body.data.nodeId)),
    );
  signal.throwIfAborted();
  await db
    .delete(nodes)
    .where(
      and(eq(nodes.runId, auth.runId), eq(nodes.nodeId, body.data.nodeId)),
    );
  signal.throwIfAborted();
  return { status: 200 as const, body: { ok: true as const } };
});

const portBody$ = bodyResultOf(nodeTunnelContract.openSandboxPort);
const openPort$ = command(async ({ get, set }, signal: AbortSignal) => {
  set(setResHeader$, "Cache-Control", "private, no-store");
  const auth = get(organizationAuthContext$);
  const body = await get(portBody$);
  signal.throwIfAborted();
  if (!body.ok) {
    return body.response;
  }
  const { port } = body.data;
  // PostgreSQL treats UUIDs case-insensitively. Match the Guest's canonical audience.
  const runId = body.data.runId.toLowerCase();
  if (
    auth.tokenType !== "agent" ||
    !auth.runId ||
    auth.runId.toLowerCase() === runId
  ) {
    return unavailable();
  }
  signal.throwIfAborted();
  const db = get(db$);
  const instant = now();
  const [offer] = await db
    .select({
      nodeId: ports.nodeId,
      exp: ports.expiresAtSeconds,
      irohTransport: ports.irohTransport,
    })
    .from(ports)
    .where(
      and(
        isNotNull(ports.irohTransport),
        eq(ports.runId, runId),
        eq(ports.port, port),
        or(isNull(ports.leaseUntil), gt(ports.leaseUntil, new Date(instant))),
        exists(
          db
            .select({ id: runs.runId })
            .from(runs)
            .where(ownedRun(auth, auth.runId)),
        ),
        exists(
          db
            .select({ id: runs.runId })
            .from(runs)
            .where(matchesAssignment(auth, runId, ports)),
        ),
      ),
    );
  signal.throwIfAborted();
  if (!offer) {
    return unavailable();
  }
  const nodeId = `sandbox:${runId}:${offer.nodeId}`;
  return set(
    authorizeSandbox$,
    auth,
    { ...offer, nodeId },
    [`tcp://127.0.0.1:${port}`],
    signal,
  );
});

const contextBody$ = bodyResultOf(nodeTunnelContract.openAgentContext);
const openContext$ = command(async ({ get, set }, signal: AbortSignal) => {
  set(setResHeader$, "Cache-Control", "private, no-store");
  const auth = get(organizationAuthContext$);
  const body = await get(contextBody$);
  signal.throwIfAborted();
  if (!body.ok) {
    return body.response;
  }
  const runId = body.data.runId.toLowerCase();
  const peer = auth.tokenType === "agent";
  if (peer && (!auth.runId || auth.runId.toLowerCase() === runId)) {
    return unavailable();
  }
  signal.throwIfAborted();
  const db = get(db$);
  const instant = now();
  const input = alias(chatEvents, "queued_input");
  // An agent-initiated Run inherits eligibility from the original queued
  // prompt. Background parents can send chat messages but cannot grant it.
  const inherited = exists(
    db
      .select({ id: chatEvents.id })
      .from(chatEvents)
      .innerJoin(input, eq(input.id, chatEvents.revokesEventId))
      .where(
        and(eq(chatEvents.id, runs.runId), eq(input.sourceNodeAccess, true)),
      ),
  );
  const source = peer
    ? exists(
        db
          .select({ id: runs.runId })
          .from(runs)
          .where(
            and(
              ownedRun(auth, auth.runId),
              or(ne(runs.triggerSource, "agent"), inherited),
            ),
          ),
      )
    : undefined;
  const [offer] = await db
    .select({
      nodeId: nodes.nodeId,
      leaseId: nodes.leaseId,
      exp: nodes.expiresAtSeconds,
      targets: nodes.targets,
      irohTransport: nodes.irohTransport,
    })
    .from(nodes)
    .where(
      and(
        isNotNull(nodes.irohTransport),
        eq(nodes.runId, runId),
        source,
        or(
          eq(nodes.targets, ["svc:agent:context"]),
          peer ? eq(nodes.targets, ["svc:agent"]) : undefined,
        ),
        or(isNull(nodes.leaseUntil), gt(nodes.leaseUntil, new Date(instant))),
        exists(
          db
            .select({ id: runs.runId })
            .from(runs)
            .where(matchesAssignment(auth, runId, nodes)),
        ),
      ),
    );
  signal.throwIfAborted();
  if (!offer) {
    return unavailable();
  }
  const nodeId =
    offer.targets[0] === "svc:agent:context"
      ? `context:${runId}:${offer.nodeId}${offer.leaseId ? ":" + offer.leaseId : ""}`
      : `sandbox:${runId}:${offer.nodeId}`;
  return set(
    authorizeSandbox$,
    auth,
    { ...offer, nodeId },
    ["svc:agent"],
    signal,
  );
});

const hostAuth = {
  requireOrganization: true,
  accept: ["agent"],
  requiredCapability: "sandbox-node:publish",
} as const;
export const sandboxNodeRoutes: readonly RouteEntry[] = [
  {
    route: nodeTunnelContract.openSandboxPort,
    handler: authRoute(hostAuth, openPort$),
  },
  {
    route: nodeTunnelContract.openAgentContext,
    handler: authRoute(
      {
        requireOrganization: true,
        missingOrganizationStatus: 401,
        accept: ["session", "agent"],
        requiredCapability: "chat-event:write",
      },
      openContext$,
    ),
  },
  {
    route: nodeTunnelContract.offerSandbox,
    handler: authRoute(hostAuth, offer$),
  },
  {
    route: nodeTunnelContract.releaseSandbox,
    handler: authRoute(hostAuth, release$),
  },
];
