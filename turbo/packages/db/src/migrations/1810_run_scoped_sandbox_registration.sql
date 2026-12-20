ALTER TABLE "sandbox_nodes" ALTER COLUMN "pipe_id" DROP NOT NULL;--> statement-breakpoint
ALTER TABLE "sandbox_nodes" ALTER COLUMN "pipe_exp" DROP NOT NULL;--> statement-breakpoint
ALTER TABLE "sandbox_nodes" ALTER COLUMN "claimed" DROP DEFAULT;--> statement-breakpoint
ALTER TABLE "sandbox_nodes" ALTER COLUMN "claimed" DROP NOT NULL;--> statement-breakpoint
ALTER TABLE "sandbox_nodes" ALTER COLUMN "lease_until" DROP NOT NULL;--> statement-breakpoint
ALTER TABLE "sandbox_ports" ALTER COLUMN "pipe_id" DROP NOT NULL;--> statement-breakpoint
ALTER TABLE "sandbox_ports" ALTER COLUMN "pipe_exp" DROP NOT NULL;--> statement-breakpoint
ALTER TABLE "sandbox_ports" ALTER COLUMN "claimed" DROP NOT NULL;--> statement-breakpoint
ALTER TABLE "sandbox_ports" ALTER COLUMN "lease_until" DROP NOT NULL;