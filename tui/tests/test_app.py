from __future__ import annotations

import asyncio
import json
from pathlib import Path

from textual.widgets import Button, DataTable, Input, Select, Static

from deploykit_tui.app import DeployKitApp
from deploykit_tui.modals import ConfirmScreen, DeployScreen, EnvSetScreen, TeamAddScreen
from tests.support import calls, settle, text_of


def run_app(stub_state, environment: str = "prod"):
    return DeployKitApp(
        project=stub_state["project"],
        environment=environment,
        kit_bin=str(stub_state["stub"]),
    )


def test_app_starts_with_header_overview_and_check(stub_state):
    async def scenario():
        app = run_app(stub_state)
        async with app.run_test(size=(120, 40)) as pilot:
            await settle(app, pilot)
            header = text_of(app.query_one("#header", Static))
            assert "demo" in header
            assert "prod" in header
            assert "deploy@vps.example.com:22" in header
            assert "2.5.1" in header
            body = text_of(app.query_one("#overview-body", Static))
            assert "sha-aaa" in body
            assert "sha-old" in body
            assert "ghcr.io/example/demo/api:latest" in body
            assert "demo warning" in body
            assert app.status_data["current"] == "sha-aaa"
            assert app.check_data["ok"] is True
            recorded = calls(stub_state)
            assert ["info", "--json"] in [call["clean"] for call in recorded]
            assert ["status", "--json"] in [call["clean"] for call in recorded]
            assert ["check", "--json"] in [call["clean"] for call in recorded]

    asyncio.run(scenario())


def test_environment_switch_reloads_and_does_not_leak_previous_data(stub_state):
    async def scenario():
        app = run_app(stub_state)
        async with app.run_test(size=(120, 40)) as pilot:
            await settle(app, pilot)
            await pilot.press("bracketright")
            await settle(app, pilot)
            assert app.environment == "staging"
            assert "staging.example.com" in text_of(app.query_one("#header", Static))
            assert app.status_data["current"] == "stag-111"
            assert "sha-aaa" not in text_of(app.query_one("#overview-body", Static))

            await pilot.press("2")
            await settle(app, pilot)
            assert app.env_data["environment"] == "staging"
            table = app.query_one("#env-files", DataTable)
            assert table.row_count == 1
            assert table.get_row_at(0)[0] == "env/staging.env"
            env_calls = [c for c in calls(stub_state) if c["clean"] == ["env", "list", "--json"]]
            assert env_calls[-1]["environment"] == "staging"

    asyncio.run(scenario())


def test_env_tab_lists_files_keys_and_set_sends_value_on_stdin(stub_state):
    async def scenario():
        app = run_app(stub_state)
        async with app.run_test(size=(120, 40)) as pilot:
            await settle(app, pilot)
            await pilot.press("2")
            await settle(app, pilot)
            files = app.query_one("#env-files", DataTable)
            keys = app.query_one("#env-keys", DataTable)
            assert files.row_count == 2
            assert app._selected_file == "env/api.env"
            assert keys.row_count == 2
            assert keys.get_row_at(0)[0] == "API_KEY"

            await pilot.press("s")
            await pilot.pause()
            assert isinstance(app.screen, EnvSetScreen)
            app.screen.query_one("#value", Input).value = "s3cret-value"
            app.screen.query_one("#dialog-confirm", Button).press()
            await settle(app, pilot)

            env_set = [c for c in calls(stub_state) if c["clean"][:2] == ["env", "set"]]
            assert len(env_set) == 1
            assert env_set[0]["clean"] == ["env", "set", "env/api.env", "API_KEY"]
            assert env_set[0]["stdin"] == "s3cret-value"
            assert all("s3cret-value" not in str(arg) for arg in env_set[0]["argv"])
            assert any("ok: set key" in line for line in app.job_lines)
            assert app.busy is False

    asyncio.run(scenario())


def test_env_generate_passes_no_stdin(stub_state):
    async def scenario():
        app = run_app(stub_state)
        async with app.run_test(size=(120, 40)) as pilot:
            await settle(app, pilot)
            await pilot.press("2")
            await settle(app, pilot)
            await pilot.press("s")
            await pilot.pause()
            select = app.screen.query_one("#generate", Select)
            select.value = "hex32"
            app.screen.query_one("#dialog-confirm", Button).press()
            await settle(app, pilot)
            env_set = [c for c in calls(stub_state) if c["clean"][:2] == ["env", "set"]]
            assert env_set[-1]["clean"] == [
                "env",
                "set",
                "env/api.env",
                "API_KEY",
                "--generate",
                "hex32",
            ]
            assert env_set[-1]["stdin"] is None

    asyncio.run(scenario())


def test_env_unset_requires_confirmation(stub_state):
    async def scenario():
        app = run_app(stub_state)
        async with app.run_test(size=(120, 40)) as pilot:
            await settle(app, pilot)
            await pilot.press("2")
            await settle(app, pilot)
            await pilot.press("u")
            await pilot.pause()
            assert isinstance(app.screen, ConfirmScreen)
            app.screen.query_one("#dialog-cancel", Button).press()
            await settle(app, pilot)
            assert not [c for c in calls(stub_state) if c["clean"][:2] == ["env", "unset"]]

            await pilot.press("u")
            await pilot.pause()
            app.screen.query_one("#dialog-confirm", Button).press()
            await settle(app, pilot)
            unsets = [c for c in calls(stub_state) if c["clean"][:2] == ["env", "unset"]]
            assert len(unsets) == 1
            assert unsets[0]["clean"] == ["env", "unset", "env/api.env", "API_KEY"]

    asyncio.run(scenario())


def test_deploy_runs_dry_run_then_confirms_with_tag(stub_state):
    async def scenario():
        app = run_app(stub_state)
        async with app.run_test(size=(120, 40)) as pilot:
            await settle(app, pilot)
            await pilot.press("d")
            await settle(app, pilot)
            assert isinstance(app.screen, DeployScreen)
            plan_text = text_of(app.screen.query_one("#plan", Static))
            assert "demo-api" in plan_text
            assert "demo-web" in plan_text
            app.screen.query_one("#tag", Input).value = "sha-new"
            app.screen.query_one("#dialog-confirm", Button).press()
            await settle(app, pilot)
            recorded = [c["clean"] for c in calls(stub_state)]
            assert ["deploy", "--dry-run", "--json"] in recorded
            assert ["deploy", "--tag", "sha-new"] in recorded
            assert any("ok: deploy --tag sha-new" in line for line in app.job_lines)
            assert app.busy is False

    asyncio.run(scenario())


def test_deploy_plan_can_be_cancelled(stub_state):
    async def scenario():
        app = run_app(stub_state)
        async with app.run_test(size=(120, 40)) as pilot:
            await settle(app, pilot)
            await pilot.press("d")
            await settle(app, pilot)
            assert isinstance(app.screen, DeployScreen)
            app.screen.query_one("#dialog-cancel", Button).press()
            await settle(app, pilot)
            recorded = [c["clean"] for c in calls(stub_state)]
            assert ["deploy", "--dry-run", "--json"] in recorded
            assert not [c for c in recorded if c and c[0] == "deploy" and "--dry-run" not in c]

    asyncio.run(scenario())


def test_rollback_requires_confirmation(stub_state):
    async def scenario():
        app = run_app(stub_state)
        async with app.run_test(size=(120, 40)) as pilot:
            await settle(app, pilot)
            await pilot.press("r")
            await pilot.pause()
            assert isinstance(app.screen, ConfirmScreen)
            app.screen.query_one("#dialog-cancel", Button).press()
            await settle(app, pilot)
            assert not [c for c in calls(stub_state) if c["clean"] == ["rollback"]]

            await pilot.press("r")
            await pilot.pause()
            app.screen.query_one("#dialog-confirm", Button).press()
            await settle(app, pilot)
            assert [c for c in calls(stub_state) if c["clean"] == ["rollback"]]
            assert app.busy is False

    asyncio.run(scenario())


def test_logs_stream_to_the_log_tab(stub_state):
    async def scenario():
        app = run_app(stub_state)
        async with app.run_test(size=(120, 40)) as pilot:
            await settle(app, pilot)
            await pilot.press("4")
            await settle(app, pilot)
            app.query_one("#log-tail", Input).value = "50"
            await pilot.press("g")
            await settle(app, pilot)
            assert app.logs_lines[0] == "api-1  | listening on 3000"
            assert app.logs_lines[1] == "api-1  | ready"
            logs_call = [c for c in calls(stub_state) if c["clean"][:1] == ["logs"]][-1]
            assert logs_call["clean"] == ["logs", "--tail", "50", "-f"]
            assert logs_call["environment"] == "prod"

    asyncio.run(scenario())


def test_logs_stop_terminates_the_stream(stub_state):
    (Path(stub_state["state"]) / "logs_hang").write_text("")

    async def scenario():
        app = run_app(stub_state)
        async with app.run_test(size=(120, 40)) as pilot:
            await settle(app, pilot)
            await pilot.press("4")
            await settle(app, pilot)
            await pilot.press("g")
            for _ in range(80):
                await pilot.pause(0.03)
                if app.logs_proc is not None:
                    break
            assert app.logs_proc is not None
            for _ in range(80):
                await pilot.pause(0.03)
                if len(app.logs_lines) >= 2:
                    break
            assert app.logs_lines[:2] == ["api-1  | listening on 3000", "api-1  | ready"]
            await pilot.press("x")
            await settle(app, pilot)
            assert app.logs_proc is None
            assert app.logs_lines[-1].startswith("[logs ended: exit")

    asyncio.run(scenario())


def test_help_opens_and_closes(stub_state):
    from deploykit_tui.modals import HelpScreen

    async def scenario():
        app = run_app(stub_state)
        async with app.run_test(size=(120, 40)) as pilot:
            await settle(app, pilot)
            await pilot.press("question_mark")
            await pilot.pause()
            assert isinstance(app.screen, HelpScreen)
            await pilot.press("escape")
            await pilot.pause()
            assert not isinstance(app.screen, HelpScreen)

    asyncio.run(scenario())


def test_known_hosts_output_goes_to_the_job_pane(stub_state):
    async def scenario():
        app = run_app(stub_state)
        async with app.run_test(size=(120, 40)) as pilot:
            await settle(app, pilot)
            await pilot.press("k")
            await settle(app, pilot)
            assert any("ssh-ed25519" in line for line in app.job_lines)
            assert any("SHA256:demofingerprint" in line for line in app.job_lines)

    asyncio.run(scenario())


def test_team_tab_loads_adds_and_confirms_removal(stub_state):
    async def scenario():
        app = run_app(stub_state)
        async with app.run_test(size=(120, 40)) as pilot:
            await settle(app, pilot)
            await pilot.press("3")
            await settle(app, pilot)
            table = app.query_one("#team-table", DataTable)
            assert table.row_count == 2
            assert app.team_data["environments"][0]["recipients"][0]["name"] == "alice"

            await pilot.press("a")
            await pilot.pause()
            assert isinstance(app.screen, TeamAddScreen)
            app.screen.query_one("#name", Input).value = "bob"
            app.screen.query_one("#age-key", Input).value = "age1bobkey"
            app.screen.query_one("#dialog-confirm", Button).press()
            await settle(app, pilot)
            adds = [c for c in calls(stub_state) if c["clean"][:2] == ["team", "add"]]
            assert adds[-1]["clean"] == ["team", "add", "bob", "age1bobkey"]

            await pilot.press("m")
            await pilot.pause()
            assert isinstance(app.screen, ConfirmScreen)
            app.screen.query_one("#dialog-confirm", Button).press()
            await settle(app, pilot)
            removes = [c for c in calls(stub_state) if c["clean"][:2] == ["team", "remove"]]
            assert removes[-1]["clean"] == ["team", "remove", "alice"]

    asyncio.run(scenario())


def test_env_diff_displays_without_values(stub_state):
    (Path(stub_state["state"]) / "env_diff.json").write_text(
        json.dumps(
            {
                "schema_version": 1,
                "project": "demo",
                "environment": "prod",
                "has_differences": True,
                "files": [
                    {
                        "path": "env/api.env",
                        "status": "present",
                        "differences": [{"key": "ONLY_REPO", "kind": "only_in_repo"}],
                    }
                ],
            }
        )
    )
    (Path(stub_state["state"]) / "env_diff_rc").write_text("1")

    async def scenario():
        app = run_app(stub_state)
        async with app.run_test(size=(120, 40)) as pilot:
            await settle(app, pilot)
            await pilot.press("v")
            await settle(app, pilot)
            assert app.diff_data["has_differences"] is True
            assert "env/api.env: ONLY_REPO only in repo" in app.job_lines

    asyncio.run(scenario())


def test_info_failure_shows_an_error_panel_without_crashing(stub_state):
    (Path(stub_state["state"]) / "info_error").write_text("not a deploykit project\n")

    async def scenario():
        app = run_app(stub_state)
        async with app.run_test(size=(120, 40)) as pilot:
            await pilot.pause()
            assert app.fatal_error and "not a deploykit project" in app.fatal_error
            assert "error" in text_of(app.query_one("#header", Static))
            assert "not a deploykit project" in text_of(app.query_one("#overview-body", Static))
            assert app.busy is False

    asyncio.run(scenario())
