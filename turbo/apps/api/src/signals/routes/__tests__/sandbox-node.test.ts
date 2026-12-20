import { createWebhookCallbackApi } from "./helpers/api-bdd-webhooks";
import {
  setupOkouRelayEnv,
  standardRelayUrls,
  standardRelayUrlsWithWnamHome,
} from "./helpers/iroh-host";
import { generateKeyPairSync, randomUUID, sign } from "node:crypto";
import { describe, expect, it, onTestFinished } from "vitest";

import {
  nodeTunnelContract,
  type IrohSandboxTransport,
} from "@okouai/api-contracts/contracts/node-tunnel";

import { accept, testContext } from "../../../__tests__/test-context";
import { setupApp } from "../../../__tests__/test-helpers";
import { mockOptionalEnv } from "../../../lib/env";
import { now, withMockNowForTest } from "../../../lib/time";

import { nodeTunnelRoutes } from "../node-tunnel";

import { createBddApi, type ApiTestUser } from "./helpers/api-bdd";

import { createRunsApi } from "./helpers/api-bdd-runs";

import { createChatEventsFixture } from "./helpers/chat-events-fixture";

import { createRouteMocks } from "./helpers/route-test";

function orgActor(actor: ApiTestUser) {
  if (!actor.orgId) {
    throw new Error("Expected an organization member");
  }
  return {
    userId: actor.userId,
    orgId: actor.orgId,
    orgRole: actor.orgRole,
  };
}

describe("Sandbox tunnel grants", () => {
  const context = testContext();
  const mocks = createRouteMocks(context);
  const bdd = createBddApi(context);
  const runs = createRunsApi(context);
  const chatFixture = createChatEventsFixture(context);
  const webhooks = createWebhookCallbackApi(context);
  it("issues independent context and port tickets for each active Sandbox publication", async () => {
    const member = bdd.user();
    const identity = orgActor(member);
    bdd.acceptStorageWrites();
    runs.acceptStorageDownloads();
    runs.acceptTelemetryIngest();
    chatFixture.chatCallbacks.disableVapid();
    mockOptionalEnv("OPENROUTER_API_KEY", "bdd-sandbox-v3-key");
    const group = await runs.configureRunnerGroup({ maxConcurrent: 2 });
    await runs.grantProEntitlement(member);
    mocks.clerk.session(identity.userId, identity.orgId);

    const tunnel = setupApp({ context, routes: nodeTunnelRoutes })(
      nodeTunnelContract,
    );

    await chatFixture.sendChatRun(member, {
      prompt: "Sandbox V3 offer",
      model: null,
      computerUseHostId: null,
    });
    const execution = await runs.nextReceivedExecution(group);
    const { runId } = execution;
    const runToken = execution.platformEnvironment.OKOU_TOKEN;
    if (!runToken) {
      throw new Error("Expected OKOU_TOKEN");
    }
    const runHeaders = { authorization: `Bearer ${runToken}` };
    const sessionHeaders = { authorization: "Bearer clerk-session" };
    onTestFinished(async () => {
      await runs.requestCancelRun(member, runId, [200]);
      await webhooks.requestAgentComplete(
        { runId, exitCode: 1, error: "Run cancelled" },
        { authorization: `Bearer ${execution.sandboxToken}` },
        [200],
      );
    });

    setupOkouRelayEnv();

    const nodeId = randomUUID();
    const { publicKey, privateKey } = generateKeyPairSync("ed25519");
    const rawPub = publicKey
      .export({ type: "spki", format: "der" })
      .subarray(-32);
    const endpointId = rawPub.toString("hex");
    const proofTimestamp = Math.floor(now() / 1000);
    const signSandboxTransport = (
      subject: string,
      relayUrls: string[] = ["https://wnam.relay.okou.site"],
    ): IrohSandboxTransport => {
      const endpointProof = sign(
        null,
        Buffer.from(
          `okou-iroh-endpoint-proof-v3\n${subject}\n${endpointId}\n${proofTimestamp}`,
          "utf8",
        ),
        privateKey,
      ).toString("base64url");
      return {
        endpointId,
        endpointProof,
        proofTimestamp,
        relayUrls,
        directAddrs: ["127.0.0.1:41234"],
      };
    };

    // Tampered proof is rejected with 400 INVALID_IROH_TRANSPORT.
    const badProof = await accept(
      tunnel.offerSandbox({
        headers: runHeaders,
        body: {
          nodeId,
          targets: ["svc:agent"],
          irohTransport: signSandboxTransport(`sandbox:${runId}:wrong-node`),
        },
      }),
      [400],
    );
    expect(badProof.body.error.code).toBe("INVALID_IROH_TRANSPORT");

    // Sandbox hints must be HTTPS origins.
    await accept(
      tunnel.offerSandbox({
        headers: runHeaders,
        body: {
          nodeId,
          targets: ["svc:agent"],
          irohTransport: signSandboxTransport(`sandbox:${runId}:${nodeId}`, [
            "https://relay.example.com/?token=unexpected",
          ]),
        },
      }),
      [400],
    );

    // A stale custom origin cannot add a destination to the returned routes.
    const validTransport = signSandboxTransport(`sandbox:${runId}:${nodeId}`, [
      "https://wnam.relay.okou.site",
      "https://old.relay.example.com",
    ]);
    const contextOffer = await accept(
      tunnel.offerSandbox({
        headers: runHeaders,
        body: {
          nodeId,
          targets: ["svc:agent:context"],
          irohTransport: validTransport,
        },
      }),
      [200],
    );

    expect(contextOffer.body.leaseId).toBeDefined();
    const onContextOffer = await accept(
      tunnel.offerSandbox({
        headers: runHeaders,
        body: {
          nodeId,
          targets: ["svc:agent:context"],
          previousLeaseId: contextOffer.body.leaseId,
          irohTransport: validTransport,
        },
      }),
      [200],
    );

    // Rotation invalidates the old lease, even for the same signed endpoint.
    await accept(
      tunnel.offerSandbox({
        headers: runHeaders,
        body: {
          nodeId,
          targets: ["svc:agent:context"],
          previousLeaseId: contextOffer.body.leaseId,
          irohTransport: validTransport,
        },
      }),
      [409],
    );
    expect(onContextOffer.body.irohRelays).toStrictEqual(standardRelayUrls);
    expect(onContextOffer.body.irohRelayToken).toMatch(/^okr1\./u);

    // A Guest still draining from the previous release expects the rotated audience.
    const legacy = await accept(
      tunnel.openAgentContext({ headers: sessionHeaders, body: { runId } }),
      [200],
    );
    expect(legacy.body.v3.target.nodeId).toBe(
      `context:${runId}:${nodeId}:${onContextOffer.body.leaseId}`,
    );
    await accept(
      tunnel.releaseSandbox({ headers: runHeaders, body: { nodeId } }),
      [200],
    );
    const current = randomUUID();
    const publishContext = (id: string) => {
      return tunnel.offerSandbox({
        headers: runHeaders,
        body: {
          registration: "run",
          nodeId: id,
          targets: ["svc:agent:context"],
          irohTransport: signSandboxTransport(`sandbox:${runId}:${id}`),
        },
      });
    };
    const registered = await accept(publishContext(current), [200]);
    expect(registered.body.leaseId).toBeUndefined();
    expect(registered.body.leaseSeconds).toBeUndefined();
    await accept(publishContext(randomUUID()), [409]);
    // A late release by the previous owner must not retire the replacement.
    await accept(
      tunnel.releaseSandbox({ headers: runHeaders, body: { nodeId } }),
      [200],
    );
    const openContext = () => {
      return accept(
        tunnel.openAgentContext({ headers: sessionHeaders, body: { runId } }),
        [200],
      );
    };
    const [onContext, second] = await Promise.all([
      openContext(),
      openContext(),
    ]);
    expect(second.body.authorization.ticket).not.toBe(
      onContext.body.authorization.ticket,
    );
    expect(second.body.v3.target.nodeId).toBe(onContext.body.v3.target.nodeId);
    expect(onContext.body.v3.target).toMatchObject({
      nodeId: `context:${runId}:${current}`,
      endpointId,
      relayUrls: standardRelayUrlsWithWnamHome,
      directAddrs: ["127.0.0.1:41234"],
    });
    expect(onContext.body.v3.target.relayToken).toMatch(/^okr1\./u);
    const onClaims: unknown = JSON.parse(
      Buffer.from(
        onContext.body.authorization.ticket.split(".")[1] ?? "",
        "base64url",
      ).toString("utf8"),
    );
    expect(onClaims).toMatchObject({ eid: endpointId, scope: ["svc:agent"] });

    const later = now() + 120_000;
    const reconnected = await withMockNowForTest(later, openContext);
    expect(reconnected.body.authorization.ticketExp).toBe(
      Math.floor(later / 1000) + 60,
    );
    expect(reconnected.body.v3.target.nodeId).toBe(
      onContext.body.v3.target.nodeId,
    );

    const portNodeId = randomUUID();
    await accept(
      tunnel.offerSandbox({
        headers: runHeaders,
        body: {
          registration: "run",
          nodeId: portNodeId,
          targets: ["tcp://127.0.0.1:8080"],
          irohTransport: signSandboxTransport(`sandbox:${runId}:${portNodeId}`),
        },
      }),
      [200],
    );
    await chatFixture.requestSendEventWithBearer(
      runToken,
      { clientEventId: randomUUID(), prompt: "Peer sandbox V3 caller" },
      [201],
    );
    const peerExec = await runs.nextReceivedExecution(group);
    const peerToken = peerExec.platformEnvironment.OKOU_TOKEN;
    if (!peerToken) {
      throw new Error("Expected peer OKOU_TOKEN");
    }
    onTestFinished(async () => {
      await runs.requestCancelRun(member, peerExec.runId, [200]);
      await webhooks.requestAgentComplete(
        { runId: peerExec.runId, exitCode: 1, error: "Run cancelled" },
        { authorization: `Bearer ${peerExec.sandboxToken}` },
        [200],
      );
    });

    // Releasing an independently owned slot must leave the TCP publication live.
    await accept(
      tunnel.releaseSandbox({ headers: runHeaders, body: { nodeId: current } }),
      [200],
    );
    await accept(
      tunnel.openAgentContext({ headers: sessionHeaders, body: { runId } }),
      [404],
    );
    const onPort = await accept(
      tunnel.openSandboxPort({
        headers: { authorization: `Bearer ${peerToken}` },
        body: { runId, port: 8080 },
      }),
      [200],
    );
    expect(onPort.body.v3.target).toMatchObject({
      nodeId: `sandbox:${runId}:${portNodeId}`,
      endpointId,
      relayUrls: standardRelayUrlsWithWnamHome,
      directAddrs: ["127.0.0.1:41234"],
    });
    expect(onPort.body.v3.target.relayToken).toMatch(/^okr1\./u);
    const portClaims: unknown = JSON.parse(
      Buffer.from(
        onPort.body.authorization.ticket.split(".")[1] ?? "",
        "base64url",
      ).toString("utf8"),
    );
    expect(portClaims).toMatchObject({
      eid: endpointId,
      scope: ["tcp://127.0.0.1:8080"],
    });

    const peerHeaders = { authorization: `Bearer ${peerToken}` };
    const reopened = await accept(
      tunnel.openSandboxPort({
        headers: peerHeaders,
        body: { runId, port: 8080 },
      }),
      [200],
    );
    expect(reopened.body.authorization.ticket).not.toBe(
      onPort.body.authorization.ticket,
    );
    await accept(
      tunnel.openSandboxPort({
        headers: peerHeaders,
        body: { runId, port: 8081 },
      }),
      [404],
    );
    const peerNodeId = randomUUID();
    const publish = () => {
      return tunnel.offerSandbox({
        headers: peerHeaders,
        body: {
          registration: "run",
          nodeId: peerNodeId,
          targets: ["tcp://127.0.0.1:9090"],
          irohTransport: signSandboxTransport(
            `sandbox:${peerExec.runId}:${peerNodeId}`,
          ),
        },
      });
    };
    const claim = () => {
      return tunnel.openSandboxPort({
        headers: runHeaders,
        body: { runId: peerExec.runId, port: 9090 },
      });
    };
    await accept(publish(), [200]);
    await accept(
      tunnel.releaseSandbox({
        headers: peerHeaders,
        body: { nodeId: peerNodeId },
      }),
      [200],
    );
    await accept(claim(), [404]);
    await accept(publish(), [200]);
    const reverse = await accept(claim(), [200]);
    expect(reverse.body.v3.target).toMatchObject({
      nodeId: `sandbox:${peerExec.runId}:${peerNodeId}`,
      endpointId,
    });
  });
});
