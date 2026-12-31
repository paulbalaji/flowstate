#!/usr/bin/env python3
"""Draw the picture that chats show for a link to a page of the website, one preview.jpg beside each index.html.

The title, the state of a plan and the picture come from the page, and docs/link-preview.html is the template. A story
uses docs/story-preview.html, with its cover on the right. Only previews that no longer match their
page are drawn again. Needs macOS and Chrome or Chromium, which stays headless."""
import os
import subprocess
import sys
import tempfile
from html import escape
from pathlib import Path

import website

PLACES = ["Library/Caches/ms-playwright/chromium_headless_shell*/*/chrome-headless-shell",
          "Applications/Google Chrome.app/Contents/MacOS/Google Chrome"]


def browser():
    found = [path for root in (Path.home(), Path("/")) for place in PLACES for path in sorted(root.glob(place), reverse=True)]
    if os.environ.get("CHROME") or found:
        return os.environ.get("CHROME") or found[0]
    sys.exit("Install Chrome or set CHROME to a Chromium")


def picture(card):
    """The picture of a card as HTML."""
    if card.picture and card.picture.suffix == ".svg":
        return card.picture.read_text()
    if card.picture:
        x, y, zoom = (card.place.split() + ["1"])[:3]
        return f'<img src="{card.picture.as_uri()}" alt="" style="object-position: {x} {y}; transform-origin: {x} {y}; scale: {zoom}">'
    return card.drawing.replace('="/', f'="{website.ROOT.as_uri()}/')


def draw(page, chrome, folder):
    card, inside = page.card, picture(page.card)
    kind = "type" if " " in card.title else "type word"
    if inside:
        kind, inside = "", f'<div class="picture{" drawing" if card.picture.suffix == ".svg" else ""}">{inside}</div>'
    if card.line:
        kind += " release"
    save(fill(website.TEMPLATE, card, kind=kind, picture=inside), page.preview, card.digest, chrome, folder)


def draw_story(page, chrome, folder):
    """The preview with title and line, and the cover on more of its own ground, so it fills the right half."""
    card = page.card
    cover = card.picture.read_text().replace('viewBox="0 0 600 400" width="1200" height="800"', 'viewBox="0 -115 600 630"', 1) if card.picture else ""
    texts = {"picture": cover, "length": "long" if len(card.title) > 44 else "", "style": (website.ROOT / "style.css").as_uri()}
    save(fill(website.STORY_TEMPLATE, card, kind="", **texts), page.preview, card.digest, chrome, folder)


def fill(template, card, **texts):
    html = template.read_text()
    for name, value in {"note": escape(card.note), "title": escape(card.title), "line": escape(card.line), "mark": website.MARK.as_uri(), **texts}.items():
        html = html.replace("{" + name + "}", value)
    return html


def save(html, file, digest, chrome, folder, window=(1200, 630)):
    (folder / "card.html").write_text(html)
    subprocess.run([chrome, "--headless=new", "--use-mock-keychain", "--password-store=basic", "--allow-file-access-from-files", f"--user-data-dir={folder}/profile",
                    "--hide-scrollbars", f"--window-size={window[0]},{window[1]}", f"--screenshot={folder}/card.png", (folder / "card.html").as_uri()], check=True, capture_output=True)
    for quality in range(88, 40, -6):
        subprocess.run(["sips", "-s", "format", "jpeg", "-s", "formatOptions", str(quality), folder / "card.png", "--out", folder / "card.jpg"], check=True, capture_output=True)
        data = (folder / "card.jpg").read_bytes()
        if len(data) < website.HEAVIEST - 100:
            break
    # A comment inside the JPEG says what it was drawn from, so the check needs no browser.
    note = digest.encode()
    file.write_bytes(data[:2] + b"\xff\xfe" + (len(note) + 2).to_bytes(2, "big") + note + data[2:])
    print(file.relative_to(website.ROOT))


def main():
    if sys.argv[1:]:
        sys.exit(__doc__)
    chrome = browser()
    with tempfile.TemporaryDirectory() as folder:
        for page in website.read():
            if page.is_story:
                if website.jpeg(page.preview)[1] != page.card.digest:
                    draw_story(page, chrome, Path(folder))
            elif website.jpeg(page.preview)[1] != page.card.digest:
                draw(page, chrome, Path(folder))


if __name__ == "__main__":
    main()
