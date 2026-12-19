from __future__ import annotations

import argparse
import sys
from pathlib import Path

from . import __version__


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="kit-tui",
        description="Terminal UI for deploykit projects.",
    )
    parser.add_argument(
        "--project",
        "-C",
        default=".",
        help="project directory (default: current directory)",
    )
    parser.add_argument(
        "--env",
        "-e",
        default="prod",
        help="kit environment (default: prod)",
    )
    parser.add_argument(
        "--kit-bin",
        default=None,
        help="path to the kit binary (default: DEPLOYKIT_KIT, then kit on PATH)",
    )
    parser.add_argument("--version", action="store_true", help="print version and exit")
    args = parser.parse_args(argv)

    if args.version:
        print(f"deploykit-tui {__version__}")
        return 0

    from .app import DeployKitApp

    app = DeployKitApp(
        project=Path(args.project),
        environment=args.env,
        kit_bin=args.kit_bin,
    )
    app.run()
    return 0


if __name__ == "__main__":
    sys.exit(main())
