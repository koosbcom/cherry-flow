"""Tests scripts/make-test-link-sample.sh, which copies samples/test-link-app into a new local git repo.

Run from this folder: python3 -m unittest -v make_sample_test
These live in the kit, not in the sample, so they never run (or skip) inside a copy, and they fail when the
script is missing.
"""

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
APP = REPO / "samples" / "test-link-app"
MAKE_SAMPLE = REPO / "scripts" / "make-test-link-sample.sh"


class MakeSampleScriptTests(unittest.TestCase):
    def test_the_script_exists_and_is_executable(self):
        self.assertTrue(MAKE_SAMPLE.is_file())
        self.assertTrue(os.access(MAKE_SAMPLE, os.X_OK))

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_SYSTEM=os.devnull,
                        GIT_CONFIG_NOSYSTEM="1", HOME=str(self.tmp))
        for key in ("GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL", "GIT_DIR",
                    "GIT_WORK_TREE", "GIT_INDEX_FILE"):
            self.env.pop(key, None)

    def run_script(self, *args):
        return subprocess.run(["bash", str(MAKE_SAMPLE), *args], capture_output=True, text=True, env=self.env,
                              timeout=60)

    def git(self, folder, *args):
        return subprocess.run(["git", "-C", str(folder), *args], capture_output=True, text=True, env=self.env,
                              check=True).stdout

    def test_makes_a_repo_with_one_commit_a_clean_status_and_no_remote(self):
        target = self.tmp / "nested" / "horta"
        result = self.run_script(str(target))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.git(target, "rev-list", "--count", "HEAD").strip(), "1")
        self.assertEqual(self.git(target, "status", "--porcelain"), "")
        self.assertEqual(self.git(target, "remote").strip(), "")
        files = set(self.git(target, "ls-files").split())
        for path in ("cherry-preview.json", "infra/template.json", "infra/template_test.py", "service/Dockerfile",
                     "web/handler.py", "worker/handler.py", "fake-payments/handler.py", "seed/data.json"):
            self.assertIn(path, files)
        self.assertFalse(any("__pycache__" in f or f.endswith(".pyc") for f in files))
        self.assertEqual((target / "infra" / "template.json").read_bytes(), (APP / "infra" / "template.json").read_bytes())

    def test_the_copy_runs_its_own_template_tests(self):
        target = self.tmp / "horta"
        self.assertEqual(self.run_script(str(target)).returncode, 0)
        result = subprocess.run(["python3", "-m", "unittest", "template_test"], cwd=target / "infra",
                                capture_output=True, text=True, env=dict(self.env, PYTHONDONTWRITEBYTECODE="1"),
                                timeout=120)
        self.assertEqual(result.returncode, 0, result.stderr[-2000:])

    def test_refuses_a_folder_that_is_not_empty_and_leaves_it_alone(self):
        target = self.tmp / "horta"
        target.mkdir()
        (target / "mine.txt").write_text("keep", encoding="utf-8")
        result = self.run_script(str(target))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not empty", result.stderr)
        self.assertEqual(sorted(p.name for p in target.iterdir()), ["mine.txt"])

    def test_an_empty_existing_folder_is_used(self):
        target = self.tmp / "horta"
        target.mkdir()
        self.assertEqual(self.run_script(str(target)).returncode, 0)
        self.assertEqual(self.git(target, "rev-list", "--count", "HEAD").strip(), "1")

    def test_needs_exactly_one_folder(self):
        for args in ((), ("a", "b")):
            result = self.run_script(*[str(self.tmp / a) for a in args])
            self.assertEqual(result.returncode, 2, args)
            self.assertIn("usage", result.stderr)
        self.assertEqual(list(self.tmp.iterdir()), [])

    def test_a_failed_commit_removes_the_folder_it_made(self):
        target = self.tmp / "horta"
        fake_bin = self.tmp / "bin"
        fake_bin.mkdir()
        real_git = shutil.which("git")
        fake = fake_bin / "git"
        fake.write_text(f'#!/bin/sh\nfor a in "$@"; do [ "$a" = commit ] && exit 1; done\nexec "{real_git}" "$@"\n',
                        encoding="utf-8")
        fake.chmod(0o755)
        self.env["PATH"] = f"{fake_bin}{os.pathsep}{self.env['PATH']}"
        result = self.run_script(str(target))
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(target.exists())

    def test_a_failed_commit_in_an_empty_existing_folder_empties_it_again(self):
        target = self.tmp / "horta"
        target.mkdir()
        fake_bin = self.tmp / "bin"
        fake_bin.mkdir()
        real_git = shutil.which("git")
        fake = fake_bin / "git"
        fake.write_text(f'#!/bin/sh\nfor a in "$@"; do [ "$a" = commit ] && exit 1; done\nexec "{real_git}" "$@"\n',
                        encoding="utf-8")
        fake.chmod(0o755)
        self.env["PATH"] = f"{fake_bin}{os.pathsep}{self.env['PATH']}"
        self.assertNotEqual(self.run_script(str(target)).returncode, 0)
        self.assertTrue(target.is_dir())
        self.assertEqual(list(target.iterdir()), [])

    def fake_repo(self):
        """A throwaway repo with the script and a tiny committed sample, so tests can commit odd files to it."""
        repo = self.tmp / "repo"
        (repo / "scripts").mkdir(parents=True)
        shutil.copy2(MAKE_SAMPLE, repo / "scripts" / MAKE_SAMPLE.name)
        app = repo / "samples" / "test-link-app"
        app.mkdir(parents=True)
        (app / "cherry-preview.json").write_text('{"version": 1}\n', encoding="utf-8")
        (app / "a.txt").write_text("sample\n", encoding="utf-8")
        ident = ["-c", "user.name=t", "-c", "user.email=t@example.invalid"]
        subprocess.run(["git", "init", "-q", str(repo)], check=True, env=self.env)
        subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True, env=self.env)
        subprocess.run(["git", "-C", str(repo), *ident, "commit", "-qm", "base"], check=True, env=self.env)
        return repo, app, ident

    def run_fake(self, repo, target):
        return subprocess.run(["bash", str(repo / "scripts" / MAKE_SAMPLE.name), str(target)], capture_output=True,
                              text=True, env=self.env, timeout=60)

    def test_untracked_files_are_not_copied(self):
        repo, app, _ = self.fake_repo()
        (app / "scratch.txt").write_text("not committed\n", encoding="utf-8")
        target = self.tmp / "horta"
        result = self.run_fake(repo, target)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(sorted(self.git(target, "ls-files").split()), [".gitignore", "a.txt", "cherry-preview.json"])

    def test_an_untracked_symlink_to_a_file_outside_the_app_is_not_copied(self):
        repo, app, _ = self.fake_repo()
        outside = self.tmp / "outside.txt"
        outside.write_text("invented secret-looking fixture\n", encoding="utf-8")
        (app / "link.txt").symlink_to(outside)
        target = self.tmp / "horta"
        self.assertEqual(self.run_fake(repo, target).returncode, 0)
        self.assertFalse((target / "link.txt").exists())
        self.assertNotIn("fixture", "".join(p.read_text(encoding="utf-8") for p in target.rglob("*")
                                             if p.is_file() and ".git" not in p.parts))

    def test_a_tracked_symlink_is_refused_and_nothing_is_left_behind(self):
        repo, app, ident = self.fake_repo()
        outside = self.tmp / "outside.txt"
        outside.write_text("invented fixture\n", encoding="utf-8")
        (app / "link.txt").symlink_to(outside)
        subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True, env=self.env)
        subprocess.run(["git", "-C", str(repo), *ident, "commit", "-qm", "link"], check=True, env=self.env)
        target = self.tmp / "horta"
        result = self.run_fake(repo, target)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("symlink", result.stderr)
        self.assertFalse(target.exists())

    def test_a_tracked_file_replaced_by_a_symlink_in_the_work_tree_is_refused(self):
        repo, app, _ = self.fake_repo()
        outside = self.tmp / "outside.txt"
        outside.write_text("invented fixture\n", encoding="utf-8")
        (app / "a.txt").unlink()
        (app / "a.txt").symlink_to(outside)
        target = self.tmp / "horta"
        result = self.run_fake(repo, target)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("symlink", result.stderr)
        self.assertFalse(target.exists())


    def commit_all(self, repo, ident, message):
        subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True, env=self.env)
        subprocess.run(["git", "-C", str(repo), *ident, "commit", "-qm", message], check=True, env=self.env)

    def outside_folder(self):
        outside = self.tmp / "outside"
        outside.mkdir()
        (outside / "b.txt").write_text("invented fixture from outside\n", encoding="utf-8")
        (outside / "a.txt").write_text("invented fixture from outside\n", encoding="utf-8")
        (outside / "cherry-preview.json").write_text('{"version": 1}\n', encoding="utf-8")
        return outside

    def assert_no_fixture(self, target):
        if not target.exists():
            return
        for path in target.rglob("*"):
            if path.is_file() and ".git" not in path.relative_to(target).parts:
                self.assertNotIn("fixture", path.read_text(encoding="utf-8", errors="replace"), path)

    def test_a_tracked_folder_replaced_by_a_symlink_is_refused(self):
        repo, app, ident = self.fake_repo()
        (app / "sub").mkdir()
        (app / "sub" / "b.txt").write_text("sample\n", encoding="utf-8")
        self.commit_all(repo, ident, "sub")
        shutil.rmtree(app / "sub")
        (app / "sub").symlink_to(self.outside_folder(), target_is_directory=True)
        target = self.tmp / "horta"
        result = self.run_fake(repo, target)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("symlink", result.stderr)
        self.assertFalse(target.exists())

    def test_an_app_folder_that_is_a_symlink_is_refused(self):
        repo, app, _ = self.fake_repo()
        shutil.rmtree(app)
        app.symlink_to(self.outside_folder(), target_is_directory=True)
        target = self.tmp / "horta"
        result = self.run_fake(repo, target)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("symlink", result.stderr)
        self.assertFalse(target.exists())

    def test_a_samples_folder_that_is_a_symlink_is_refused(self):
        repo, app, _ = self.fake_repo()
        elsewhere = self.tmp / "elsewhere"
        shutil.move(str(repo / "samples"), elsewhere)
        (elsewhere / "test-link-app" / "a.txt").write_text("invented fixture from outside\n", encoding="utf-8")
        (repo / "samples").symlink_to(elsewhere, target_is_directory=True)
        target = self.tmp / "horta"
        result = self.run_fake(repo, target)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("symlink", result.stderr)
        self.assertFalse(target.exists())

    def test_copies_the_tracked_content_not_an_unstaged_edit(self):
        repo, app, _ = self.fake_repo()
        (app / "a.txt").write_text("invented fixture written after the commit\n", encoding="utf-8")
        target = self.tmp / "horta"
        result = self.run_fake(repo, target)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((target / "a.txt").read_text(encoding="utf-8"), "sample\n")
        self.assert_no_fixture(target)

    def test_a_tracked_file_missing_from_the_work_tree_is_still_copied(self):
        repo, app, _ = self.fake_repo()
        (app / "a.txt").unlink()
        target = self.tmp / "horta"
        result = self.run_fake(repo, target)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((target / "a.txt").read_text(encoding="utf-8"), "sample\n")

    def test_the_executable_bit_is_kept(self):
        repo, app, ident = self.fake_repo()
        (app / "run.sh").write_text("#!/bin/sh\necho hi\n", encoding="utf-8")
        (app / "run.sh").chmod(0o755)
        self.commit_all(repo, ident, "exec")
        target = self.tmp / "horta"
        self.assertEqual(self.run_fake(repo, target).returncode, 0)
        self.assertTrue(os.access(target / "run.sh", os.X_OK))
        self.assertFalse(os.access(target / "a.txt", os.X_OK))


    def conflict(self, repo, path):
        """Puts path in the index at stages 1, 2 and 3 only, as an unresolved merge leaves it."""
        shas = []
        for text in ("base", "ours", "theirs"):
            shas.append(subprocess.run(["git", "-C", str(repo), "hash-object", "-w", "--stdin"], input=text + "\n",
                                       capture_output=True, text=True, check=True, env=self.env).stdout.strip())
        info = f"0 {'0' * 40}\t{path}\n" + "".join(f"100644 {sha} {stage}\t{path}\n"
                                                        for stage, sha in enumerate(shas, start=1))
        subprocess.run(["git", "-C", str(repo), "update-index", "--index-info"], input=info, text=True, check=True,
                       env=self.env)
        stages = subprocess.run(["git", "-C", str(repo), "ls-files", "-s", "--", path], capture_output=True,
                                text=True, check=True, env=self.env).stdout
        self.assertEqual(sorted(line.split()[2] for line in stages.splitlines()), ["1", "2", "3"])

    def test_a_conflicted_manifest_is_refused_before_any_folder_is_made(self):
        repo, _, _ = self.fake_repo()
        self.conflict(repo, "samples/test-link-app/cherry-preview.json")
        target = self.tmp / "horta"
        result = self.run_fake(repo, target)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("samples/test-link-app/cherry-preview.json", result.stderr)
        self.assertIn("conflict", result.stderr)
        self.assertFalse(target.exists())

    def test_a_conflicted_file_leaves_an_empty_existing_folder_empty(self):
        repo, _, _ = self.fake_repo()
        self.conflict(repo, "samples/test-link-app/a.txt")
        target = self.tmp / "horta"
        target.mkdir()
        result = self.run_fake(repo, target)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("samples/test-link-app/a.txt", result.stderr)
        self.assertEqual(list(target.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
