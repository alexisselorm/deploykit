from __future__ import annotations

import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from deploykit_tui.kit import Kit, KitError, find_kit_binary, terminate_process
from tests.support import calls


def test_command_puts_project_before_and_env_after_the_command(stub_state):
    kit = Kit(str(stub_state["stub"]), stub_state["project"], "staging")
    cmd = kit.command("env", "list", "--json")
    assert cmd[0] == str(stub_state["stub"])
    assert cmd[1:3] == ["-C", str(stub_state["project"].resolve())]
    assert cmd[3:6] == ["env", "list", "--json"]
    assert cmd[-2:] == ["--env", "staging"]


def test_json_and_stdin_never_put_a_secret_in_argv(stub_state):
    kit = Kit(str(stub_state["stub"]), stub_state["project"], "prod")
    info = kit.json("info", "--json")
    assert info["project"] == "demo"

    result = kit.run("env", "set", "env/api.env", "API_KEY", input_text="s3cret")
    assert result.returncode == 0
    recorded = calls(stub_state)
    set_call = recorded[-1]
    assert set_call["clean"] == ["env", "set", "env/api.env", "API_KEY"]
    assert set_call["stdin"] == "s3cret"
    assert all("s3cret" not in str(arg) for arg in set_call["argv"])


def test_json_reports_stderr_on_failure_and_allows_expected_nonzero(stub_state):
    kit = Kit(str(stub_state["stub"]), stub_state["project"], "prod")
    (Path(stub_state["state"]) / "status_error").write_text("boom from server\n")
    with pytest.raises(KitError) as caught:
        kit.json("status", "--json")
    assert "boom from server" in str(caught.value)

    (Path(stub_state["state"]) / "check_rc").write_text("1")
    check = kit.json("check", "--json", allow_nonzero=True)
    assert check["ok"] is True


def test_find_kit_binary_rejects_missing_paths():
    with pytest.raises(KitError):
        find_kit_binary("/nonexistent/kit")


def test_terminate_process_stops_a_child_session():
    proc = subprocess.Popen(
        [sys.executable, "-c", "import time; time.sleep(30)"],
        start_new_session=True,
    )
    terminate_process(proc)
    assert proc.poll() is not None


def test_real_kit_info_json_uses_the_installed_library():
    if not shutil.which("yq") or not shutil.which("jq"):
        pytest.skip("needs yq and jq")
    repo = Path(__file__).resolve().parents[2]
    kit_bin = repo / "bin" / "kit"
    sample = repo / "examples" / "sample-app"
    data = Kit(str(kit_bin), sample, "prod").json("info", "--json")
    assert data["schema_version"] == 1
    assert data["project"] == "sample-app"
    assert data["environment"] == "prod"
    assert "api" in data["services"]
    assert data["environments"][0]["name"] == "prod"
