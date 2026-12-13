"""Memory tool contract: action-specific validation, structured diagnosis,
replay hygiene, and end-to-end save/readback through the dispatch path.

Corrects and supersedes the diagnostic-only tests of the original
fix/memory-name-diagnosis commit (review: PR #31 comment 7672447013):
- Action-specific required fields are machine-enforced before dispatch
  (memory.json can only require `action` globally without breaking
  search/list; providers do not reliably support conditional schemas).
- No guessed or truncated identifier suggestions; no raw value echo.
- Structured, bounded corrective feedback.
- Malformed historical memory calls are NOT replayed as valid examples.
- Actual agent-tool save/readback through the real dispatcher.
"""

from __future__ import annotations

import json
from typing import Any
from unittest.mock import MagicMock

import pytest

from turnstone.core import lowering
from turnstone.core.memory import (
    delete_structured_memory,
    get_structured_memory_by_name,
    save_structured_memory_strict,
)
from turnstone.core.session import ChatSession


def _session(**kwargs: Any) -> ChatSession:
    from tests._session_helpers import make_session

    defaults: dict[str, Any] = dict(
        client=MagicMock(),
        model="test-model",
        instructions=None,
        temperature=0.5,
        max_tokens=4096,
        tool_timeout=30,
    )
    defaults.update(kwargs)
    return make_session(**defaults)


def _prep(session: ChatSession, args: dict[str, Any]) -> dict[str, Any]:
    return session._prepare_memory("c-" + json.dumps(args, sort_keys=True)[:16], args)


class TestActionShapeValidation:
    """Deterministic predispatch validation: required / unknown / fused."""

    def test_save_without_any_fields_refused_with_structured_diagnosis(self) -> None:
        s = _session()
        item = _prep(s, {"action": "save", "content": "x", "description": "d"})
        assert "execute" not in item
        assert item["diagnosis"]["missing_fields"] == ["name"]
        assert item["diagnosis"]["action"] == "save"
        assert item["diagnosis"]["required_fields"] == ["name", "content", "description"]

    def test_save_with_fused_name_key_refused(self) -> None:
        s = _session()
        item = _prep(
            s,
            {
                "action": "save",
                "content": "x",
                "description": "d",
                "name5": "ts_probe_5",
            },
        )
        assert "execute" not in item
        assert item["diagnosis"]["fused_name_key"] == "name5"
        # The refusal must NOT echo the value or guess a truncated id.
        assert "ts_probe_5" not in item["error"]
        assert "ts" != item["error"]  # sanity
        assert "correction" in item["diagnosis"]
        assert "plain 'name' field" in item["diagnosis"]["correction"]

    def test_save_with_stray_query_key_refused(self) -> None:
        # The measured 2026-12-08 shape: query/limit riding on a save.
        s = _session()
        item = _prep(
            s,
            {
                "action": "save",
                "name": "ok_name",
                "content": "x",
                "description": "d",
                "query": "q",
                "limit": 5,
            },
        )
        assert "execute" not in item
        assert sorted(item["diagnosis"]["unknown_fields"]) == ["limit", "query"]

    def test_save_without_description_refused(self) -> None:
        s = _session()
        item = _prep(s, {"action": "save", "name": "n", "content": "x"})
        assert "execute" not in item
        assert item["diagnosis"]["missing_fields"] == ["description"]

    def test_get_without_name_refused(self) -> None:
        s = _session()
        item = _prep(s, {"action": "get", "query": "x"})
        assert "execute" not in item
        assert item["diagnosis"]["missing_fields"] == ["name"]

    def test_delete_without_name_refused_and_no_target_inferred(self) -> None:
        s = _session()
        item = _prep(s, {"action": "delete", "nameX": ""})
        assert "execute" not in item
        assert item["diagnosis"]["fused_name_key"] == "nameX"
        # Never infer a deletion target: the fused key's (empty) value
        # must not appear as a usable name anywhere in the payload.
        assert item.get("name") is None

    def test_multiple_fused_keys_reported_without_hint(self) -> None:
        s = _session()
        item = _prep(
            s,
            {
                "action": "save",
                "content": "x",
                "description": "d",
                "name1": "a",
                "name2": "b",
            },
        )
        assert "execute" not in item
        assert item["diagnosis"]["multiple_fused_name_keys"] is True
        assert item["diagnosis"]["fused_name_key"] is None

    def test_unknown_action_refused(self) -> None:
        s = _session()
        item = _prep(s, {"action": "purge"})
        assert "execute" not in item

    def test_search_and_list_unaffected(self) -> None:
        s = _session()
        ok_search = _prep(s, {"action": "search", "query": "x"})
        assert ok_search.get("execute") is not None
        ok_list = _prep(s, {"action": "list"})
        assert ok_list.get("execute") is not None

    def test_valid_save_still_dispatches(self) -> None:
        s = _session()
        item = _prep(
            s,
            {
                "action": "save",
                "name": "valid_probe_name",
                "content": "c",
                "description": "d",
            },
        )
        assert item.get("execute") is not None
        assert item["name"] == "valid_probe_name"

    def test_diagnosis_is_bounded(self) -> None:
        s = _session()
        args: dict[str, Any] = {"action": "save", "content": "x", "description": "d"}
        for i in range(20):
            args[f"junk_{i}"] = "v"
        item = _prep(s, args)
        assert len(item["diagnosis"]["received_fields"]) <= 8
        assert len(item["diagnosis"]["unknown_fields"]) <= 8


class TestReplayHygiene:
    """Malformed historical memory calls are not valid wire examples."""

    def _sanitize(self, calls: list[dict[str, Any]]) -> list[dict[str, Any]]:
        msgs = [{"role": "assistant", "tool_calls": calls}]
        return lowering.sanitize_tool_call_arguments(msgs)[0]["tool_calls"]

    def test_fused_call_replaced_on_wire(self) -> None:
        calls = [
            {
                "id": "c1",
                "type": "function",
                "function": {
                    "name": "memory",
                    "arguments": json.dumps(
                        {
                            "action": "save",
                            "content": "x",
                            "description": "d",
                            "name5": "ts_probe_5",
                        }
                    ),
                },
            }
        ]
        out = self._sanitize(calls)
        args = json.loads(out[0]["function"]["arguments"])
        assert args["malformed_call_replayed_as_refusal"] is True
        assert args["action"] == "save"
        assert "name5" in args["received_fields"]
        # The fused key itself is gone from the wire example.
        assert "name5" not in args

    def test_missing_name_call_replaced_on_wire(self) -> None:
        calls = [
            {
                "id": "c2",
                "type": "function",
                "function": {
                    "name": "memory",
                    "arguments": json.dumps(
                        {
                            "action": "save",
                            "content": "x",
                            "description": "d",
                            "scope": "project",
                            "query": "q",
                            "limit": 5,
                        }
                    ),
                },
            }
        ]
        out = self._sanitize(calls)
        args = json.loads(out[0]["function"]["arguments"])
        assert args["malformed_call_replayed_as_refusal"] is True

    def test_valid_memory_call_replayed_byte_for_byte(self) -> None:
        raw = json.dumps(
            {
                "action": "save",
                "name": "good_name",
                "content": "c",
                "description": "d",
            }
        )
        calls = [
            {
                "id": "c3",
                "type": "function",
                "function": {"name": "memory", "arguments": raw},
            }
        ]
        out = self._sanitize(calls)
        assert out[0]["function"]["arguments"] == raw  # byte-identical

    def test_non_memory_calls_untouched(self) -> None:
        calls = [
            {
                "id": "c4",
                "type": "function",
                "function": {"name": "bash", "arguments": '{"command": "ls"}'},
            }
        ]
        out = self._sanitize(calls)
        assert out[0]["function"]["arguments"] == '{"command": "ls"}'

    def test_canonical_input_not_mutated(self) -> None:
        raw = json.dumps(
            {"action": "save", "content": "x", "description": "d", "name5": "v"}
        )
        calls = [
            {
                "id": "c5",
                "type": "function",
                "function": {"name": "memory", "arguments": raw},
            }
        ]
        msgs = [{"role": "assistant", "tool_calls": calls}]
        lowering.sanitize_tool_call_arguments(msgs)
        assert msgs[0]["tool_calls"][0]["function"]["arguments"] == raw

    def test_invalid_json_memory_call_replayed_as_explicit_marker(self) -> None:
        # Non-JSON arguments: legalize first collapses to {}, then the
        # structure guard replaces the now-empty (still invalid) example
        # with the explicit malformed marker - an opaque {} replay would
        # itself model a memory call with no arguments at all.
        calls = [
            {
                "id": "c6",
                "type": "function",
                "function": {"name": "memory", "arguments": "not json"},
            }
        ]
        out = self._sanitize(calls)
        args = json.loads(out[0]["function"]["arguments"])
        assert args["malformed_call_replayed_as_refusal"] is True
        assert args["action"] == "(unknown)"


class TestEndToEndDispatch:
    """Actual save + exact readback through the real dispatcher."""

    def test_save_readback_and_delete_roundtrip(self, tmp_db) -> None:
        s = _session(ws_id="ws-mem-e2e", user_id="u-mem-e2e")
        prepared = _prep(
            s,
            {
                "action": "save",
                "name": "e2e_identifier_probe",
                "content": "exact content for readback",
                "description": "e2e roundtrip probe",
                "type": "reference",
                "scope": "workstream",
            },
        )
        assert prepared.get("execute") is not None
        s._execute_prepared_tool = None  # guard against accidental use
        call_id, msg = prepared["execute"](
            {**prepared, "_principal_id": s._tool_prepare_principal_id()}
        )
        assert "Saved memory 'e2e_identifier_probe'" in msg

        # Exact identifier readback through get.
        got = _prep(s, {"action": "get", "name": "e2e_identifier_probe", "scope": "workstream"})
        call_id, content = got["execute"](
            {**got, "_principal_id": s._tool_prepare_principal_id()}
        )
        assert "exact content for readback" in content
        assert "[reference:workstream] e2e_identifier_probe" in content

        # Storage-level exactness.
        row = get_structured_memory_by_name(
            "e2e_identifier_probe", scope="workstream", scope_id="ws-mem-e2e"
        )
        assert row is not None
        assert row["content"] == "exact content for readback"
        assert row["name"] == "e2e_identifier_probe"

        # Delete, then honest not-found.
        dele = _prep(s, {"action": "delete", "name": "e2e_identifier_probe", "scope": "workstream"})
        call_id, msg = dele["execute"](
            {**dele, "_principal_id": s._tool_prepare_principal_id()}
        )
        assert "Deleted" in msg or "deleted" in msg
        assert get_structured_memory_by_name(
            "e2e_identifier_probe", scope="workstream", scope_id="ws-mem-e2e"
        ) is None

    def test_search_list_still_work_after_contract(self, tmp_db) -> None:
        s = _session(ws_id="ws-mem-e2e2", user_id="u-mem-e2e2")
        prepared = _prep(
            s,
            {
                "action": "save",
                "name": "searchable_probe",
                "content": "searchable content",
                "description": "search probe",
                "scope": "workstream",
            },
        )
        prepared["execute"]({**prepared, "_principal_id": s._tool_prepare_principal_id()})
        srch = _prep(s, {"action": "search", "query": "searchable"})
        _, res = srch["execute"]({**srch, "_principal_id": s._tool_prepare_principal_id()})
        assert "searchable_probe" in res

    def test_malformed_call_never_reaches_storage(self, tmp_db) -> None:
        s = _session(ws_id="ws-mem-e2e3", user_id="u-mem-e2e3")
        item = _prep(
            s,
            {
                "action": "save",
                "content": "should never land",
                "description": "d",
                "name5": "fused",
            },
        )
        assert "execute" not in item
        from turnstone.core.memory import get_structured_memory_by_name

        assert get_structured_memory_by_name(
            "fused", scope="workstream", scope_id="ws-mem-e2e3"
        ) is None
        assert get_structured_memory_by_name(
            "name5", scope="workstream", scope_id="ws-mem-e2e3"
        ) is None


class TestSchemaDeclaration:
    """memory.json carries the closed property set and per-action prose."""

    def test_schema_closed_and_documented(self) -> None:
        import json as _json
        from pathlib import Path

        d = _json.loads(
            (Path(__file__).parent.parent / "turnstone" / "tools" / "memory.json").read_text()
        )
        params = d["parameters"]
        assert params["additionalProperties"] is False
        assert params["required"] == ["action"]
        desc = d["description"]
        assert "save requires name+content+description" in desc
        assert "Never fuse a field name with its value" in desc
        # All enforcement keys are declared properties.
        declared = set(params["properties"])
        for allowed in ChatSession._MEMORY_ACTION_ALLOWED.values():
            assert allowed <= declared
