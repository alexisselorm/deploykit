"""Builds deploykit-manual.pdf from manual.html; needs Chrome, Chromium or Brave, and pypdf."""
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from pypdf import PdfReader, PdfWriter

HERE = Path(__file__).resolve().parent
# Chromium-based only: Firefox has no command-line print to PDF.
BROWSERS = ["google-chrome", "google-chrome-stable", "chromium", "chromium-browser", "brave-browser"]
CHROME_FLAGS = ["--headless=new", "--disable-gpu", "--no-sandbox",
          "--no-pdf-header-footer", "--run-all-compositor-stages-before-draw",
          "--virtual-time-budget=15000"]


def find_browser() -> str:
    for name in BROWSERS:
        if path := shutil.which(name):
            return path
    sys.exit(f"no Chromium-based browser found; install one of: {', '.join(BROWSERS)}")


def print_pdf(browser: str, html: str, out: Path, workdir: Path) -> None:
    page = workdir / f"{out.stem}.html"
    page.write_text(html)
    subprocess.run([browser, *CHROME_FLAGS, f"--print-to-pdf={out}", page.as_uri()],
                   check=True, capture_output=True)


def main() -> None:
    browser = find_browser()
    source = (HERE / "manual.html").read_text()
    # Chrome shrinks a full-bleed cover that shares a document with margined pages, so the
    # cover and the body are printed separately and merged.
    cover = re.search(r"<!-- =+ COVER =+ -->.*?</section>", source, re.S).group(0)
    markers = re.search(r'<svg width="0".*?</svg>', source, re.S).group(0)
    # The body starts on the second sheet, so its page numbers start at 2.
    body_only = source.replace(cover, "").replace(
        "</style>", "@page :first { counter-increment: page 2; }\n</style>", 1)
    cover_only = re.sub(r"<body>.*</body>", "<body>" + markers + cover + "</body>", source, flags=re.S)
    cover_only = cover_only.replace("margin: 22mm 19mm 22mm 19mm;", "margin: 0;")

    with tempfile.TemporaryDirectory() as tmp:
        workdir = Path(tmp)
        print_pdf(browser, cover_only, workdir / "cover.pdf", workdir)
        print_pdf(browser, body_only, workdir / "body.pdf", workdir)
        writer = PdfWriter()
        writer.add_page(PdfReader(workdir / "cover.pdf").pages[0])
        for page in PdfReader(workdir / "body.pdf").pages:
            writer.add_page(page)
        writer.add_metadata({"/Title": "deploykit Operator's Manual", "/Subject": "deploykit " + (HERE.parent.parent / "VERSION").read_text().strip()})
        out = HERE / "deploykit-manual.pdf"
        with out.open("wb") as fh:
            writer.write(fh)
    print(f"wrote {out} with {browser}", file=sys.stderr)


if __name__ == "__main__":
    main()
