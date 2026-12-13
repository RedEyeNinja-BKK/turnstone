"""Memory tool contract v2: one shared value-free shape contract, byte-exact
replay hygiene, bounded real-dispatch repair, cross-session persistence.

Corrects the v1 review findings (PR #32 comment 7673028732):
- Replay never rewrites historical tool-call bytes: a malformed memory call
  is replayed byte-for-byte with its stored refusal result paired on the
  wire — no invented marker fields outside the closed schema.
- ONE pure shape contract (``lowering.memory_shape_report``) serves both the
  replay/predispatch boundary and the diagnosis formatter; it is total
  (never raises on unhashable/non-object payloads) and rejects wrong types
  deterministically.
- Refusals are value-free: counts and shape classes only — no model-controlled
  key text, values, or action tokens are ever echoed.
- The one-correction-turn budget is enforced per session: the first malformed
  call gets the full structured correction; every repeat gets a bare refusal
  with no new payload.

Real-dispatch tests drive ``send()`` through the armed provider fake with
paired tool results (not sanitizer-in-isolation) and prove cross-session
readback through the real dispatcher.
"""

from __future__ import annotations

import json
from typing import Any
from unittest.mock import MagicMock

import pytest

from tests._session_helpers import arm_session, make_session, RecordingUI
from turnstone.core import lowering
from turnstone.core.memory import get_structured_memory_by_name
from turnstone.core.providers import StreamChunk, ToolCallDelta
from turnstone.core.session import ChatSession


def _register_ws(ws_id: str, user_id: str) -> None:
    """Persist the workstream row so send() durability does not discard it."""
    from turnstone.core.memory import register_workstream

    register_workstream(ws_id, user_id=user_id)


def _session(**kwargs: Any) -> ChatSession:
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


def _prep(session: ChatSession, args: Any) -> dict[str, Any]:
    return session._prepare_memory("c-" + json.dumps(args, sort_keys=True, default=str)[:16], args)


def _blob(payload: Any) -> str:
    """JSON rendering of a refusal payload for value-echo assertions."""
    return json.dumps(payload, default=str)


class _DispatchUI(RecordingUI):
    """RecordingUI plus the system-turn seam send() touches."""

    def on_system_turn(self, content, source, meta=None):
        self._rec("system_turn", content)


class TestShapeContract:
    """The one pure, total, value-free shape contract in lowering."""

    def test_unhashable_action_rejected_not_raised(self) -> None:
        # Finding 2: a non-string action reached a frozenset membership test
        # in the v1 replay validator and raised TypeError.  The contract is
        # total: it classifies and refuses instead.
        report = lowering.memory_shape_report({"action": ["save"]})
        assert report["ok"] is False
        assert "action_not_a_string" in report["reasons"]

    def test_non_object_payload_rejected(self) -> None:
        report = lowering.memory_shape_report(["save"])
        assert report["ok"] is False
        assert "arguments_not_an_object" in report["reasons"]

    def test_missing_action_rejected(self) -> None:
        report = lowering.memory_shape_report({"name": "n"})
        assert report["ok"] is False
        assert "action_missing" in report["reasons"]

    def test_unknown_action_classified_without_echo(self) -> None:
        report = lowering.memory_shape_report({"action": "purge-all"})
        assert report["ok"] is False
        assert "action_unknown" in report["reasons"]
        assert "purge-all" not in json.dumps(report)

    def test_missing_required_fields_listed_by_contract_name(self) -> None:
        report = lowering.memory_shape_report({"action": "save", "content": "x"})
        assert report["ok"] is False
        assert sorted(report["missing_fields"]) == ["description", "name"]
        assert "required_fields_missing" in report["reasons"]

    def test_wrong_declared_type_rejected_deterministically(self) -> None:
        report = lowering.memory_shape_report(
            {"action": "save", "name": 123, "content": "x", "description": "d"}
        )
        assert report["ok"] is False
        assert "field_not_string:name" in report["reasons"]

    def test_limit_must_be_an_int_not_bool_or_str(self) -> None:
        for bad in ("5", True, 1.5):
            report = lowering.memory_shape_report({"action": "search", "limit": bad})
            assert report["ok"] is False, bad
            assert "field_not_integer:limit" in report["reasons"], bad

    def test_reasons_and_classes_never_carry_model_text(self) -> None:
        report = lowering.memory_shape_report(
            {
                "action": "save",
                "content": "x",
                "description": "d",
                "name5": "secret-value",
                "weird keyé": 1,
                "k" * 200: "v",
            }
        )
        blob = json.dumps(report)
        assert "secret-value" not in blob
        assert "weird keyé" not in blob
        assert ("k" * 200) not in blob
        assert report["fused_name_key_count"] == 1
        assert report["unknown_field_count"] == 3
        assert report["non_ascii_key_names"] is True
        assert report["oversized_key_names"] is True

    def test_null_on_required_string_field_falls_through_to_value_gate(self) -> None:
        # JSON null on a required string field matches the historical
        # ``or ""`` semantics: the shape gate passes it through so the
        # per-action value gate refuses it with the readable contract-owned
        # empty-field message.  It is not a wrong-type case.
        report = lowering.memory_shape_report(
            {"action": "save", "name": "n", "content": "c", "description": None}
        )
        assert report["ok"] is True
        assert report["reasons"] == []

    def test_valid_shapes_pass(self) -> None:
        assert lowering.memory_shape_report(
            {"action": "save", "name": "n", "content": "c", "description": "d"}
        )["ok"]
        assert lowering.memory_shape_report({"action": "list", "limit": 5})["ok"]
        assert lowering.memory_shape_report({"action": "search", "query": "q"})["ok"]

    def test_contract_is_shared_with_the_session_classvars(self) -> None:
        # One definition: the session aliases the lowering constants rather
        # than re-declaring them.
        assert ChatSession._MEMORY_ACTION_REQUIRED == lowering.MEMORY_REQUIRED_FIELDS
        assert ChatSession._MEMORY_ACTION_ALLOWED == lowering.MEMORY_ALLOWED_FIELDS


class TestPreparedShapeRefusals:
    """Predispatch refusals: deterministic, value-free, never crashing."""

    def test_non_dict_args_refused_not_raised(self) -> None:
        s = _session()
        item = _prep(s, ["action"])
        assert "execute" not in item
        assert "Error:" in item["error"]

    def test_unhashable_action_refused_not_raised(self) -> None:
        s = _session()
        item = _prep(s, {"action": ["save"]})
        assert "execute" not in item
        assert "['save']" not in item["error"]

    def test_wrong_type_name_refused_without_value_echo(self) -> None:
        s = _session()
        item = _prep(s, {"action": "save", "name": 123, "content": "x", "description": "d"})
        assert "execute" not in item
        assert "123" not in item["error"]
        assert any("field_not_string:name" == r for r in item["diagnosis"]["reasons"])

    def test_save_with_fused_name_key_refused_value_free(self) -> None:
        s = _session()
        item = _prep(
            s,
            {"action": "save", "content": "x", "description": "d", "name5": "ts_probe_5"},
        )
        assert "execute" not in item
        blob = _blob(item)
        # Neither the fused key name nor its value is echoed anywhere.
        assert "name5" not in blob
        assert "ts_probe_5" not in blob
        assert item["diagnosis"]["fused_name_key_count"] == 1
        assert item["diagnosis"]["multiple_fused_name_keys"] is False
        assert "plain 'name' field" in item["diagnosis"]["correction"]

    def test_save_with_stray_query_key_refused_by_count(self) -> None:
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
        assert item["diagnosis"]["unknown_field_count"] == 2
        assert "query" not in _blob(item)
        assert "limit" not in _blob(item)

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
        assert item["diagnosis"]["fused_name_key_count"] == 1
        assert "nameX" not in _blob(item)
        # Never infer a deletion target.
        assert item.get("name") is None

    def test_multiple_fused_keys_counted_without_hint(self) -> None:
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
        assert item["diagnosis"]["fused_name_key_count"] == 2
        assert item["diagnosis"]["multiple_fused_name_keys"] is True
        assert "name1" not in _blob(item)
        assert "name2" not in _blob(item)

    def test_unknown_action_refused_without_echo(self) -> None:
        s = _session()
        item = _prep(s, {"action": "purge"})
        assert "execute" not in item
        assert "purge" not in _blob(item)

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

    def test_refusal_payload_is_bounded(self) -> None:
        s = _session()
        args: dict[str, Any] = {"action": "save", "content": "x", "description": "d"}
        for i in range(20):
            args[f"junk_{i}"] = "v"
        item = _prep(s, args)
        assert item["diagnosis"]["unknown_field_count"] == 20
        # Counts only — no junk key text anywhere in the payload.
        assert "junk_0" not in _blob(item)
        assert "junk_19" not in _blob(item)


class TestOneCorrectionTurnBudget:
    """The per-session malformed-call budget is enforced, not claimed."""

    def test_first_malformed_gets_full_diagnosis(self) -> None:
        s = _session()
        item = _prep(s, {"action": "save", "content": "x", "description": "d", "name5": "v"})
        assert "correction" in item["diagnosis"]
        assert s._memory_malformed_calls == 1

    def test_second_malformed_gets_bare_refusal(self) -> None:
        s = _session()
        first = _prep(s, {"action": "save", "content": "x", "description": "d", "name5": "v"})
        assert "diagnosis" in first
        second = _prep(s, {"action": "save", "name": "n", "query": "q"})
        assert "execute" not in second
        assert "diagnosis" not in second
        assert "correction" not in second["error"]
        assert s._memory_malformed_calls == 2

    def test_budget_is_per_session(self) -> None:
        s1 = _session()
        s2 = _session()
        _prep(s1, {"action": "save", "content": "x", "description": "d", "name5": "v"})
        # A different session instance still gets the full correction.
        fresh = _prep(s2, {"action": "save", "content": "x", "description": "d", "name5": "v"})
        assert "diagnosis" in fresh

    def test_valid_calls_do_not_consume_the_budget(self) -> None:
        s = _session()
        ok = _prep(s, {"action": "list"})
        assert ok.get("execute") is not None
        assert s._memory_malformed_calls == 0
        bad = _prep(s, {"action": "save", "content": "x", "description": "d", "name5": "v"})
        assert "diagnosis" in bad


def _memory_call_chunks(call_id: str, arguments: str) -> list[StreamChunk]:
    """Script one model turn that emits a single memory tool call."""
    return [
        StreamChunk(tool_call_deltas=[ToolCallDelta(index=0, id=call_id, name="memory")]),
        StreamChunk(
            tool_call_deltas=[ToolCallDelta(index=0, arguments_delta=arguments)],
            finish_reason="tool_calls",
        ),
    ]


class TestRealDispatchCorrection:
    """Real ``send()`` loops: paired tool results, scripted repair, readback.

    These drive the actual provider lowering seam — the malformed call, its
    stored refusal result, and the correction all appear in the SECOND
    provider request's wire messages — not a sanitizer in isolation.
    """

    def test_malformed_call_replayed_byte_for_byte_with_paired_refusal(self, tmp_db) -> None:
        _register_ws("ws-mem-dispatch", "u-mem-dispatch")
        s = _session(
            ws_id="ws-mem-dispatch", user_id="u-mem-dispatch", ui=_DispatchUI()
        )
        malformed = '{"action": "save", "content": "x", "description": "d", "name5": "v"}'
        valid = (
            '{"action": "save", "name": "repair_probe", '
            '"content": "fixed content", "description": "corrected on retry", '
            '"scope": "workstream"}'
        )
        provider = arm_session(
            s,
            _memory_call_chunks("tc_1", malformed),
            _memory_call_chunks("tc_2", valid),
            [StreamChunk(content_delta="done", finish_reason="stop")],
        )
        s.send("save a memory")

        assert provider.create_streaming.call_count == 3
        # Second request wire: the malformed call is byte-identical to what
        # the model emitted, paired with its stored refusal result.  No
        # invented marker fields anywhere.
        wire2 = provider.create_streaming.call_args_list[1].kwargs["messages"]
        assert "malformed_call_replayed_as_refusal" not in json.dumps(wire2)
        malformed_on_wire = [
            tc["function"]["arguments"]
            for m in wire2
            if m.get("role") == "assistant" and m.get("tool_calls")
            for tc in m["tool_calls"]
        ]
        assert malformed in malformed_on_wire
        tool_msgs = [m for m in wire2 if m.get("role") == "tool"]
        assert any(
            m.get("tool_call_id") == "tc_1" and "Error:" in (m.get("content") or "")
            for m in tool_msgs
        )

        # The corrected save landed through the real dispatcher.
        row = get_structured_memory_by_name(
            "repair_probe", scope="workstream", scope_id="ws-mem-dispatch"
        )
        assert row is not None
        assert row["content"] == "fixed content"

    def test_malformed_repeat_terminates_without_new_correction(self, tmp_db) -> None:
        _register_ws("ws-mem-repeat", "u-mem-repeat")
        s = _session(
            ws_id="ws-mem-repeat", user_id="u-mem-repeat", ui=_DispatchUI()
        )
        bad1 = '{"action": "save", "content": "x", "description": "d", "name5": "v"}'
        bad2 = '{"action": "save", "name": "repeat_probe", "query": "q"}'
        provider = arm_session(
            s,
            _memory_call_chunks("tc_1", bad1),
            _memory_call_chunks("tc_2", bad2),
            [StreamChunk(content_delta="stopped", finish_reason="stop")],
        )
        s.send("save it")

        assert provider.create_streaming.call_count == 3
        assert s._memory_malformed_calls == 2
        wire3 = provider.create_streaming.call_args_list[2].kwargs["messages"]
        refusal_texts = [
            m.get("content") or "" for m in wire3 if m.get("role") == "tool"
        ]
        # First refusal carries the structured correction; the repeat gets a
        # bare refusal with no new correction payload.
        assert any("correction:" in t for t in refusal_texts)
        assert any("Error:" in t and "correction:" not in t for t in refusal_texts)
        # The repeated malformed attempt never mutated storage.
        assert (
            get_structured_memory_by_name(
                "repeat_probe", scope="workstream", scope_id="ws-mem-repeat"
            )
            is None
        )

    def test_cross_session_readback_through_real_dispatcher(self, tmp_db) -> None:
        _register_ws("ws-mem-cross", "u-mem-cross")
        s1 = _session(
            ws_id="ws-mem-cross", user_id="u-mem-cross", ui=_DispatchUI()
        )
        provider1 = arm_session(
            s1,
            _memory_call_chunks(
                "tc_1",
                '{"action": "save", "name": "cross_probe", '
                '"content": "cross-session content", "description": "d", '
                '"scope": "workstream"}',
            ),
            [StreamChunk(content_delta="saved", finish_reason="stop")],
        )
        s1.send("save")
        assert provider1.create_streaming.call_count == 2

        s2 = _session(
            ws_id="ws-mem-cross", user_id="u-mem-cross", ui=_DispatchUI()
        )
        provider2 = arm_session(
            s2,
            _memory_call_chunks(
                "tc_1", '{"action": "get", "name": "cross_probe", "scope": "workstream"}'
            ),
            [StreamChunk(content_delta="read", finish_reason="stop")],
        )
        s2.send("read it back")

        wire2 = provider2.create_streaming.call_args_list[1].kwargs["messages"]
        tool_texts = [m.get("content") or "" for m in wire2 if m.get("role") == "tool"]
        assert any("cross-session content" in t for t in tool_texts)


class TestReplayHygiene:
    """Historical memory calls replay byte-for-byte; nothing is rewritten.

    The universal legalizer (pre-existing, all tools) still collapses
    non-JSON arguments to ``{}`` so a strict renderer cannot reject the
    request; the memory-specific rewriting v1 added is gone.
    """

    def _sanitize(self, calls: list[dict[str, Any]]) -> list[dict[str, Any]]:
        msgs = [{"role": "assistant", "tool_calls": calls}]
        return lowering.sanitize_tool_call_arguments(msgs)[0]["tool_calls"]

    def test_fused_call_replayed_byte_for_byte(self) -> None:
        raw = json.dumps(
            {"action": "save", "content": "x", "description": "d", "name5": "ts_probe_5"}
        )
        calls = [
            {
                "id": "c1",
                "type": "function",
                "function": {"name": "memory", "arguments": raw},
            }
        ]
        out = self._sanitize(calls)
        assert out[0]["function"]["arguments"] == raw  # byte-identical
        assert "malformed_call_replayed_as_refusal" not in out[0]["function"]["arguments"]

    def test_missing_name_call_replayed_byte_for_byte(self) -> None:
        raw = json.dumps(
            {
                "action": "save",
                "content": "x",
                "description": "d",
                "scope": "project",
                "query": "q",
                "limit": 5,
            }
        )
        calls = [
            {
                "id": "c2",
                "type": "function",
                "function": {"name": "memory", "arguments": raw},
            }
        ]
        out = self._sanitize(calls)
        assert out[0]["function"]["arguments"] == raw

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
        assert out[0]["function"]["arguments"] == raw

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

    def test_invalid_json_collapses_via_the_universal_legalizer(self) -> None:
        # Pre-existing legalize behavior shared by every tool: non-JSON
        # arguments become "{}" so a strict renderer cannot reject the
        # request.  No memory-specific marker is added on top.
        calls = [
            {
                "id": "c6",
                "type": "function",
                "function": {"name": "memory", "arguments": "not json"},
            }
        ]
        out = self._sanitize(calls)
        assert out[0]["function"]["arguments"] == "{}"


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
        assert "name5" not in _blob(item)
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
