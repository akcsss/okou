import {
  type NodeTunnelService,
  NODE_ANDROID_CAPABILITY,
  NODE_SERVICE_CAPABILITY,
  NODE_TUNNEL_V3_CAPABILITY,
  NODE_V3_PRESENCE,
} from "@okouai/api-contracts/contracts/node-tunnel";
import { androidVersionSchema } from "@okouai/api-contracts/validators/android-version";
import type { ComputerUsePermissions } from "@okouai/db/jsonb-contracts/computer-use-host";
import { computerUseHosts } from "@okouai/db/runtime/computer-use-host";
import { sql } from "drizzle-orm";

const androidProfile = Object.freeze([
  NODE_ANDROID_CAPABILITY,
  NODE_TUNNEL_V3_CAPABILITY,
  NODE_V3_PRESENCE,
  NODE_SERVICE_CAPABILITY,
]);

const readFiles = "node.android.fs.read.v1";
const createFiles = "node.android.fs.create.v1";
const tcp = "node.android.tcp.v1";
const allowedCapabilities = Object.freeze([
  ...androidProfile,
  readFiles,
  createFiles,
  tcp,
]);

// The Android handler checks the selected tree and read/create rights per request.
export function androidServices(capabilities: readonly string[]) {
  const services: AndroidGrant["service"][] = [];
  if (capabilities.includes(readFiles) || capabilities.includes(createFiles)) {
    services.push("fs");
  }
  if (capabilities.includes(tcp)) {
    services.push("forward");
  }
  return services;
}

export interface AndroidGrant {
  readonly service: "fs" | "forward";
  readonly runId: string;
}

export function requestedAndroidGrant(
  host: { userId: string; supportedCapabilities: readonly string[] },
  request: {
    userId: string;
    runId?: string | null;
    operations?: readonly NodeTunnelService[];
  },
): AndroidGrant | undefined {
  if (
    !request.runId ||
    host.userId !== request.userId ||
    request.operations?.length !== 1
  ) {
    return undefined;
  }
  // Mapping to computer grants loses the distinction between svc:meta and
  // svc:fs and drops browser operations. Check the raw operation instead.
  const [operation] = request.operations;
  const service =
    operation === "svc:fs" ? "fs" : operation === "tcp" ? "forward" : undefined;
  if (
    !service ||
    !androidServices(host.supportedCapabilities).includes(service)
  ) {
    return undefined;
  }
  return { service, runId: request.runId };
}

export function validAndroidHost(params: {
  readonly supportedCapabilities: readonly string[];
  readonly appVersion: string;
  readonly permissions: ComputerUsePermissions;
}) {
  const { supportedCapabilities, permissions } = params;
  return (
    androidVersionSchema.safeParse(params.appVersion).success &&
    supportedCapabilities.every((capability) => {
      return allowedCapabilities.includes(capability);
    }) &&
    androidProfile.every((capability) => {
      return supportedCapabilities.includes(capability);
    }) &&
    !permissions.accessibility &&
    !permissions.screenRecording &&
    permissions.automation?.chrome.status !== "granted" &&
    permissions.automation?.safari.status !== "granted"
  );
}

export function androidHostCondition() {
  return sql`${computerUseHosts.supportedCapabilities} @> jsonb_build_array(${NODE_ANDROID_CAPABILITY}::text)`;
}
