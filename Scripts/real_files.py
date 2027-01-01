#!/usr/bin/env python3
"""Compare a real photo from each camera with the numbers of the last release.

  Scripts/real_files.py               one line per camera, an error if any got worse, changed or did not run
  Scripts/real_files.py --save 0.7.0  keep today's numbers as that release

The photos stay out of git. .build/real-files.tsv in the main checkout lists them, one per line: a label with
camera and ISO, a tab and the path. Include both the original Sony α7 and the α7 IV. REAL_FILES names another list. Labels are printed, paths are not."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
SAVED = Path(__file__).with_suffix(".json")
LOGS = ROOT / ".build/real-files"
LINE = re.compile(r"(Export against preview|TIFF against preview|As Shot|Auto|Eyedropper) .*")
NUMBER = re.compile(r"(?<![\w.])-?\d+(?:\.\d+)?(?:e-?\d+)?")
NOISE = 0.05  # Codes of 255.


def numbers(log):
    """What the checks measured, by name. Times are left out."""
    found = {}
    for line in log.splitlines():
        if LINE.fullmatch(line):
            name, _, rest = line.partition(": ")
            rest = re.split(r" in \S+ seconds| of 255", rest)[0]
            key = f"{name} {rest.split('(')[0]}" if name.startswith("Auto") else name
            found[key] = [round(float(n), 3) for n in NUMBER.findall(rest)]
    return found


def matches(reading, measured):
    if isinstance(reading, dict):
        return measured is not None and any(matches(row, measured) for row in reading.values())
    return len(reading) == len(measured) and all(
        abs(a - b) <= max(NOISE, abs(a) / 100) for a, b in zip(reading, measured))


def compare(before, now):
    """What got worse, and what is merely different."""
    worse, other = [], []
    for name in before.keys() | now.keys():
        old, new = before.get(name), now.get(name)
        # The eyedropper can read a fresh frame or a saved 13-bit one. Match a complete reading.
        if isinstance(old, dict):
            if not matches(old, new):
                other.append(f"{name}: {old} before, {new} now")
        elif old is None or new is None or len(old) != len(new):
            other.append(f"{name}: {old} before, {new} now")
        elif " against preview " in name:  # The mean difference and the shift, both best at 0.
            if any(abs(b) > abs(a) + NOISE for a, b in zip(old, new)):
                worse.append(f"{name}: {old} before, {new} now")
        elif not matches(old, new):
            other.append(f"{name}: {old} before, {new} now")
    return sorted(worse), sorted(other)


def measure(program, number, path):
    """The numbers of one photo, or why there are none."""
    if not Path(path).is_file():
        return None, "the photo is missing"
    with tempfile.TemporaryDirectory() as home, open(LOGS / f"{number}.log", "w+") as log:
        try:
            code = subprocess.run([program, "--real-file", path], stdout=log, stderr=subprocess.STDOUT, timeout=500,
                                  env={**os.environ, "FLOWSTATE_HOME": home, "TMPDIR": home + "/"}).returncode
        except subprocess.TimeoutExpired:
            return None, "no answer after 500 seconds"
        log.seek(0)
        text = log.read()
    if code:
        said = re.findall(r"FAIL (.*)", text)
        return None, (said[-1] if said else f"stopped with code {code}").replace(Path(path).name, "the photo")
    return numbers(text), None


def save(release, before, now):
    if None in now.values() or before.keys() - now.keys():
        sys.exit("Nothing saved. Every camera has to run first.")
    photos = {label: readings.copy() for label, readings in now.items()}
    for label, readings in before.items():
        for name, pair in readings.items():
            if isinstance(pair, dict):
                if not matches(pair, now[label].get(name)):
                    sys.exit(f"Nothing saved. {label}: {name} matches neither reference.")
                photos[label][name] = pair
    text = json.dumps({"release": release, "photos": photos}, indent=1, ensure_ascii=False)
    SAVED.write_text(re.sub(r"\[[^]]*\]", lambda found: " ".join(found[0].split()), text) + "\n")  # One line each.


def main():
    common = subprocess.check_output(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"], cwd=ROOT, text=True)
    listed = Path(os.environ.get("REAL_FILES") or Path(common.strip()).parent / ".build/real-files.tsv")
    if not listed.is_file():
        sys.exit("No list of photos. The top of Scripts/real_files.py says what it holds.")
    photos = [line.split("\t") for line in listed.read_text().splitlines() if line]
    subprocess.run(["Scripts/zig.sh", "checks"], cwd=ROOT, check=True, stdout=subprocess.DEVNULL)
    folder = subprocess.check_output(["swift", "build", "-c", "release", "--show-bin-path"], cwd=ROOT, text=True).strip()
    LOGS.mkdir(parents=True, exist_ok=True)
    saved = json.loads(SAVED.read_text()) if SAVED.exists() else {"release": None, "photos": {}}
    expected = saved.get("expected", {"photos": {}})
    before, now, failed = saved["photos"] | expected["photos"], {}, False
    with ThreadPoolExecutor(3) as pool:
        jobs = [(label, pool.submit(measure, f"{folder}/Checks", i, path)) for i, (label, path) in enumerate(photos, 1)]
        for i, (label, job) in enumerate(jobs, 1):
            release = expected["release"] if label in expected["photos"] else saved["release"]
            now[label], error = job.result()
            worse, other = compare(before.get(label, {}), now[label] or {})
            found = worse + other
            state = (f"FAILED, {error}" if error else "new, nothing to compare with" if label not in before else
                     f"WORSE than {release}, {worse[0]}" if worse else
                     f"CHANGED since {release}, {other[0]}" if other else f"as good as {release}")
            if len(found) > 1 and not error and label in before:
                state += f" and {len(found) - 1} more, see .build/real-files/{i}.log"
            failed |= bool(error or found or label not in before)
            print(f"{label}: {state}", flush=True)
    for label in before.keys() - now.keys():
        failed = True
        print(f"{label}: FAILED, not in the list")
    # Both cameras use ARW. A second copy of either cannot cover the other.
    for model in ("ILCE-7", "ILCE-7M4"):
        if not any(photo and f"As Shot {model}" in photo for photo in now.values()):
            sys.exit(f"No completed check for {model}")
    if "--save" in sys.argv:
        save(sys.argv[sys.argv.index("--save") + 1], before, now)
        return
    sys.exit(failed)


if __name__ == "__main__":
    main()
