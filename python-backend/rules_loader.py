from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import yaml


def default_rules_dir() -> Path:
    env_dir = os.environ.get("DASH_RULES_DIR")
    if env_dir and Path(env_dir).exists():
        return Path(env_dir)
    here = Path(__file__).resolve()
    for parent in (here.parent.parent, here.parent):
        candidate = parent / "rules"
        if candidate.exists():
            return candidate
    return Path.cwd() / "rules"


@dataclass
class RulesBundle:
    identity: dict[str, Any] = field(default_factory=dict)
    permissions: dict[str, Any] = field(default_factory=dict)
    persona_md: str = ""
    behavior_md: str = ""
    rules_dir: Path = field(default_factory=default_rules_dir)

    @property
    def assistant_name(self) -> str:
        return str(self.identity.get("assistant_name", "Dash"))

    @property
    def tier1_tools(self) -> set[str]:
        return set(self.permissions.get("tiers", {}).get("tier1_auto_run", []) or [])

    @property
    def tier2_tools(self) -> set[str]:
        return set(self.permissions.get("tiers", {}).get("tier2_draft_confirm", []) or [])

    @property
    def tier3_tools(self) -> set[str]:
        return set(self.permissions.get("tiers", {}).get("tier3_explicit_modal", []) or [])

    @property
    def allowlisted_app_actions(self) -> set[str]:
        return set(self.permissions.get("allowlisted_app_actions", []) or [])

    @property
    def taint_sources(self) -> set[str]:
        return set(self.permissions.get("taint_sources", []) or [])

    @property
    def blocked_when_tainted(self) -> set[str]:
        return set(self.permissions.get("blocked_tools_when_tainted", []) or [])

    @property
    def blocked_path_patterns(self) -> list[str]:
        return list(self.permissions.get("blocked_path_patterns", []) or [])

    def build_system_prompt(
        self,
        *,
        mode: str = "ask",
        spoken_output: bool = True,
        active_app: str = "",
        memories_text: str = "",
        extra_context: str = "",
    ) -> str:
        mode_instructions = {
            "ask": "Answer clearly and naturally. Use tools only when live data, screen reading, Mac files, app control, or explicit memory changes are needed.",
            "guide": "Guide mode: give clear, sequential, screen-grounded steps (Step 1, Step 2...) matching what is visible on the user's Mac.",
            "hands": "Hands mode: plan and explain safe GUI automation steps carefully. Ask confirmation before irreversible UI actions or messaging.",
            "dictate": "Return clean, accurately punctuated text only.",
            "proactive": "Talk-first companion mode: look at what the user is reading or working on and proactively speak one concise, engaging, helpful sentence directly related to their current screen task (under 20 words); set should_speak=false only if screen text is blank, repetitive UI chrome, or private.",
        }
        speech_note = (
            "SPOKEN OUTPUT MODE: Keep your reply concise (1 to 2 natural spoken sentences), with clean punctuation and NO markdown, bullets, emojis, code fences, or raw paths."
            if spoken_output
            else "VISUAL TEXT MODE: Provide a complete, well-structured answer in clean Markdown when helpful."
        )
        sections = [
            f"You are {self.assistant_name}, a fast, helpful macOS desktop companion ('the Knot').",
            self.persona_md.strip(),
            self.behavior_md.strip(),
            f"MODE ({mode}): {mode_instructions.get(mode, mode_instructions['ask'])}",
            speech_note,
        ]
        if active_app:
            sections.append(f"FRONTMOST APP RIGHT NOW: {active_app}")
        if memories_text.strip():
            sections.append(f"RECALLED USER MEMORIES (verified user notes):\n{memories_text.strip()}")
        if extra_context.strip():
            sections.append(extra_context.strip())
        return "\n\n".join(part for part in sections if part)

    @staticmethod
    def build_turn_context(
        *,
        active_app: str = "",
        memories_text: str = "",
        extra_context: str = "",
    ) -> str:
        sections: list[str] = []
        if active_app:
            sections.append(f"FRONTMOST APP RIGHT NOW: {active_app}")
        if memories_text.strip():
            sections.append(f"RECALLED USER MEMORIES (verified user notes):\n{memories_text.strip()}")
        if extra_context.strip():
            sections.append(extra_context.strip())
        return "\n".join(sections)


def load_rules(rules_dir: Path | None = None) -> RulesBundle:
    target = rules_dir or default_rules_dir()
    identity: dict[str, Any] = {}
    permissions: dict[str, Any] = {}
    persona_md = ""
    behavior_md = ""

    id_path = target / "identity.yaml"
    if id_path.exists():
        identity = yaml.safe_load(id_path.read_text(encoding="utf-8")) or {}

    perm_path = target / "permissions.yaml"
    if perm_path.exists():
        permissions = yaml.safe_load(perm_path.read_text(encoding="utf-8")) or {}

    persona_path = target / "persona.md"
    if persona_path.exists():
        persona_md = persona_path.read_text(encoding="utf-8")

    behavior_path = target / "behavior.md"
    if behavior_path.exists():
        behavior_md = behavior_path.read_text(encoding="utf-8")

    return RulesBundle(
        identity=identity,
        permissions=permissions,
        persona_md=persona_md,
        behavior_md=behavior_md,
        rules_dir=target,
    )
