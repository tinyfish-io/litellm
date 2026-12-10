import json
from collections.abc import Awaitable, Callable, Iterable, Mapping, Sequence, Set
from dataclasses import dataclass
from datetime import timedelta
from types import MappingProxyType
from typing import TYPE_CHECKING, Final, Literal, Protocol, TypeAlias
from uuid import uuid4

from pydantic import JsonValue, TypeAdapter, ValidationError

from litellm._logging import verbose_proxy_logger
from litellm.models.object_permission import StoredProfileGrantError
from litellm.proxy.db.exception_handler import PrismaDBExceptionHandler
from litellm.proxy.management_helpers.mcp_auth_profile_grants import GrantError, UnreachableServer, canonicalize_grants
from litellm.proxy.mcp_server.auth_profiles import parse_auth_profiles
from litellm.types.mcp_server.auth_profile import MCPAuthProfile

if TYPE_CHECKING:
    from litellm.proxy.db.prisma_client import PrismaTransaction, PrismaTransactionManager

OwnerKind: TypeAlias = Literal["key", "team", "agent"]
_OWNER_TABLES: Final[Mapping[OwnerKind, tuple[str, str]]] = MappingProxyType(
    {
        "key": ("LiteLLM_VerificationToken", "token"),
        "team": ("LiteLLM_TeamTable", "team_id"),
        "agent": ("LiteLLM_AgentsTable", "agent_id"),
    }
)
_LOCK_SERVERS_SQL: Final = """SELECT server_id, additional_auth, approval_status FROM "LiteLLM_MCPServerTable"
WHERE server_id = ANY($1::text[]) OR server_id IN (SELECT jsonb_object_keys(mcp_auth_profiles)
FROM "LiteLLM_ObjectPermissionTable" WHERE object_permission_id = $2 AND jsonb_typeof(mcp_auth_profiles) = 'object')
ORDER BY server_id COLLATE "C" FOR UPDATE"""
_HOLDERS_SQL: Final = """WITH held AS (SELECT object_permission_id FROM "LiteLLM_ObjectPermissionTable"
WHERE jsonb_typeof(mcp_auth_profiles) = 'object' AND jsonb_exists(mcp_auth_profiles, $1)
AND ($2::text[] IS NULL OR lower(mcp_auth_profiles ->> $1) = ANY($2::text[])))
SELECT 'key' AS kind, COALESCE(key_alias, 'key without alias') AS name FROM "LiteLLM_VerificationToken" JOIN held USING (object_permission_id)
UNION ALL SELECT 'team', COALESCE(team_alias, team_id) FROM "LiteLLM_TeamTable" JOIN held USING (object_permission_id)
UNION ALL SELECT 'agent', agent_name FROM "LiteLLM_AgentsTable" JOIN held USING (object_permission_id) ORDER BY kind, name"""
_STORED_GRANTS_SQL: Final = """SELECT object_permission_id, mcp_auth_profiles FROM "LiteLLM_ObjectPermissionTable"
WHERE object_permission_id = ANY($1::text[]) AND mcp_auth_profiles IS NOT NULL AND mcp_auth_profiles <> '{}'::jsonb"""
_RUNTIME_STATUSES: Final = frozenset({None, "active", "approved"})
GRANT_LOCK_WAIT: Final = timedelta(seconds=5)
GRANT_TX_MARGIN: Final = timedelta(seconds=10)


@dataclass(frozen=True, slots=True)
class GrantOwner:
    kind: OwnerKind
    owner_id: str


@dataclass(frozen=True, slots=True)
class NewOwner:
    object_permission_id: str | None = None


@dataclass(frozen=True, slots=True)
class PermissionGrantWrite:
    permission: Mapping[str, object]
    grants: Mapping[str, str]
    reachable: Set[str] | None
    config_profiles: Mapping[str, Sequence[MCPAuthProfile]]
    keep_stored: bool = False


@dataclass(frozen=True, slots=True)
class GrantsWritten:
    object_permission_id: str
    grants: Mapping[str, str]


@dataclass(frozen=True, slots=True)
class LockBusy:
    pass


@dataclass(frozen=True, slots=True)
class OwnerMissing:
    owner: GrantOwner


@dataclass(frozen=True, slots=True)
class GrantHolder:
    kind: OwnerKind
    name: str


@dataclass(frozen=True, slots=True)
class StillGranted:
    holders: tuple[GrantHolder, ...]


GrantWriteResult: TypeAlias = GrantsWritten | GrantError | StoredProfileGrantError | LockBusy | OwnerMissing


class RawQueries(Protocol):
    async def query_raw(self, query: str, *args: object) -> Sequence[Mapping[str, object]]: ...


class Transactions(Protocol):
    def tx(self, *, timeout: timedelta) -> "PrismaTransactionManager": ...


@dataclass(frozen=True, slots=True)
class _ServerRow:
    server_id: str
    additional_auth: JsonValue
    approval_status: str | None


@dataclass(frozen=True, slots=True)
class _StoredGrantRow:
    object_permission_id: str
    mcp_auth_profiles: JsonValue


_OWNER_ROWS: Final = TypeAdapter(tuple[Mapping[Literal["object_permission_id"], str | None], ...])
_SERVER_ROWS: Final = TypeAdapter(tuple[_ServerRow, ...])
_STORED_GRANT_ROWS: Final = TypeAdapter(tuple[_StoredGrantRow, ...])
_HOLDERS: Final = TypeAdapter(tuple[GrantHolder, ...])
_PROFILE_BY_SERVER: Final = TypeAdapter(Mapping[str, str])


def _decode_grants(raw: JsonValue) -> Mapping[str, str] | StoredProfileGrantError:
    try:
        return _PROFILE_BY_SERVER.validate_python(raw, strict=True)
    except ValidationError:
        return StoredProfileGrantError.UNREADABLE


async def _linked_permission(tx: "PrismaTransaction", owner: GrantOwner | NewOwner) -> str | None | OwnerMissing:
    if isinstance(owner, NewOwner):
        return owner.object_permission_id
    table, column = _OWNER_TABLES[owner.kind]
    sql: Final = f'SELECT object_permission_id FROM "{table}" WHERE "{column}" = $1 FOR UPDATE'
    rows: Final = _OWNER_ROWS.validate_python(await tx.query_raw(sql, owner.owner_id))
    return rows[0]["object_permission_id"] if rows else OwnerMissing(owner)


async def write_grants_in(
    tx: "PrismaTransaction", intent: PermissionGrantWrite, owner: GrantOwner | NewOwner
) -> GrantsWritten | GrantError | StoredProfileGrantError | OwnerMissing:
    linked: Final = await _linked_permission(tx, owner)
    if isinstance(linked, OwnerMissing):
        return linked
    permission: Final = {k: v for k, v in intent.permission.items() if k != "mcp_auth_profiles"}
    if linked is None and intent.keep_stored and not permission:
        return GrantsWritten("", MappingProxyType({}))
    perm_id: Final = linked or str(uuid4())
    perm_sql: Final = 'SELECT 1 FROM "LiteLLM_ObjectPermissionTable" WHERE object_permission_id = $1 FOR UPDATE'
    await tx.query_raw(perm_sql, perm_id)
    server_rows: Final = _SERVER_ROWS.validate_python(
        await tx.query_raw(_LOCK_SERVERS_SQL, sorted(frozenset(intent.grants)), perm_id)
    )
    kept: Final = (await stored_grants(tx, (perm_id,))).get(perm_id, {}) if intent.keep_stored else None
    if isinstance(kept, StoredProfileGrantError):
        return kept
    if kept is not None and intent.reachable is not None:
        unreachable: Final = sorted(s for s in kept if s not in intent.reachable)
        if unreachable:
            return UnreachableServer(unreachable[0])
    db_profiles: Final = {
        r.server_id: p if isinstance(p := parse_auth_profiles(r.server_id, r.additional_auth or ()), tuple) else ()
        for r in server_rows
        if r.approval_status in _RUNTIME_STATUSES
    }
    grants: Final = (
        kept
        if kept is not None
        else canonicalize_grants(intent.grants, {**db_profiles, **intent.config_profiles}, reachable=intent.reachable)
    )
    if not isinstance(grants, Mapping):
        return grants
    await tx.litellm_objectpermissiontable.upsert(
        where={"object_permission_id": perm_id},
        data={"create": {**permission, "object_permission_id": perm_id}, "update": permission},
    )
    if not intent.keep_stored:
        await tx.execute_raw(
            'UPDATE "LiteLLM_ObjectPermissionTable" SET "mcp_auth_profiles" = $1::jsonb WHERE object_permission_id = $2',
            json.dumps(dict(grants)) if grants else None,
            perm_id,
        )
    if linked is None and isinstance(owner, GrantOwner):
        tbl, col = _OWNER_TABLES[owner.kind]
        link_sql: Final = f'UPDATE "{tbl}" SET object_permission_id = $1 WHERE "{col}" = $2'
        await tx.execute_raw(link_sql, perm_id, owner.owner_id)
    return GrantsWritten(perm_id, MappingProxyType(dict(grants)))


async def bounded_lock_wait(tx: RawQueries, lock_wait: timedelta) -> None:
    await tx.query_raw("SELECT set_config('lock_timeout', $1, true)", f"{int(lock_wait.total_seconds() * 1000)}ms")


def is_lock_contention(error: Exception) -> bool:
    return PrismaDBExceptionHandler.is_lock_timeout_error(error) or PrismaDBExceptionHandler.is_deadlock_error(error)


async def write_permission_with_grants(
    database: Transactions,
    owner: GrantOwner,
    intent: PermissionGrantWrite,
    on_commit: Callable[[GrantsWritten], Awaitable[None]],
    *,
    lock_wait: timedelta = GRANT_LOCK_WAIT,
) -> GrantWriteResult:
    try:
        async with database.tx(timeout=lock_wait + GRANT_TX_MARGIN) as tx:
            await bounded_lock_wait(tx, lock_wait)
            result: Final = await write_grants_in(tx, intent, owner)
    except Exception as error:
        if is_lock_contention(error):
            return LockBusy()
        raise
    if isinstance(result, GrantsWritten):
        try:
            await on_commit(result)
        except Exception as error:  # noqa: BLE001  # the grants are committed, so a failed invalidation only logs
            msg: Final = "MCP auth profile grants written to %s, invalidation failed: %s"
            verbose_proxy_logger.warning(msg, result.object_permission_id, type(error).__name__)
    return result


async def grant_holders(tx: RawQueries, server_id: str, profile_ids: Set[str] | None = None) -> tuple[GrantHolder, ...]:
    lowered: Final = None if profile_ids is None else sorted(frozenset(p.lower() for p in profile_ids))
    return _HOLDERS.validate_python(await tx.query_raw(_HOLDERS_SQL, server_id, lowered))


async def lock_server_unless_granted(
    tx: RawQueries, server_id: str, profile_ids: Set[str] | None = None
) -> StillGranted | None:
    sql: Final = 'SELECT server_id FROM "LiteLLM_MCPServerTable" WHERE server_id = $1 FOR UPDATE'
    if not await tx.query_raw(sql, server_id):
        return None
    return StillGranted(holders) if (holders := await grant_holders(tx, server_id, profile_ids)) else None


async def stored_grants(
    database: RawQueries, object_permission_ids: Iterable[str | None]
) -> Mapping[str, Mapping[str, str] | StoredProfileGrantError]:
    wanted: Final = sorted({pid for pid in object_permission_ids if pid})
    if not wanted:
        return MappingProxyType({})
    rows: Final = _STORED_GRANT_ROWS.validate_python(await database.query_raw(_STORED_GRANTS_SQL, wanted))
    return MappingProxyType({r.object_permission_id: g for r in rows if (g := _decode_grants(r.mcp_auth_profiles))})
