"""Prepare disposable staging56 source inputs. Does not execute Hub or run tests."""
from contextlib import contextmanager
from pathlib import Path
import shutil
import tempfile

CANDIDATE_MODULES = (
    "hub.py", "collaboration_policy.py", "collaboration_store.py",
    "collaboration_task_adapter.py", "room_team.py",
)

def copy_candidate_modules(source, destination):
    source = Path(source)
    destination = Path(destination)
    sources = [source / name for name in CANDIDATE_MODULES]
    if any(path.is_symlink() or not path.is_file() for path in sources):
        raise ValueError("current Hub source or companion file is missing")
    for path in sources:
        shutil.copyfile(path, destination / path.name)

@contextmanager
def stage_inputs(repo):
    repo = Path(repo).resolve(strict=True)
    fixtures = repo / "tests" / "hub-staging56"
    old = fixtures / "hub_prod_baseline.py"
    if old.is_symlink() or not old.is_file():
        raise ValueError("historical migration input is missing")
    with tempfile.TemporaryDirectory(prefix="pack-staging56-candidate-") as directory:
        work = Path(directory)
        for path in fixtures.iterdir():
            if path.suffix not in {".py", ".mjs", ".sh"} or path.name == "hub.py":
                continue
            if path.is_symlink() or not path.is_file():
                raise ValueError(f"fixture must be a regular file: {path.name}")
            shutil.copyfile(path, work / path.name)
        copy_candidate_modules(repo / "hub", work)
        yield work


if __name__ == "__main__":
    import os
    import subprocess

    repo = Path(__file__).resolve().parents[2]
    with stage_inputs(repo) as work:
        (work / ".pack-staging56-scratch").touch(mode=0o600, exist_ok=False)
        raise SystemExit(subprocess.call(
            ["bash", "run_tests.sh", "--staged-worker"], cwd=work,
            env=dict(os.environ, PACK_STAGING56_WORK=str(work.resolve())),
        ))
