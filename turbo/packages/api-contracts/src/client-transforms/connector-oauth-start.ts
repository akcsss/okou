import {
  builtinConnectorOauthStartContract,
  builtinConnectorOpenIdStartContract,
} from "../contracts/connectors";
import type { ClientResponseTransform } from "./types";

// Installed iOS builds bind POST /api/connectors/:connectorSlug/oauth/start and
// /openid/start with nativeAppAuthorization.provider restricted to
// "strava" | "tiktok" | "dropbox" | "spotify". Real iOS calls only ever pass
// nativeAppAuthorization: "ios", so omitting provider: "google" preserves the
// exact iOS contract without affecting iOS behavior. Remove these transforms,
// route mounts, and tests once the enforced iOS App Store floor excludes older
// builds.
function omitGoogleNativeAppAuthorization(body: unknown): unknown {
  const parsed =
    builtinConnectorOauthStartContract.start.responses[200].parse(body);
  if (parsed.nativeAppAuthorization?.provider === "google") {
    const { nativeAppAuthorization: _omitted, ...rest } = parsed;
    return rest;
  }
  return parsed;
}

export const connectorOauthStartIosTransforms: readonly ClientResponseTransform[] =
  [
    {
      client: "ios",
      method: builtinConnectorOauthStartContract.start.method,
      path: builtinConnectorOauthStartContract.start.path,
      status: 200,
      maxVersion: null,
      since: "#57546",
      transform: omitGoogleNativeAppAuthorization,
    },
  ];

export const connectorOpenIdStartIosTransforms: readonly ClientResponseTransform[] =
  [
    {
      client: "ios",
      method: builtinConnectorOpenIdStartContract.start.method,
      path: builtinConnectorOpenIdStartContract.start.path,
      status: 200,
      maxVersion: null,
      since: "#57546",
      transform: omitGoogleNativeAppAuthorization,
    },
  ];
