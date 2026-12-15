#!/usr/bin/env python3
"""ユーザーストーリーを整形しているエージェントの実行情報を取得する。"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import uuid
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Iterable, Mapping


UNKNOWN = "不明"
SESSION_ID_PATTERN = re.compile(r"^[0-9A-Za-z._-]+$")


@dataclass(frozen=True)
class ExecutionContext:
    execution_environment: str
    model: str = UNKNOWN
    reasoning_level: str = UNKNOWN


def get_workfile_owner(
    environ: Mapping[str, str] | None = None,
    session_id: str | None = None,
) -> str:
    """セッションを区別し、パスへ安全に埋め込める所有トークンを返す。"""
    current_environ = os.environ if environ is None else environ
    if session_id == "${CLAUDE_SESSION_ID}":
        session_id = None
    if current_environ.get("CLAUDECODE") == "1" or session_id:
        namespace = "claude"
        identifier = session_id or current_environ.get("CLAUDE_CODE_SESSION_ID")
    else:
        namespace = "codex"
        identifier = current_environ.get("CODEX_THREAD_ID")
    if identifier and identifier.strip():
        digest = hashlib.sha256(identifier.encode("utf-8")).hexdigest()
        return f"{namespace}-{digest}"
    return f"run-{uuid.uuid4().hex}"


def detect_execution_context(
    environ: Mapping[str, str] | None = None,
    home: Path | None = None,
) -> ExecutionContext:
    """実行中のClaude CodeまたはCodexセッションから実効値を取得する。"""

    current_environ = os.environ if environ is None else environ
    current_home = Path.home() if home is None else home

    if current_environ.get("CLAUDECODE") == "1":
        return _detect_claude_code(current_environ, current_home)
    if current_environ.get("CODEX_THREAD_ID"):
        return _detect_codex(current_environ, current_home)
    return ExecutionContext(execution_environment=UNKNOWN)


def _detect_claude_code(
    environ: Mapping[str, str],
    home: Path,
) -> ExecutionContext:
    session_id = environ.get("CLAUDE_CODE_SESSION_ID", "")
    model = UNKNOWN

    if _is_safe_session_id(session_id):
        transcript = _newest_file(
            (home / ".claude" / "projects",),
            f"{session_id}.jsonl",
        )
        if transcript is not None:
            model = _read_claude_model(transcript)

    return ExecutionContext(
        execution_environment="Claude Code",
        model=model,
        reasoning_level=_non_empty(environ.get("CLAUDE_EFFORT")),
    )


def _detect_codex(
    environ: Mapping[str, str],
    home: Path,
) -> ExecutionContext:
    session_id = environ.get("CODEX_THREAD_ID", "")
    if not _is_safe_session_id(session_id):
        return ExecutionContext(execution_environment="Codex")

    codex_home_value = environ.get("CODEX_HOME")
    codex_home = Path(codex_home_value).expanduser() if codex_home_value else home / ".codex"
    transcript = _newest_file(
        (codex_home / "sessions", codex_home / "archived_sessions"),
        f"*{session_id}.jsonl",
    )
    if transcript is None:
        return ExecutionContext(execution_environment="Codex")

    model, reasoning_level = _read_codex_context(transcript)
    return ExecutionContext(
        execution_environment="Codex",
        model=model,
        reasoning_level=reasoning_level,
    )


def _read_claude_model(path: Path) -> str:
    model = UNKNOWN
    for record in _read_json_lines(path):
        if record.get("type") != "assistant":
            continue
        message = record.get("message")
        if not isinstance(message, dict):
            continue
        candidate = message.get("model")
        if isinstance(candidate, str) and candidate.strip() and candidate != "<synthetic>":
            model = candidate
    return model


def _read_codex_context(path: Path) -> tuple[str, str]:
    model = UNKNOWN
    reasoning_level = UNKNOWN

    for record in _read_json_lines(path):
        record_type = record.get("type")
        payload = record.get("payload")
        if not isinstance(payload, dict):
            continue

        if record_type == "turn_context":
            model = _prefer_non_empty(payload.get("model"), model)
            reasoning_level = _prefer_non_empty(payload.get("effort"), reasoning_level)
            continue

        if record_type != "event_msg" or payload.get("type") != "thread_settings_applied":
            continue
        settings = payload.get("thread_settings")
        if not isinstance(settings, dict):
            continue
        model = _prefer_non_empty(settings.get("model"), model)
        reasoning_level = _prefer_non_empty(
            settings.get("reasoning_effort"),
            reasoning_level,
        )

    return model, reasoning_level


def _read_json_lines(path: Path) -> Iterable[dict[str, object]]:
    try:
        with path.open(encoding="utf-8") as transcript:
            for line in transcript:
                try:
                    record = json.loads(line)
                except (json.JSONDecodeError, UnicodeDecodeError):
                    continue
                if isinstance(record, dict):
                    yield record
    except OSError:
        return


def _newest_file(roots: Iterable[Path], pattern: str) -> Path | None:
    candidates: list[Path] = []
    for root in roots:
        if not root.is_dir():
            continue
        try:
            candidates.extend(path for path in root.rglob(pattern) if path.is_file())
        except OSError:
            continue
    if not candidates:
        return None
    return max(candidates, key=_mtime_or_zero)


def _mtime_or_zero(path: Path) -> float:
    try:
        return path.stat().st_mtime
    except OSError:
        return 0.0


def _is_safe_session_id(session_id: str) -> bool:
    return bool(session_id and SESSION_ID_PATTERN.fullmatch(session_id))


def _prefer_non_empty(candidate: object, fallback: str) -> str:
    if isinstance(candidate, str) and candidate.strip():
        return candidate
    return fallback


def _non_empty(candidate: str | None) -> str:
    if candidate is not None and candidate.strip():
        return candidate
    return UNKNOWN


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--session-id", help="Claude Codeのスキル置換で得たセッションID")
    args = parser.parse_args()
    context = detect_execution_context()
    result = asdict(context)
    result["workfile_owner"] = get_workfile_owner(session_id=args.session_id)
    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
