"""Choose the CI jobs that a commit needs: those whose files differ from a commit that already passed.

A run only succeeds when every job it left out was covered by an earlier success, so any successful commit is a sound
base, on whichever branch it was. A file without a rule runs everything. A tag needs one run with every job in it."""
import ast
from functools import cache
import json
import os
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parent.parent
APP = {"package", "install-15", "checks-26"}
JOBS = {"portable", "tools", "engine", "native"} | APP
SITE = set()  # The site job itself always runs.

# The first match counts. A folder ends in a slash. Rules for Sources and Python come from the code, below.
RULES = [
    ("website/", SITE), ("website-redirect/", SITE), ("wrangler.jsonc", SITE), ("docs/", SITE),
    ("README.md", SITE), ("CHANGELOG.md", SITE), ("AGENTS.md", SITE), ("LICENSE", SITE), (".gitignore", SITE),
    ("Scripts/website.py", SITE), ("Scripts/stories.py", SITE), ("Scripts/release_times.py", SITE), ("Scripts/link_previews.py", SITE),
    ("Scripts/limit_demo.zig", SITE),
    (".github/", JOBS), ("build.zig", JOBS), ("Package.swift", JOBS), ("Zig/", JOBS),
    ("Scripts/zig.sh", JOBS), ("Scripts/host.sh", JOBS), ("Scripts/package.sh", JOBS), ("Scripts/check-swift.sh", JOBS),
    ("Scripts/run_tests.py", JOBS), ("Scripts/ci_jobs.py", JOBS),
    ("Scripts/stack.py", APP | {"tools"}),
    ("Resources/", APP), ("Scripts/icon.swift", APP), ("Scripts/icon/", APP),
    ("Scripts/install.sh", {"package", "install-15"}),
    ("Scripts/synthetic_dng.py", {"tools", "native"}),
    # Run by hand, or read by the Python tests at most.
    *((f"Scripts/{name}", {"tools"}) for name in (
        "brush-timing.sh", "check-linux.sh", "check-response.sh", "profile-probe.cpp", "profile-probe.sh", "release.sh",
        "real_files.json", "reference_capture.lua", "samples.tsv", "screenshots.sh", "warp_probe.swift", "zr-probe.mm", "zr-probe.sh")),
]
# What each job builds from Package.swift. Everything a target depends on counts too.
PRODUCTS = {
    "native": ["Checks", "KernelBench"],
    "package": ["AppChecks", "FlowstateCLI", "RenderPairs", "Screenshots"],
    "install-15": ["AppChecks", "FlowstateCLI", "RenderPairs", "Screenshots"],
    "checks-26": ["AppChecks"],
}


@cache
def targets():
    """Each Swift target with the names of its dependencies."""
    found = {}
    for call in re.split(r"\.(?=\w*[tT]arget\()", (ROOT / "Package.swift").read_text())[1:]:
        name, rest = re.match(r'\w+\(name: "(\w+)"(.*)', call, re.S).groups()
        listed = re.search(r"dependencies: \[(.*?)\]", rest, re.S)
        found[name] = re.findall(r'"(\w+)"', listed[1]) if listed else []
    return found


def closure(names, needs):
    found, todo = set(), list(names)
    while todo:
        name = todo.pop()
        if name not in found:
            found.add(name)
            todo += needs(name)
    return found


def imports(name):
    """The files in Scripts that this one imports, or names as a script to run."""
    text = (ROOT / f"Scripts/{name}.py").read_text()
    found = set(re.findall(r"(\w+)\.py\b", text))
    for node in ast.walk(ast.parse(text)):
        if isinstance(node, ast.ImportFrom) and node.module:
            found |= set(node.module.split("."))
        if isinstance(node, (ast.Import, ast.ImportFrom)):
            found |= {part for alias in node.names for part in alias.name.split(".")}
    return {name for name in found if (ROOT / f"Scripts/{name}.py").exists()}


@cache
def app_tests():
    """The Python files behind the tests that run with the app."""
    workflow = (ROOT / ".github/workflows/checks.yml").read_text()
    return closure(re.search(r"SCREENSHOTS=.*run_tests\.py (.*)", workflow)[1].split(), imports)


def jobs_for(file):
    """The jobs that a change to this file can break, or None without a rule."""
    for path, jobs in RULES:
        if file == path or path.endswith("/") and file.startswith(path):
            return jobs
    if target := re.match(r"Sources/(\w+)/", file):
        packages = targets()
        if target[1] in packages:
            return {job for job, products in PRODUCTS.items() if target[1] in closure(products, lambda name: packages.get(name, []))}
    if script := re.fullmatch(r"Scripts/(\w+)\.py", file):
        return {"tools", "package", "install-15"} if script[1] in app_tests() else {"tools"}
    return None


def needed(files):
    """The jobs for these changes, each with the file that asks for it."""
    reasons = {}
    for file in files:
        jobs = jobs_for(file)
        for job in JOBS if jobs is None else jobs:
            reasons.setdefault(job, f"{file} changed" if jobs is not None else f"{file} has no rule")
    return reasons


def output(*command):
    return subprocess.run(command, cwd=ROOT, check=True, capture_output=True, text=True).stdout


def complete(run):
    """Whether every job ran in this run, and none was left out."""
    listed = json.loads(output("gh", "api", f"repos/{os.environ['GITHUB_REPOSITORY']}/actions/runs/{run}/jobs?per_page=100"))["jobs"]
    return JOBS <= {re.sub(r" \(.*", "", job["name"]) for job in listed if job["conclusion"] == "success"}


def choose(tag):
    """The jobs to run with their reasons, and the commit that covers the others."""
    runs = json.loads(output("gh", "api", f"repos/{os.environ['GITHUB_REPOSITORY']}/actions/workflows/checks.yml/runs"
                             "?event=push&status=success&per_page=50"))["workflow_runs"]
    best, base = dict.fromkeys(JOBS, "a tag needs one run of everything" if tag else "no earlier success to compare with"), None
    for run in runs:
        commit = run["head_sha"]
        if subprocess.run(["git", "cat-file", "-e", commit + "^{commit}"], cwd=ROOT, capture_output=True).returncode:
            continue  # Its branch is gone.
        # Without rename detection a moved file counts at both its paths.
        reasons = needed(output("git", "diff", "--name-only", "--no-renames", "-z", commit, "HEAD").split("\0")[:-1])
        if tag:
            if reasons or not complete(run["id"]):
                continue
            return dict.fromkeys(APP, "check and save the tag’s Metal library"), commit
        if base is None or len(reasons) < len(best):
            best, base = reasons, commit
        if not best:
            break
    return best, base


def main():
    jobs, base = choose(os.environ["GITHUB_REF"].startswith("refs/tags/"))
    lines = [f"- **{job}** runs: {jobs[job]}" if job in jobs else f"- {job} skipped: nothing it tests changed since {base[:8]}, which passed"
             for job in sorted(JOBS)]
    print(*lines, sep="\n")
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
        print(*lines, sep="\n", file=summary)
    with open(os.environ["GITHUB_OUTPUT"], "a") as result:
        print(f"jobs={json.dumps(sorted(jobs))}", file=result)


if __name__ == "__main__":
    main()
