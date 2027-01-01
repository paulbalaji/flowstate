"""Draw a story of the blog, for Scripts/website.py.

A story is website/blog/SLUG/index.html, dated by the work it describes. Its writer gives a title, one line, the time, a
topic, the release it belongs to and the text. This adds the headline, the list of its parts, the way to the next story and
whatever follows from the numbers in the text: charts from tables, bytes from a list of fields, the link of a piece of code.
What is drawn stands between <!-- drawn --> comments and is drawn again each time, and so are the ids of the headings and
the elements inside code. Change the table and run Scripts/website.py."""
import re
from datetime import datetime
from html import escape, unescape
from html.parser import HTMLParser
from math import ceil, floor, log10

import code_colours
import release_times

HUB = "https://github.com/paulbalaji/flowstate"
TOPICS = {"Speed": "speed", "Colour and detail": "colour", "Files and safety": "files", "Interface": "interface", "How we test": "tests", "How it’s made": "made"}
# What a reader sees for a topic. Short, so that all of them fit on two rows of a phone.
SHORT = {"Colour and detail": "Colour", "Files and safety": "Files", "How we test": "Testing"}


def label(topic):
    return escape(SHORT.get(topic, topic))


LONGEST_TITLE, LONGEST_LINE, LONGEST_LABEL = 80, 110, 20
SCRIPT = "/blog/story.js"
# These blocks can be played with. Without the script they are pictures, lists and tables.
PLAYS = ("compare", "walk", "toggle", "bytes")
BLOCKS = {*PLAYS, "bars", "lines", "diagram", "code", "table", "own", "pixels", "words"}
CODE = re.compile(r"<pre[^>]*><code>(.*?)</code></pre>", re.S)
DRAWN = re.compile(r"\s*<!-- drawn -->.*?<!-- /drawn -->", re.S)
FIGURE = re.compile(r'(<figure(?: class="([^"]*)")?(?: [^>]*)?>)(.*?)(</figure>)', re.S)
HEADING = re.compile(r"<h2\b[^>]*>(.*?)</h2>", re.S)
CODE_LINK = re.compile(re.escape(HUB) + r"/(blob/[0-9a-f]{40}/[\w./+-]+#L\d+(-L\d+)?|commit/[0-9a-f]{40})")
SINCE = re.compile(r"<aside[^>]*> ?<p><strong>Since then, (?:\d{1,2} [A-Z][a-z]+|later that day)(?:, \d+\.\d+\.\d+(?: and \d+\.\d+\.\d+)?)?\.</strong> ")
TIME = re.compile(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ")
NUMBER = re.compile(r"\d{1,3}(,\d{3})+(\.\d+)?|\d+(\.\d+)?")
REQUEST = re.compile(r"\b(fetch|importScripts|import)\s*\(|\b(XMLHttpRequest|WebSocket|EventSource|sendBeacon|localStorage|sessionStorage|indexedDB)\b|document\.cookie")
VOID = {"img", "br", "hr", "input", "source", "meta", "link"}


def words(html):
    return " ".join(unescape(re.sub("<[^>]+>", "", html)).split())


def day(time):
    return f"{time.day} {time:%B %Y}"


def moment(published):
    return datetime.fromisoformat(published.replace("Z", "+00:00"))


def attribute(tag, name, missing=""):
    found = re.search(rf'\s{name}="([^"]*)"', tag)
    return unescape(found[1]) if found else missing


class Table(HTMLParser):
    """The cells of the first table, row by row, which rows are marked, what they say about their change, and which columns are marked."""
    def __init__(self, text):
        super().__init__()
        self.rows, self.marked, self.said, self.columns, self.inside, self.done = [], [], [], [], False, False
        self.feed(text)
        self.rows = [[" ".join(cell.split()) for cell in row] for row in self.rows]

    def handle_starttag(self, tag, attributes):
        if self.done:
            return
        if tag == "tr":
            self.rows.append([])
            self.marked.append("on" in (dict(attributes).get("class") or "").split())
            self.said.append(dict(attributes).get("data-change"))
        elif tag in ("td", "th") and self.rows:
            self.rows[-1].append("")
            self.inside = True
            if len(self.rows) == 1:
                self.columns.append("on" in (dict(attributes).get("class") or "").split())

    def handle_endtag(self, tag):
        self.inside = self.inside and tag not in ("td", "th")
        self.done = self.done or tag == "table"

    def handle_data(self, data):
        if self.inside and not self.done:
            self.rows[-1][-1] += data


def value(text):
    return float(text.replace(",", "")) if NUMBER.fullmatch(text) else None


def steps(longest, most=4, beyond=False):
    """Round numbers from zero, never more than fit on a phone. With beyond the last one is at the longest or past it."""
    size = 10 ** floor(log10(longest))
    step = next(step for step in (size / 10, size / 5, size / 2, size, 2 * size, *([2.5 * size] if most == 1 else []), 5 * size) if longest / step < most)
    count = ceil(longest / step - 1e-9) if beyond else floor(longest / step + 1e-9)
    return [round(tick * step, 10) for tick in range(count + 1)]


def short(number):
    return f"{number:,.10f}".rstrip("0").rstrip(".") if number % 1 else f"{number:,.0f}"


def with_unit(text, unit):
    return text + (unit if unit == "%" else f"\N{NO-BREAK SPACE}{unit}" if unit else "")


def marks(longest, unit, width):
    """The round numbers below a chart with their labels, as many as fit side by side on the narrowest phone. The last one is
    at the longest bar or beyond it."""
    for most in (4, 3, 2, 1):
        ticks = steps(longest, most, beyond=True)
        labels = [short(tick) for tick in ticks[:-1]] + [with_unit(short(ticks[-1]), unit)]
        middles = [width * tick / ticks[-1] for tick in ticks]
        if all(right - left > 4 * (len(one) + len(other)) + 10 for left, right, one, other in zip(middles, middles[1:], labels, labels[1:])):
            return list(zip(ticks, labels))
    # The bars have the unit too, so the last number can do without where it would run into the zero.
    return list(zip(ticks, map(short, ticks)))


def follows(said, before, after):
    """Whether two numbers allow what is said about their change. Each stands for all that is printed the same way."""
    number, kind = re.fullmatch(r"([\d.,]+)(x faster|% less|% more)(?: time)?", said).groups()
    last = {text: .5 / 10 ** len(text.partition(".")[2]) for text in (number, before, after)}
    ends = [(value(before) + one * last[before], value(after) + other * last[after]) for one in (-1, 1) for other in (-1, 1)]
    if any(first <= 0 or second <= 0 for first, second in ends):
        return True
    changes = [first / second if kind == "x faster" else 100 * (1 - second / first) * (1 if kind == "% less" else -1) for first, second in ends]
    # A gain may be rounded down and a loss up, the other way only to the nearest.
    down, up = (1, 2) if kind == "% more" else (2, 1)
    return min(changes) - down * last[number] < value(number) < max(changes) + up * last[number]


def untrue(table):
    """What a row says about its change and its two numbers don't bear out."""
    for row, said in zip(table.rows, table.said):
        for before, after, words in [*zip(row[1:], row[2:], [said] if len(row) == 3 else []), *zip(row, row[1:], row[2:])]:
            before, after = (re.sub(r"\s(?:ms|s|MB|KB|GB)$", "", cell) for cell in (before, after))
            if words and re.fullmatch(r"[\d.,]+(?:x faster|% (?:less|more)(?: time)?)", words) and None not in (value(before), value(after)) and not follows(words, before, after):
                yield f"“{words}” doesn’t follow from {before} and {after}"


def bars(tag, body):
    """Red is the newer build, which stands in the last column, or whatever is marked. data-red="no" leaves every bar grey.
    With one column its rows are what is compared, and short names stand beside their bars, as the names of columns do."""
    table = Table(body)
    head, rows, marked, columns = table.rows[0][1:], table.rows[1:], table.marked[1:], table.columns[1:]
    newest = attribute(tag, "data-red") != "no" and not any(marked + columns) and len(head) > 1
    unit = attribute(tag, "data-unit")
    # “of 7” counts out of seven, so a full bar is seven and the line below it says 0 and 7.
    total = value(unit[3:]) if unit.startswith("of ") else None
    longest = total or max(value(cell) for row in rows for cell in row[1:])
    beside = len(head) == 1 and max(len(row[0]) for row in rows) <= 12
    names = head if len(head) > 1 else [row[0] for row in rows] if beside else [""]
    numbers = [with_unit(cell, unit) for row in rows for cell in row[1:]]
    longest_name = max(map(len, names)) if len(names) > 1 else 0
    left, wordy = longest_name and longest_name * .5 + .75, longest_name > 12
    room = max(len(number) + number.count("%") for number in numbers) * .5 + 1
    ticks = [(0, "0"), (total, short(total))] if total else marks(longest, unit, 284 - 16 * ((0 if wordy else left) + room))
    longest = ticks[-1][0]
    drawn = []
    for row, on, said in zip(rows, marked, table.said[1:]):
        change = f" <strong>{escape(said)}</strong>" if said else ""
        if not said and len(head) == 2 and unit in ("ms", "s", "MB") and attribute(tag, "data-change") != "no":
            change = f" <strong>{release_times.follows(*row[1:], unit == 'MB')}</strong>"
        if not beside:
            drawn.append(f"          <p>{escape(row[0])}{change}</p>")
        for place, (name, cell) in enumerate(zip([row[0]] if beside else names, row[1:])):
            red = on or columns[place] or newest and place == len(head) - 1
            label = f"<span>{escape(name)}</span>" if name else ""
            drawn.append(f'          <div>{label}<svg class="{"new" if red else "old"}" width="{100 * value(cell) / longest:.3f}%"><rect width="100%" height="100%"/></svg><span>{escape(with_unit(cell, unit))}</span></div>')
    lines = []
    for tick, label in ticks:
        place = f"{100 * tick / longest:.3f}%"
        lines.append(f'<line x1="{place}" x2="{place}" y2="100%"/><text x="{place}" y="100%" dy="1.4em">{label}</text>')
    drawn.append(f'          <svg class="axis">{"".join(lines)}</svg>')
    return f'<div class="times{" wordy" if wordy else ""}" style="--version: {left:g}rem; --label: {room:g}rem" aria-hidden="true">\n        <div>\n' + "\n".join(drawn) + "\n        </div>\n      </div>"


def lines(tag, body):
    """From zero, at true distances along the bottom if those are numbers."""
    table = Table(body)
    head, rows = table.rows[0][1:], table.rows[1:]
    unit, along = attribute(tag, "data-unit"), attribute(tag, "data-x")
    longest = max(value(cell) for row in rows for cell in row[1:] if cell)
    ticks = steps(longest * 1.02, 5)
    # The last line stands above everything drawn.
    ticks.append(round(ticks[-1] + ticks[1], 10))
    top = ticks[-1]
    places = [value(row[0]) for row in rows]
    if None in places:
        places = [100 * at / (len(rows) - 1) for at in range(len(rows))]
        every = -(-len(rows) // 6)
        names = [(place, row[0]) for at, (place, row) in enumerate(zip(places, rows)) if at % every == 0]
    else:
        low, high = min(places), max(places)
        names = [(100 * (tick - low) / (high - low), short(tick)) for tick in steps(high, 5) if tick >= low]
        if low and names[0][0] > 12:
            names.insert(0, (0, rows[places.index(low)][0]))
        places = [100 * (place - low) / (high - low) for place in places]
    colours = ["mid", "old", "new"][-len(head):]
    if any(table.columns):
        colours = ["new" if on else "old" for on in table.columns[1:]]
    elif attribute(tag, "data-red") == "no":
        colours = ["mid", "old"][-len(head):]
    drawn = []
    for tick in ticks:
        y = f"{100 - 100 * tick / top:.3f}%"
        drawn.append(f'<line x2="100%" y1="{y}" y2="{y}"/><text class="y" x="0" y="{y}" dx="-.6em" dy=".35em">{with_unit(short(tick), unit) if tick == ticks[-1] else short(tick)}</text>')
    drawn += [f'<text x="{place:.3f}%" y="100%" dy="1.6em">{escape(name)}</text>' for place, name in names]
    for column, colour in enumerate(colours, 1):
        points = [(place, 100 - 100 * value(row[column]) / top) if row[column] else None for place, row in zip(places, rows)]
        path, pen = "", "M"
        for point in points:
            path += f"{pen}{point[0]:.3f} {point[1]:.3f}" if point else ""
            pen = "L" if point else "M"
        drawn.append(f'<svg viewBox="0 0 100 100" preserveAspectRatio="none"><path class="{colour}" d="{path}"/></svg>')
        drawn += [f'<circle class="{colour}" cx="{point[0]:.3f}%" cy="{point[1]:.3f}%" r="3.5"/>' for point in points if point and len(rows) <= 25]
    # A capital, as in MB, is wider than a digit.
    left = f"{max(sum(.7 if letter.isupper() else .5 for letter in (with_unit(short(tick), unit) if tick == ticks[-1] else short(tick))) for tick in ticks) + .75:g}rem"
    # The name of the last place stands half beside the chart.
    right = f"{max(.3 * len(names[-1][1]), .5):g}rem"
    key = "".join(f'<span class="{colour}">{escape(name)}</span>' for colour, name in zip(colours, head)) if len(head) > 1 else ""
    named = f"\n        <p>{escape(along)}</p>" if along else ""
    return f'<div class="plot" style="--left: {left}; --right: {right}" aria-hidden="true">\n        <p class="key">{key}</p>\n        <svg>{"".join(drawn)}</svg>{named}\n      </div>'


def dump(tag, body):
    """Every byte with its character. Neighbouring fields differ in their grey."""
    table = Table(body)
    cells, ends = [], None
    for field, (row, on) in enumerate(zip(table.rows[1:], table.marked[1:])):
        start = int(row[0], 0)
        if ends is not None and start != ends:
            cells.append('<span class="gap">…</span>')
        found = row[1].split()
        ends = start + len(found)
        kind = ' class="on"' if on else ' class="even"' if field % 2 else ""
        for byte in found:
            sign = chr(int(byte, 16)) if 0x20 < int(byte, 16) < 0x7F else "\N{MIDDLE DOT}"
            cells.append(f'<span data-field="{field}"{kind}>{byte}<i>{escape(sign)}</i></span>')
    return f'<div class="dump" aria-hidden="true">{"".join(cells)}</div>'


def written_in(tag):
    """The language of a figure with code."""
    return code_colours.language(attribute(tag, "data-language"), attribute(tag, "data-file"))


def source(tag, body):
    file, places, commit = (attribute(tag, f"data-{name}") for name in ("file", "lines", "commit"))
    if not file:
        return ""
    # Two excerpts in one box, such as 32-33,336-338, are both named. The link goes to the first.
    ranges = [part.split("-") for part in places.split(",")]
    where = "#L" + "-L".join(dict.fromkeys(ranges[0]))
    named = " and ".join(" to ".join(dict.fromkeys(part)) for part in ranges)
    said = f"Lines {named}" if len(set(places.replace(",", "-").split("-"))) > 1 else f"Line {named}"
    return f'<p class="from"><a href="{HUB}/blob/{commit}/{escape(file)}{where}">{escape(file)}</a> <span>{said}</span></p>'


DRAW = {"bars": bars, "lines": lines, "bytes": dump, "code": source}


def code(inside, language):
    """A piece of code with its colours and lines. Only one with a table in it can scroll, so only that takes the focus."""
    drawn = code_colours.lines(code_colours.colour(inside, language))
    focus = ' tabindex="0"' if '<span class="l row"' in drawn else ""
    return f"<pre{focus}><code>{drawn}</code></pre>"


def named(body):
    """Every heading with an id made of its words, for the list of the parts and for links."""
    used = set(re.findall(r'<(?!h2\b)[^>]*\sid="([^"]*)"', body))

    def name(heading):
        slug = start = re.sub(r"[^a-z0-9]+", "-", re.sub("[’']", "", words(heading[1]).lower())).strip("-")
        for again in range(2, 99):
            if slug not in used:
                break
            slug = f"{start}-{again}"
        used.add(slug)
        return f'<h2 id="{slug}">{heading[1]}</h2>'
    return HEADING.sub(name, body)


UNITS = r"(?:ms|s|h|[KMGT]i?B|px|pt|K|nm|mm|cm|MP|Hz|kHz|EV|µs|ns)"
APART = re.compile(r"(<!--.*?-->|<(script|style|svg|pre|code|kbd)\b.*?</\2>|<[^>]*>)", re.S)


def held(body):
    """A number and its unit, or two numbers with × between them, never part at the end of a line. Neither does the unit a
    column has in its head."""
    parts, at, room = [], 0, code_colours.SMALL
    for tag in APART.finditer(body):
        # The columns of a demo or a table are narrower than the text.
        if tag[0].startswith(("<figure", "</figure")):
            room = 15 if re.search(r'class="[^"]*\b(?:own|table)\b', tag[0]) else code_colours.SMALL
        # What a demo says at its longest has to break where the text does.
        longest = re.sub(r'(?<= data-longest=")[^"]*', lambda said: held_text(said[0]), tag[0])
        parts += [held_text(body[at:tag.start()]), breakable(tag[0], room) if tag[2] == "code" else longest]
        at = tag.end()
    body = "".join(parts) + held_text(body[at:])
    return re.sub(rf"(<th\b[^>]*>[^<]*,) ({UNITS})(?=</th>)", r"\1&nbsp;\2", body)


def breakable(code, room):
    """What fits on a phone stays in one piece and moves to the next line. A longer call may break at its bracket and its dots,
    a longer name where its words meet."""
    def pieces(run):
        if len(unescape(run[0])) <= room:
            return run[0]
        return re.sub(rf"(?<![&\w])\w{{{room + 1},}}", lambda name: code_colours.HUMPS.sub("<wbr>", name[0]), re.sub(r"(?<=\()(?=\w)|(?<=::)(?=\w)|(?<=\w)(?=\.[A-Za-z])", "<wbr>", run[0]))
    tag, inside, end = re.fullmatch(r"(<code\b[^>]*>)(.*)(</code>)", code.replace("<wbr>", ""), re.S).groups()
    return tag + re.sub(r"[^\s<>]+", pieces, inside) + end


def held_text(text):
    text = re.sub(rf"(?<=\d) ({UNITS})(?![\w%])", r"&nbsp;\1", text)
    text = re.sub(r"(?<=\d) × (?=\d)", "&nbsp;×&nbsp;", text)
    return re.sub(r"(?<=\w)'(?=\w)", "’", text)


def shaped(words, inside):
    """What a table does on a phone goes by what is in it. Short numbers keep their columns (few). Long words get a row for
    each cell, with the name of its column before it (tall). style.css gives the rest of the wide ones a row for their names."""
    inside = re.sub(r' data-head="[^"]*"', "", re.sub(r'<table class="(?:few|tall)">', "<table>", inside))
    rows = [row for row in Table(inside).rows if row]
    if len(rows) < 2 or len(rows[0]) < 3 or any(len(row) != len(rows[0]) for row in rows):
        return inside
    wide = [max([len(cell) for cell in column[1:]] + [len(word) for word in column[0].split()]) for column in zip(*rows)]
    if not words:
        return inside.replace("<table>", '<table class="few">', 1) if len(wide) > 3 and sum(wide) <= 31 else inside
    if sum(wide) <= 60:
        return inside

    def row(found):
        names = iter(rows[0])
        return re.sub(r"<(t[hd])\b([^>]*)>", lambda cell: f'<{cell[1]}{cell[2]}{heading(next(names, ""), cell[1])}>', found[0])

    def heading(name, tag):
        return f' data-head="{escape(name)}"' if tag == "td" and name and name != rows[0][0] else ""
    top, start, rest = inside.partition("<tbody>")
    return top.replace("<table>", '<table class="tall">', 1) + start + re.sub(r"<tr\b.*?</tr>", row, rest, flags=re.S)


def fill(body):
    """The text of a story with everything that follows from its words and numbers."""
    def draw(figure):
        tag, names, inside, end = figure.groups("")
        if any(broken(tag, names, inside)):
            return tag + inside + end
        part = next((DRAW[name](tag, inside) for name in names.split() if name in DRAW), "")
        if part:
            inside = f"\n      <!-- drawn -->{part}<!-- /drawn -->{inside}"
        if "code" in names.split():
            inside = CODE.sub(lambda found: code(found[1], written_in(tag)), inside)
        if "table" in names.split():
            inside = shaped("words" in names.split(), inside)
        if "lines" in names.split():
            inside = re.sub(r"<table>.*?</table>", lambda table: f"<!-- drawn --><details><summary>The numbers</summary><!-- /drawn -->{table[0]}<!-- drawn --></details><!-- /drawn -->", inside, count=1, flags=re.S)
        return tag + inside + end
    return named(FIGURE.sub(draw, held(DRAWN.sub("", body))))


def broken(tag, names, inside):
    """What keeps a figure from being drawn."""
    kind = next((name for name in names.split() if name in DRAW), "")
    table = Table(inside)
    yield from untrue(table)
    if kind in ("bars", "lines"):
        if len(table.rows) < 2 or len({len(row) for row in table.rows}) != 1 or not 2 <= len(table.rows[0]) <= (5 if kind == "bars" else 4):
            yield f"A figure “{kind}” needs a table with a heading and {'one to four' if kind == 'bars' else 'one to three'} columns of numbers, each row equally long"
            return
        for row in table.rows[1:]:
            for cell in row[1:]:
                if value(cell) is None and not (kind == "lines" and not cell):
                    yield f"A figure “{kind}” has “{cell}” where a number belongs"
        if any(len(name) > LONGEST_LABEL for name in table.rows[0][1:]):
            yield f"A figure “{kind}” has a column with more than {LONGEST_LABEL} characters in its name"
        if " data-unit=" not in tag:
            yield f"A figure “{kind}” needs data-unit. Leave it empty if there is none"
        if not any(value(cell) for row in table.rows[1:] for cell in row[1:]):
            yield f"A figure “{kind}” has no number above zero"
    if kind == "lines":
        if len(table.rows) < 3:
            yield "A figure “lines” needs two points"
        if not attribute(tag, "data-x"):
            yield "A figure “lines” needs data-x with what runs along the bottom"
    if kind == "bytes":
        total, ends = 0, 0
        if len(table.rows) < 2:
            yield "A figure “bytes” needs a row for each field"
        for row in table.rows[1:]:
            if len(row) != 3 or not re.fullmatch(r"0[xX][0-9A-Fa-f]+|0|[1-9]\d*", row[0]) or not re.fullmatch(r"[0-9A-Fa-f]{2}( [0-9A-Fa-f]{2})*", row[1]):
                yield f"A figure “bytes” needs an offset such as 0x1A4, bytes such as “32 30” and a meaning in each row, not {row}"
                continue
            if int(row[0], 0) < ends:
                yield f"The offset {row[0]} in a figure “bytes” lies inside the field before it"
            total, ends = total + len(row[1].split()), int(row[0], 0) + len(row[1].split())
        if total > 128:
            yield f"A figure “bytes” shows {total} bytes. Use at most 128"
    if kind == "code" and not written_in(tag):
        yield f"A figure “code” needs data-language: {', '.join(code_colours.KEYWORDS)}, or text for output and everything without colours"
    if kind == "code" and len(CODE.findall(inside)) != 1:
        yield "A figure “code” needs one <pre><code> … </code></pre>"
    if kind == "code" and (odd := set(re.findall(r"</?(\w+)", code_colours.OURS.sub("", "".join(CODE.findall(inside))))) - {"mark", "del", "ins", "i"}):
        yield f"A figure “code” has <{'>, <'.join(sorted(odd))}> in its code. Use only <mark>, <del> and <ins>"
    if kind == "code" and ("<del>" in inside) != bool(attribute(tag, "data-before")):
        yield "A figure “code” with <del> needs data-before with the commit where those lines stood, and the other way round"
    if kind == "code" and re.search(r"\sdata-(file|lines|commit)=", tag):
        if not attribute(tag, "data-file") or not re.fullmatch(r"\d+(-\d+)?(,\d+(-\d+)?)*", attribute(tag, "data-lines")) or not re.fullmatch("[0-9a-f]{40}", attribute(tag, "data-commit")):
            yield "A figure “code” from our code needs data-file, data-lines such as 98-106 or 32-33,336-338 and data-commit with the full hash"


def beside(story):
    """What stands beside a story: its topic, its day, its release and, from three headings on, its parts."""
    when = moment(story.published)
    known = story.release_page
    place = f', <a href="{known.path}">{story.release}</a>' if known else ""
    parts = re.findall(r'<h2 id="([^"]*)">(.*?)</h2>', story.body, re.S)
    rows = "\n".join(f'            <li><a href="#{name}">{escape(words(heading), quote=False)}</a></li>' for name, heading in parts)
    listed = f"""
        <nav aria-label="On this page">
          <ol>
{rows}
          </ol>
        </nav>""" if len(parts) > 2 else ""
    return f"""      <div class="margin">
        <p class="when"><a href="/blog/#{TOPICS.get(story.topic, "")}">{label(story.topic)}</a> <span><time datetime="{story.published}">{day(when)}</time>{place}</span></p>{listed}
      </div>"""


def main(story):
    """Everything inside <main>. older and newer are the stories before and after."""
    ways = [(name, other) for name, other in (("Previous", story.older), ("Next", story.newer)) if other]
    onward = "\n".join(f"""      <a class="{name.lower()}" href="{other.path}" rel="{'prev' if name == 'Previous' else 'next'}"><span>{name}</span> <strong>{other.name}</strong></a>""" for name, other in ways)
    onward = f"""
    <nav class="onward" aria-label="More stories">
{onward}
    </nav>""" if ways else ""
    plays = {name for _, names, _, _ in FIGURE.findall(story.body) for name in names.split()} & set(PLAYS)
    script = f'\n    <script src="{SCRIPT}" defer></script>' if plays else ""
    return f"""<main>
    <div class="post">
{beside(story)}
      <article class="story">
      <div class="topic">
        <h1>{story.name}</h1>
        <p class="line">{held_text(story.description)}</p>
      </div>
      <!-- story -->
{story.body}
      <!-- /story -->
      </article>
    </div>{onward}{script}
  </main>"""


def own(main):
    """What the writer wrote, from a new page or from one that was drawn before."""
    found = re.search(r"<!-- story -->\n?(.*?)\n?[ ]*<!-- /story -->", main, re.S) or re.search(r"<main>\n?(.*?)\s*</main>", main, re.S)
    return found[1] if found else ""


COVER = "cover.svg"


def listing(stories):
    """The list, newest first: the newest large, the next few with large covers, the rest with small ones. A topic in the address
    leaves only its stories and keeps that shape, without a script: website/style.css counts within the topic."""
    used = [(short, name, count) for name, short in TOPICS.items() if (count := sum(story.topic == name for story in stories))]
    rules = " ".join(f".stories:has(#{short}:target) li:not(.{short}) {{ display: none }}" for short, _, _ in used)
    links = "\n".join(f'        <a href="#{short}"><span id="{short}">{label(name)}</span> <small>{count}</small></a>' for short, name, count in used)
    rows = []
    for place, story in enumerate(sorted(stories, key=lambda story: story.published, reverse=True)):
        rows.append(f"""        <li class="{TOPICS.get(story.topic, "")}">
          <img src="{story.path}{COVER}" {'fetchpriority="high"' if not place else 'loading="lazy"' if place > 4 else 'decoding="async"'} width="1200" height="800" alt="">
          <div>
            <p class="about"><time datetime="{story.published}">{day(moment(story.published))}</time> <span>{label(story.topic)}</span></p>
            <h2><a href="{story.path}">{story.name}</a></h2>
            <p>{story.description}</p>
          </div>
        </li>""")
    rows = "\n".join(rows)
    return f"""      <style>{rules}</style>
      <nav class="topics" aria-label="Topics">
        <a href="#all"><span id="all">All</span> <small>{len(stories)}</small></a>
{links}
      </nav>
      <ol>
{rows}
      </ol>
      <p class="more end"><a href="/releases/">All releases</a> <a href="/feed.xml">Atom feed</a></p>
"""


CONTROL = re.compile(r"(?:input|select|button|\[type=[^\]]*\])(?::[\w-]+(?:\([^)]*\))?|\[aria[^\]]*\])*$")
LOOK = re.compile(r"(?:^|;)\s*(?:background|border|box-shadow|outline|appearance|accent-color|color|opacity|height|min-height|padding|font)[\w-]*\s*:")


# Classes of style.css that a demo may use too.
SHARED = {"formula", "moving"}


def bare(css):
    """The classes that a rule of style.css names without saying where. Such a rule would reach into any demo."""
    selectors = re.findall(r"([^{};]+)\{", re.sub(r"/\*.*?\*/", "", css, flags=re.S))
    single = re.compile(r"(?:^|,)\s*\.([\w-]+)(?:[:\[.][^\s>+~,]*)?\s*(?=,|$)")
    return {name for selector in selectors for name in single.findall(selector)} - SHARED


def problems(story, releases):
    """What is wrong with one story, apart from what every page has to keep to."""
    place, body = story.path, DRAWN.sub("", story.body)
    if body.count("<pre") != sum(inside.count("<pre") for _, names, inside, _ in FIGURE.findall(body) if "code" in names.split()):
        yield f"{place} has a <pre> outside a figure “code”, where nothing colours it"
    for name, given in (("title", story.name), ("description, the line below the headline", story.description), ("topic", story.topic), ("release", story.release)):
        if not given:
            yield f"{place} has no {name}"
    if len(unescape(story.name)) > LONGEST_TITLE:
        yield f"The title of {place} has {len(unescape(story.name))} characters. Use at most {LONGEST_TITLE}"
    if len(unescape(story.description)) > LONGEST_LINE:
        yield f"The line of {place} has {len(unescape(story.description))} characters. Use at most {LONGEST_LINE}"
    if story.topic and story.topic not in TOPICS:
        yield f"{place} has the topic “{story.topic}”. Use one of {', '.join(TOPICS)}"
    if not TIME.fullmatch(story.updated):
        yield f"{place} needs article:modified_time, when it went online, such as 2026-12-31T18:00:00Z"
    known = {release.version: release for release in releases}
    if story.release not in known:
        yield f"{place} belongs to {story.release or 'no release'}, which has no release notes"
    else:
        earlier = [release for release in releases if release.published < story.published]
        later = [release for release in releases if release.published > story.published]
        near = {max(earlier, key=lambda release: release.published).version} if earlier else set()
        near |= {min(later, key=lambda release: release.published).version} if later else set()
        if story.release not in near:
            yield f"{place} belongs to {story.release}, but at {story.published} it lies next to {' and '.join(sorted(near))}"
    for css in re.findall(r"<style>(.*?)</style>", body, re.S):
        for selector, rules in re.findall(r"([^{}]+)\{([^{}]*)\}", re.sub(r"@media[^{]*\{", "", css)):
            if CONTROL.search(selector.strip()) and LOOK.search(rules):
                yield f"{place}: “{' '.join(selector.split())}” changes how a control looks. style.css draws all of them, so only place them"
    figures = FIGURE.findall(body)
    reaching = bare(story.file.parents[2].joinpath("style.css").read_text())
    for tag, names, inside, _ in figures:
        if "own" in names.split():
            used = {name for given in re.findall(r'<[a-z][^>]* class="([^"]*)"', re.sub(r"<script.*?</script>", "", inside, flags=re.S)) for name in given.split()}
            for name in sorted(used & reaching):
                yield f"{place} has the class “{name}” in a demo, and style.css has a rule for it. Start the name with the id of the figure"
    if not figures:
        yield f"{place} needs at least one figure"
    if body.count("<figure") != len(figures):
        yield f"{place} has a figure inside another one, or its class isn’t the first thing in the tag"
    for tag, names, inside, _ in figures:
        for problem in broken(tag, names, inside):
            yield f"{place}: {problem}"
        for name in set(names.split()) - BLOCKS:
            yield f"{place} has a figure “{name}”, which isn’t a building block. Use “own” for something of your own"
        if "<figcaption>" not in inside:
            yield f"{place} has a figure “{names}” without a caption"
        children = re.findall(r"<div>\s*<p>(.*?)</p>", inside, re.S)
        if "compare" in names.split() and (len(children) != 2 or inside.count("<img") != 2 or len(set(re.findall(r' width="(\d+)" height="(\d+)"', inside))) != 1):
            yield f"{place}: A figure “compare” needs two <div>, each with a label in <p> and a picture of the same size"
        if "toggle" in names.split() and not 2 <= len(children) <= 4:
            yield f"{place}: A figure “toggle” needs two to four <div>, each starting with its name in <p>"
        if {"compare", "toggle"} & set(names.split()) and any(len(words(child)) > LONGEST_LABEL for child in children):
            yield f"{place}: A label in a figure “{names}” has more than {LONGEST_LABEL} characters"
        if "walk" in names.split() and not 2 <= len(re.findall(r"<li\b", inside)) <= 8:
            yield f"{place}: A figure “walk” needs two to eight steps"
    drawn = story.file.with_name(COVER)
    if not drawn.is_file():
        yield f"{place} needs {COVER}, the drawing for the list and the link preview"
    else:
        # The list shows it 3 to 2 and the link preview with more ground above and below.
        if not re.match(r'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 600 400" width="1200" height="800"[^>]*><title>[^<]+</title><rect (?:x="0" y="-120" width="600" height="640"|width="600" height="400") fill="#191919"/>', drawn.read_text()):
            yield f"{place}: {COVER} should start as the others do: viewBox 0 0 600 400, a title, then its ground in #191919"
        if re.search(r"<(?:image|script|style|foreignObject|a)\b|href=", drawn.read_text()):
            yield f"{place}: {COVER} is a drawing by itself, without pictures, links, styles or scripts"
    for heading in re.findall(r"<h[13456]\b|<(?:header|footer|main|section)\b", body):
        yield f"{place} uses {heading}>. Inside a story only <h2> works as a heading"
    for image in re.findall(r"<img\b[^>]*>", body):
        if not re.search(r'\salt="[^"]+"', image) or not re.search(r' width="\d*[02468]" height="\d*[02468]"', image):
            yield f"{place} needs a description in alt and an even width and height on {image}"
    for svg in re.findall(r"<svg\b(?! x=)[^>]*>", body):
        if "aria-label=" not in svg and "aria-hidden=" not in svg:
            yield f"{place} needs an aria-label on {svg}"
        if "viewBox=" not in svg and " height=" not in svg:
            yield f"{place} needs a height on {svg}, or a viewBox if it has to keep its proportions"
    for note in re.findall(r"<aside\b.*?</aside>", body, re.S):
        if not SINCE.match(" ".join(note.split())):
            yield f"{place} has an aside that doesn’t start as all of them do: <strong>Since then, 31 December, 0.15.0.</strong> The version may be missing if there was none"
    ids = re.findall(r'<figure[^>]* id="([\w-]+)"', body)
    for style in re.findall(r"<style>(.*?)</style>", body, re.S):
        plain = re.sub(r"/\*.*?\*/|@(?:media|supports|container)[^{]*\{|@keyframes[^{]*\{(?:[^{}]*\{[^{}]*\})*[^{}]*\}", "", style, flags=re.S)
        for rule in re.findall(r"([^{}]+)\{", plain):
            for selector in re.split(r",(?![^(]*\))", rule):
                if selector.strip() and not any(re.match(rf"#{name}(?![\w-])", selector.strip()) for name in ids):
                    yield f"{place} has the style “{selector.strip()}”, which could change the rest of the page. Start it with the id of its figure"
