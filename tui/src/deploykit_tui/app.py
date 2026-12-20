from __future__ import annotations

import subprocess
from pathlib import Path
from typing import Any, Callable

from rich.text import Text
from textual.app import App, ComposeResult
from textual.binding import Binding
from textual.containers import Container, Horizontal, Vertical
from textual.screen import ModalScreen
from textual.widgets import (
    Button,
    Checkbox,
    DataTable,
    Input,
    RichLog,
    Select,
    Static,
    TabbedContent,
    TabPane,
)

from .kit import Kit, KitError, find_kit_binary, terminate_process
from .modals import (
    ConfirmScreen,
    DeployScreen,
    EmailScreen,
    EnvSetScreen,
    HelpScreen,
    TeamAddScreen,
)


class DeployKitApp(App[None]):
    CSS = """
    Screen { background: $background; }
    #header { dock: top; height: auto; padding: 0 1; background: $panel; }
    #tabs { height: 1fr; }
    #overview-body { padding: 1 2; height: 1fr; }
    #env-layout { height: 1fr; }
    #env-files-label, #env-keys-label { height: 1; padding: 0 1; background: $panel; }
    #env-files { height: 1fr; }
    #env-keys { height: 1fr; }
    #team-table { height: 1fr; }
    #logs-layout { height: 1fr; }
    #logs-controls { height: auto; padding: 0 1; }
    #logs-controls Select { width: 28; }
    #logs-controls Input { width: 12; margin-left: 1; }
    #logs-controls Checkbox { margin-left: 1; }
    #logs-view { height: 1fr; }
    #server-body { padding: 1 2; height: 1fr; }
    #job-log { height: 8; border-top: solid $primary; display: none; }
    #job-log.visible { display: block; }
    #hints { dock: bottom; height: 1; padding: 0 1; background: $panel; color: $text-muted; }
    ModalScreen { align: center middle; }
    #dialog { width: 76; max-width: 95%; height: auto; max-height: 90%; background: $surface; border: thick $primary; padding: 1 2; }
    #dialog-title { text-style: bold; }
    #dialog-message { margin: 1 0; }
    #dialog-buttons { height: auto; align-horizontal: right; }
    #dialog-buttons Button { margin-left: 1; }
    #dialog-error { color: $error; height: auto; }
    #dialog-hint { color: $text-muted; margin-top: 1; }
    DeployScreen #dialog { width: 92; }
    #plan { max-height: 16; height: auto; margin: 1 0; }
    #key, #value, #generate, #name, #age-key, #email, #tag { margin-bottom: 1; }
    """

    BINDINGS = [
        Binding("q", "quit_app", "Quit", show=False),
        Binding("question_mark", "help", "Help", show=False),
        Binding("1", "tab_overview", "Overview", show=False),
        Binding("2", "tab_env", "Env files", show=False),
        Binding("3", "tab_team", "Team", show=False),
        Binding("4", "tab_logs", "Logs", show=False),
        Binding("5", "tab_server", "Server", show=False),
        Binding("d", "deploy", "Deploy", show=False),
        Binding("r", "rollback", "Rollback", show=False),
        Binding("s", "env_set", "Set key", show=False),
        Binding("u", "env_unset", "Unset key", show=False),
        Binding("e", "env_edit", "Edit file", show=False),
        Binding("v", "env_diff", "Diff", show=False),
        Binding("p", "env_pull", "Pull env files", show=False),
        Binding("a", "team_add", "Add member", show=False),
        Binding("m", "team_remove", "Remove member", show=False),
        Binding("g", "logs_start", "Start logs", show=False),
        Binding("x", "logs_stop", "Stop logs", show=False),
        Binding("t", "server_traefik", "Install Traefik", show=False),
        Binding("k", "known_hosts", "Known hosts", show=False),
        Binding("bracketright", "next_env", "Next env", show=False),
        Binding("bracketleft", "prev_env", "Previous env", show=False),
        Binding("f5", "refresh", "Refresh", show=False),
    ]

    def __init__(
        self,
        project: Path,
        environment: str = "prod",
        kit_bin: str | None = None,
    ) -> None:
        super().__init__()
        self.project = Path(project)
        self.environment = environment
        self.kit_bin_arg = kit_bin
        self.kit: Kit | None = None
        self.fatal_error: str | None = None
        self.info_data: dict[str, Any] = {}
        self.status_data: dict[str, Any] = {}
        self.check_data: dict[str, Any] = {}
        self.env_data: dict[str, Any] = {}
        self.team_data: dict[str, Any] = {}
        self.diff_data: dict[str, Any] = {}
        self.busy = False
        self.logs_proc: subprocess.Popen[str] | None = None
        self.job_lines: list[str] = []
        self.logs_lines: list[str] = []
        self._env_files: list[dict[str, Any]] = []
        self._selected_file: str | None = None
        self._selected_key: str | None = None
        self._team_rows: list[tuple[str, str | None, str] | None] = []

    # ------------------------------------------------------------------ layout

    def compose(self) -> ComposeResult:
        yield Static(Text("deploykit"), id="header")
        with TabbedContent(initial="tab-overview", id="tabs"):
            with TabPane("Overview", id="tab-overview"):
                yield Static(Text("Loading..."), id="overview-body")
            with TabPane("Env files", id="tab-env"):
                with Vertical(id="env-layout"):
                    yield Static(Text("Env files"), id="env-files-label")
                    yield DataTable(id="env-files", cursor_type="row", zebra_stripes=True)
                    yield Static(Text("Keys"), id="env-keys-label")
                    yield DataTable(id="env-keys", cursor_type="row", zebra_stripes=True)
            with TabPane("Team", id="tab-team"):
                yield DataTable(id="team-table", cursor_type="row", zebra_stripes=True)
            with TabPane("Logs", id="tab-logs"):
                with Vertical(id="logs-layout"):
                    with Horizontal(id="logs-controls"):
                        yield Select([], id="log-service", allow_blank=True, prompt="all services")
                        yield Input(value="100", placeholder="tail", id="log-tail")
                        yield Checkbox("follow", value=True, id="log-follow")
                        yield Button("Show logs", id="logs-start", variant="primary")
                        yield Button("Stop logs", id="logs-stop")
                    yield RichLog(id="logs-view", max_lines=2000, wrap=True, markup=False)
            with TabPane("Server", id="tab-server"):
                yield Static(Text(""), id="server-body")
        yield RichLog(id="job-log", max_lines=1000, wrap=True, markup=False)
        yield Static(Text(""), id="hints")

    def on_mount(self) -> None:
        self.query_one("#env-files", DataTable).add_columns("file", "status", "keys")
        self.query_one("#env-keys", DataTable).add_columns("key", "state")
        self.query_one("#team-table", DataTable).add_columns("env", "name", "key / error")
        self.query_one("#hints", Static).update(
            Text("1-5 tabs | d deploy | r rollback | ]/[ env | F5 refresh | ? help | q quit")
        )
        try:
            binary = find_kit_binary(self.kit_bin_arg)
            self.kit = Kit(binary, self.project, self.environment)
            info = self.kit.json("info", "--json")
        except KitError as exc:
            self._show_fatal(str(exc))
            return
        self.info_data = info
        envs = [entry.get("name", "") for entry in info.get("environments", [])]
        if self.environment not in envs:
            fallback = info.get("environment")
            if isinstance(fallback, str) and fallback in envs:
                self._set_env_name(fallback)
            elif envs:
                self._set_env_name(envs[0])
        self._populate_log_services()
        self._update_header()
        self._render_server()
        tabs = self.query_one("#tabs", TabbedContent)
        if not tabs.active:
            tabs.active = "tab-overview"
        self.refresh_current()

    def _set_env_name(self, name: str) -> None:
        self.environment = name
        if self.kit is not None:
            self.kit.environment = name

    def _show_fatal(self, message: str) -> None:
        self.fatal_error = message
        self.query_one("#header", Static).update(Text("deploykit | error"))
        self.query_one("#overview-body", Static).update(Text(message))
        self.query_one("#server-body", Static).update(Text(""))

    def _populate_log_services(self) -> None:
        options: list[tuple[str, str]] = [("all services", "")]
        for service in self.info_data.get("services", []):
            options.append((str(service), str(service)))
        select = self.query_one("#log-service", Select)
        select.set_options(options)
        select.value = ""
        if not self.logs_lines:
            view = self.query_one("#logs-view", RichLog)
            view.clear()
            view.write(Text("Press Show logs (g) to stream container logs from the server.", style="dim"))

    # ------------------------------------------------------------------ helpers

    def _modal_open(self) -> bool:
        return len(self.screen_stack) > 1 and isinstance(self.screen, ModalScreen)

    def _blocked(self) -> bool:
        return self.fatal_error is not None or self.kit is None or self._modal_open()

    def _env_entry(self) -> dict[str, Any]:
        for entry in self.info_data.get("environments", []):
            if entry.get("name") == self.environment:
                return entry
        return {}

    def _target_line(self) -> str:
        entry = self._env_entry()
        user = entry.get("user") or "?"
        host = entry.get("host") or "?"
        port = entry.get("port") or "?"
        directory = entry.get("dir") or "?"
        server = entry.get("server") or "?"
        return f"{user}@{host}:{port} {directory} ({server} server)"

    def _update_header(self) -> None:
        kit_version = self.info_data.get("kit_version", "?")
        project = self.info_data.get("project") or self.project.name
        entry = self._env_entry()
        target = self._target_line()
        text = Text()
        text.append(f"{project} ", style="bold")
        text.append(f"| {self.environment} ")
        text.append(f"| {target} ", style="cyan")
        if entry:
            sources = entry.get("sources", {})
            text.append(
                f"(host: {sources.get('host', '?')}, user: {sources.get('user', '?')}) ",
                style="dim",
            )
        text.append(f"| kit {kit_version}", style="dim")
        self.query_one("#header", Static).update(text)

    def _show_job(self) -> None:
        self.query_one("#job-log", RichLog).add_class("visible")

    def _append_job(self, line: str) -> None:
        self._show_job()
        self.job_lines.append(line)
        self.query_one("#job-log", RichLog).write(line)

    def _notify(self, message: str, severity: str = "information") -> None:
        self.notify(message, severity=severity)

    # ------------------------------------------------------------------ workers

    def _load_overview(self, env: str) -> None:
        assert self.kit is not None
        try:
            status: dict[str, Any] = self.kit.json("status", "--json", env=env)
        except KitError as exc:
            status = {"error": str(exc)}
        try:
            check: dict[str, Any] = self.kit.json(
                "check", "--json", env=env, allow_nonzero=True
            )
        except KitError as exc:
            check = {"ok": False, "errors": [str(exc)], "warnings": []}
        self.call_from_thread(self._apply_overview, env, status, check)

    def _apply_overview(self, env: str, status: dict[str, Any], check: dict[str, Any]) -> None:
        if env != self.environment:
            return
        self.status_data = status
        self.check_data = check
        self.query_one("#overview-body", Static).update(self._overview_text(status, check))

    def _overview_text(self, status: dict[str, Any], check: dict[str, Any]) -> Text:
        text = Text()
        if "error" in status:
            text.append("Status unavailable\n", style="bold red")
            text.append(str(status["error"]) + "\n")
        elif status.get("fallback") == "text":
            text.append(
                "The server's remote.sh is older; showing text status (a deploy updates it).\n",
                style="yellow",
            )
            text.append(str(status.get("text", "")) + "\n")
        else:
            text.append("Release\n", style="bold")
            text.append(f"  current:  {status.get('current') or '(none)'}\n")
            text.append(f"  previous: {status.get('previous') or '(none)'}\n")
            if status.get("restored"):
                text.append("  restored: images point at a recorded release\n", style="yellow")
            if status.get("interrupted"):
                text.append("  interrupted: a deploy stopped before it finished\n", style="yellow")
            if status.get("protected"):
                text.append("  protected: " + ", ".join(status["protected"]) + "\n")
            services = status.get("services") or []
            if services:
                text.append("\nServices\n", style="bold")
                for service in services:
                    running = str(service.get("running_id") or "")
                    if running.startswith("sha256:"):
                        running = running[:19]
                    elif running:
                        running = running[:12]
                    text.append(
                        f"  {str(service.get('name', '')):<14} {service.get('image', '')}  {running}\n"
                    )
            registry = status.get("registry") or []
            if registry:
                text.append("\nRegistry\n", style="bold")
                for line in registry:
                    text.append("  " + str(line) + "\n")
            text.append("\nHistory\n", style="bold")
            history = status.get("history") or []
            if history:
                for line in history:
                    text.append("  " + str(line) + "\n")
            else:
                text.append("  (none)\n")
        text.append("\nCheck\n", style="bold")
        if check.get("ok"):
            text.append("  ok: env files, compose file and manifest are consistent\n", style="green")
        for error in check.get("errors", []):
            text.append("  error: " + str(error) + "\n", style="red")
        for warning in check.get("warnings", []):
            text.append("  warning: " + str(warning) + "\n", style="yellow")
        ci_refs = check.get("ci_refs") or []
        if ci_refs:
            text.append("  CI refs: " + ", ".join(str(ref) for ref in ci_refs) + "\n", style="dim")
        return text

    def refresh_overview(self) -> None:
        if self.fatal_error or self.kit is None:
            return
        env = self.environment
        self.run_worker(
            lambda: self._load_overview(env),
            thread=True,
            group="read-overview",
            exclusive=True,
        )

    def _load_env(self, env: str) -> None:
        assert self.kit is not None
        try:
            data: dict[str, Any] = self.kit.json("env", "list", "--json", env=env)
        except KitError as exc:
            data = {"error": str(exc), "files": []}
        self.call_from_thread(self._apply_env, env, data)

    def _apply_env(self, env: str, data: dict[str, Any]) -> None:
        if env != self.environment:
            return
        self.env_data = data
        self._env_files = list(data.get("files", []))
        table = self.query_one("#env-files", DataTable)
        table.clear()
        for entry in self._env_files:
            keys = entry.get("keys") or []
            missing = sum(1 for key in keys if key.get("state") in ("missing", "allowed"))
            status = str(entry.get("status") or "present")
            table.add_row(
                str(entry.get("path", "")),
                status,
                str(len(keys)) + (f" ({missing} unset)" if missing else ""),
                key=str(entry.get("path", "")),
            )
        if data.get("error"):
            self._append_job("error: " + str(data["error"]))
        self.query_one("#env-files-label", Static).update(Text(f"Env files ({self.environment})"))
        if self._env_files:
            keep = None
            for idx, entry in enumerate(self._env_files):
                if entry.get("path") == self._selected_file:
                    keep = idx
                    break
            self.select_file(keep if keep is not None else 0)
            table.move_cursor(row=0 if keep is None else keep)
        else:
            self._selected_file = None
            self._selected_key = None
            self.query_one("#env-keys", DataTable).clear()
            self.query_one("#env-keys-label", Static).update(Text("Keys (none)"))

    def select_file(self, which: int | str) -> None:
        index = which
        if isinstance(which, str):
            index = next(
                (i for i, entry in enumerate(self._env_files) if entry.get("path") == which),
                -1,
            )
        assert isinstance(index, int)
        if index < 0 or index >= len(self._env_files):
            return
        entry = self._env_files[index]
        path = str(entry.get("path", ""))
        self._selected_file = path
        self._selected_key = None
        keys_table = self.query_one("#env-keys", DataTable)
        keys_table.clear()
        keys = entry.get("keys") or []
        for item in keys:
            keys_table.add_row(str(item.get("name", "")), str(item.get("state", "")), key=str(item.get("name", "")))
        self.query_one("#env-keys-label", Static).update(
            Text(f"Keys in {path} ({len(keys)})")
        )
        if keys:
            self._selected_key = str(keys[0].get("name", ""))
            keys_table.move_cursor(row=0)

    def refresh_env(self) -> None:
        if self.fatal_error or self.kit is None:
            return
        env = self.environment
        self.run_worker(
            lambda: self._load_env(env),
            thread=True,
            group="read-env",
            exclusive=True,
        )

    def _load_team(self) -> None:
        assert self.kit is not None
        try:
            data: dict[str, Any] = self.kit.json("team", "list", "--json")
        except KitError as exc:
            data = {"error": str(exc), "environments": []}
        self.call_from_thread(self._apply_team, data)

    def _apply_team(self, data: dict[str, Any]) -> None:
        self.team_data = data
        table = self.query_one("#team-table", DataTable)
        table.clear()
        self._team_rows = []
        if data.get("error"):
            table.add_row("error", "-", str(data["error"]))
            self._team_rows.append(None)
            return
        for entry in data.get("environments", []):
            env_name = str(entry.get("name", ""))
            if entry.get("error"):
                table.add_row(env_name, "-", str(entry["error"]))
                self._team_rows.append(None)
                continue
            recipients = entry.get("recipients") or []
            if not recipients:
                table.add_row(env_name, "(none)", "")
                self._team_rows.append(None)
                continue
            for recipient in recipients:
                raw_name = recipient.get("name")
                key = str(recipient.get("key", ""))
                display = str(raw_name) if raw_name else "(unnamed)"
                table.add_row(env_name, display, key)
                self._team_rows.append((env_name, raw_name, key))

    def refresh_team(self) -> None:
        if self.fatal_error or self.kit is None:
            return
        self.run_worker(self._load_team, thread=True, group="read-team", exclusive=True)

    def refresh_current(self) -> None:
        if self.fatal_error or self.kit is None:
            return
        active = self.query_one("#tabs", TabbedContent).active
        if active == "tab-overview":
            self.refresh_overview()
        elif active == "tab-env":
            self.refresh_env()
        elif active == "tab-team":
            self.refresh_team()
        elif active == "tab-server":
            self._render_server()

    # ------------------------------------------------------------------ mutations

    def start_mutation(
        self,
        title: str,
        args: list[str],
        input_text: str | None = None,
        env: str | None = None,
    ) -> None:
        if self._blocked():
            return
        if self.busy:
            self._notify("another job is running", "warning")
            return
        self.stop_logs()
        self.busy = True
        log = self.query_one("#job-log", RichLog)
        log.clear()
        self.job_lines = []
        self._show_job()
        display_env = env or self.environment
        self._append_job(f"$ kit {args[0]} ... ({display_env})")
        self.run_worker(
            lambda: self._run_mutation(title, args, input_text, env),
            thread=True,
            group="job",
            exclusive=True,
        )

    def _run_mutation(
        self,
        title: str,
        args: list[str],
        input_text: str | None,
        env: str | None,
    ) -> int:
        assert self.kit is not None
        returncode = 1
        try:
            returncode = self.kit.stream(
                args,
                env=env,
                input_text=input_text,
                on_line=lambda line: self.call_from_thread(self._append_job, line),
            )
        except KitError as exc:
            self.call_from_thread(self._append_job, f"error: {exc}")
        except Exception as exc:  # keep worker failures inside the job pane
            self.call_from_thread(self._append_job, f"error: {exc}")
        self.call_from_thread(self._job_finished, title, returncode)
        return returncode

    def _job_finished(self, title: str, returncode: int) -> None:
        self._append_job(f"[{title}: exit {returncode}]")
        self.busy = False
        if returncode == 0:
            self._notify(f"{title} done")
        else:
            self._notify(f"{title} failed (exit {returncode})", "error")
        self.refresh_current()

    # ------------------------------------------------------------------ tab events

    def on_tabbed_content_tab_activated(self, event: TabbedContent.TabActivated) -> None:
        if event.tabbed_content.id == "tabs":
            self.refresh_current()

    def on_data_table_row_highlighted(self, event: DataTable.RowHighlighted) -> None:
        if event.data_table.id == "env-files" and self._env_files:
            if 0 <= event.cursor_row < len(self._env_files):
                self.select_file(event.cursor_row)
        elif event.data_table.id == "env-keys" and self._env_files and self._selected_file:
            entry = next(
                (item for item in self._env_files if item.get("path") == self._selected_file),
                None,
            )
            if entry:
                keys = entry.get("keys") or []
                if 0 <= event.cursor_row < len(keys):
                    self._selected_key = str(keys[event.cursor_row].get("name", ""))

    def on_button_pressed(self, event: Button.Pressed) -> None:
        button_id = event.button.id
        if button_id == "logs-start":
            self.action_logs_start()
        elif button_id == "logs-stop":
            self.action_logs_stop()

    # ------------------------------------------------------------------ actions

    def _switch_tab(self, tab_id: str) -> None:
        if self._blocked():
            return
        tabs = self.query_one("#tabs", TabbedContent)
        if tabs.active == tab_id:
            self.refresh_current()
        else:
            tabs.active = tab_id

    def action_tab_overview(self) -> None:
        self._switch_tab("tab-overview")

    def action_tab_env(self) -> None:
        self._switch_tab("tab-env")

    def action_tab_team(self) -> None:
        self._switch_tab("tab-team")

    def action_tab_logs(self) -> None:
        self._switch_tab("tab-logs")

    def action_tab_server(self) -> None:
        self._switch_tab("tab-server")

    def action_refresh(self) -> None:
        if self._blocked():
            return
        self.refresh_current()

    def action_help(self) -> None:
        if self._modal_open():
            return
        self.push_screen(HelpScreen())

    def action_next_env(self) -> None:
        self._cycle_env(1)

    def action_prev_env(self) -> None:
        self._cycle_env(-1)

    def _cycle_env(self, delta: int) -> None:
        if self._blocked():
            return
        names = [e.get("name") for e in self.info_data.get("environments", [])]
        names = [str(name) for name in names if name]
        if len(names) < 2:
            self._notify("only one environment in this project", "warning")
            return
        try:
            index = names.index(self.environment)
        except ValueError:
            index = 0
        target = names[(index + delta) % len(names)]
        self._set_env_name(target)
        self._selected_file = None
        self._selected_key = None
        self._env_files = []
        self.status_data = {}
        self.check_data = {}
        self.env_data = {}
        self.diff_data = {}
        for table_id in ("#env-files", "#env-keys"):
            self.query_one(table_id, DataTable).clear()
        self.query_one("#overview-body", Static).update(Text("Loading..."))
        self.query_one("#env-files-label", Static).update(Text(f"Env files ({target})"))
        self.query_one("#env-keys-label", Static).update(Text("Keys"))
        self._update_header()
        self._render_server()
        self.refresh_current()
        self._notify(f"environment: {target}")

    def action_deploy(self) -> None:
        if self._blocked():
            return
        if self.busy:
            self._notify("another job is running", "warning")
            return
        self.stop_logs()
        self.busy = True
        log = self.query_one("#job-log", RichLog)
        log.clear()
        self.job_lines = []
        self._show_job()
        self._append_job(f"$ kit deploy --dry-run ({self.environment})")
        env = self.environment
        self.run_worker(
            lambda: self._load_deploy_plan(env),
            thread=True,
            group="job",
            exclusive=True,
        )

    def _load_deploy_plan(self, env: str) -> None:
        assert self.kit is not None
        try:
            plan = self.kit.json("deploy", "--dry-run", "--json", env=env)
        except KitError as exc:
            self.call_from_thread(self._deploy_plan_failed, str(exc))
            return
        self.call_from_thread(self._deploy_plan_ready, env, plan)

    def _deploy_plan_failed(self, message: str) -> None:
        self._append_job("error: " + message)
        self.busy = False
        self._notify("deploy dry-run failed", "error")

    def _deploy_plan_ready(self, env: str, plan: dict[str, Any]) -> None:
        self.busy = False
        if env != self.environment:
            return

        def chosen(tag: str | None) -> None:
            if tag is None:
                return
            args = ["deploy"]
            if tag:
                args += ["--tag", tag]
            self.start_mutation("deploy", args)

        target = f"{self.project.name} | {env} | {self._target_line()}"
        self.push_screen(DeployScreen(plan, target), chosen)

    def action_rollback(self) -> None:
        if self._blocked():
            return
        if self.busy:
            self._notify("another job is running", "warning")
            return

        def done(confirmed: bool | None) -> None:
            if confirmed:
                self.start_mutation("rollback", ["rollback"])

        self.push_screen(
            ConfirmScreen(
                "Roll back",
                f"Roll back {self.project.name} ({self.environment}) on {self._target_line()} "
                "to the previous release?",
                confirm_label="Roll back",
            ),
            done,
        )

    def _require_file(self) -> str | None:
        if not self._selected_file:
            self._notify("select an env file on the Env files tab (2)", "warning")
            return None
        return self._selected_file

    def action_env_set(self) -> None:
        if self._blocked():
            return
        target = self._require_file()
        if target is None:
            return

        def chosen(result: tuple[str, str, str] | None) -> None:
            if result is None:
                return
            key, value, generate = result
            args = ["env", "set", target, key]
            input_text: str | None = value
            if generate:
                args += ["--generate", generate]
                input_text = None
            self.start_mutation(f"set {key}", args, input_text=input_text)

        self.push_screen(
            EnvSetScreen(self.environment, target, self._selected_key or ""),
            chosen,
        )

    def action_env_unset(self) -> None:
        if self._blocked():
            return
        target = self._require_file()
        if target is None:
            return
        key = self._selected_key
        if not key:
            self._notify("select a key on the Env files tab", "warning")
            return

        def done(confirmed: bool | None) -> None:
            if confirmed:
                self.start_mutation(f"unset {key}", ["env", "unset", target, key])

        self.push_screen(
            ConfirmScreen(
                "Unset variable",
                f"Remove {key} from {self.environment}'s {target} on {self._target_line()}?",
                confirm_label="Unset",
            ),
            done,
        )

    def action_env_edit(self) -> None:
        if self._blocked():
            return
        target = self._require_file()
        if target is None:
            return
        if self.busy:
            self._notify("another job is running", "warning")
            return
        self.stop_logs()
        assert self.kit is not None
        with self.suspend():
            returncode = self.kit.call_interactive("env", "edit", target)
        if returncode not in (0, 200):
            self._notify(f"edit exited {returncode}", "error")
        self.refresh_current()

    def action_env_diff(self) -> None:
        if self._blocked():
            return
        env = self.environment
        self.run_worker(
            lambda: self._load_diff(env),
            thread=True,
            group="read-diff",
            exclusive=True,
        )

    def _load_diff(self, env: str) -> None:
        assert self.kit is not None
        try:
            data = self.kit.json("env", "diff", "--json", env=env, allow_nonzero=True)
        except KitError as exc:
            self.call_from_thread(self._show_output, "diff failed", str(exc))
            return
        self.call_from_thread(self._show_diff, env, data)

    def _show_diff(self, env: str, data: dict[str, Any]) -> None:
        if env != self.environment:
            return
        self.diff_data = data
        lines: list[str] = []
        for entry in data.get("files", []):
            path = entry.get("path", "")
            status = entry.get("status", "")
            if status != "present":
                lines.append(f"{path}: {status.replace('_', ' ')}")
            for diff in entry.get("differences") or []:
                lines.append(f"{path}: {diff.get('key')} {str(diff.get('kind', '')).replace('_', ' ')}")
        if not data.get("has_differences"):
            lines.insert(0, f"{env}: repo and server match")
        log = self.query_one("#job-log", RichLog)
        log.clear()
        self.job_lines = []
        self._show_job()
        for line in lines:
            self._append_job(line)

    def action_env_pull(self) -> None:
        if self._blocked():
            return
        if self.busy:
            self._notify("another job is running", "warning")
            return

        def done(confirmed: bool | None) -> None:
            if confirmed:
                self.start_mutation("env pull", ["env", "pull"])

        self.push_screen(
            ConfirmScreen(
                "Pull env files",
                f"Encrypt the server's env files from {self._target_line()} into deploy/{self.environment}/? "
                "Existing files are kept unless --force is passed.",
                confirm_label="Pull",
            ),
            done,
        )

    def action_team_add(self) -> None:
        if self._blocked():
            return

        def chosen(result: tuple[str, str] | None) -> None:
            if result is None:
                return
            name, key = result
            self.start_mutation(f"team add {name}", ["team", "add", name, key])

        self.push_screen(TeamAddScreen(self.environment), chosen)

    def action_team_remove(self) -> None:
        if self._blocked():
            return
        table = self.query_one("#team-table", DataTable)
        if not self._team_rows or not (0 <= table.cursor_row < len(self._team_rows)):
            self._notify("select a team member on the Team tab (3)", "warning")
            return
        row = self._team_rows[table.cursor_row]
        if row is None:
            self._notify("that row is not a member", "warning")
            return
        env_name, name, key = row
        if env_name != self.environment:
            self._notify(
                f"switch to {env_name} (] or [) to manage its members", "warning"
            )
            return
        who = name if name else key
        label = name if name else key[:12]

        def nuke(confirmed: bool | None) -> None:
            if not confirmed:
                return
            if name == "ci":
                def second(again: bool | None) -> None:
                    if again:
                        self.start_mutation(
                            f"team remove {label}",
                            ["team", "remove", str(who), "--yes"],
                        )
                self.push_screen(
                    ConfirmScreen(
                        "Remove ci",
                        f"CI will not be able to deploy {self.environment} once ci is removed. "
                        "Remove it and rotate its data keys?",
                        confirm_label="Remove ci",
                    ),
                    second,
                )
            else:
                self.start_mutation(
                    f"team remove {label}",
                    ["team", "remove", str(who)],
                )

        self.push_screen(
            ConfirmScreen(
                "Remove team member",
                f"Revoke {label} from {self.environment}? Data keys rotate and the values to "
                "rotate are listed in the output; git history still holds them.",
                confirm_label="Remove",
            ),
            nuke,
        )

    # ------------------------------------------------------------------ logs

    def action_logs_start(self) -> None:
        if self._blocked():
            return
        if self.logs_proc is not None and self.logs_proc.poll() is None:
            self._notify("logs are already streaming", "warning")
            return
        assert self.kit is not None
        select = self.query_one("#log-service", Select)
        service = select.value
        service = service if isinstance(service, str) else ""
        tail = self.query_one("#log-tail", Input).value.strip()
        follow = self.query_one("#log-follow", Checkbox).value
        args = ["logs"]
        if service:
            args.append(service)
        if tail:
            args += ["--tail", tail]
        if follow:
            args.append("-f")
        env = self.environment
        self.logs_lines = []
        self.query_one("#logs-view", RichLog).clear()
        self.run_worker(
            lambda: self._stream_logs(args, env),
            thread=True,
            group="logs",
            exclusive=True,
        )

    def _stream_logs(self, args: list[str], env: str) -> None:
        assert self.kit is not None

        def started(proc: subprocess.Popen[str]) -> None:
            self.logs_proc = proc
            self.call_from_thread(self._logs_started)

        def line(text: str) -> None:
            self.call_from_thread(self._logs_line, text)

        returncode = 1
        try:
            returncode = self.kit.stream(args, env=env, on_line=line, on_start=started)
        except KitError as exc:
            self.call_from_thread(self._logs_line, f"error: {exc}")
        self.call_from_thread(self._logs_finished, returncode)

    def _logs_started(self) -> None:
        self._notify("streaming logs")

    def _logs_line(self, line: str) -> None:
        self.logs_lines.append(line)
        # docker compose colours its output; render the escapes instead of printing them.
        self.query_one("#logs-view", RichLog).write(Text.from_ansi(line))

    def _logs_finished(self, returncode: int) -> None:
        self.logs_proc = None
        final = f"[logs ended: exit {returncode}]"
        self.logs_lines.append(final)
        self.query_one("#logs-view", RichLog).write(final)

    def action_logs_stop(self) -> None:
        if self._blocked():
            return
        if self.logs_proc is None:
            self._notify("no log stream running", "warning")
            return
        terminate_process(self.logs_proc)
        self._notify("stopping logs")

    def stop_logs(self) -> None:
        if self.logs_proc is not None:
            terminate_process(self.logs_proc)
            self.logs_proc = None

    # ------------------------------------------------------------------ server

    def _render_server(self) -> None:
        if self.kit is None:
            return
        entry = self._env_entry()
        server = entry.get("server") or "?"
        text = Text()
        text.append(f"Server for {self.environment}\n\n", style="bold")
        text.append(f"  kind:   {server}\n")
        text.append(f"  target: {self._target_line()}\n\n")
        if server == "own":
            text.append("  t  install the server-wide Traefik (needs an ACME email)\n")
        else:
            text.append("  shared server: its owner runs Traefik; kit does not install one\n")
        text.append("  k  show host keys and fingerprints for VPS_KNOWN_HOSTS\n")
        self.query_one("#server-body", Static).update(text)

    def action_server_traefik(self) -> None:
        if self._blocked():
            return
        entry = self._env_entry()
        if entry.get("server") != "own":
            self._notify("Traefik install is only for an own server", "warning")
            return

        def with_email(email: str | None) -> None:
            if not email:
                return

            def confirmed(yes: bool | None) -> None:
                if yes:
                    self.start_mutation(
                        "server traefik",
                        ["server", "traefik", "--email", email],
                    )

            self.push_screen(
                ConfirmScreen(
                    "Install Traefik",
                    f"Install Traefik on {self._target_line()} with ACME email {email}?",
                    confirm_label="Install",
                ),
                confirmed,
            )

        self.push_screen(EmailScreen(), with_email)

    def action_known_hosts(self) -> None:
        if self._blocked():
            return
        assert self.kit is not None
        env = self.environment
        self.run_worker(
            lambda: self._load_known_hosts(env),
            thread=True,
            group="read-known",
            exclusive=True,
        )

    def _load_known_hosts(self, env: str) -> None:
        assert self.kit is not None
        try:
            result = self.kit.run("ci", "known-hosts", env=env)
            text = "\n".join(part for part in (result.stdout.strip(), result.stderr.strip()) if part)
        except KitError as exc:
            text = f"error: {exc}"
        self.call_from_thread(self._show_output, "known-hosts", text)

    def _show_output(self, title: str, text: str) -> None:
        log = self.query_one("#job-log", RichLog)
        log.clear()
        self.job_lines = []
        self._show_job()
        self._append_job(f"[{title}]")
        for line in text.splitlines():
            self._append_job(line)

    # ------------------------------------------------------------------ quit

    def action_quit_app(self) -> None:
        if self._modal_open():
            return
        if self.busy:
            def confirmed(yes: bool | None) -> None:
                if yes:
                    self._quit_now()

            self.push_screen(
                ConfirmScreen(
                    "Quit",
                    "A job is running. Quitting closes the local stream; the server keeps its "
                    "lock until SSH ends. Quit anyway?",
                    confirm_label="Quit",
                ),
                confirmed,
            )
            return
        self._quit_now()

    def _quit_now(self) -> None:
        self.stop_logs()
        self.exit()

    def on_unmount(self) -> None:
        terminate_process(self.logs_proc)
        self.logs_proc = None
