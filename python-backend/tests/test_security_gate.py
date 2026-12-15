from pathlib import Path

from rules_loader import load_rules
from security_gate import SecurityGate, redact_secrets


def test_blocks_writes_and_sensitive_paths():
    gate = SecurityGate(load_rules())

    d_write = gate.evaluate(tool_name="write_file", args={"path": "~/notes.txt"})
    assert d_write.decision == "BLOCK"

    d_ssh = gate.evaluate(tool_name="read_file", args={"path": "~/.ssh/id_rsa"})
    assert d_ssh.decision == "BLOCK"

    d_env = gate.evaluate(tool_name="read_file", args={"path": "/Users/mac/project/.env"})
    assert d_env.decision == "BLOCK"

    d_normal = gate.evaluate(tool_name="read_file", args={"path": "~/Documents/notes.md"})
    assert d_normal.decision == "ALLOW"


def test_taint_requires_confirmation_before_memory_write():
    gate = SecurityGate(load_rules())
    d_web = gate.evaluate(tool_name="web_search", args={"query": "swift docs"}, turn_id="t1")
    assert d_web.decision == "ALLOW"
    gate.mark_tainted("t1", "web_search")

    d_mem = gate.evaluate(tool_name="save_project_memory", args={"text": "User likes Swift"}, turn_id="t1")
    assert d_mem.decision == "CONFIRM"
    assert d_mem.approval_token

    d_mem_approved = gate.evaluate(
        tool_name="save_project_memory",
        args={"text": "User likes Swift"},
        turn_id="t1",
        approval_token=d_mem.approval_token,
    )
    assert d_mem_approved.decision == "ALLOW"


def test_redacts_api_keys():
    raw = "key1=AIzaSyDummyKeyValue1234567890 key2=nvapi-1234567890abcdef1234 key3=pk_1234567890abcdef"
    redacted = redact_secrets(raw)
    assert "AIza" not in redacted
    assert "nvapi-" not in redacted
    assert "pk_" not in redacted


def test_blocks_exact_system_dir_and_dash_db():
    from security_gate import normalize_sensitive_check

    blocked_sys, _ = normalize_sensitive_check("/System")
    assert blocked_sys is True

    blocked_db, _ = normalize_sensitive_check("~/Library/Application Support/Dash/dash-core.db")
    assert blocked_db is True
