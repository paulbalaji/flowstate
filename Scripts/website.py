#!/usr/bin/env python3
"""Write the parts that all pages in website/ share, then check every page.

A page has its own <title>, description and <main>, and a post has the time it was published. The headline and <title> of
a release post come from the version in its address. A story has more, see Scripts/stories.py. Run this after changing a
page or a file in docs/release-times. It fills in the rest of the head, the header, the footer, the charts, the download of
a release post, the list of stories, the sitemap and the feed.
Scripts/link_previews.py draws the preview.jpg beside each page. With --check this changes nothing and fails if a page or
its preview is out of date."""
import hashlib
import re
import sys
from functools import cached_property
from html import escape, unescape
from html.parser import HTMLParser
from pathlib import Path
from typing import NamedTuple, Optional
from urllib.parse import urldefrag, urljoin, urlsplit

import release_times
import stories

ROOT = Path(__file__).resolve().parent.parent / "website"
SITE, HUB = "https://flowstate.rocks", "https://github.com/paulbalaji/flowstate"
MENU = [("/features/", "Features"), ("/blog/", "Blog"), ("/releases/", "Releases"), ("/roadmap/", "Roadmap"), ("/install/", "Install")]
README = (ROOT.parent / "README.md").read_text()
MENU_ITEMS = tuple(name for file in (ROOT.parent / "Sources" / "Flowstate").glob("*.swift") for name in re.findall(r'"([^"\\]+…)"', file.read_text()))
# Cloudflare sends this page, with the header and a way back, for an address that doesn't exist.
LOST = "/404.html"
TEMPLATE, MARK = ROOT.parent / "docs" / "link-preview.html", ROOT / "mark.svg"
STORY_TEMPLATE = ROOT.parent / "docs" / "story-preview.html"
HEAVIEST = 200_000
# The picture of a story in the list.
# The line below the headline of a release takes at most two lines on its link preview.
LONGEST = 90
# Words that praise without saying anything.
FILLER = re.compile(r"\b(leverag\w+|seamless\w*|robust\w*|holistic\w*|comprehensive\w*|effortless\w*|powerful\w*|best practices?|tl;dr)\b", re.I)
# Give the reason itself, not who asked for it.
FEEDBACK = re.compile(r"\b(?:told|asked|wrote to|suggested to) us\b", re.I)
# A plan at the end of a page about a feature must not read like part of the app.
STATE = re.compile(r"\b(planned|testing|idea|later|on hold)\b", re.I)
# How things work belongs on a page here, so besides raw measurements nothing else on GitHub is linked. A story also links
# to lines of our code, at the commit it talks about.
ON_GITHUB = re.compile(re.escape(HUB) + r"(/releases(/.*)?|/blob/main/(LICENSE|CHANGELOG\.md|docs/screenshots\.md(#photo-credits)?|docs/release-times/[\d.]+\.json)|/issues/new)?")
# Everything a page shows or runs comes from this site.
OUTSIDE = re.compile(r"""\b(?:src|srcset|poster|data)="(?:https?:)?//[^"]*"|url\(["']?(?:https?:)?//[^)]*\)|@import\b[^;]*|<(?:iframe|object|embed|base)\b[^>]*>""")
SCRIPTS = {stories.SCRIPT, "/demo/limit-to.js"}
# A longer page in docs/ has become a diary.
DIARY = 4_000


def jpeg(file):
    """The size of a JPEG and its first comment, from the headers."""
    data = file.read_bytes() if file.is_file() else b""
    at, comment = 2, ""
    while data[at:at + 1] == b"\xff":
        marker, length = data[at + 1], int.from_bytes(data[at + 2:at + 4], "big")
        if marker == 0xFE:
            comment = comment or data[at + 4:at + 2 + length].decode(errors="replace")
        if 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC):
            return (int.from_bytes(data[at + 7:at + 9], "big"), int.from_bytes(data[at + 5:at + 7], "big")), comment
        at += 2 + length
    return None, comment


class Card(NamedTuple):
    """What the link preview of a page shows."""
    title: str
    note: str
    picture: Optional[Path]
    place: str
    about: str
    line: str = ""
    # A drawing or chart from inside a story, as HTML.
    drawing: str = ""
    story: bool = False

    @property
    def digest(self):
        if self.story:
            parts = [self.title, self.note, self.line, self.place, self.drawing, STORY_TEMPLATE.read_text(), MARK.read_text()]
            return hashlib.sha256("\0".join(parts).encode() + (self.picture.read_bytes() if self.picture else b"")).hexdigest()
        parts = [self.title, self.note, self.line, self.place, TEMPLATE.read_bytes(), MARK.read_bytes(), self.picture.read_bytes() if self.picture else ""]
        return hashlib.sha256(b"\0".join(part if isinstance(part, bytes) else part.encode() for part in parts)).hexdigest()

    @property
    def alt(self):
        title = f"{self.title}, {self.note}" if self.note else f"flowstate {self.title}"
        return escape(". ".join(part for part in (title, self.line.rstrip("."), self.about) if part))


class Pictures(HTMLParser):
    """The pictures that a page shows when it opens. Those in a list stand for other pages."""
    def __init__(self, text):
        super().__init__()
        self.found, self.section, self.input, self.version, self.skip = [], "", 0, "", False
        self.feed(text)

    def handle_starttag(self, tag, attributes):
        values = dict(attributes)
        if tag == "section":
            self.section, self.input, self.version = values.get("class") or "", 0, ""
        elif tag == "input":
            self.input += 1
            if "checked" in values:
                self.version = ("one", "two", "three", "four")[self.input - 1]
        elif tag == "picture":
            # "part" says how a picture is cropped, everything else which version it shows.
            self.skip = values.get("class", self.version) not in (self.version, "part")
        elif tag == "img" and not self.skip and "list" not in self.section.split():
            self.found.append(values)


class Page:
    def __init__(self, file):
        self.file, self.text = file, file.read_text()
        folder = file.parent.relative_to(ROOT).as_posix()
        self.path = LOST if file.name == LOST[1:] else "/" if folder == "." else f"/{folder}/"
        release = re.fullmatch(r"/blog/(\d+)-(\d+)-(\d+)/", self.path)
        self.version = ".".join(release.groups()) if release else ""
        self.headline = f"{self.version} Release Notes" if release else ""
        self.title = f"{self.headline} · flowstate" if release else self.find(r"<title>(.*?)</title>")
        self.description = self.find(r'<meta name="description" content="(.*?)">')
        self.main = self.find(r"(<main>.*</main>)")
        if release:
            self.main = re.sub(r"(<h1[^>]*>).*?(</h1>)", rf"\g<1>{self.headline}\g<2>", self.main, count=1, flags=re.S)
            self.main = release_times.fill(self.version, self.main)
        # Numbers keep their units on every page, long names in the text may break where their words meet.
        self.main = stories.held(self.main)
        self.line = self.find(r'</h1>\s*<p class="line">([^<]+)</p>') if release else ""
        self.published = self.find(r'<meta property="article:published_time" content="(.*?)">')
        self.preview = file.with_name("preview.jpg")
        self.is_story = self.path.startswith("/blog/") and self.path != "/blog/" and not release
        if self.is_story:
            self.name = self.title.removesuffix(" · flowstate")
            self.title = f"{self.name} · flowstate" if self.name else ""
            self.topic = unescape(self.find(r'<meta property="article:section" content="(.*?)">'))
            self.release = self.find(r'<meta property="article:tag" content="(.*?)">')
            self.body = stories.fill(stories.own(self.main))
            self.older = self.newer = self.release_page = None
        # The day a story went online. A release went online when it came out.
        self.updated = self.find(r'<meta property="article:modified_time" content="(.*?)">') if self.is_story else self.published

    def find(self, pattern):
        found = re.search(pattern, self.text, re.S)
        return found[1] if found else ""

    @cached_property
    def card(self):
        """The title of the page, the state of a plan and a picture. A release shows its version and the line below it.

        The picture is the first one the page shows, or the one with data-card="X Y ZOOM", which also says which part. With
        data-card="none", or without a picture, the title fills the card. A drawing named preview.svg beside the page
        comes before all of them."""
        if self.is_story:
            return self.story_card()
        title = unescape(re.sub("<[^>]+>", "", self.find(r"<h1[^>]*>(.*?)</h1>")))
        note = unescape(re.sub("<[^>]+>", "", self.find(r'<p class="when">(.*?)</p>'))).split(",")[0] or "flowstate"
        line = unescape(self.line)
        if self.headline:
            title, note = self.headline.split()[0], ""
        drawing = self.file.with_name("preview.svg")
        if drawing.is_file():
            return Card(title, note, drawing, "50% 50%", re.search(r"<title>(.*?)</title>", drawing.read_text())[1], line)
        shown = Pictures(self.main).found
        chosen = next((values for values in shown if "data-card" in values), shown[0] if shown else {})
        place = chosen.get("data-card", "50% 50%")
        if not chosen or place == "none":
            return Card(title, note, None, "", "", line)
        picture = ROOT / chosen["src"].lstrip("/")
        return Card(title, note, picture, place, chosen["alt"] if picture.suffix == ".svg" else f"Part of a picture: {chosen['alt']}", line)

    def story_card(self):
        """A story shows its topic, title, line and its cover."""
        drawn = self.file.with_name(stories.COVER)
        about = stories.words(re.search(r"<title>(.*?)</title>|$", drawn.read_text())[0]) if drawn.is_file() else ""
        return Card(unescape(self.name), stories.SHORT.get(self.topic, self.topic), drawn if drawn.is_file() else None, "50% 50%", about, unescape(self.description), story=True)

    def shared(self):
        menu = "\n".join(f'      <a href="{path}"{self.current(path)}>{name}</a>' for path, name in MENU)
        published = f'\n  <meta property="article:published_time" content="{self.published}">' if self.published else ""
        if self.is_story:
            published += "".join(f'\n  <meta property="article:{name}" content="{escape(value)}">' for name, value in (("modified_time", self.updated), ("section", self.topic), ("tag", self.release)))
        # An address that doesn't exist has nothing to share or to find.
        about = '\n  <meta name="robots" content="noindex">' if self.path == LOST else f"""
  <meta property="og:type" content="{'article' if self.published else 'website'}">{published}
  <meta property="og:url" content="{SITE}{self.path}">
  <meta property="og:title" content="{self.title}">
  <meta property="og:description" content="{self.description}">
  <meta property="og:site_name" content="flowstate">
  <meta property="og:image" content="{SITE}{self.path}preview.jpg">
  <meta property="og:image:type" content="image/jpeg">
  <meta property="og:image:width" content="1200">
  <meta property="og:image:height" content="630">
  <meta property="og:image:alt" content="{self.card.alt}">
  <meta name="twitter:card" content="summary_large_image">
  <meta name="twitter:description" content="{self.description}">"""
        canonical = "" if self.path == LOST else f'\n  <link rel="canonical" href="{SITE}{self.path}">'
        return f"""<!doctype html>
<html lang="en-GB">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="description" content="{self.description}">{about}
  <meta name="theme-color" content="#0e0e0e">
  <title>{self.title}</title>{canonical}
  <link rel="icon" href="/mark.svg" type="image/svg+xml">
  <link rel="alternate" href="/feed.xml" type="application/atom+xml" title="flowstate blog">
  <link rel="stylesheet" href="/style.css">
</head>
<body{' class="release"' if self.version else ''}>
  <header>
    <a class="brand" href="/"{self.current("/")}><img src="/mark.svg" width="28" height="28" alt="">flowstate</a>
    <nav aria-label="Site">
{menu}
      <a class="hub" href="{HUB}">GitHub</a>
    </nav>
  </header>

  {self.main}

  <footer>
    <p>Photographs by the National Park Service unless noted. <a href="{HUB}/blob/main/docs/screenshots.md#photo-credits">Photo credits</a></p>
    <p><a href="{HUB}/issues/new">Report a problem or suggest a feature</a> <a href="{HUB}">GitHub</a> <a href="{HUB}/blob/main/LICENSE">GPL v3 licence</a></p>
  </footer>
</body>
</html>
"""

    def current(self, path):
        if self.path == path:
            return ' aria-current="page"'
        # Release notes keep their address under /blog/ and belong to Releases.
        inside = path == "/releases/" if self.version else path != "/" and self.path.startswith(path)
        return ' aria-current="true"' if inside else ""


class Links(HTMLParser):
    def __init__(self, text):
        super().__init__()
        self.ids, self.links = [], []
        self.feed(text)

    def handle_starttag(self, tag, attributes):
        for name, value in attributes:
            if name == "id":
                self.ids.append(value)
            elif name in ("href", "src"):
                self.links.append(value)
            elif name == "srcset":
                self.links += [part.split()[0] for part in value.split(",")]
            elif name == "content" and value.startswith(SITE):
                self.links.append(value)


def number(version):
    return tuple(map(int, version.split(".")))


# The first version that opens the projects of today. /install/ says so too, and problems() compares the two.
OPENS = "0.20.0"
# The first version called flowstate. It and all later ones refuse .silvergrain projects and start with a catalogue of their own.
RENAMED = "0.2.0"
# Until 0.9.0 the menu had this name, and people who update from there have to find it.
FORMER = "Back Up Catalogue… in 0.8.1 and earlier"
# As many as only a wide picture has room for.
MANY = re.compile(r"(?<!of )\b(?:five|six|seven|eight|nine|ten|eleven|twelve)(?: small)? (?:photos|projects|thumbnails|tiles)\b|\bsame six\b", re.I)
# The versions that update projects, each with the number it puts into the name of its backup. The app keeps this list.
release_notes = sorted(
    (".".join(match.groups()) for file in ROOT.glob("blog/*/index.html")
     if (match := re.fullmatch(r"(\d+)-(\d+)-(\d+)", file.parent.name))),
    key=number,
)
rendering = (ROOT.parent / "Sources" / "Grain" / "Rendering.swift").read_text()
UPDATES = {}
for at, when, version in re.findall(r"// (\d+), (in|after) (\d+\.\d+\.\d+)\.", rendering):
    if when == "after":
        version = next((release for release in release_notes if number(release) > number(version)), "")
    if version:
        UPDATES[version] = int(at)


def backup(version):
    """The way back, the same words wherever it's told. It was wrong three times while every page had its own."""
    name = max((at for update, at in UPDATES.items() if number(update) <= number(version)), default=0)
    return f"Before {version} updates a project, it saves a dated backup beside it, with <strong>before v{name}</strong> in its name. To go back, open a copy of that backup in the version you used before. It won’t include later edits."


def download(page, newest):
    """The button of every release post offers the newest version. Its own version stays as a link, with the full list of
    changes. So the day a release comes out no older post offers something older any more. What a post says about going back
    was true for its version. The way back from the newest one is another, so the button says it."""
    file = "{0}/releases/download/v{1}/flowstate-{1}.zip"
    changes = f'{HUB}/releases/tag/v{page.version}'
    if page is newest:
        update = '<a href="#update">Should you update?</a> ' if ' id="update"' in page.main else ""
        words = f'Free and open source. {update}See <a href="{changes}">every change in {page.version}</a>'
    else:
        words = f'The newest version. <a href="{file.format(HUB, page.version)}">Download {page.version}</a> or see <a href="{changes}">every change in it</a>'
        if number(page.version) < number(RENAMED):
            words += f'. {newest.version} can’t open a Silvergrain catalogue or project. Keep {page.version} for those.'
        elif number(page.version) < number(OPENS):
            words += f'. Once {newest.version} updates your project, versions before {OPENS} can’t open it. {newest.version} saves a dated backup first. <a href="/install/#update">How to go&nbsp;back</a>'
    return f'<p class="get"><a class="button" href="{file.format(HUB, newest.version)}">Download {newest.version}</a> <span>{words}</span></p>'


def pictures(page):
    return {link for link in Links(page.main).links if link.startswith("/photos/")}


def sitemap(pages):
    places = "\n".join(f"  <url><loc>{SITE}{page.path}</loc></url>" for page in pages)
    return f"""<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
{places}
</urlset>
"""


def feed(pages):
    """Stories and release notes in one order, by the time of what they describe. A story says when it went online too."""
    posts = sorted((page for page in pages if page.published), key=lambda page: page.published, reverse=True)
    entries = "\n".join(f"""  <entry>
    <title>{escape(unescape(post.title.removesuffix(' · flowstate')))}</title>
    <link href="{SITE}{post.path}"/>
    <id>{SITE}{post.path}</id>
    <published>{post.published}</published>
    <updated>{post.updated}</updated>
    <summary>{escape(unescape(post.description))}</summary>
  </entry>""" for post in posts)
    return f"""<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <title>flowstate</title>
  <link href="{SITE}/blog/"/>
  <link rel="self" href="{SITE}/feed.xml"/>
  <id>{SITE}/blog/</id>
  <updated>{max(post.updated for post in posts)}</updated>
  <author><name>flowstate</name></author>
{entries}
</feed>
"""


def problems(pages):
    if not UPDATES or sorted(UPDATES.values()) != list(range(2, len(UPDATES) + 2)):
        yield "Scripts/website.py can't read the updates in Sources/Grain/Rendering.swift. Each needs an 'in' or 'after' release marker."
    parsed = {page.path: Links(page.shared()) for page in pages}
    linked = {"/"}
    blog, releases = (next(page for page in pages if page.path == path) for path in ("/blog/", "/releases/"))
    # Worked out here again: the function that draws the list can't vouch for itself.
    wanted = [path for _, path in sorted(((page.published, page.path) for page in pages if page.is_story), reverse=True)]
    if re.findall(r'<h2><a href="([^"]+)">', blog.main) != wanted:
        yield f"/blog/ should list these once each, newest first: {', '.join(wanted)}"
    # A rule for the switches of a picture that doesn't say so also reaches a slider in a demo that has labels behind it.
    for rule in re.findall(r"[^{}]*(?=\{)", re.sub(r"/\*.*?\*/", "", (ROOT / "style.css").read_text(), flags=re.S)):
        for selector in rule.split(","):
            if re.match(r"\s*input\b[^ ]* ~", selector):
                yield f"website/style.css: “{' '.join(selector.split())}” reaches every input. Start it with .pick >"
    minutes = {}
    for page in pages:
        if page.published:
            minutes.setdefault(page.published[:16], []).append(page.path)
    for minute, paths in minutes.items():
        if len(paths) > 1:
            yield f"{' and '.join(paths)} have the same time, {minute}. Move one by a minute"
    versions = sorted((page for page in pages if page.version), key=lambda page: tuple(map(int, page.version.split("."))))
    for earlier, later in zip(versions, versions[1:]):
        if later.published <= earlier.published:
            yield f"{later.path} came out at {later.published}, but {earlier.path} at {earlier.published}. Use publishedAt of the GitHub release"
    # Each release goes above the one before it, and only the first one is the latest.
    listed = re.findall(r'<h2><a href="(/blog/[\d-]+/)">.*?</h2>', releases.main, re.S)
    wanted = [page.path for page in reversed(versions)]
    if listed != wanted:
        wrong = next((path for path, other in zip(listed, wanted) if path != other), None)
        yield f"/releases/ isn't newest first: {wrong} is in the wrong place" if wrong else "/releases/ doesn't list every release once"
    if re.findall(r'<li class="released">\s*<h2><a href="([^"]*)"', releases.main) != wanted[:1] or re.findall(r'<h2><a href="([^"]*)">[^<]*</a> <span class="when">Latest', releases.main) != wanted[:1]:
        yield f"/releases/ has to mark {wanted[0]} as the latest, and only that"
    for page in versions:
        # The post and the list of releases show the day in words.
        when = stories.day(stories.moment(page.published))
        listed = re.search(rf'<h[23]><a href="{page.path}">.*?</h[23]>', releases.main, re.S)
        for place, text in ((page.path, page.find(r'<p class="when[^"]*">(.*?)</p>')), ("/releases/", listed[0] if listed else when)):
            if when not in text:
                yield f"{place} shows another day for {page.version} than {when}, when it came out"
    for page in pages:
        found = parsed[page.path]
        # <p data-gap="What is missing"> marks something nobody can write yet, so the page can't go out without it.
        for gap in re.findall(r'\bdata-gap(?:="([^"]*)")?', page.text):
            yield f"{page.path} still has a gap: {gap or 'nobody said what is missing'}"
        # ⌘' is a key. Anywhere else the text has curved ones.
        if straight := re.search(r"[^\0]{0,20}(?<!⌘)['\"][^\0]{0,20}", unescape(stories.APART.sub("\0", page.main))):
            yield f"{page.path} has a straight quotation mark in “{straight[0].strip()}”"
        if left := page.text.count("TODO"):
            yield f"{page.path} still says TODO {left} times"
        for name in ("title", "description", "main"):
            if not getattr(page, name):
                yield f"{page.path} has no {name}"
        for name in ("title", "description"):
            if any(getattr(page, name) == getattr(other, name) for other in pages if other is not page):
                yield f"{page.path} has the same {name} as another page"
        if page.path == "/install/" and f"Versions before {OPENS} can’t open an updated project" not in page.main:
            yield f"/install/ and OPENS in Scripts/website.py name different versions that open today’s projects"
        # A phone may get a crop of the picture, and hears the same description.
        for picture in re.findall(r"<picture\b.*?</picture>", page.main, flags=re.S):
            alt = re.search(r'\balt="([^"]*)"', picture)[1]
            if "max-width" in picture and ("filmstrip" in alt or "on the left" in alt and "on the right" in alt or MANY.search(alt)):
                yield f"{page.path}: “{alt}” describes the wide picture. Say only what the crop for phones shows as well"
        ours = re.sub(r'<span class="backup">.*?</span>|<p class="get">.*?</p>', "", page.main, flags=re.S)
        if named := re.search(r"before v\d+", ours):
            yield f"{page.path} says “{named[0]}” by itself. Use <span class=\"backup\"></span>, Scripts/website.py fills it in"
        if page.version:
            for sentence in re.split(r"(?<=[.?!…])\s|</?(?:p|li|strong|h[23])\b[^>]*>", ours):
                if re.search(r"\bflowstate\b(?! \d)[^,]*\b(?:backup|backs? up|makes? one)\b", re.sub("<[^>]+>", "", sentence)):
                    yield f"{page.path} says “{sentence.strip()}” The button on that page has the newest version, so say which one makes the backup"
            yield from release_times.problems(page.version, page.main)
            if page.main.count('<p class="get">') != 1:
                yield f'{page.path} needs one <p class="get"></p> where the download goes. Scripts/website.py fills it in'
        # Every release has the same headline, so the line below says what is in it.
        if page.headline:
            if f">{page.headline}</h1>" not in page.main:
                yield f"{page.path} needs the headline “{page.headline}”"
            if not page.line:
                yield f"{page.path} needs a <p class=\"line\"> right below the headline with the two or three biggest things in the release"
            elif len(unescape(page.line)) > LONGEST:
                yield f"The line below the headline of {page.path} needs to fit on its link preview. Use at most {LONGEST} characters"
            elif not page.description.startswith(page.line):
                yield f"The description of {page.path} should start with the line below its headline"
            elif not re.search(rf'<h[23]><a href="{page.path}">{re.escape(page.version)}</a>', releases.main):
                yield f"/releases/ should list {page.path} with its version"
        if page.is_story:
            yield from stories.problems(page, [release for release in pages if release.version])
        for outside in OUTSIDE.findall(re.sub(r"<code>.*?</code>", "", page.main, flags=re.S)):
            yield f"{page.path} loads something from another site: {outside}. Keep a copy here"
        for tag, code in re.findall(r"<script\b([^>]*)>(.*?)</script>", page.main, re.S):
            source = re.search(r'\ssrc="([^"]*)"', tag)
            if source and source[1] not in SCRIPTS:
                yield f"{page.path} runs {source[1]}. Only {' and '.join(sorted(SCRIPTS))} or a script inside the page"
            if page.is_story and (request := stories.REQUEST.search(code)):
                yield f"{page.path} has a script with {request[0].strip('( ')}. A story asks for nothing and stores nothing"
        for name in {name for name in found.ids if found.ids.count(name) > 1}:
            yield f"{page.path} uses the id {name} twice"
        text = f"{page.title} {page.description} {page.main}"
        if re.search("[–—]|&[mn]dash;", text):
            yield f"{page.path} has a dash that should be a comma or a full stop"
        if re.search(r"…\.|\w\.\.(?!\.)", re.sub("<[^>]+>", "", re.sub("<code>.*?</code>", "", text, flags=re.S))):
            yield f"{page.path} has two full stops in a row"
        for word in FILLER.findall(re.sub("<[^>]+>", " ", text)):
            yield f"{page.path} says “{word}”. Say what it does instead"
        for section in re.findall(r'<section class="beside".*?</section>', text, re.S):
            if any(int(width) < 1000 for width in re.findall(r'<img[^>]* width="(\d+)"', section)):
                yield f"{page.path} stretches a small picture. Use class=\"beside small\""
        # Names of menu items and the ISO settings we checked come from the app and the README.
        if page.path.startswith(("/features/", "/lightroom/", "/install/")):
            words = re.sub("<[^>]+>", " ", text)
            for end in re.finditer("…", words := words.replace(FORMER, "")):
                if not words[:end.end()].endswith(MENU_ITEMS):
                    yield f"{page.path} names a menu item the app doesn’t have: {words[:end.end()][-40:]}"
        if page.path == "/features/raw/":
            for camera, about in re.findall(r"<li><strong>(.*?)</strong>(.*?)</li>", re.search(r'id="cameras".*?</section>', text, re.S)[0]):
                rows = " ".join(line for line in README.splitlines() if line.startswith(f"| {camera} |"))
                for number in set(re.findall(r"\d+", re.sub(r"(?<=\d),(?=\d{3})", "", about))) - set(re.findall(r"\d+", rows)):
                    yield f"{page.path} says {number} for the {camera}, but the README doesn’t"
        for value in re.findall(r"ISO (?:[\d,]+(?:, | and | or | to ))*(\d{5,}|\d,\d{3})(?![\d,]*\d)", re.sub("<[^>]+>", " ", text)):
            yield f"{page.path} says ISO {value}. From five digits on it takes a separator, ISO 12,800, below that none, ISO 6400"
        if FEEDBACK.search(re.sub("<[^>]+>", " ", text)):
            yield f"{page.path} mentions someone’s feedback. Give the reason itself"
        for heading in re.findall(r'<section[^>]* id="next".*?<h2[^>]*>(.*?)</h2>', page.main, re.S):
            if not STATE.search(heading):
                yield f"{page.path} plans “{heading}” without saying how far it is"
        size, drawn = jpeg(page.preview)
        if drawn != page.card.digest:
            yield f"The link preview of {page.path} is missing or out of date. Run Scripts/link_previews.py"
        elif size != (1200, 630) or page.preview.stat().st_size > HEAVIEST:
            yield f"The link preview of {page.path} should be 1200 by 630 and under {HEAVIEST // 1000} KB"
        if any(page.card.digest == other.card.digest for other in pages if other is not page):
            yield f"{page.path} has the same link preview as another page"
        # A page about a feature or a plan shows something no other one does.
        if page.path.startswith("/features/") and page.path != "/features/":
            others = {picture for other in pages if other.path.startswith("/features/") and other.path not in ("/features/", page.path) for picture in pictures(other)}
            if not pictures(page) - others:
                yield f"{page.path} has no picture of its own"
        # The menu is on every page, so only <main> shows whether something leads to a page.
        own = Links(page.main).links
        for link in dict.fromkeys(found.links):
            if link.startswith(HUB):
                if not ON_GITHUB.fullmatch(link) and not (page.is_story and stories.CODE_LINK.fullmatch(link)):
                    yield f"{page.path} links to {link}. Give it a page here"
                continue
            target, anchor = urldefrag(urljoin(SITE + page.path, link))
            if not target.startswith(SITE + "/"):
                continue
            path = urlsplit(target).path
            file = ROOT / path.lstrip("/")
            if not (file / "index.html" if path.endswith("/") else file).is_file():
                yield f"{page.path} links to {link}, which is missing"
            elif anchor and path in parsed and anchor not in parsed[path].ids:
                yield f"{page.path} links to {link}, but there is no such place on that page"
            if path != page.path and (link in own or path in dict(MENU)):
                linked.add(path)
        if page.path == "/roadmap/":
            posts = {post.version for post in pages if post.version}
            for version in sorted(set(re.findall(r"\bv?(\d+\.\d+\.\d+)\b", text))):
                if version in posts or release_times.at_or_before_app_version(version):
                    yield f"{page.path} still mentions {version}. Move released versions to /releases/"
            # After 0.7.0 comes 0.8.0 or 1.0.0.
            planned = [(int(major), int(minor)) for major, minor in re.findall(r"<h2>(\d+)\.(\d+)\.0\b", page.main)]
            for (major, minor), following in zip(planned, planned[1:]):
                if following not in ((major, minor + 1), (major + 1, 0)):
                    yield f"{page.path} goes from {major}.{minor}.0 to {following[0]}.{following[1]}.0"
    leads = [next(iter(re.findall(r'<img [^>]*?src="([^"]+)"', page.main)), None) for page in pages if page.path.count("/") == 3]
    for picture in {lead for lead in leads if lead and leads.count(lead) > 2}:
        yield f"{picture} comes first on more than two pages"
    for file in ROOT.rglob("*.png"):
        head = file.read_bytes().partition(b"IDAT")[0]
        # Chrome draws dark tones lighter or darker for a plain gamma than for sRGB. sips writes one when it crops.
        if b"gAMA" in head and b"sRGB" not in head and b"iCCP" not in head:
            yield f"{file.relative_to(ROOT.parent)} has a gamma and no sRGB mark, so Chrome shifts its colours. Take gAMA and cHRM out"
    for file in ROOT.rglob("*.avif"):
        # Browsers can leave a picture from sips empty when its width or height is odd.
        sizes = re.findall(rb"ispe\0{4}(.{4})(.{4})", file.read_bytes(), re.S)
        if any(int.from_bytes(side, "big") % 2 for side in max(sizes, default=())):
            yield f"/{file.relative_to(ROOT)} needs an even width and height"
    for page in pages:
        if page.path not in linked:
            yield f"No page links to {page.path}"


def project_words():
    """Only Lightroom has catalogues. Check the app's strings and current pages, including alt text."""
    root = ROOT.parent
    word = re.compile(r"\bcatalogue[sd]?\b", re.I)
    for pattern in ("Sources/Flowstate/*.swift", "Sources/Grain/*.swift", "Zig/**/*.zig", "website/**/*.html", "website/**/*.svg", "README.md"):
        for file in root.glob(pattern):
            if "blog" in file.parts:
                continue
            for number, line in enumerate(file.read_text().replace(FORMER, "").splitlines(), 1):
                if not word.search(line):
                    continue
                if file.suffix in (".swift", ".zig"):
                    if line.lstrip().startswith(("//", 'test "')):
                        continue
                    line = " ".join(re.findall(r'"([^"]*)"', line))
                    if line == "Catalogue.sqlite":
                        continue
                if word.search(line) and "Lightroom" not in line:
                    yield f"{file.relative_to(root)}:{number} use project for flowstate or name Lightroom"


def read():
    pages = sorted(map(Page, ROOT.rglob("index.html")), key=lambda page: page.path)
    told = sorted((page for page in pages if page.is_story), key=lambda page: page.published)
    for story in told:
        if not stories.TIME.fullmatch(story.published):
            sys.exit(f"{story.path} needs article:published_time such as 2026-12-27T06:05:00Z, or it has no place in the list")
    versions = {page.version: page for page in pages if page.version}
    for older, story, newer in zip([None, *told], told, [*told[1:], None]):
        story.older, story.newer, story.release_page = older, newer, versions.get(story.release)
        story.main = stories.main(story)
    newest = versions[max(versions, key=lambda version: tuple(map(int, version.split("."))))]
    for page in versions.values():
        page.main = re.sub(r'<p class="get">.*?</p>', lambda _: download(page, newest), page.main, flags=re.S)
    for page in pages:
        page.main = re.sub(r'(<span class="backup">).*?(</span>)', lambda part: part[1] + backup(page.version or newest.version) + part[2], page.main, flags=re.S)
        if page.path == "/blog/":
            page.main = re.sub(r"(<!-- stories -->\n).*?([ ]*<!-- /stories -->)", lambda part: part[1] + stories.listing(told) + part[2], page.main, flags=re.S)
    return pages


def main():
    check = sys.argv[1:] == ["--check"]
    if sys.argv[1:] and not check:
        sys.exit(__doc__)
    pages = read()
    wrong = []
    lost = Page(ROOT / LOST[1:])
    wanted = {page.file: page.shared() for page in [*pages, lost] if page.main}
    wanted |= {ROOT / "sitemap.xml": sitemap(pages), ROOT / "feed.xml": feed(pages)}
    for file, text in wanted.items():
        if not file.exists() or file.read_text() != text:
            if check:
                wrong.append(f"website/{file.relative_to(ROOT)} is out of date. Run Scripts/website.py")
            else:
                file.write_text(text)
    wrong += problems(pages)
    wrong += [f"{LOST} links to {link}, which is missing" for link in Links(lost.main).links if not any(link == page.path for page in pages)]
    wrong += project_words()
    for file in sorted((ROOT.parent / "docs").glob("*.md")):
        if (words := len(file.read_text().split())) > DIARY:
            wrong.append(f"docs/{file.name} has {words} words. Keep what is true today and move trials and measurements to the issue or commit")
    print("\n".join(wrong) or f"{len(pages)} pages are fine")
    sys.exit(bool(wrong))


if __name__ == "__main__":
    main()
