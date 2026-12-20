import {
  bigint,
  boolean,
  integer,
  jsonb,
  pgTable,
  primaryKey,
  text,
  timestamp,
  uuid,
} from "drizzle-orm/pg-core";
import type { SandboxIrohTransport } from "@okouai/db/jsonb-contracts/sandbox-node";
import { activeAgentRuns } from "./active-agent-run";

// Draining Guests still send lease renewals. Run registrations leave these
// columns null. Drop them after the last pre-registration Runner exits.
function outgoingGuestColumns() {
  return {
    leaseId: text("pipe_id"),
    expiresAtSeconds: integer("pipe_exp"),
    leaseUntil: timestamp("lease_until"),
  };
}

// One Agent service per Run. Removing the active Run retires all its publications.
export const sandboxNodes = pgTable("sandbox_nodes", {
  runId: uuid("run_id")
    .primaryKey()
    .references(
      () => {
        return activeAgentRuns.runId;
      },
      { onDelete: "cascade" },
    ),
  nodeId: uuid("node_id").notNull(),
  runnerGeneration: bigint("runner_generation", { mode: "number" }).notNull(),
  runnerId: uuid("runner_id").notNull(),
  targets: text("targets").array().notNull(),
  ...outgoingGuestColumns(),
  irohTransport: jsonb("iroh_transport").$type<SandboxIrohTransport>(),
  claimed: boolean("claimed"),
});

// Each loopback port has its own publication, independent of Agent Context.
// nodeId identifies the publisher so a late release cannot remove its successor.
export const sandboxPorts = pgTable(
  "sandbox_ports",
  {
    runId: uuid("run_id")
      .notNull()
      .references(
        () => {
          return activeAgentRuns.runId;
        },
        { onDelete: "cascade" },
      ),
    port: integer("port").notNull(),
    nodeId: uuid("node_id").notNull(),
    runnerGeneration: bigint("runner_generation", { mode: "number" }).notNull(),
    runnerId: uuid("runner_id").notNull(),
    ...outgoingGuestColumns(),
    irohTransport: jsonb("iroh_transport").$type<SandboxIrohTransport>(),
    claimed: boolean("claimed"),
  },
  (table) => {
    return [primaryKey({ columns: [table.runId, table.port] })];
  },
);
