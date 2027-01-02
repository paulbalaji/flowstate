"""Run the Python test files in parallel processes: run_tests.py [test_name ...]"""
from concurrent.futures import ProcessPoolExecutor, as_completed
import io
import os
from pathlib import Path
import sys
import time
import unittest


def run(name):
    start, stream = time.monotonic(), io.StringIO()
    try:
        result = unittest.TextTestRunner(stream, verbosity=2).run(unittest.defaultTestLoader.loadTestsFromName(name))
    except SystemExit as error:  # Left alone, a file that exits on import would end the whole run, even with success.
        return False, 0, 0, time.monotonic() - start, f"{stream.getvalue()}SystemExit: {error.code}\n"
    # A file that runs and skips nothing has lost its tests.
    passed = result.wasSuccessful() and bool(result.testsRun or result.skipped)
    return passed, result.testsRun, len(result.skipped), time.monotonic() - start, stream.getvalue()


def main():
    names = sys.argv[1:] or sorted(path.stem for path in Path(__file__).parent.glob("test_*.py"))
    if sys.platform == "darwin" and any(name in names for name in ("test_reference_render", "test_app_tools", "test_iphone_import")):
        build = Path(__file__).resolve().parents[1] / ".build"
        for key, tool in (("RENDER_PAIRS", "RenderPairs"), ("SCREENSHOTS", "Screenshots"), ("FLOWSTATE_CLI", "bin/flowstate")):
            if key == "SCREENSHOTS" and "test_app_tools" not in names:
                continue
            if key == "FLOWSTATE_CLI" and not {"test_app_tools", "test_reference_render"}.intersection(names):
                continue
            path = os.environ.setdefault(key, str(build / tool))
            if not Path(path).is_file() or not os.access(path, os.X_OK):
                sys.exit(f"Missing {key} executable at {path}. Run Scripts/zig.sh tools first.")
    failed, tests, skipped = [], 0, 0
    with ProcessPoolExecutor(os.cpu_count()) as pool:
        jobs = {pool.submit(run, name): name for name in names}
        for job in as_completed(jobs):
            try:
                passed, count, skips, seconds, output = job.result()
            except Exception as error:  # A crashed kernel ends its process and breaks the pool.
                passed, count, skips, seconds, output = False, 0, 0, 0, f"{type(error).__name__}: {error}\n"
            print(f"{output}{jobs[job]}: {seconds:.1f} s\n", flush=True)
            tests, skipped = tests + count, skipped + skips
            if not passed:
                failed.append(jobs[job])
    print(f"Ran {tests} tests from {len(names)} files, {skipped} skipped")
    if failed or not names:
        sys.exit(f"FAILED: {', '.join(sorted(failed)) or 'no test files'}")


if __name__ == "__main__":
    main()
