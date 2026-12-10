# Agent change request contracts

This model is for verification only. The shipping proxy has no change request routes,
dashboard links, migration, or registration point.

## Existing behavior

| Surface | Contract and owner | Regression evidence |
| --- | --- | --- |
| Admin writes | `agent_endpoints/endpoints.py` authorizes and `agent_registry.py` writes DB agents and updates the registry. PUT without a card retains patch semantics, but still requires the agent name. CRUD can configure managed identity; `AgentIdentityStore.record_authentication` records authentication separately. `POST /v1/agents/{agent_id}/kill_switch` calls the configured webhook and writes audit, but does not edit the agent. | `test_agent_management.py` covers CRUD, stable ID, duplicate names, team denial, patch semantics, and credential redaction. |
| Terraform | `resource_agent.go` creates with POST, reads with GET, updates with PATCH followed by GET, and deletes with DELETE. The state keeps configured card JSON; a fresh import receives the proxy-merged card. Configured credentials and static headers stay in state, but the provider does not populate them on import. This is not an HTTP redaction promise for static headers. | Focused Go provider tests check method and payload; the proxy CRUD test separately covers full-card PATCH and legacy PUT. Run the CLI round trip below to check state. |
| Public visibility | `POST /v1/agents/{agent_id}/make_public` appends an agent; `POST /v1/agents/make_public` replaces the list. Both update `litellm.public_agent_groups` and save `litellm_settings.public_agent_groups` outside CRUD. `GET /public/agent_hub` filters registry cards by this allowlist. Discovery does not grant invocation. | `test_endpoints.py` checks append and duplicate behavior. `test_public_endpoints.py` checks configured membership, an empty list, and proxy URL rewriting. |
| Key, team, and group grants | `agent_permission_handler.py` resolves key and team object permissions and stable access-group IDs. For personal keys, `personal_key_owner_teams_with_status` reads owner-team membership. Key/team edits, `team_member_add`, `team_member_delete`, `update_access_group`, and `delete_access_group` can change grants without agent CRUD. | `test_agent_access.py` and `test_agent_least_privilege.py` exercise eligible and denied callers and card access. |
| Managed-agent invocation | `resolve_managed_agent_ceilings` reads current access-group contents. Strict authorization intersects the agent's grants with the group ceiling, caller restrictions, and, in delegated mode, verified human grants. The group ceiling is not a grant by itself. | `test_managed_authorization.py` checks admitted policy and delegated human grants. |
| Runtime | A2A ID/card handlers and name routing consume the agent registry. Chat and model listing can use the router and registry; misses can read through to the DB, and refresh can load YAML agents alongside DB agents. | `test_agent_access.py` checks A2A dispatch, denied calls, and scoped cards. `tests/e2e/a2a/test_a2a_agent_e2e.py` drives a real provider behind A2A. |
| Management readers | The dashboard's Agents page uses `networking.tsx` for agent list and detail. Terraform's `litellm_agent` and `litellm_agents` data sources use the same routes. The list data source can request an upstream health check. | `data_source_agent_test.go` covers Terraform list and detail. The API regression tests exercise the HTTP contract, not the rendered dashboard. |
| Non-configuration writes | `delete_access_group` detaches agent rows in the group deletion transaction. The spend writer updates agent spend by ID and writes daily rollups separately. Identity authentication history uses the binding revision in the Rust repository. | Keep spend and authentication bookkeeping separate from the versioned configuration. The CRUD round trip does not exercise these writes. |
| MCP grants | `managed_agent_access.py` resolves the current access-group ceilings and restricts server and tool access for managed agents. | `test_managed_agent_access.py` covers server and tool restrictions. |

The existing permission fallback and cache behavior are baseline behavior. A
Terraform plan can see the old agent settings when a different worker handles
refresh after a committed edit. A worker that cached an agent can also return
it after another worker deletes it. The CRUD test checks write responses against
the committed row. It starts a private single-worker proxy so the final GET
tests eviction on the worker that deleted the agent. The governed path cannot
use a cached read as proof of authorization or of the current version.

A duplicate agent name returns 400 if the worker already knows the name or 409
if the database rejects the insert. Both responses leave only the original
agent in the database.

### Live Terraform round trip

With a disposable proxy, build the provider in `litellm/deploy/terraform/provider`
and point Terraform's `dev_overrides` for `berriai/litellm` at the binary directory.
Set `LITELLM_API_BASE` and `LITELLM_API_KEY` in the environment. Use only disposable
values for sensitive resource inputs. Run `terraform apply` with a card and an
RPM limit, edit both, and apply again. Use `terraform show -json` to compare the
ID and configured card across both applies, and verify the new values through
admin GET and PostgreSQL. In separate empty state, import the ID and check that
the card matches the API response but neither sensitive input is set. Run
`terraform plan` to check refresh and destroy from the original state. Do not
reapply the imported configuration over the first state.

## Model boundary

`Workflow.tla` interleaves two caller-scoped submission keys competing for one live
aggregate. A worker may present any observed revision, including one superseded
by a second worker. Absent and pending requests, stale/rebase, withdraw, reject,
approve, duplicate submit, and a direct admin write all have explicit outcomes.
A crash before commit stutters. A lost response after commit leaves the committed
state visible for a retry or read. No transaction stays open during review.

- **I1:** Initial state has no publications. Only apply and direct writes append a
  publication. Each step appends at most one, and existing publications cannot
  change. A direct write leaves request and submission state unchanged, so a
  request edit cannot publish by tagging its write as direct. A separate action
  check covers submit, revise, reject, and withdraw, even when a submit replay
  would otherwise look like a direct write. When there is room for another
  version, a direct write must be available and advance the version once.
- **I2:** A decision needs the current revision and an open state. Its write closes
  the request, so later decisions cannot append another record. Rebase increments
  the revision. The command checks try every expected revision and reject commands
  that name the wrong one, even if the decision would record the latest revision.
  These checks use the modeled transition relation, so defining a command without
  including its transition does not satisfy them.
  An admitted command must change only the named request as specified.
  Rejection and withdrawal preserve the reviewed revision on both the request
  and its decision record.
  Within the model bound, approval of the current revision at the
  current base must publish the reviewed draft, not the original submit payload.
- **I4 (base only):** For each pending request whose base no longer matches,
  approval at its current revision can only mark it stale. The check requires
  that outcome to be enabled, so a silent no-op fails even though an unrelated
  crash may stutter. The publication check also reads the pending
  request's base before the commit, so stamping the latest version cannot hide
  a stale approval.
- **Idempotency:** A submission key denotes one request identity. The original
  submit payload remains bound to the key across later revisions. Replay with the
  same payload returns that identity and a different payload conflicts without
  returning an ID. TLC requires both replies through the transition relation.
  The reply's alternating marker lets TLC distinguish identical consecutive
  replies from no step. It is not an API field or a storage write. Neither retry
  changes the request, its reviewed draft, or any stored history.

The model assumes serialized, atomic transitions. It does not model authority,
real grant writes, replica reads, or delivery. Add those transitions when their
implementations land. TLC checks only the bounds in `Workflow.cfg`. Legacy HTTP
compatibility and the dark boundary require separate proxy evidence.

GitHub Actions does not run TLC yet. Run from this directory with TLC 2.19 from the
[TLA+ tools v1.7.4 release](https://github.com/tlaplus/tlaplus/releases/tag/v1.7.4).
Set `TLA2TOOLS_JAR` to the downloaded jar and `TLC_STATE_DIR` to a scratch directory:

```sh
java -XX:+UseParallelGC -Xmx512m -cp "$TLA2TOOLS_JAR" tlc2.TLC -workers 2 -metadir "$TLC_STATE_DIR" Workflow.tla
```
