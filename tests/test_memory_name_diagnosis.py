"""Regression tests for the memory save/get/delete missing-name diagnosis.

Root cause of the recurring "Error: memory name is required" loop
(workstream 471ae1282, 2026-12-08 and 2026-12-13): the model omits the
``name`` key entirely or emits a fused key (``"name5": ...``), and the
bare error gave it nothing to correct, so retries repeated the miss.
These tests pin the diagnosis: it names the received keys and the fused
candidate, and it NEVER accepts a fused key as a valid name.
"""

from __future__ import annotations

from typing import Any
from unittest.mock import MagicMock

from turnstone.core.session import ChatSession


def _session() -> ChatSession:
    return ChatSession(
        client=MagicMock(),
        model="test-model",
        ui=MagicMock(),
        instructions=None,
        temperature=0.5,
        max_tokens=4096,
        tool_timeout=30,
    )


def _diagnosis(args: dict[str, Any]) -> str:
    return ChatSession._memory_name_diagnosis(args)


class TestMemoryNameDiagnosis:
    def test_no_arguments_besides_action(self) -> None:
        out = _diagnosis({"action": "save"})
        assert "no arguments were received" in out

    def test_plain_key_drop_names_received_keys(self) -> None:
        # Measured 2026-12-08 12:17:52: keys included description/scope/
        # query/limit but no name.
        args = {
            "action": "save",
            "content": "x",
            "description": "d",
            "scope": "project",
            "query": "q",
            "limit": 5,
        }
        out = _diagnosis(args)
        assert "received keys: content, description, limit, query, scope" in out

    def test_fused_key_is_named_with_hint(self) -> None:
        # Measured 2026-12-13 12:32:44: {"name5": "ts_repair_probe_5"}.
        args = {
            "action": "save",
            "content": "x",
            "description": "d",
            "name5": "ts_repair_probe_5",
        }
        out = _diagnosis(args)
        assert "name5" in out
        assert "fused 'name' + value" in out
        assert '"name": "ts"' in out or 'resend with "name"' in out

    def test_fused_key_with_empty_value(self) -> None:
        args = {"action": "get", "nameX": ""}
        out = _diagnosis(args)
        assert "nameX" in out
        assert "no usable value" in out

    def test_clean_args_have_no_fused_clause(self) -> None:
        args = {"action": "save", "content": "x", "description": "d"}
        out = _diagnosis(args)
        assert "fused" not in out

    def test_non_string_fused_value_ignored(self) -> None:
        args = {"action": "save", "name_count": 5}
        out = _diagnosis(args)
        assert "fused" not in out
        assert "received keys: name_count" in out


class TestMemorySaveMissingNameWiring:
    """The prepared save error carries the diagnosis, and fails closed."""

    def test_save_missing_name_error_carries_diagnosis(self) -> None:
        session = _session()
        item = session._prepare_memory(
            "c1",
            {"action": "save", "content": "x", "description": "d"},
        )
        assert item.get("error")
        assert "'name' is required for save" in item["error"]
        assert "received keys: content, description" in item["error"]
        assert "execute" not in item  # nothing dispatched

    def test_save_fused_name_is_refused_with_hint(self) -> None:
        session = _session()
        item = session._prepare_memory(
            "c2",
            {
                "action": "save",
                "content": "x",
                "description": "d",
                "name9": "ts_probe_9",
            },
        )
        assert item.get("error")
        assert "'name' is required for save" in item["error"]
        assert "name9" in item["error"]
        assert "execute" not in item  # fail closed, never dispatch

    def test_save_with_name_still_dispatches(self) -> None:
        session = _session()
        item = session._prepare_memory(
            "c3",
            {
                "action": "save",
                "name": "synthetic_probe_name",
                "content": "x",
                "description": "d",
            },
        )
        assert item.get("execute") is not None
        assert item["name"] == "synthetic_probe_name"

    def test_get_missing_name_error_carries_diagnosis(self) -> None:
        session = _session()
        item = session._prepare_memory("c4", {"action": "get", "query": "x"})
        assert item.get("error")
        assert "'name' is required for get" in item["error"]
        assert "received keys: query" in item["error"]

    def test_delete_missing_name_error_carries_diagnosis(self) -> None:
        session = _session()
        item = session._prepare_memory("c5", {"action": "delete"})
        assert item.get("error")
        assert "name is required for delete" in item["error"]
