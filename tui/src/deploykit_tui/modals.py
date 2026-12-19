from __future__ import annotations

import re
from typing import Any

from rich.text import Text
from textual.app import ComposeResult
from textual.containers import Container, Horizontal, VerticalScroll
from textual.screen import ModalScreen
from textual.widgets import Button, Input, Select, Static


NAME_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,63}$")
KEY_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
AGE_RE = re.compile(r"^age1[0-9a-z]+$")
EMAIL_RE = re.compile(r"^[^\s@]+@[^\s@]+\.[^\s@]+$")


class ConfirmScreen(ModalScreen[bool]):
    BINDINGS = [
        ("y", "confirm", "Confirm"),
        ("n", "cancel", "Cancel"),
        ("escape", "cancel", "Cancel"),
    ]

    def __init__(self, title: str, message: str, *, confirm_label: str = "Confirm") -> None:
        super().__init__()
        self.dialog_title = title
        self.message = message
        self.confirm_label = confirm_label

    def compose(self) -> ComposeResult:
        with Container(id="dialog"):
            yield Static(Text(self.dialog_title), id="dialog-title")
            yield Static(Text(self.message), id="dialog-message")
            with Horizontal(id="dialog-buttons"):
                yield Button("Cancel", id="dialog-cancel")
                yield Button(self.confirm_label, id="dialog-confirm", variant="error")

    def on_button_pressed(self, event: Button.Pressed) -> None:
        if event.button.id == "dialog-confirm":
            self.dismiss(True)
        elif event.button.id == "dialog-cancel":
            self.dismiss(False)

    def action_confirm(self) -> None:
        self.dismiss(True)

    def action_cancel(self) -> None:
        self.dismiss(False)


class EnvSetScreen(ModalScreen[tuple[str, str, str] | None]):
    BINDINGS = [
        ("escape", "cancel", "Cancel"),
    ]

    def __init__(self, environment: str, path: str, initial_key: str = "") -> None:
        super().__init__()
        self.environment = environment
        self.path = path
        self.initial_key = initial_key

    def compose(self) -> ComposeResult:
        with Container(id="dialog"):
            yield Static(Text("Set variable"), id="dialog-title")
            yield Static(Text(f"{self.environment}  {self.path}"), id="dialog-message")
            yield Input(
                value=self.initial_key,
                placeholder="KEY_NAME",
                id="key",
            )
            yield Input(
                placeholder="Value (hidden); leave empty when generating",
                password=True,
                id="value",
            )
            yield Select(
                [
                    ("Use the value above", ""),
                    ("Generate hex32", "hex32"),
                    ("Generate hex64", "hex64"),
                    ("Generate base64-32", "base64-32"),
                ],
                value="",
                allow_blank=False,
                id="generate",
            )
            yield Static(Text(""), id="dialog-error")
            with Horizontal(id="dialog-buttons"):
                yield Button("Cancel", id="dialog-cancel")
                yield Button("Set", id="dialog-confirm", variant="primary")
            yield Static(
                Text("Values are sent to kit on stdin and never appear in argv."),
                id="dialog-hint",
            )

    def on_button_pressed(self, event: Button.Pressed) -> None:
        if event.button.id == "dialog-cancel":
            self.dismiss(None)
            return
        if event.button.id != "dialog-confirm":
            return
        key = self.query_one("#key", Input).value.strip()
        value = self.query_one("#value", Input).value
        generate = self.query_one("#generate", Select).value or ""
        generate = "" if generate == Select.BLANK else str(generate)
        if not KEY_RE.match(key):
            self.query_one("#dialog-error", Static).update(
                Text("Key must be letters, digits and underscores, not starting with a digit.")
            )
            return
        if not generate and "\n" in value:
            self.query_one("#dialog-error", Static).update(Text("Value cannot contain a line break."))
            return
        self.dismiss((key, value, generate))

    def action_cancel(self) -> None:
        self.dismiss(None)


class TeamAddScreen(ModalScreen[tuple[str, str] | None]):
    BINDINGS = [
        ("escape", "cancel", "Cancel"),
    ]

    def __init__(self, environment: str) -> None:
        super().__init__()
        self.environment = environment

    def compose(self) -> ComposeResult:
        with Container(id="dialog"):
            yield Static(Text("Add team member"), id="dialog-title")
            yield Static(Text(f"Let someone decrypt {self.environment}"), id="dialog-message")
            yield Input(placeholder="name (lowercase)", id="name")
            yield Input(placeholder="age1...", id="age-key")
            yield Static(Text(""), id="dialog-error")
            with Horizontal(id="dialog-buttons"):
                yield Button("Cancel", id="dialog-cancel")
                yield Button("Add", id="dialog-confirm", variant="primary")

    def on_button_pressed(self, event: Button.Pressed) -> None:
        if event.button.id == "dialog-cancel":
            self.dismiss(None)
            return
        if event.button.id != "dialog-confirm":
            return
        name = self.query_one("#name", Input).value.strip()
        key = self.query_one("#age-key", Input).value.strip()
        if not NAME_RE.match(name):
            self.query_one("#dialog-error", Static).update(
                Text("Names are lowercase letters, digits, '_' and '-'.")
            )
            return
        if not AGE_RE.match(key):
            self.query_one("#dialog-error", Static).update(Text("That is not an age public key."))
            return
        self.dismiss((name, key))

    def action_cancel(self) -> None:
        self.dismiss(None)


class EmailScreen(ModalScreen[str | None]):
    BINDINGS = [
        ("escape", "cancel", "Cancel"),
    ]

    def compose(self) -> ComposeResult:
        with Container(id="dialog"):
            yield Static(Text("Install Traefik"), id="dialog-title")
            yield Static(Text("Let's Encrypt account email"), id="dialog-message")
            yield Input(placeholder="you@example.com", id="email")
            yield Static(Text(""), id="dialog-error")
            with Horizontal(id="dialog-buttons"):
                yield Button("Cancel", id="dialog-cancel")
                yield Button("Install", id="dialog-confirm", variant="primary")

    def on_button_pressed(self, event: Button.Pressed) -> None:
        if event.button.id == "dialog-cancel":
            self.dismiss(None)
            return
        if event.button.id != "dialog-confirm":
            return
        email = self.query_one("#email", Input).value.strip()
        if not EMAIL_RE.match(email):
            self.query_one("#dialog-error", Static).update(Text("Enter a valid email address."))
            return
        self.dismiss(email)

    def action_cancel(self) -> None:
        self.dismiss(None)


def format_plan(plan: dict[str, Any]) -> Text:
    text = Text()
    text.append(f"project: {plan.get('project', '')} in {plan.get('app_dir', '')}\n", style="bold")
    for key, label in (
        ("recreate", "recreate"),
        ("create", "create"),
        ("unchanged", "unchanged"),
        ("other", "other"),
        ("protected", "protected (never touched)"),
    ):
        items = plan.get(key) or []
        if isinstance(items, list):
            rendered = ", ".join(str(item) for item in items) if items else "none"
        else:
            rendered = str(items)
        text.append(f"{label:<12} {rendered}\n")
    if plan.get("note"):
        text.append(str(plan["note"]), style="dim")
    return text


class DeployScreen(ModalScreen[str | None]):
    BINDINGS = [
        ("escape", "cancel", "Cancel"),
    ]

    def __init__(self, plan: dict[str, Any], target: str) -> None:
        super().__init__()
        self.plan = plan
        self.target = target

    def compose(self) -> ComposeResult:
        with Container(id="dialog"):
            yield Static(Text("Deploy"), id="dialog-title")
            yield Static(Text(self.target), id="dialog-message")
            yield VerticalScroll(Static(format_plan(self.plan), id="plan"))
            yield Input(placeholder="optional --tag (IMAGE_TAG)", id="tag")
            yield Static(
                Text("Confirm deploys to this target. Ctrl-C stops the local stream."),
                id="dialog-hint",
            )
            with Horizontal(id="dialog-buttons"):
                yield Button("Cancel", id="dialog-cancel")
                yield Button("Deploy", id="dialog-confirm", variant="error")

    def on_button_pressed(self, event: Button.Pressed) -> None:
        if event.button.id == "dialog-cancel":
            self.dismiss(None)
            return
        if event.button.id == "dialog-confirm":
            self.dismiss(self.query_one("#tag", Input).value.strip())

    def action_cancel(self) -> None:
        self.dismiss(None)


HELP_TEXT = """\
1 overview   2 env files   3 team   4 logs   5 server

d   deploy: dry-run plan, then confirm
r   rollback to the previous release
] [ next / previous environment
F5  refresh the current tab

Env files tab:
  s   set a key (value masked, sent on stdin)
  u   unset the selected key
  e   edit the selected file in $EDITOR
  v   diff the repository against the server
  p   pull the server's env files into the repository

Team tab:
  a   add a member to the current environment
  m   remove the selected member

Logs tab:
  g   start streaming logs for the selected service
  x   stop the stream

Server tab:
  t   install Traefik on an own server
  k   show host keys and fingerprints for CI

q   quit      ?   this help
"""


class HelpScreen(ModalScreen[None]):
    BINDINGS = [
        ("escape", "close", "Close"),
        ("q", "close", "Close"),
        ("question_mark", "close", "Close"),
    ]

    def compose(self) -> ComposeResult:
        with Container(id="dialog"):
            yield Static(Text("Keys"), id="dialog-title")
            yield Static(Text(HELP_TEXT), id="dialog-message")
            with Horizontal(id="dialog-buttons"):
                yield Button("Close", id="dialog-confirm", variant="primary")

    def on_button_pressed(self, event: Button.Pressed) -> None:
        if event.button.id == "dialog-confirm":
            self.dismiss(None)

    def action_close(self) -> None:
        self.dismiss(None)
