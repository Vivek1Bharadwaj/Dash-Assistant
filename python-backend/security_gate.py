from __future__ import annotations

import os
import re
import secrets
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from rules_loader import RulesBundle


SECRET_PATTERNS = [
    re.compile(r"\b(?:pk|sk|rk)_[A-Za-z0-9_\-]{12,}\b"),
    re.compile(r"\bsk-(?:proj-|ant-)?[A-Za-z0-9_\-]{16,}\b"),
    re.compile(r"\bAIza[0-9A-Za-z_\-]{20,}\b"),
    re.compile(r"\bnvapi-[A-Za-z0-9_\-]{16,}\b"),
    re.compile(r"(?i)bearer\s+[A-Za-z0-9._\-]{16,}"),
]

WRITE_OR_DELETE_TOOLS = {
    "write_file",
    "edit_file",
    "delete_file",
    "remove_file",
    "rm",
    "mkdir",
    "mv",
    "cp",
    "run_shell",
    "bash",
}

DEFAULT_BLOCKED_PATTERNS = [
    "/.ssh",
    "keychains",
    "/library/keychains",
    "/etc/",
    "/system/",
    "/.aws",
    "/.gnupg",
    ".env",
    "id_rsa",
    "id_ed25519",
    "id_ecdsa",
    "dash-core.db",
    "nus-core.db",
    "project_rag.db",
]


def redact_secrets(text: str) -> str:
    cleaned = text or ""
    for pat in SECRET_PATTERNS:
        cleaned = pat.sub("[REDACTED_SECRET]", cleaned)
    return cleaned


def contains_secret(text: str) -> bool:
    return any(pat.search(text or "") for pat in SECRET_PATTERNS)


def normalize_sensitive_check(path_str: str, extra_patterns: list[str] | None = None) -> tuple[bool, str]:
    raw = (path_str or "").strip()
    if not raw:
        return True, "Empty path is not allowed."
    expanded = os.path.expanduser(raw)
    try:
        resolved = str(Path(expanded).resolve())
    except Exception:
        resolved = expanded

    candidates = [raw.lower(), expanded.lower(), resolved.lower()]
    home_ssh = str(Path.home() / ".ssh").lower()

    patterns = list(DEFAULT_BLOCKED_PATTERNS)
    for item in extra_patterns or []:
        normalized = os.path.expanduser(item).lower()
        if normalized not in patterns:
            patterns.append(normalized)

    for candidate in candidates:
        if home_ssh in candidate or candidate.startswith("/etc/") or candidate == "/etc" or candidate.startswith("/system/") or candidate == "/system":
            return True, f"Read access blocked for sensitive system or credential path: {raw}"
        base = os.path.basename(candidate)
        if base == ".env" or base.startswith(".env.") or base in {"id_rsa", "id_ed25519", "id_ecdsa"}:
            return True, f"Read access blocked for credential file: {base}"
        for pat in patterns:
            p = pat.strip().lower()
            if not p:
                continue
            if p == ".env":
                continue
            if p in candidate:
                return True, f"Read access blocked by security policy ({pat})."
    return False, ""


@dataclass
class GateDecision:
    decision: str  # "ALLOW" | "CONFIRM" | "BLOCK"
    tier: int
    reason: str = ""
    approval_token: str = ""
    summary: str = ""


@dataclass
class PendingAction:
    token: str
    tool_name: str
    args: dict[str, Any]
    summary: str
    tier: int
    created_at: float


class SecurityGate:
    def __init__(self, rules: RulesBundle, approval_ttl_sec: float = 120.0) -> None:
        self.rules = rules
        self.approval_ttl_sec = approval_ttl_sec
        self._pending: dict[str, PendingAction] = {}
        self._tainted_turns: dict[str, set[str]] = {}

    def mark_tainted(self, turn_id: str, source_tool: str) -> None:
        if source_tool in self.rules.taint_sources:
            self._tainted_turns.setdefault(turn_id, set()).add(source_tool)

    def clear_turn(self, turn_id: str) -> None:
        self._tainted_turns.pop(turn_id, None)

    def evaluate(
        self,
        *,
        tool_name: str,
        args: dict[str, Any],
        turn_id: str = "default",
        approval_token: str = "",
    ) -> GateDecision:
        if tool_name in WRITE_OR_DELETE_TOOLS:
            return GateDecision(
                decision="BLOCK",
                tier=3,
                reason="Filesystem modification or shell execution is disabled; Mac access is strictly read-only.",
            )

        # Whole-Mac read-only filesystem enforcement
        if tool_name in {"list_dir", "find_files", "read_file", "open_path"}:
            target = str(args.get("path") or args.get("root") or "")
            if target:
                blocked, reason = normalize_sensitive_check(target, self.rules.blocked_path_patterns)
                if blocked:
                    return GateDecision(decision="BLOCK", tier=3, reason=reason)

        # App action allowlist
        effective_key = tool_name
        if tool_name == "run_app_action":
            action = str(args.get("action") or "").strip()
            if action not in self.rules.allowlisted_app_actions:
                return GateDecision(
                    decision="BLOCK",
                    tier=3,
                    reason=f"App action '{action}' is not in allowlisted_app_actions.",
                )
            effective_key = f"run_app_action:{action}"

        # Tainted turn guard for durable memory writes
        if tool_name in self.rules.blocked_when_tainted and self._tainted_turns.get(turn_id):
            sources = ", ".join(sorted(self._tainted_turns[turn_id]))
            if not self._consume_valid_token(approval_token, tool_name, args):
                summary = f"Save memory after reading untrusted sources ({sources})"
                token = self._register_pending(tool_name, args, summary, tier=3)
                return GateDecision(
                    decision="CONFIRM",
                    tier=3,
                    reason=f"Turn contains untrusted data from {sources}; explicit confirmation required before saving memory.",
                    approval_token=token,
                    summary=summary,
                )

        if effective_key in self.rules.tier3_tools or tool_name in self.rules.tier3_tools:
            if self._consume_valid_token(approval_token, tool_name, args):
                return GateDecision(decision="ALLOW", tier=3)
            summary = self._summarize_action(tool_name, args)
            token = self._register_pending(tool_name, args, summary, tier=3)
            return GateDecision(
                decision="CONFIRM",
                tier=3,
                reason=f"Explicit confirmation required for {tool_name}.",
                approval_token=token,
                summary=summary,
            )

        if effective_key in self.rules.tier2_tools or tool_name in self.rules.tier2_tools:
            if self._consume_valid_token(approval_token, tool_name, args):
                return GateDecision(decision="ALLOW", tier=2)
            summary = self._summarize_action(tool_name, args)
            token = self._register_pending(tool_name, args, summary, tier=2)
            return GateDecision(
                decision="CONFIRM",
                tier=2,
                reason=f"Review and confirm before sending or committing {tool_name}.",
                approval_token=token,
                summary=summary,
            )

        if effective_key in self.rules.tier1_tools or tool_name in self.rules.tier1_tools:
            return GateDecision(decision="ALLOW", tier=1)

        return GateDecision(
            decision="BLOCK",
            tier=3,
            reason=f"Tool '{tool_name}' is not permitted by rules/permissions.yaml.",
        )

    def resolve_approval(self, approval_token: str, approved: bool) -> PendingAction | None:
        self._prune_expired()
        pending = self._pending.get(approval_token)
        if not pending:
            return None
        if not approved:
            self._pending.pop(approval_token, None)
            return None
        return pending

    def _consume_valid_token(self, token: str, tool_name: str, args: dict[str, Any]) -> bool:
        self._prune_expired()
        if not token:
            return False
        pending = self._pending.get(token)
        if not pending:
            return False
        if pending.tool_name != tool_name:
            return False
        self._pending.pop(token, None)
        return True

    def _register_pending(self, tool_name: str, args: dict[str, Any], summary: str, tier: int) -> str:
        self._prune_expired()
        token = secrets.token_urlsafe(18)
        self._pending[token] = PendingAction(
            token=token,
            tool_name=tool_name,
            args=dict(args),
            summary=summary,
            tier=tier,
            created_at=time.time(),
        )
        return token

    def _prune_expired(self) -> None:
        now = time.time()
        expired = [k for k, v in self._pending.items() if now - v.created_at > self.approval_ttl_sec]
        for k in expired:
            self._pending.pop(k, None)

    @staticmethod
    def _summarize_action(tool_name: str, args: dict[str, Any]) -> str:
        safe_parts = []
        for k, v in args.items():
            val = redact_secrets(str(v))
            if len(val) > 80:
                val = val[:77] + "..."
            safe_parts.append(f"{k}={val}")
        return f"{tool_name}({', '.join(safe_parts)})"
