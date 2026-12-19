#!/usr/bin/env python3
"""Test stand-in for the kit CLI. Driven by JSON fixtures in STUB_STATE."""
from __future__ import annotations

import json
import os
import sys
import time
from pathlib import Path


def main() -> int:
    state_dir = os.environ.get("STUB_STATE")
    if not state_dir:
        print("STUB_STATE is not set", file=sys.stderr)
        return 2
    state = Path(state_dir)
    raw = sys.argv[1:]
    clean: list[str] = []
    project = ""
    environment = ""
    index = 0
    while index < len(raw):
        arg = raw[index]
        if arg == "-C" and index + 1 < len(raw):
            project = raw[index + 1]
            index += 2
        elif arg == "--env" and index + 1 < len(raw):
            environment = raw[index + 1]
            index += 2
        else:
            clean.append(arg)
            index += 1

    def pick(name: str) -> Path:
        specific = state / f"{name}_{environment}.json"
        if specific.exists():
            return specific
        return state / f"{name}.json"

    def record(stdin_text: str | None = None) -> None:
        entry = {
            "argv": raw,
            "clean": clean,
            "project": project,
            "environment": environment,
            "stdin": stdin_text,
        }
        with (state / "calls.jsonl").open("a", encoding="utf-8") as handle:
            handle.write(json.dumps(entry) + "\n")

    def emit(path: Path) -> int:
        if not path.exists():
            print(f"stub: missing fixture {path.name}", file=sys.stderr)
            return 1
        sys.stdout.write(path.read_text(encoding="utf-8"))
        sys.stdout.flush()
        return 0

    def exit_code(name: str) -> int:
        path = state / name
        if path.exists():
            try:
                return int(path.read_text().strip())
            except ValueError:
                return 1
        return 0

    if clean[:2] == ["info", "--json"]:
        error = state / "info_error"
        if error.exists():
            record()
            print(error.read_text(encoding="utf-8").strip(), file=sys.stderr)
            return 1
        record()
        return emit(pick("info"))

    if clean[:2] == ["check", "--json"]:
        record()
        code = emit(pick("check"))
        return exit_code("check_rc") if code == 0 else code

    if clean[:2] == ["status", "--json"]:
        record()
        error = state / "status_error"
        if error.exists():
            print(error.read_text(encoding="utf-8").strip(), file=sys.stderr)
            return 1
        return emit(pick("status"))

    if clean[:3] == ["env", "list", "--json"]:
        record()
        return emit(pick("env_list"))

    if clean[:3] == ["env", "diff", "--json"]:
        record()
        code = emit(pick("env_diff"))
        return exit_code("env_diff_rc") if code == 0 else code

    if clean[:3] == ["team", "list", "--json"]:
        record()
        return emit(pick("team"))

    if clean[:4] == ["deploy", "--dry-run", "--json"]:
        record()
        error = state / "plan_error"
        if error.exists():
            print(error.read_text(encoding="utf-8").strip(), file=sys.stderr)
            return 1
        return emit(pick("plan"))

    if clean and clean[0] == "logs":
        record()
        log_file = state / "logs.txt"
        lines = log_file.read_text(encoding="utf-8").splitlines() if log_file.exists() else []
        for line in lines:
            print(line, flush=True)
        if (state / "logs_hang").exists():
            while True:
                time.sleep(0.2)
        return 0

    if clean[:2] == ["env", "set"]:
        stdin_text: str | None = None
        if "--generate" not in clean:
            stdin_text = sys.stdin.read()
        record(stdin_text)
        print("ok: set key", file=sys.stderr)
        return exit_code("env_set_rc")

    if clean[:3] == ["ci", "known-hosts"]:
        record()
        sys.stdout.write("vps.example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIdemo\n")
        print("256 SHA256:demofingerprint (ED25519)", file=sys.stderr)
        return 0

    # mutations: deploy, rollback, env unset, env pull, team add/remove, server traefik
    stdin_text = sys.stdin.read() if clean[:2] == ["env", "pull"] else None
    record(stdin_text)
    output_file = state / "mutation_output.txt"
    if output_file.exists():
        for line in output_file.read_text(encoding="utf-8").splitlines():
            print(line, file=sys.stderr)
    else:
        print(f"ok: {' '.join(clean)}", file=sys.stderr)
    for index, item in enumerate(clean):
        if item == "deploy":
            return exit_code("deploy_rc")
    return exit_code("mutation_rc")


if __name__ == "__main__":
    raise SystemExit(main())
