# ADR-0040: Postgres errors are terse, in the app and on the server

- **Status:** Accepted
- **Date:** 2026-12-27
- **Design reference:** DESIGN.md §13.5
- **Relates to:** ADR-0039

## Context

§13.5 keeps `customer_phone` out of the logs with `config.filter_parameters`. That covers request
parameters. It does not cover Postgres, which quotes the whole row when a constraint refuses it:

```
PG::CheckViolation: ERROR:  new row for relation "orders" violates check constraint "…"
DETAIL:  Failing row contains (2, 2026-12-27, …, Pat, +15555550123, …).
```

Observed by making a real Postgres refuse an order: Rails printed the number in the production log, and
Postgres printed it in its own.

## Decision

- **In the app,** every connection asks libpq for terse messages (`config/initializers/postgres_errors.rb`).
  The detail is absent from the message, whoever logs it: Rails, Sidekiq, an error tracker later.
- **On the server,** `log_error_verbosity=terse`, and `log_min_error_statement=panic`, in compose and in
  the cluster. The second is for the failing statement, which Postgres logs too: `insert_all` and the like
  write values into the SQL. No order is written that way today, and the next one should not need a memory.

## Alternatives considered

- **Filter the log lines.** Rejected: one filter per logger, each of which has to recognise every way a
  value can be quoted, and an error tracker would not go through any of them.
- **Rescue and re-raise in the services that write orders.** Rejected: the next write forgets.

## Consequences

- An error still names the table, column or constraint. It no longer shows which value, and neither do
  the hint and context lines. The detail stays on the exception (`PG_DIAG_MESSAGE_DETAIL`).
- Rails tells violations apart by SQLSTATE, not by text, so its exception classes are unchanged.
- Postgres's log no longer shows the SQL that failed. The app's exception still has it (`error.sql`).
- The server settings are arguments of the Postgres container, so applying them restarts that pod once.
- **Logs already written keep what they have.** This stops new lines only.
