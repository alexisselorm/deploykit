from __future__ import annotations

import json
import os
import shutil
import signal
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable


class KitError(RuntimeError):
    """A kit command failed or returned something that was not the expected JSON."""

    def __init__(
        self,
        message: str,
        *,
        returncode: int = 1,
        stdout: str = "",
        stderr: str = "",
    ) -> None:
        super().__init__(message)
        self.returncode = returncode
        self.stdout = stdout
        self.stderr = stderr


@dataclass
class CommandResult:
    returncode: int
    stdout: str
    stderr: str


def find_kit_binary(explicit: str | None = None) -> str:
    if explicit:
        path = shutil.which(explicit) or (explicit if Path(explicit).is_file() else None)
        if not path:
            raise KitError(f"kit binary not found: {explicit}")
        return str(path)
    from_env = os.environ.get("DEPLOYKIT_KIT")
    if from_env:
        path = shutil.which(from_env) or (from_env if Path(from_env).is_file() else None)
        if not path:
            raise KitError(f"DEPLOYKIT_KIT points at a missing file: {from_env}")
        return str(path)
    found = shutil.which("kit")
    if found:
        return found
    raise KitError(
        "kit was not found on PATH; install deploykit or pass --kit-bin /path/to/kit"
    )


def terminate_process(proc: subprocess.Popen[str] | None) -> None:
    if proc is None or proc.poll() is not None:
        return
    try:
        os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
    except (ProcessLookupError, PermissionError, OSError):
        try:
            proc.terminate()
        except OSError:
            pass
    try:
        proc.wait(timeout=3)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
        except (ProcessLookupError, PermissionError, OSError):
            try:
                proc.kill()
            except OSError:
                pass
        try:
            proc.wait(timeout=1)
        except (subprocess.TimeoutExpired, OSError):
            pass


class Kit:
    """Thin wrapper around the installed kit CLI. Never uses a shell."""

    def __init__(self, binary: str, project: Path, environment: str) -> None:
        self.binary = binary
        self.project = project.resolve()
        self.environment = environment

    def command(self, *args: str, env: str | None = None) -> list[str]:
        environment = env or self.environment
        return [
            self.binary,
            "-C",
            str(self.project),
            *args,
            "--env",
            environment,
        ]

    def run(
        self,
        *args: str,
        env: str | None = None,
        input_text: str | None = None,
        timeout: float | None = None,
    ) -> CommandResult:
        cmd = self.command(*args, env=env)
        try:
            proc = subprocess.run(
                cmd,
                capture_output=True,
                text=True,
                input=input_text,
                timeout=timeout,
                check=False,
            )
        except FileNotFoundError as exc:
            raise KitError(f"could not run kit: {exc}") from exc
        except subprocess.TimeoutExpired as exc:
            raise KitError(f"kit {' '.join(args)} timed out") from exc
        return CommandResult(proc.returncode, proc.stdout, proc.stderr)

    def json(
        self,
        *args: str,
        env: str | None = None,
        timeout: float | None = 120,
        allow_nonzero: bool = False,
    ) -> Any:
        result = self.run(*args, env=env, timeout=timeout)
        if result.returncode != 0 and not allow_nonzero:
            message = result.stderr.strip() or result.stdout.strip() or f"exit {result.returncode}"
            raise KitError(message, returncode=result.returncode, stdout=result.stdout, stderr=result.stderr)
        if not result.stdout.strip():
            message = result.stderr.strip() or f"kit {' '.join(args)} returned no JSON"
            raise KitError(message, returncode=result.returncode or 1, stdout=result.stdout, stderr=result.stderr)
        try:
            return json.loads(result.stdout)
        except json.JSONDecodeError as exc:
            message = result.stderr.strip() or f"kit {' '.join(args)} returned invalid JSON: {exc}"
            raise KitError(message, returncode=result.returncode, stdout=result.stdout, stderr=result.stderr) from exc

    def stream(
        self,
        args: list[str],
        *,
        env: str | None = None,
        input_text: str | None = None,
        on_line: Callable[[str], None] | None = None,
        on_start: Callable[[subprocess.Popen[str]], None] | None = None,
    ) -> int:
        cmd = self.command(*args, env=env)
        try:
            proc = subprocess.Popen(
                cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                stdin=subprocess.PIPE if input_text is not None else subprocess.DEVNULL,
                text=True,
                bufsize=1,
                start_new_session=True,
            )
        except FileNotFoundError as exc:
            raise KitError(f"could not run kit: {exc}") from exc
        if on_start is not None:
            on_start(proc)
        if input_text is not None and proc.stdin is not None:
            try:
                proc.stdin.write(input_text)
                proc.stdin.close()
            except (BrokenPipeError, OSError):
                pass
        assert proc.stdout is not None
        try:
            for line in proc.stdout:
                if on_line is not None:
                    on_line(line.rstrip("\n"))
        finally:
            proc.stdout.close()
            if input_text is None and proc.stdin is not None:
                proc.stdin.close()
        return proc.wait()

    def call_interactive(self, *args: str, env: str | None = None) -> int:
        """Run a command attached to the terminal, for editors after the TUI is suspended."""
        return subprocess.call(self.command(*args, env=env))
