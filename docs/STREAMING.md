# OJS gRPC Streaming Guide

## Overview

OJS defines two **optional** server-streaming RPCs that provide real-time job delivery and lifecycle event monitoring over gRPC:

| RPC | Direction | Purpose |
|-----|-----------|---------|
| `StreamJobs` | Server → Client | Push jobs to workers as they become available |
| `StreamEvents` | Server → Client | Deliver lifecycle events for monitoring/observability |

Both RPCs use **server-side streaming**: the client sends a single request and the server pushes messages over the stream as they become available. These RPCs are marked as OPTIONAL in the conformance specification — implementations MAY support them at any conformance level (0–4).

---

## StreamJobs

### Semantics

`StreamJobs` is a high-throughput alternative to polling via the unary `Fetch` RPC. Instead of the client repeatedly calling `Fetch`, the server pushes `Job` messages to the client as they become available in the subscribed queues.

```protobuf
rpc StreamJobs(StreamJobsRequest) returns (stream Job);
```

### Flow Control

1. **Concurrency limit:** The client specifies `max_concurrent` in `StreamJobsRequest`. The server MUST NOT push more jobs than this limit minus the number of currently unacknowledged jobs.

2. **ACK/NACK via unary RPCs:** Each job delivered on the stream MUST be acknowledged via a separate `Ack` or `Nack` unary RPC call. The stream itself does not carry acknowledgments.

3. **Backpressure mechanism:**
   - The server tracks the number of in-flight (unacknowledged) jobs per stream.
   - When `in_flight == max_concurrent`, the server stops pushing new jobs until an `Ack` or `Nack` is received.
   - If the client stops reading from the stream (gRPC flow control), the server SHOULD buffer up to a reasonable limit and then stop fetching from the backend.

4. **Queue priority:** Jobs are dispatched from queues in the order specified in `StreamJobsRequest.queues` (left-to-right priority). The first queue with available work is serviced first.

### Reconnection Behavior

Streams are inherently ephemeral. Clients MUST handle disconnections gracefully:

1. **On stream termination (server-initiated or network):**
   - Any jobs that were delivered but not yet ACKed are **NOT** automatically failed.
   - Those jobs will be reclaimed by the backend after their `visibility_timeout` expires.
   - The client SHOULD finish processing any in-progress jobs and ACK/NACK them via unary RPCs (which use a separate connection).

2. **Reconnection strategy:**
   - Use exponential backoff: start at 100ms, double each attempt, cap at 30s.
   - Add jitter (±25%) to prevent thundering herd on server restarts.
   - Reset the backoff timer after a successful stream that delivers at least one job.

3. **Idempotency:** The same job MAY be delivered again on a new stream if the previous delivery was not ACKed before the visibility timeout expired. Handlers MUST be idempotent or use the unique job extension for deduplication.

### Message Ordering

- **Within a single queue:** Jobs are delivered in priority order (highest priority first), then FIFO within the same priority level.
- **Across queues:** No total ordering guarantee. The server interleaves jobs from multiple queues based on availability and queue priority (left-to-right).
- **Ordering is best-effort:** Due to concurrent delivery and varying processing times, the order in which jobs are ACKed may differ from delivery order.

### Error Codes

| gRPC Status Code | When Sent | Client Action |
|-----------------|-----------|---------------|
| `OK` | Normal stream termination (server shutting down gracefully) | Reconnect with backoff |
| `UNAVAILABLE` | Server overloaded or temporarily unreachable | Reconnect with backoff |
| `CANCELLED` | Client cancelled the stream | Intentional; no reconnect needed |
| `DEADLINE_EXCEEDED` | Stream-level deadline exceeded | Reconnect with new deadline |
| `RESOURCE_EXHAUSTED` | Too many concurrent streams from this client | Back off; reduce concurrency |
| `INVALID_ARGUMENT` | Bad request (empty queues, invalid max_concurrent) | Fix request; do not retry |
| `UNAUTHENTICATED` | Missing or invalid credentials | Re-authenticate before retry |
| `PERMISSION_DENIED` | Client not authorized for requested queues | Do not retry; check permissions |
| `UNIMPLEMENTED` | Server does not support StreamJobs | Fall back to polling via Fetch |
| `INTERNAL` | Unexpected server error | Reconnect with backoff; alert |

### Keepalive / Heartbeat

- The server SHOULD send a **keepalive job** (a `Job` message with `type: "stream.keepalive"` and empty args) every **30 seconds** on idle streams where no real jobs are available.
- Clients MUST recognize keepalive messages and NOT process them as real jobs. Filter by checking `job.type == "stream.keepalive"`.
- If the client does not receive any message (including keepalives) for **90 seconds**, it SHOULD assume the stream is dead and reconnect.
- gRPC-level keepalive pings (`GRPC_ARG_KEEPALIVE_TIME_MS`) are orthogonal and SHOULD also be configured (recommended: 30s).

---

## StreamEvents

### Semantics

`StreamEvents` delivers real-time lifecycle events for monitoring, dashboards, and observability tooling. It is a read-only stream that does not affect job processing.

```protobuf
rpc StreamEvents(StreamEventsRequest) returns (stream Event);
```

### Delivery Guarantees

- **Best-effort delivery:** Events MAY be dropped under extreme load. This stream is designed for observability, not for reliable event sourcing.
- **No replay:** If the client disconnects and reconnects, events emitted during the disconnection are lost. There is no offset or cursor mechanism.
- **No deduplication:** The same event MAY be delivered more than once in rare cases (e.g., during server failover).

### Filtering

`StreamEventsRequest` supports optional filters:

- **`event_types`**: Array of event type strings (e.g., `["job.completed", "job.failed"]`). Empty = all events.
- **`queues`**: Only events for jobs in these queues.
- **`job_types`**: Only events for these job types.

Filters are applied server-side to minimize network traffic.

### Flow Control and Backpressure

1. **Server-side buffering:** The server buffers events when the client is slow to consume. Recommended buffer size: 1000 events.
2. **Overflow behavior:** When the buffer is full, the server SHOULD drop the oldest events (not the newest) and increment a dropped-events counter.
3. **No acknowledgment required:** Events are fire-and-forget. The client does not need to acknowledge receipt.

### Reconnection Behavior

1. **On disconnection:** The client loses any buffered events. No replay is available.
2. **Reconnection strategy:** Same as StreamJobs — exponential backoff with jitter.
3. **Resumption:** The client simply opens a new stream. There is no "resume from" mechanism.

### Error Codes

| gRPC Status Code | When Sent | Client Action |
|-----------------|-----------|---------------|
| `OK` | Normal stream termination | Reconnect if monitoring is needed |
| `UNAVAILABLE` | Server overloaded | Reconnect with backoff |
| `CANCELLED` | Client cancelled | Intentional; no reconnect |
| `INVALID_ARGUMENT` | Bad filter parameters | Fix request |
| `UNAUTHENTICATED` | Missing credentials | Re-authenticate |
| `UNIMPLEMENTED` | Server does not support StreamEvents | Use polling or webhooks instead |
| `INTERNAL` | Unexpected server error | Reconnect with backoff |

### Keepalive

- The server SHOULD send a keepalive event (type `"stream.keepalive"`) every **30 seconds** on idle streams.
- Clients SHOULD filter out keepalive events before processing.
- Keepalive timeout: if no message received for **90 seconds**, assume stream is dead.

---

## Client Implementation Patterns

### Go Client Example

```go
package main

import (
	"context"
	"log"
	"math"
	"math/rand"
	"time"

	ojsv1 "github.com/openjobspec/ojs-proto/gen/go/ojs/v1"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

func streamJobs(ctx context.Context, client ojsv1.OJSServiceClient) {
	const (
		maxBackoff     = 30 * time.Second
		initialBackoff = 100 * time.Millisecond
		keepaliveType  = "stream.keepalive"
	)
	backoff := initialBackoff

	for {
		select {
		case <-ctx.Done():
			return
		default:
		}

		stream, err := client.StreamJobs(ctx, &ojsv1.StreamJobsRequest{
			Queues:        []string{"critical", "default"},
			MaxConcurrent: 10,
		})
		if err != nil {
			st, ok := status.FromError(err)
			if ok && st.Code() == codes.Unimplemented {
				log.Println("StreamJobs not supported; falling back to polling")
				return
			}
			log.Printf("StreamJobs connection failed: %v; retrying in %v", err, backoff)
			sleep(ctx, backoff)
			backoff = nextBackoff(backoff, maxBackoff)
			continue
		}

		// Reset backoff on successful connection
		backoff = initialBackoff
		log.Println("StreamJobs connected")

		for {
			job, err := stream.Recv()
			if err != nil {
				log.Printf("StreamJobs stream ended: %v", err)
				break // Reconnect
			}

			// Skip keepalive messages
			if job.GetType() == keepaliveType {
				continue
			}

			// Process job in a goroutine
			go processJob(ctx, client, job)
		}
	}
}

func processJob(ctx context.Context, client ojsv1.OJSServiceClient, job *ojsv1.Job) {
	// ... execute job handler ...

	// ACK on success
	_, err := client.Ack(ctx, &ojsv1.AckRequest{
		JobId: job.GetId(),
	})
	if err != nil {
		log.Printf("Failed to ACK job %s: %v", job.GetId(), err)
	}
}

func nextBackoff(current, max time.Duration) time.Duration {
	next := time.Duration(float64(current) * 2)
	if next > max {
		next = max
	}
	// Add ±25% jitter
	jitter := float64(next) * (0.75 + rand.Float64()*0.5)
	return time.Duration(jitter)
}

func sleep(ctx context.Context, d time.Duration) {
	select {
	case <-ctx.Done():
	case <-time.After(d):
	}
}
```

### TypeScript Client Example

```typescript
import { OJSServiceClient } from "./generated/ojs/v1/service_grpc_pb";
import { StreamJobsRequest, AckRequest } from "./generated/ojs/v1/service_pb";
import { Job } from "./generated/ojs/v1/job_pb";
import * as grpc from "@grpc/grpc-js";

const KEEPALIVE_TYPE = "stream.keepalive";
const MAX_BACKOFF_MS = 30_000;
const INITIAL_BACKOFF_MS = 100;

class OJSStreamWorker {
  private client: OJSServiceClient;
  private backoffMs = INITIAL_BACKOFF_MS;
  private running = true;

  constructor(address: string) {
    this.client = new OJSServiceClient(
      address,
      grpc.credentials.createInsecure()
    );
  }

  async start(queues: string[], maxConcurrent: number): Promise<void> {
    while (this.running) {
      try {
        await this.connectStream(queues, maxConcurrent);
      } catch (err: any) {
        if (err.code === grpc.status.UNIMPLEMENTED) {
          console.log("StreamJobs not supported; falling back to polling");
          return;
        }
        console.error(
          `Stream error: ${err.message}; reconnecting in ${this.backoffMs}ms`
        );
        await this.sleep(this.backoffMs);
        this.backoffMs = this.nextBackoff();
      }
    }
  }

  private connectStream(
    queues: string[],
    maxConcurrent: number
  ): Promise<void> {
    return new Promise((resolve, reject) => {
      const request = new StreamJobsRequest();
      request.setQueuesList(queues);
      request.setMaxConcurrent(maxConcurrent);

      const stream = this.client.streamJobs(request);

      // Reset backoff on successful connection
      this.backoffMs = INITIAL_BACKOFF_MS;

      stream.on("data", (job: Job) => {
        if (job.getType() === KEEPALIVE_TYPE) return;
        this.processJob(job).catch((err) =>
          console.error(`Job processing error: ${err.message}`)
        );
      });

      stream.on("error", (err: grpc.ServiceError) => reject(err));
      stream.on("end", () => resolve());
    });
  }

  private async processJob(job: Job): Promise<void> {
    try {
      // ... execute job handler ...

      // ACK on success
      const ackReq = new AckRequest();
      ackReq.setJobId(job.getId());
      await new Promise<void>((resolve, reject) => {
        this.client.ack(ackReq, (err) => (err ? reject(err) : resolve()));
      });
    } catch (err) {
      // NACK on failure (omitted for brevity)
      throw err;
    }
  }

  private nextBackoff(): number {
    const next = Math.min(this.backoffMs * 2, MAX_BACKOFF_MS);
    const jitter = next * (0.75 + Math.random() * 0.5);
    return Math.floor(jitter);
  }

  private sleep(ms: number): Promise<void> {
    return new Promise((resolve) => setTimeout(resolve, ms));
  }

  stop(): void {
    this.running = false;
  }
}

// Usage
const worker = new OJSStreamWorker("localhost:50051");
worker.start(["critical", "default"], 10);
```

---

## Error Handling Matrix

### StreamJobs Error Handling

| Scenario | gRPC Code | Server Behavior | Client Behavior |
|----------|-----------|-----------------|-----------------|
| No jobs available | — | Send keepalive every 30s | Wait; process keepalives |
| Job available | — | Push `Job` message | Process job; ACK/NACK via unary |
| Worker ACKs job | — | Decrement in-flight counter | Continue processing |
| Worker NACKs job | — | Evaluate retry policy; decrement counter | Continue processing |
| `max_concurrent` reached | — | Stop pushing; wait for ACK/NACK | Continue processing active jobs |
| Visibility timeout expires | — | Reclaim job; make available again | Job may be re-delivered |
| Server shutting down | `OK` | Close stream gracefully | Finish active jobs; reconnect |
| Server overloaded | `UNAVAILABLE` | Close stream | Reconnect with backoff |
| Network partition | `UNAVAILABLE` | — | Detect via keepalive timeout; reconnect |
| Invalid request | `INVALID_ARGUMENT` | Reject immediately | Fix request; do not retry |
| Auth failure | `UNAUTHENTICATED` | Reject immediately | Re-authenticate; retry once |
| Feature not supported | `UNIMPLEMENTED` | Reject immediately | Fall back to polling via `Fetch` |

### StreamEvents Error Handling

| Scenario | gRPC Code | Server Behavior | Client Behavior |
|----------|-----------|-----------------|-----------------|
| Events flowing | — | Push `Event` messages | Process events |
| No events (idle) | — | Send keepalive every 30s | Wait; filter keepalives |
| Buffer overflow | — | Drop oldest events | Accept data loss (best-effort) |
| Server shutting down | `OK` | Close stream | Reconnect if monitoring needed |
| Network partition | `UNAVAILABLE` | — | Reconnect; accept event gap |
| Invalid filter | `INVALID_ARGUMENT` | Reject immediately | Fix filter parameters |
| Feature not supported | `UNIMPLEMENTED` | Reject immediately | Use webhooks or polling |

---

## Backpressure Strategies for Implementers

### Server-Side (Backend Implementers)

1. **Token bucket for StreamJobs:**
   - Maintain a per-stream counter: `tokens = max_concurrent - in_flight`.
   - Only fetch from the backend when `tokens > 0`.
   - Increment `in_flight` on push; decrement on ACK/NACK.

2. **Bounded buffer for StreamEvents:**
   - Use a ring buffer (recommended: 1000 events).
   - When full, overwrite the oldest entry.
   - Track `dropped_count` for observability.

3. **gRPC flow control:**
   - Respect the gRPC transport-level flow control window.
   - If `stream.Send()` blocks, stop fetching from the backend.
   - Use `grpc.MaxSendMsgSize` to limit individual message sizes.

### Client-Side (SDK Implementers)

1. **Bounded processing pool:**
   - Limit concurrent job processing goroutines/threads to `max_concurrent`.
   - If all processing slots are full, the gRPC client will naturally apply backpressure by not reading from the stream.

2. **Graceful shutdown:**
   - On shutdown signal, stop reading from the stream.
   - Wait for all in-progress jobs to complete.
   - ACK/NACK all in-progress jobs before closing.
   - The server will reclaim any unacknowledged jobs after visibility timeout.

3. **Health monitoring:**
   - Track time since last message received.
   - If > 90s, assume stream is dead and reconnect.
   - Expose stream health as a metric for dashboards.

---

## Configuration Recommendations

### Server Configuration

| Parameter | Recommended Value | Description |
|-----------|------------------|-------------|
| Keepalive interval | 30s | Time between keepalive messages on idle streams |
| Keepalive timeout | 90s | Client-side detection threshold |
| Max concurrent streams per connection | 100 | gRPC `MAX_CONCURRENT_STREAMS` |
| Event buffer size | 1000 | Ring buffer for StreamEvents |
| Max message size | 4 MB | `grpc.MaxSendMsgSize` |

### Client Configuration

| Parameter | Recommended Value | Description |
|-----------|------------------|-------------|
| Initial reconnect backoff | 100ms | First retry delay |
| Max reconnect backoff | 30s | Cap on exponential backoff |
| Jitter factor | ±25% | Randomization to prevent thundering herd |
| Keepalive timeout | 90s | Assume dead if no message for this long |
| gRPC keepalive time | 30s | `GRPC_ARG_KEEPALIVE_TIME_MS` |
| gRPC keepalive timeout | 10s | `GRPC_ARG_KEEPALIVE_TIMEOUT_MS` |
