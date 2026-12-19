from __future__ import annotations

import asyncio
import json
from pathlib import Path
from typing import Any


def calls(state: dict[str, Any]) -> list[dict[str, Any]]:
    path = Path(state["state"]) / "calls.jsonl"
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line]


def text_of(widget: Any) -> str:
    value = getattr(widget, "content", None)
    if value is None:
        value = getattr(widget, "renderable", None)
    if value is None:
        return str(widget)
    if hasattr(value, "plain"):
        return str(value.plain)
    return str(value)


async def settle(app: Any, pilot: Any, pause: float = 0.03) -> None:
    for _ in range(60):
        await pilot.pause(pause)
        active = list(app.workers)
        if not active and not app.busy and app.logs_proc is None:
            await pilot.pause(pause)
            return
        if active:
            try:
                await asyncio.wait_for(app.workers.wait_for_complete(), timeout=0.25)
            except asyncio.TimeoutError:
                pass
    await pilot.pause(pause)
