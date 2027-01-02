import json
import re
import subprocess
import unittest
from unittest.mock import patch

if __package__:
    from . import ci_jobs
else:
    import ci_jobs

APP, JOBS, ROOT, SITE, jobs_for, needed = ci_jobs.APP, ci_jobs.JOBS, ci_jobs.ROOT, ci_jobs.SITE, ci_jobs.jobs_for, ci_jobs.needed


class CIJobTests(unittest.TestCase):
    def test_every_file_has_a_rule(self):
        files = subprocess.check_output(["git", "ls-files"], cwd=ROOT, text=True).splitlines()
        rules = {file: jobs_for(file) for file in files}
        self.assertEqual([file for file, jobs in rules.items() if jobs is None], [], "Add these to RULES in Scripts/ci_jobs.py")
        # The checks of the app need the job that builds it. Left out, it would take them along without a failure.
        self.assertEqual([file for file, jobs in rules.items() if jobs & APP and "package" not in jobs], [])

    def test_a_rule_that_names_nothing_is_stale(self):
        self.assertEqual([path for path, _ in ci_jobs.RULES if not (ROOT / path).exists()], [])

    def test_the_jobs_are_those_of_the_workflow(self):
        workflow = (ROOT / ".github/workflows/checks.yml").read_text()
        asked = re.findall(r"contains\(fromJSON\(needs\.site\.outputs\.jobs\), '([\w-]+)'\)", workflow)
        self.assertEqual(sorted(asked), sorted(JOBS))

    def test_each_job_covers_the_scripts_and_targets_it_names(self):
        workflow = (ROOT / ".github/workflows/checks.yml").read_text()
        host = (ROOT / "Scripts/host.sh").read_text()
        blocks = dict(re.findall(r"^  ([\w-]+):\n((?:    .*\n|\n)+)", workflow.split("\njobs:\n")[1], re.M))
        for job in JOBS:
            for script in re.findall(r"Scripts/[\w./-]+", blocks[job]):
                self.assertIn(job, jobs_for(script), f"{job} runs {script}")
        for script in ("build.zig", "Scripts/host.sh", "Scripts/zig.sh", "Scripts/package.sh"):
            for name in re.findall(r"(?:Scripts|Resources)/[\w-]+\.\w+", (ROOT / script).read_text()):
                self.assertLessEqual(APP, jobs_for(name), f"{script} uses {name}")
        for products, jobs in (("KernelBench|Checks", {"native"}), ("FlowstateCLI|RenderPairs|Screenshots", {"package", "install-15"}), ("FlowstateMac", APP)):
            for product in products.split("|"):
                self.assertIn(product, host + (ROOT / "build.zig").read_text())
                self.assertLessEqual(jobs, jobs_for(f"Sources/{product.removesuffix('Mac')}/New.swift"))

    def test_changes_run_what_they_can_break(self):
        for files, jobs in [
            (["website/index.html", "docs/zig.md", "CHANGELOG.md"], SITE),
            (["Sources/Flowstate/App.swift"], APP),
            (["Sources/AppChecks/WorkspaceChecks.swift"], APP),
            (["Sources/Checks/CropChecks.swift"], {"native"}),
            (["Sources/Grain/Export.swift"], APP | {"native"}),
            (["Sources/WindowBench/WindowBench.swift"], set()),
            (["Zig/crop.zig"], JOBS),
            (["Package.swift"], JOBS),
            (["Scripts/tone_order.py"], {"tools"}),
            (["Scripts/test_app_score.py"], {"tools", "package", "install-15"}),
            (["docs/a.md", "Scripts/tone_order.py", "Resources/wordmark.svg"], APP | {"tools"}),
        ]:
            with self.subTest(files):
                self.assertEqual(set(needed(files)), jobs)

    def test_a_file_without_a_rule_runs_everything(self):
        for file in ("Scripts/new.sh", "Sources/New/New.swift", "new.txt", "websites/a", "docs.zig"):
            self.assertEqual(set(needed([file])), JOBS, file)

    def choose(self, runs, changes, tag=False, complete=()):
        def output(*command):
            if command[0] == "git":
                return "".join(file + "\0" for file in changes[command[-2]])
            if "/jobs" in command[-1]:
                run = int(re.search(r"runs/(\d+)/", command[-1])[1])
                return json.dumps({"jobs": [{"name": job, "conclusion": "success" if run in complete else "skipped"} for job in JOBS]})
            return json.dumps({"workflow_runs": [{"head_sha": commit, "id": run} for run, commit in enumerate(runs)]})
        with patch.object(ci_jobs, "output", output), patch.object(ci_jobs.subprocess, "run") as found, \
                patch.dict("os.environ", GITHUB_REPOSITORY="a/b"):
            found.side_effect = lambda command, **_: subprocess.CompletedProcess(command, command[-1].startswith("gone"))
            jobs, base = ci_jobs.choose(tag)
            return set(jobs), base

    def test_the_closest_success_decides(self):
        changes = {"far": ["Zig/crop.zig", "docs/a.md"], "near": ["Sources/Checks/CropChecks.swift"]}
        self.assertEqual(self.choose(["far", "near"], changes), ({"native"}, "near"))
        self.assertEqual(self.choose(["gone", "near"], changes), ({"native"}, "near"))
        self.assertEqual(self.choose([], changes), (JOBS, None))

    def test_a_tag_needs_a_run_with_every_job(self):
        changes = {"same": [], "docs": ["docs/a.md"], "code": ["Zig/crop.zig"]}
        self.assertEqual(self.choose(["same"], changes, tag=True), (JOBS, None))
        self.assertEqual(self.choose(["same", "docs"], changes, tag=True, complete=[1]), (APP, "docs"))
        self.assertEqual(self.choose(["code"], changes, tag=True, complete=[0]), (JOBS, None))


if __name__ == "__main__":
    unittest.main()
