# ADR-0039: Tracing with stock OpenTelemetry, and what it needed on top

- **Status:** Accepted
- **Date:** 2026-12-27
- **Design reference:** DESIGN.md §15, §13.5, §14.6
- **Relates to:** ADR-0026

## Context

§15 specifies traces through the stock OpenTelemetry gems, off unless an OTLP endpoint is set, and
says what a span may hold. The gems' defaults do not meet that on their own. Observed by running
them against this app:

- `record_exception` stores the exception's message, and the whole message again inside the
  stacktrace. A row Postgres refuses is quoted in that message, `customer_phone` included. The Redis
  instrumentation also copies an error's message into the span's status.
- Every query outside a request starts a trace of its own. Sidekiq polls Redis about once a second
  and ActionCable talks to it all shift, so real traces drown.
- Nothing puts the trace id on a log line.

## Decision

**One initializer, `config/initializers/opentelemetry.rb`, holds all of it.**

- **The gems are `require: false`** and loaded only when the endpoint is set. "Off" means not in the
  process, which a spec checks.
- **`record_exception` and `status=` are overridden on the SDK's span** to keep the class and the
  backtrace and drop every message. At the span rather than in an exporter, so the message is never
  held, whichever exporter runs.
- **A trace may start only at a request or a job.** A sampler drops roots that would be a client or
  internal span. Everything under a request or a job is kept.
- **The trace id is a second log tag**, `[trace_id=…]`, after the request id, and a key in Sidekiq's
  job context, so it is on the `done` line.
- **Action Pack, pg, redis and sidekiq only.** The `rails` umbrella gem adds Active Record, Active
  Job, Action View and others: more spans per request that say what these four already say.

## Alternatives considered

- **Clean messages up with a pattern** (redact what looks like a phone number). Rejected: it has to
  recognise every way a value can be quoted, and fails silently when it does not.
- **Strip messages in a wrapping exporter.** Rejected: it has to be remembered for every exporter.
- **`trace_root_spans: false` on Redis.** Only the Redis instrumentation has such an option; pg does
  not, and the sampler covers both.

## Consequences

- A trace says that a request failed with `PG::CheckViolation` and where, not what the message was.
- Two methods of the SDK are overridden, so an upgrade that renames them would bring messages back.
  `spec/config/tracing_spec.rb` refuses a real row in a real Postgres and fails if that happens.
- An unreachable backend costs the shop nothing but a warning in the log: spans are sent from a
  background thread and dropped when its queue is full.
- **This does not clean the application log.** Rails still logs an unhandled exception's message, so
  the same refused row prints a phone number there. That predates tracing and needs its own fix.
