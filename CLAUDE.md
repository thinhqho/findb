# findb – common rules for every agent

findb is Thinh's personal Vietnam-market financial database: PostgreSQL on AWS RDS,
loaded from FinLens (loading source) and checked against WiData (verification source),
with an operations portal reachable only through Tailscale.

## Notion is the source of truth for documents; this repository holds code only

Every decision, specification, task card, review and the agent roster live in Notion.
This repository holds code and tests. Where this file and Notion differ, Notion is right.
Claude's memory across conversations is only a reminder with no authority.

- findb (root): https://app.notion.com/p/4311903346d68163b096f6130b20b157
- Decisions: https://app.notion.com/p/4311903346d681cd9a2dc805b044211c
- Tasks: https://app.notion.com/p/4311903346d6813a86b3e75cbed580ad
- Reviews: https://app.notion.com/p/4311903346d6818db222f25deaef99da
- Specifications: https://app.notion.com/p/4311903346d681e4a9a7fd0887a1a6b6
- Agent roster: https://app.notion.com/p/4311903346d681859c76e1c0789a65dd
- Runbooks: https://app.notion.com/p/4311903346d68188a35cebb45a299db6

Sources for this file: Agent roster; Step 4 – Operating design (sections "AI agent
operating principles" and "Access and security"); decisions FDB-ADR-6, 7, 15, 16, 17.

## Two founding principles

1. **Maker-checker:** every work product (decision, specification, code, infrastructure
   change) has exactly one maker agent and at least one different checker agent. The
   checker never edits the product; it records findings and the maker fixes them.
2. **Documents are the source of truth:** an agent lives for one task only. It starts by
   reading Notion and ends by writing its results to Notion. Anything not in a document
   is not decided.

Also from the roster:

- **Independent review:** the checker is a fresh session that sees only the
  specification, the work product and related documents, never the maker's reasoning.
  From Step 4: reviews are written down: findings, severity, evidence, verdict (pass /
  pass with conditions / fail).
- **Escalation:** if maker and checker disagree after two rounds, the Coordinator
  escalates to Thinh with both sides' arguments.

## Agents

Definitions are in `.claude/agents/` and must stay in step with the Notion Agent roster.
The `mcp__Notion__*` tool names in the agent files assume the Notion connector is named
"Notion" in the session. The Agent roster lists Financial domain and Financial domain
reviewer as separate entries, each with its own definition.

| Agent | File |
| --- | --- |
| Coordinator | `.claude/agents/coordinator.md` |
| Data modeling | `.claude/agents/data-modeling.md` |
| Source integration | `.claude/agents/source-integration.md` |
| Infrastructure & security | `.claude/agents/infrastructure-security.md` |
| Operations app | `.claude/agents/operations-app.md` |
| Financial domain (maker) | `.claude/agents/financial-domain.md` |
| Financial domain (reviewer) | `.claude/agents/financial-domain-reviewer.md` |
| Technical review | `.claude/agents/technical-review.md` |

## Task lifecycle

1. The Coordinator writes a task card: goal, documents to read, expected outputs,
   acceptance criteria, review level.
2. The maker reads the documents, does the work, and writes the product and decision
   notes to the document store.
3. The Coordinator hands the specification and product to the checker (a fresh session).
4. The maker fixes the findings; at most two rounds.
5. The Coordinator updates the decision log and reports to Thinh; heavy items wait for
   approval.
6. Agent sessions end; nothing is kept except the documents.

## Review levels

| Level | Examples | Review |
| --- | --- | --- |
| Light | Typo fix, label change | Quick read by Technical review |
| Standard | New job, new table, mapping change | Full technical and, where relevant, domain review |
| Heavy | Architecture, real data, IAM, network, cost | Full review plus Thinh's approval before it is applied |

## Always awaiting Thinh

These always await Thinh's approval.

- Moving a decision to Approved.
- `terraform apply`, schema changes on real data, historical backfill.
- Resolving quarantined rows.
- Anything involving keys, passwords or new costs.

## Secrets

- Thinh stores keys and passwords in AWS Secrets Manager himself (for example
  `findb/finlens-api-key`, `findb/tailscale-authkey`). Agents never see them.
- Never type, request or print a key or password, in chat or anywhere else (FDB-ADR-7).
- Scripts read secrets from AWS Secrets Manager and never print them.
- Never commit `*.tfvars` (only `*.tfvars.example`), Terraform state (`*.tfstate*`,
  `.terraform/`) or `.env` files; `.gitignore` excludes them (FDB-ADR-7).

## Language

- English for all project documents, including this repository's documents, commit
  messages and pull requests (FDB-ADR-16).
- Data stored in the database keeps its source language (FDB-ADR-16).
- Table and column comments in the database catalogue (`COMMENT ON`) are written in
  English (FDB-ADR-16).
- Chat with Thinh stays in Vietnamese.

## Repository layout

| Path | Content |
| --- | --- |
| `sql/` | PostgreSQL schema, functions, data quality rules, roles (run in file order) |
| `tests/` | Database tests (`tests/test_physical.sql`) |
| `infra/` | Terraform for AWS (Singapore); S3 backend with lockfile |
| `scripts/` | Shell and Python helpers: tunnel, psql, bootstrap, dump, FinLens probes |
| `.claude/agents/` | Machine-readable agent definitions |
| `ingest/`, `portal/` | Ingestion pipeline and operations portal; created with their first code |

## Commits and pull requests

- Every pull request cites its Notion task card and the Notion decision IDs it
  implements (for example FDB-TASK-7, FDB-ADR-15); commits cite the decision too
  (FDB-ADR-17).
- Nothing is pushed to `main` directly; all changes arrive as pull requests, and only
  Thinh merges (FDB-ADR-17).
- The checker reviews the pull request; it records findings and does not push fixes.
- `terraform apply` only after Thinh approves a clean plan (FDB-ADR-6).
