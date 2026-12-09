# SPDX-License-Identifier: AGPL-3.0-or-later
"""
A cycle in asset_id_mappings must never crash or be written by the pipeline.

Seen on a production install: the stored mappings held both
``A -> B`` and ``B -> A`` (A and B both asset ids that had been persisted
as components). ``load_from_mapping`` copied them into the UnionFind
parent map, the recursive ``find()`` ping-ponged between them, and every
run died in Stage 3 with ``RecursionError: maximum recursion depth
exceeded`` — before writing anything, so the bad rows could never heal.

How the cycle was written:
  1. Run N persists ``A -> B`` (A merged away into root B).
  2. Run N+1 loads the mappings, the oversized-group safety valve nukes
     B's group from memory (its DB rows stay), and re-discovery re-mints
     the deterministic ids A and B and merges them with A as the root.
  3. Persist upserts ``B -> A`` but skips the self-referential root A —
     so the stale ``A -> B`` row survives beside it.
"""

import sys
from contextlib import contextmanager

import pandas as pd
import pytest
from unittest.mock import MagicMock, Mock

from src.database.postgres_adapter import PostgreSQLAdapter
from src.database.postgres_connection import PostgreSQLConnectionManager
from src.modules.asset_generation.domain.asset_identifier import (
    AssetIdentifier,
    UnionFind,
)
from src.modules.asset_generation.services.asset_generation_service import (
    AssetGenerationService,
)

ID_A = '0e17a486-9193-5f1b-8e0e-b957ae56ad97'
ID_B = '290dc37a-4d6b-5b48-9e8b-6295b7449497'
ID_C = '5becf633-98d8-552d-bef9-1d0b1a0550b0'


def _follows_to_a_root(store, component):
    """Walk stored component -> asset_id edges; False if they loop."""
    seen = set()
    node = component
    while node in store and store[node] != node:
        if node in seen:
            return False
        seen.add(node)
        node = store[node]
    return True


class TestLoadSurvivesCycles:

    @pytest.mark.parametrize('cycle', [
        {ID_A: ID_B, ID_B: ID_A},
        {ID_A: ID_B, ID_B: ID_C, ID_C: ID_A},
    ], ids=['two-cycle', 'three-cycle'])
    def test_load_breaks_cycle_and_keeps_members_together(self, cycle):
        mappings = dict(cycle)
        mappings['host-on-a'] = ID_A
        mappings['host-on-b'] = ID_B

        identifier = AssetIdentifier()
        identifier.load_existing_mappings(mappings)

        uf = identifier.union_find
        root = uf.find('host-on-a')
        assert uf.find('host-on-b') == root
        assert all(uf.find(member) == root for member in cycle)
        # Deterministic: the lexicographically smallest member, matching
        # the union-by-rank tiebreaker.
        assert root == min(cycle)
        assert uf.parent[root] == root

    def test_find_handles_chain_longer_than_recursion_limit(self):
        depth = sys.getrecursionlimit() + 500
        ids = [f'{i:08x}-0000-4000-8000-000000000000' for i in range(depth)]
        mappings = {ids[i]: ids[i + 1] for i in range(depth - 1)}

        uf = UnionFind()
        uf.load_from_mapping(mappings)

        assert uf.find(ids[0]) == ids[-1]


class _DictMappingRepo:
    """Mapping repo backed by a dict with the DB's upsert/delete semantics."""

    def __init__(self, rows):
        self.rows = dict(rows)

    def save_mappings_bulk(self, mappings, use_uuid=True):
        self.rows.update({c: str(a) for c, a in mappings.items()})
        return len(mappings)

    def delete_mappings(self, components):
        removed = [c for c in components if c in self.rows]
        for c in removed:
            del self.rows[c]
        return len(removed)


class TestDeleteAssetIdMappingsSql:

    def test_deletes_by_component_inside_the_pipeline_scope(self):
        conn, cursor = MagicMock(), MagicMock()
        cursor.rowcount = 2
        cm = PostgreSQLConnectionManager(database_url='postgresql://u:p@localhost:1/x')
        cm.is_scope_active = MagicMock(return_value=True)

        @contextmanager
        def fake_get_cursor(*a, **k):
            yield (cursor, conn)
        cm.get_cursor = fake_get_cursor

        deleted = PostgreSQLAdapter(cm).delete_asset_id_mappings((ID_A, ID_B))

        assert deleted == 2
        sql, params = cursor.execute.call_args.args
        assert ' '.join(sql.split()) == (
            'DELETE FROM asset_id_mappings WHERE component = ANY(%s)'
        )
        assert params == ([ID_A, ID_B],)
        # Atomic with the rest of the persist: the outer scope commits.
        conn.commit.assert_not_called()


class TestPersistNeverWritesACycle:

    def _service(self, mapping_repo):
        db = Mock()
        db.conn_manager.is_scope_active.return_value = False
        service = AssetGenerationService(db_adapter=db, enable_knowledge_base=False)
        service.mapping_repo = mapping_repo
        service.asset_repo = Mock()
        service.asset_repo.save_assets.return_value = 0
        return service

    def test_nuked_group_remint_does_not_leave_stale_root_row(self):
        rec_1, rec_2 = ['host00'], ['host01']
        scratch = UnionFind()
        id_1 = scratch.get_deterministic_raw_id(rec_1)
        id_2 = scratch.get_deterministic_raw_id(rec_2)
        # The merge below keeps the smaller id as root; call it A.
        (root_id, rec_root), (other_id, rec_other) = sorted(
            [(id_1, rec_1), (id_2, rec_2)]
        )

        # State left by the previous run: A was merged away into B, and B's
        # group carries more hostnames than the safety valve allows.
        over_limit = AssetIdentifier.MAX_HOSTNAMES_PER_GROUP + 1
        stored = {f'host{i:02d}': other_id for i in range(over_limit)}
        stored[root_id] = other_id
        repo = _DictMappingRepo(stored)
        service = self._service(repo)

        identifier = service.identifier
        identifier.load_existing_mappings(dict(repo.rows))
        assert identifier.union_find.parent == {}, 'group should be nuked'

        identifier.group_components(rec_root)
        identifier.group_components(rec_other)
        merged = identifier.group_components(rec_root + rec_other)
        assert merged == root_id

        service._persist_with_scope(pd.DataFrame(), 'run-id', None)

        assert all(_follows_to_a_root(repo.rows, c) for c in repo.rows), (
            f'persisted mappings contain a cycle: '
            f'{root_id} -> {repo.rows.get(root_id)}, '
            f'{other_id} -> {repo.rows.get(other_id)}'
        )
        # Every stored row resolves to the surviving root.
        uf = UnionFind()
        uf.load_from_mapping(dict(repo.rows))
        assert {uf.find(c) for c in repo.rows} == {root_id}
