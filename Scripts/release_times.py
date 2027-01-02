"""Draw the measured times of a release into its post, for Scripts/website.py.

docs/release-times/VERSION.json holds every time in milliseconds and every size in MB, a release beside the version before
it. A chart comparing another pair names its own versions. The post has a pair of comments for each part: boasts, each chart by
its name, frames, each measure in "work" by its name and table.
For new numbers, change the file and run Scripts/website.py. To replace the frames, paste the times of one run. In
"work", a row can leave out a measure, and has to say why a job needs more memory than before. Boasts name a row by its id, or
one of its measures in "work" as id.measure. "settings" lists numbers in the post that nobody measured, such as a quality.

Before you name a row, open the script that measured it. Write what else is inside the number into "includes", such as a
pause, another job or something prepared in advance, as a sentence for the reader. It is printed beside the row. Leave it
empty if there is nothing. Rows with samples show the range beneath each median, even for jobs in charts.
For photo steps in "work", "stepMedians" gives the individual photo medians per version. The chart shows their sum.
For a single table, give processor time and peak memory their own rows with cpuMs and peakMB respectively.
Other rows with cpuMs or peakMB still appear in separate tables for those measures.

When every number is final, set "preliminary" to false. Until then the check fails as soon as Scripts/host.sh has the
version of the post."""
import json
import re
from decimal import ROUND_HALF_UP, Decimal
from fractions import Fraction
from html import escape
from math import ceil, floor
from pathlib import Path
from statistics import median

ROOT = Path(__file__).resolve().parent.parent
PART = re.compile(r"(<!-- times: (\w+) -->\n).*?([ ]*<!-- /times -->)", re.S)
# A smaller difference can come from the measurement itself.
LEVEL = .05
# A wait of this many milliseconds shows as a stutter, and one of half a second as a freeze.
LATE, FROZEN = 20, 500
# The bars of a chart on a phone 320 pixels wide, and a digit of the numbers below them.
NARROWEST, DIGIT = 144, 8
# Times in our own words would stay behind when the numbers change.
LOOSE = re.compile(r"\d[\d.,]*\s*(?:ms|s|seconds?|times|%|x)(?![\w%])(?:\s+(?:faster|sooner|quicker|slower|longer|less))?")
ALLOWED = {"100%", "0.1 seconds"}


def at_or_before_app_version(version):
    released = re.search(r"CFBundleShortVersionString</key><string>([\d.]+)", (ROOT / "Scripts" / "host.sh").read_text())[1]
    return tuple(map(int, version.split("."))) <= tuple(map(int, released.split(".")))


def show(ms, unit, sampled=False, decimal_seconds=False):
    """Milliseconds as ms or s, or megabytes as they are. Enough decimals to follow the change beside it."""
    value = Decimal(str(ms)) / (1000 if unit == "s" else 1)
    places = "0.01" if unit == "s" and (decimal_seconds or value < 10) else "0.1" if unit == "s" or unit == "ms" and value < 100 else "1"
    if sampled and unit == "ms" and value < 10:
        places = "0.01"
    return f"{value.quantize(Decimal(places), ROUND_HALF_UP):,}\N{NO-BREAK SPACE}{unit}"


def unit(pair):
    return "s" if max(pair) >= 2000 else "ms"


def change(before, after, unit, amount=False, sampled=False):
    """Follows from the two numbers as shown."""
    if abs(after - before) < LEVEL * before:
        return "level"
    return follows(*(show(value, unit, sampled).split()[0] for value in (before, after)), amount)


def follows(before, after, amount=False):
    """The change between two numbers as they are printed. A gain is rounded down and a loss up. Processor work and memory are
    amounts, not waits."""
    before, after = (Fraction(value.replace(",", "")) for value in (before, after))
    if abs(after - before) < LEVEL * before:
        return "level"
    if after > before:
        return f"{ceil(100 * (after / before - 1))}% {'more' if amount else 'more time'}"
    if amount:
        return f"{floor(100 * (1 - after / before))}% less"
    times = floor(10 * before / after) / 10
    if times < 1.1:
        return f"{floor(100 * (1 - after / before))}% less time"
    return f"{floor(times) if times >= 10 else f'{times:g}'}x faster"


def whole(longest, step):
    """Where an axis ends: at the first round number that no bar passes."""
    return ceil(longest / step) * step


def axis(longest, step, unit):
    """Lines at round numbers from zero. Every bar in the chart shares them. The last has the unit. Zero and the last always
    show, and numbers between them that would touch in a narrow window are marked, so style.css leaves them out there."""
    ticks = range(0, floor(longest) + 1, step)
    texts = [f"{Decimal(tick) / 1000:,f}" if unit == "s" else f"{tick:,}" for tick in ticks]
    texts[-1] += f" {unit}" if ticks[-1] else ""
    room, last = (len(texts[-1]) * DIGIT + 4) * longest / (step * NARROWEST), len(ticks) - 1
    every = next((count for count in range(1, last + 1) if last % count == 0 and count >= room), last or 1)
    lines = []
    for index, (tick, text) in enumerate(zip(ticks, texts)):
        place = f"{100 * tick / longest:.3f}%"
        name = ' class="between"' if index % every else ""
        lines.append(f'<line x1="{place}" x2="{place}" y2="100%"/><text{name} x="{place}" y="100%" dy="1.4em">{text}</text>')
    return f'            <svg class="axis" aria-hidden="true">{"".join(lines)}</svg>'


def bar(version, name, ms, longest, unit, inside="", decimal_seconds=False):
    """The length is the time. release_times.problems measures it again."""
    return f'            <div><span>{version}</span><svg class="{name}" width="{100 * ms / longest:.3f}%"><rect width="100%" height="100%"/>{inside}</svg><span>{show(ms, unit, decimal_seconds=decimal_seconds)}</span></div>'


def bars(data, chart, rows, amount=False):
    unit = chart["unit"]
    decimal_seconds = data.get("decimalSeconds", False)
    versions = chart.get("versions", data["versions"])
    longest = whole(max(max(row["ms"]) for row in rows), chart["step"])
    drawn, said = [], []
    for row in rows:
        why = f'<span>{escape(row["why"])}</span>' if "why" in row else ""
        delta = f' <strong>{change(*row["ms"], unit, amount)}</strong>' if len(versions) == 2 and chart.get("showChange", True) else ""
        drawn.append(f'            <p>{escape(row["name"])}{delta}{why}</p>')
        drawn += [bar(version, "new" if version == versions[-1] else "old", ms, longest, unit,
                      decimal_seconds=decimal_seconds) for version, ms in zip(versions, row["ms"])]
        values = [show(ms, unit, decimal_seconds=decimal_seconds) for ms in row["ms"]]
        compared = f'{values[0]} before and {values[1]} now' if len(values) == 2 else ", ".join(
            f"{value} in {version}" for version, value in zip(versions, values))
        said.append(f'{row["name"]}, {compared}.' + (f' {row["why"]}.' if why else ""))
    return figure("bars", " ".join(said), drawn + [axis(longest, chart["step"], unit)], " ".join(["Shorter is better.", chart["how"], *dict.fromkeys(row["includes"] for row in rows if row.get("includes"))]))


def charts(data):
    """Each bar chart by its name, with its rows and whether it shows amounts. Those of "work" share their jobs."""
    rows = {row["id"]: row for group in data["table"] for row in group["rows"]}
    for name, chart in data["charts"].items():
        yield name, chart, [rows[row] for row in chart["rows"]], False
    work = data["work"]
    for name in (name for name in work if name != "rows"):
        yield name, work[name], [{"name": row["name"], "ms": row[name], "includes": row.get("includes")} | ({"why": row["why"]} if name == "memory" and "why" in row else {}) for row in work["rows"] if name in row], True


def finished(run):
    """When each picture was done. The next one starts on time, or as soon as the one before is done."""
    done, now = [], 0
    for index, took in enumerate(map(float, run.split())):
        now = max(now, index * 1000 / 120) + took
        done.append(now)
    return done


def frames(data, chart, _):
    """One bar for each version, cut wherever a new picture came late."""
    runs = [finished(run) for run in chart["ms"]]
    longest = whole(max(done[-1] for done in runs), chart["step"])
    drawn, waits = [], []
    for version, done, name in zip(data["versions"], runs, ("old", "new")):
        pieces = list(zip([0, *done], done))
        start, end = max(pieces, key=lambda piece: piece[1] - piece[0])
        waits.append(show(end - start, "ms"))
        cuts = "".join(f'<line x1="{100 * to / done[-1]:.3f}%" x2="{100 * to / done[-1]:.3f}%" y2="100%"/>' for (_, to), (_, after) in zip(pieces, pieces[1:]) if after - to >= LATE)
        words = [(50 * (start + end) / done[-1], "Frozen") for start, end in pieces if end - start >= FROZEN] if cuts else [(50, "Smooth")]
        labels = "".join(f'<text x="{place:.3f}%" y="50%" dy=".35em">{word}</text>' for place, word in words)
        drawn.append(bar(version, name, done[-1], longest, "s", cuts + labels))
    title = f'<p>{escape(chart["name"])} <strong>Longest wait in this run {waits[0]} down to {waits[1]}</strong></p>'
    said = f'{chart["name"]}, {show(runs[0][-1], "s")} before and {show(runs[1][-1], "s")} now. {waits[0]} was the longest wait for a new picture before and {waits[1]} now.'
    return figure("frames", said, ["            " + title, *drawn, axis(longest, chart["step"], "s")],
                  f'Shorter is better. Each piece of a bar is the wait for a new picture. Waits under {LATE} ms aren’t cut apart. {chart["how"]}')


def figure(name, said, drawn, how):
    body = "\n".join(drawn)
    return f"""        <figure class="times {name}">
          <div role="img" aria-label="{escape(said)}">
{body}
          </div>
          <figcaption>{escape(how)}</figcaption>
        </figure>
"""


def boasts(data, chosen, rows):
    items = []
    for name, words in chosen.items():
        job, _, measure = name.partition(".")
        if measure:
            pair, shown = next(row for row in data["work"]["rows"] if row.get("id") == job)[measure], data["work"][measure]["unit"]
        else:
            pair, shown = rows[name]["ms"], unit(rows[name]["ms"])
        items.append(f'          <li><strong>{change(*pair, shown, bool(measure))}</strong> {escape(words)}<span>{show(pair[0], shown)} down to {show(pair[1], shown)}</span></li>')
    return "        <ul>\n" + "\n".join(items) + "\n        </ul>\n"


def note(row):
    return f"<span>{escape(row['includes'])}</span>" if row.get("includes") else ""


def table_unit(row, measure, decimal_seconds=False):
    if measure == "peakMB":
        return "MB"
    return "s" if decimal_seconds and min(row[measure]) >= 1000 else unit(row[measure])


def table_times(row, measure="ms", decimal_seconds=False):
    units = table_unit(row, measure, decimal_seconds)
    return [show(value, units, "samples" in row, decimal_seconds) for value in row[measure]]


def table(data, groups, _, measure="ms"):
    decimal_seconds = data.get("decimalSeconds", False)

    def line(row, metric):
        label = escape(row["name"]) + (note(row) if metric == "ms" else "")
        unit = table_unit(row, metric, decimal_seconds)
        values = table_times(row, metric, decimal_seconds)
        if "samples" in row:
            values = [f'{value}<small>{show(min(runs), unit, True)}<br>{show(max(runs), unit, True)}</small>'
                      for value, runs in zip(values, row["samples"])]
        cells = "".join(f"<td>{value}</td>" for value in values)
        difference = change(*row[metric], unit, metric != "ms", "samples" in row)
        return f'            <tr><th scope="row">{label}</th>{cells}<td>{difference}</td></tr>'

    head = "".join(f'<th scope="col">{version}</th>' for version in data["versions"])
    bodies = []
    charted = {row for chart in data["charts"].values() for row in chart["rows"]}
    for group in groups:
        lines = []
        for row in group["rows"]:
            if "hidden" in row:
                continue
            if "samples" in row:
                if measure == "ms":
                    lines.append(line(row, row["metric"]))
            elif measure in row and (measure != "ms" or row["id"] not in charted):
                lines.append(line(row, measure))
        if not lines:
            continue
        rows = "\n".join(lines)
        bodies.append(f'          <tbody>\n            <tr><th scope="rowgroup" colspan="4">{escape(group["name"])}</th></tr>\n{rows}\n          </tbody>')
    if not bodies:
        return ""
    body = "\n".join(bodies)
    return f'        <table>\n          <thead><tr><td></td>{head}<th scope="col">Change</th></tr></thead>\n{body}\n        </table>\n'


def load(version):
    file = ROOT / "docs" / "release-times" / f"{version}.json"
    if not file.is_file():
        return None
    data = json.loads(file.read_text())
    for group in data["table"]:
        for row in group["rows"]:
            if "samples" in row:
                row[row["metric"]] = [median(arm) for arm in row["samples"]]
    for row in data["work"]["rows"]:
        if "stepMedians" in row:
            row["steps"] = [sum(photos) for photos in row["stepMedians"]]
    return data


def parts(data):
    rows = {row["id"]: row for group in data["table"] for row in group["rows"]}
    found = {part.__name__: part(data, data[part.__name__], rows) for part in (boasts, frames, table) if part.__name__ in data}
    for measure in ("cpuMs", "peakMB"):
        if any(measure in row and "samples" not in row for row in rows.values()):
            found[measure] = table(data, data["table"], rows, measure)
    for name, row in rows.items():
        if "sentence" in row:
            sentence = row["sentence"].format(
                *table_times(row, decimal_seconds=data.get("decimalSeconds", False)),
                seconds=[ms / 1000 for ms in row["ms"]],
            )
            found[name] = "        <p>" + escape(sentence) + "</p>\n"
    if not found.get("table"):
        found.pop("table", None)  # The charts already show every row.
    return found | {name: bars(data, chart, rows, amount) for name, chart, rows, amount in charts(data)}


def fill(version, main):
    """The page with every part drawn from the data."""
    data = load(version)
    if not data:
        return main
    drawn = parts(data)
    return PART.sub(lambda part: part[1] + drawn.get(part[2], "") + part[3], main)


def problems(version, main):
    # The page keeps a number and its unit together. Here they are read apart.
    main = main.replace("&nbsp;", " ")
    data = load(version)
    name = f"docs/release-times/{version}.json"
    if not data:
        if PART.search(main):
            yield f"{name} is missing"
        return
    placed = [part[2] for part in PART.finditer(main)]
    for part in set(parts(data)) ^ set(placed):
        yield f"{name} and the post need the same parts. Only one of them has {part}"
    if data["preliminary"] and at_or_before_app_version(version):
        yield f"{name} still has preliminary numbers. Replace them before the release, then set preliminary to false"
    # Measure the drawn bars again, apart from the code that drew them.
    drawn = [(chart["how"], chart["step"], sorted(ms for row in rows for ms in row["ms"])) for _, chart, rows, _ in charts(data)]
    if "frames" in data:
        drawn.append((data["frames"]["how"], data["frames"]["step"], sorted(finished(run)[-1] for run in data["frames"]["ms"])))
    for how, step, wanted in drawn:
        full = whole(wanted[-1], step)
        block = next((part[0] for part in PART.finditer(main) if escape(how) in part[0]), "")
        axis_svg = re.search(r'<svg class="axis"[^>]*>(.*?)</svg>', block, re.S)
        if axis_svg:
            ticks = re.findall(r'<text\b[^>]*>([\d.,]+)(?:\s+\w+)?</text>', axis_svg[1])
            if len(ticks) != len({Decimal(tick.replace(",", "")) for tick in ticks}):
                yield f"A chart axis in the post for {version} has duplicate labels"
        labels = re.findall(r'<svg class="(?:old|new)" width="([\d.]+)%">.*?</svg><span>([\d.,]+)\s(ms|s|MB)</span>', block)
        widths = sorted(float(width) for width, _, _ in labels)
        if len(widths) != len(wanted) or any(abs(width - 100 * ms / full) > .01 for width, ms in zip(widths, wanted)):
            yield f"A bar in the post for {version} has the wrong length"
        for width, value, unit in labels:
            scale = 1000 if unit == "s" else 1
            ms, half = float(value.replace(",", "")) * scale, scale * .5 / 10 ** len(value.partition(".")[2])
            if abs(float(width) / 100 * full - ms) > half + .0001 * full:
                yield f"The bar for {value} {unit} in the post for {version} doesn’t match its label"
    for row in [*(row for group in data["table"] for row in group["rows"]), *data["work"]["rows"]]:
        if "includes" not in row:
            yield f"{name} doesn’t say what “{row['name']}” includes. Look into the script that measured it"
    for row in data["work"]["rows"]:
        if "memory" in row and row["memory"][1] > row["memory"][0] and change(*row["memory"], "MB") != "level" and not row.get("why"):
            yield f"{name} doesn’t say why “{row['name']}” needs more memory"
    for loose in LOOSE.findall(re.sub("<[^>]+>", " ", PART.sub("", main))):
        if loose not in ALLOWED | set(data.get("settings", [])):
            yield f"The post for {version} says “{loose}” outside the numbers from {name}, so it would stay behind when they change"
