import { spawn } from "node:child_process";
import { generateKeyPairSync, randomUUID, sign } from "node:crypto";
import { once } from "node:events";
import { createServer as httpServer } from "node:http";
import { createConnection, type AddressInfo, type Server } from "node:net";
import { fileURLToPath } from "node:url";
import { it, expect } from "vitest";

import {
  dialGuestIrohV3,
  dialProcessIrohV3,
  type IrohV3Target,
} from "../v3/local";

import { localChannel } from "../local-channel";

import type { NodeTunnelSession } from "../session";
const binary = fileURLToPath(
  new URL("../../../../../../crates/target/debug/okou-node", import.meta.url),
);
async function listen(server: Server) {
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  return (server.address() as AddressInfo).port;
}
function encode(data: unknown) {
  return Buffer.from(JSON.stringify(data)).toString("base64url");
}

async function exchange(
  session: NodeTunnelSession,
  target: string,
  request: string,
) {
  const stream = await session.openStream(target);
  const writer = stream.writable.getWriter();
  await writer.write(Buffer.from(request));
  await writer.close();
  return new Response(stream.readable).text();
}

it("shares the Run endpoint across publishers and retires only the released sessions", async ({
  onTestFinished,
}) => {
  const runId = randomUUID();
  const { privateKey, publicKey } = generateKeyPairSync("ed25519");
  const sub = "org:user";
  interface Registration {
    nodeId: string;
    irohTransport: IrohV3Target;
    registration: string;
  }
  const registrations: Registration[] = [];
  const api = httpServer((request, response) => {
    if (request.url?.endsWith("/release")) {
      response.end("{}");
      return;
    }
    const chunks: Buffer[] = [];
    request.on("data", (chunk: Buffer) => {
      chunks.push(chunk);
    });
    request.once("end", () => {
      const body: Registration = JSON.parse(Buffer.concat(chunks).toString());
      registrations.push(body);
      response.end(
        JSON.stringify({
          keys: [
            { kid: "test", publicKey: publicKey.export({ format: "jwk" }).x },
          ],
          runId,
          nodeId: body.nodeId,
          subject: sub,
          irohRelays: ["https://127.0.0.1:1"],
          irohRelayToken: "local-test",
        }),
      );
    });
  });
  const port = await listen(api);
  const web = httpServer((_request, response) => {
    response.end("native sandbox");
  });
  const webPort = await listen(web);
  const child = spawn(binary, ["sandbox", runId], {
    env: {
      ...process.env,
      OKOU_TOKEN: "sandbox-test",
      OKOU_API_BACKEND_URL: "http://127.0.0.1:" + port,
    },
  });
  const exit = once(child, "exit");
  onTestFinished(async () => {
    child.stdin.end();
    await exit;
    web.close();
    api.close();
  });
  await once(child.stdout, "data");
  const socket = createConnection("/tmp/okou-node-" + runId + ".sock");
  const channel = localChannel(socket);
  await channel.sendHeader({ ports: [webPort], context: false });
  const ready = await channel.readHeader();
  const target = "tcp://127.0.0.1:" + webPort;
  expect(ready.targets).toEqual([target]);
  const other = createConnection("/tmp/okou-node-" + runId + ".sock");
  const secondChannel = localChannel(other);
  await secondChannel.sendHeader({
    ports: [],
    agentPort: webPort,
    context: false,
  });
  expect((await secondChannel.readHeader()).targets).toEqual(["svc:agent"]);
  expect(registrations).toHaveLength(2);
  const [first, second] = registrations;
  if (!first || !second) throw new Error("Expected both services");
  expect(first.registration).toBe("run");
  expect(second.irohTransport.endpointId).toBe(first.irohTransport.endpointId);
  expect(first.nodeId).not.toBe(second.nodeId);
  const dial = async (
    { nodeId, irohTransport }: Registration,
    service: string,
  ) => {
    const aud = "sandbox:" + runId + ":" + nodeId;
    const iat = Math.floor(Date.now() / 1000);
    const input =
      encode({ alg: "EdDSA", typ: "okou-node-ticket", kid: "test" }) +
      "." +
      encode({
        iss: "okou-api",
        sub,
        aud,
        eid: irohTransport.endpointId,
        scope: [service],
        iat,
        exp: iat + 60,
        jti: randomUUID(),
      });
    const session = await dialProcessIrohV3(binary)({
      target: irohTransport,
      ticket:
        input +
        "." +
        sign(null, Buffer.from(input), privateKey).toString("base64url"),
      expectedNodeId: aud,
      client: { kind: "cli", version: "test" },
      signal: AbortSignal.timeout(10000),
    });
    onTestFinished(() => {
      session.close();
    });
    return session;
  };
  const [session, viewer, agent] = await Promise.all([
    dial(first, target),
    dial(first, target),
    dial(second, "svc:agent"),
  ]);
  await expect(dial(first, "svc:agent")).rejects.toThrow();
  expect(session.welcome).toMatchObject({ kind: "sandbox", version: 3 });
  const request =
    "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
  await expect(exchange(session, target, request)).resolves.toContain(
    "native sandbox",
  );
  await expect(exchange(viewer, target, request)).resolves.toContain(
    "native sandbox",
  );
  socket.destroy();
  await Promise.all([session.closed, viewer.closed]);
  await expect(dial(first, target)).rejects.toThrow();
  await expect(exchange(agent, "svc:agent", request)).resolves.toContain(
    "native sandbox",
  );
  other.destroy();
  await agent.closed;
  expect(child.exitCode).toBeNull();
});

it("returns a safe V3 dial cause to the CLI without echoing private address hints", async () => {
  const runId = randomUUID();
  const child = spawn(binary, ["sandbox", runId], {
    env: { ...process.env, OKOU_TOKEN: "sandbox-test" },
  });
  const exit = once(child, "exit");
  try {
    await once(child.stdout, "data");
    await expect(
      dialGuestIrohV3(runId)({
        client: { kind: "cli", version: "1" },
        expectedNodeId: "node",
        ticket: "private-ticket",
        target: {
          endpointId: Buffer.from(
            generateKeyPairSync("ed25519").publicKey.export({
              type: "spki",
              format: "der",
            }),
          )
            .subarray(-32)
            .toString("hex"),
          relayUrls: ["https://user:secret@relay.example"],
          directAddrs: ["10.0.0.1:4444"],
        },
        signal: new AbortController().signal,
      }),
    ).rejects.toMatchObject({
      code: "invalid_address",
      message: "Invalid relay or direct address",
    });
  } finally {
    child.stdin.end();
    await exit;
  }
});
