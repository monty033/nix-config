#!/usr/bin/env python3
"""Unit tests for the nix-pr repository workflow helpers."""

from __future__ import annotations

import hashlib
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock


SCRIPT_DIR = Path(__file__).resolve().parents[1] / "scripts"
sys.path.insert(0, str(SCRIPT_DIR))

from nix_pr import (  # noqa: E402
    CommandError,
    NixPrError,
    Repository,
    _rendered_config_paths,
    _requires_second_review,
    _run_nix_validation,
    _run_rendered_config_validation,
    _run_subprocess,
    _second_review_check,
    content_fingerprint,
    fork_owner,
    frigate_image,
    is_substantive_change,
    load_receipt,
    missing_required_sections,
    parse_fork_remote,
    receipt_path,
    render_config_placeholders,
    validate_commit_message,
    verify_remote_layout,
    write_receipt,
)


class TemporaryGitRepository:
    def __init__(self) -> None:
        self.directory = tempfile.TemporaryDirectory()
        self.path = Path(self.directory.name)
        self.git("init", "-q")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "user.name", "Test User")
        (self.path / "README.md").write_text("base\n", encoding="utf-8")
        self.git("add", "README.md")
        self.git("commit", "-q", "-m", "Create base")

    def git(self, *args: str) -> str:
        result = subprocess.run(
            ["git", *args],
            cwd=self.path,
            check=True,
            text=True,
            capture_output=True,
        )
        return result.stdout.strip()

    def close(self) -> None:
        self.directory.cleanup()


class CommitMessageTests(unittest.TestCase):
    def test_accepts_contextual_imperative_message(self) -> None:
        message = (
            "Add guarded Nix PR workflow\n\n"
            "Keep repository validation and PR creation repeatable so stale bases and "
            "unreviewed changes cannot reach Forgejo.\n\n"
            "Validation:\n"
            "- unittest suite passes\n"
            "- documentation smoke test passes\n"
        )
        self.assertEqual(validate_commit_message(message), [])

    def test_rejects_trailing_period(self) -> None:
        errors = validate_commit_message("Add a workflow.\n\nExplain why it exists.\n")
        self.assertIn("subject must not end with punctuation", errors)

    def test_rejects_missing_body(self) -> None:
        errors = validate_commit_message("Add a workflow\n")
        self.assertIn("non-trivial commits require a body", errors)

    def test_rejects_forbidden_attribution(self) -> None:
        errors = validate_commit_message(
            "Add a workflow\n\nWhy it exists\n\nCo-Authored-By: Claude\n"
        )
        self.assertIn("message must not contain forbidden attribution", errors)
        self.assertIn("message must not mention Claude", errors)

    def test_rejects_obvious_past_tense_subject(self) -> None:
        errors = validate_commit_message("Added a workflow\n\nExplain why it exists\n")
        self.assertIn("subject should use imperative mood", errors)


class SubstantiveMessageTests(unittest.TestCase):
    def test_accepts_historical_markdown_format(self) -> None:
        message = (
            "calendars: publish private TaskNotes iCalendar feed\n\n"
            "## Summary\n\n"
            "Add validated TaskNotes publication through Tailscale SSH with atomic "
            "Bifrost-side feed replacement and Hermes path/timer triggers.\n\n"
            "## Why this matters\n\n"
            "The shared calendar needs a stable authenticated publication path without "
            "exposing the vault.\n\n"
            "## Verification\n\n"
            "- `scripts/nix-pr check` passed\n"
            "- Full affected-host build passed\n"
            "- The generated service configuration was inspected after evaluation\n"
        )
        errors = validate_commit_message(
            message,
            changed_files=["hosts/bifrost/configuration.nix"],
            diff_text="+" * 200,
        )
        self.assertEqual(errors, [])

    def test_rejects_missing_markdown_sections(self) -> None:
        message = (
            "calendars: publish private TaskNotes iCalendar feed\n\n"
            "Add validated TaskNotes publication through Tailscale SSH.\n"
        )
        errors = validate_commit_message(
            message,
            changed_files=["hosts/bifrost/configuration.nix"],
            diff_text="+" * 200,
        )
        self.assertIn("## Summary", "\n".join(errors))
        self.assertIn("## Verification", "\n".join(errors))

    def test_rejects_short_substantive_body(self) -> None:
        message = (
            "calendars: publish private TaskNotes iCalendar feed\n\n"
            "## Summary\n\n"
            "Add the publisher.\n\n"
            "## Verification\n\n"
            "- Parse passed\n"
        )
        errors = validate_commit_message(
            message,
            changed_files=["hosts/bifrost/configuration.nix"],
            diff_text="+" * 200,
        )
        self.assertIn("at least 350 body characters", "\n".join(errors))

    def test_small_documentation_change_still_requires_format(self) -> None:
        message = "docs: clarify PR workflow\n\nDocument the complete guarded PR workflow.\n"
        errors = validate_commit_message(
            message,
            changed_files=["README.md"],
            diff_text="+ one line\n",
        )
        self.assertIn("## Summary", "\n".join(errors))
        self.assertIn("## Verification", "\n".join(errors))

    def test_large_markdown_change_requires_historical_detail(self) -> None:
        message = (
            "docs: overhaul contributor guide\n\n"
            "## Summary\n\n"
            "Rewrite the guide.\n\n"
            "## Verification\n\n"
            "- Read the file\n"
        )
        errors = validate_commit_message(
            message,
            changed_files=["README.md"],
            diff_text="\n".join("+ line" for _ in range(50)),
        )
        self.assertIn("at least 350 body characters", "\n".join(errors))

    def test_missing_sections_helper_reports_empty_and_missing(self) -> None:
        empty = "## Summary\n\n## Verification\n\n"
        self.assertEqual(missing_required_sections(empty), ["Summary", "Verification"])
        full = "## Summary\n\nA summary\n\n## Verification\n\n- Check passed\n"
        self.assertEqual(missing_required_sections(full), [])

    def test_is_substantive_change_classifies_correctly(self) -> None:
        self.assertTrue(is_substantive_change(["hosts/bifrost/configuration.nix"], ""))
        self.assertFalse(is_substantive_change(["README.md"], "+ a\n"))
        self.assertTrue(is_substantive_change(["README.md"], "\n".join("+" for _ in range(30))))


class RepositoryStateTests(unittest.TestCase):
    def setUp(self) -> None:
        self.repo_fixture = TemporaryGitRepository()
        self.repo = Repository(self.repo_fixture.path)

    def tearDown(self) -> None:
        self.repo_fixture.close()

    def test_content_fingerprint_changes_with_file_content(self) -> None:
        base = self.repo.git("rev-parse", "HEAD").strip()
        before = content_fingerprint(self.repo, base)
        (self.repo_fixture.path / "README.md").write_text("changed\n", encoding="utf-8")
        after = content_fingerprint(self.repo, base)
        self.assertNotEqual(before, after)

    def test_content_fingerprint_includes_untracked_files(self) -> None:
        base = self.repo.git("rev-parse", "HEAD").strip()
        before = content_fingerprint(self.repo, base)
        (self.repo_fixture.path / "new.md").write_text("new\n", encoding="utf-8")
        after = content_fingerprint(self.repo, base)
        self.assertNotEqual(before, after)

    def test_receipt_round_trip_uses_explicit_state_directory(self) -> None:
        state = self.repo_fixture.path / "state"
        receipt = {
            "base_sha": "base",
            "content_fingerprint": "digest",
            "changed_files": ["README.md"],
        }
        path = write_receipt(self.repo, receipt, state)
        self.assertEqual(path, receipt_path(self.repo, state))
        self.assertEqual(load_receipt(self.repo, state), receipt)
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)

    def test_repository_reports_staged_and_unstaged_files_separately(self) -> None:
        (self.repo_fixture.path / "README.md").write_text("staged\n", encoding="utf-8")
        self.repo.git("add", "README.md")
        (self.repo_fixture.path / "README.md").write_text("unstaged\n", encoding="utf-8")
        (self.repo_fixture.path / "new.md").write_text("new\n", encoding="utf-8")
        self.assertEqual(self.repo.staged_files(), ["README.md"])
        self.assertEqual(self.repo.unstaged_files(), ["README.md"])
        self.assertIn("new.md", self.repo.changed_files(self.repo.git("rev-parse", "HEAD").strip()))


class ForkRemoteTests(unittest.TestCase):
    """The fork owner comes from the remote URL, so an account rename needs no edit."""

    def setUp(self) -> None:
        self.repo_fixture = TemporaryGitRepository()
        self.repo = Repository(self.repo_fixture.path)
        self.repo_fixture.git(
            "remote", "add", "origin", "https://git.montycasa.net/patrick/nix-config.git"
        )

    def tearDown(self) -> None:
        self.repo_fixture.close()

    def test_parses_https_clone_url(self) -> None:
        self.assertEqual(
            parse_fork_remote("https://git.montycasa.net/bernie/nix-config.git"),
            ("bernie", "nix-config"),
        )

    def test_parses_ssh_clone_url(self) -> None:
        self.assertEqual(
            parse_fork_remote("ssh://forgejo@git.montycasa.net:443/bernie/nix-config.git"),
            ("bernie", "nix-config"),
        )

    def test_rejects_foreign_hosts(self) -> None:
        for url in (
            "https://github.com/bernie/nix-config.git",
            "https://git.montycasa.net.evil.example/bernie/nix-config.git",
            "https://evil.example/git.montycasa.net/bernie/nix-config.git",
            "https://token@evil.example/bernie/nix-config.git",
        ):
            with self.subTest(url=url):
                self.assertIsNone(parse_fork_remote(url))

    def test_accepts_case_variants_and_bare_repo_names(self) -> None:
        for url in (
            "https://git.montycasa.net/bernie/nix-config",
            "https://git.montycasa.net/bernie/nix-config/",
            "https://user@git.montycasa.net/bernie/nix-config.git",
        ):
            with self.subTest(url=url):
                self.assertEqual(parse_fork_remote(url), ("bernie", "nix-config"))

    def test_host_case_is_folded_but_owner_case_is_kept(self) -> None:
        self.assertEqual(
            parse_fork_remote("https://GIT.MONTYCASA.NET/Bernie/nix-config.git"),
            ("Bernie", "nix-config"),
        )

    def test_fork_owner_tracks_the_remote_url(self) -> None:
        self.repo_fixture.git(
            "remote", "add", "fork", "https://git.montycasa.net/legacy-account/nix-config.git"
        )
        self.assertEqual(fork_owner(self.repo), "legacy-account")
        self.repo_fixture.git(
            "remote", "set-url", "fork", "https://git.montycasa.net/bernie/nix-config.git"
        )
        self.assertEqual(fork_owner(self.repo), "bernie")

    def test_accepts_a_fork_under_any_owner(self) -> None:
        self.repo_fixture.git(
            "remote", "add", "fork", "https://git.montycasa.net/bernie/nix-config.git"
        )
        verify_remote_layout(self.repo)

    def test_rejects_the_canonical_repository_as_fork(self) -> None:
        self.repo_fixture.git(
            "remote", "add", "fork", "https://git.montycasa.net/patrick/nix-config.git"
        )
        with self.assertRaises(NixPrError):
            verify_remote_layout(self.repo)

    def test_rejects_a_fork_of_a_different_repository(self) -> None:
        self.repo_fixture.git(
            "remote", "add", "fork", "https://git.montycasa.net/bernie/hermes-library.git"
        )
        with self.assertRaises(NixPrError):
            verify_remote_layout(self.repo)


class RenderedConfigGateTests(unittest.TestCase):
    """The gate that stops template changes from reaching a host unvalidated."""

    def setUp(self) -> None:
        self.repo_fixture = TemporaryGitRepository()
        self.repo = Repository(self.repo_fixture.path)

    def tearDown(self) -> None:
        self.repo_fixture.close()

    def test_classifies_rendered_deployment_configs(self) -> None:
        changed = [
            "hosts/nxc/frigate/frigate-config.yml",
            "hosts/frigate/config.yml",
            "hosts/frigate/other/config.yaml",
            "hosts/nxc/frigate/configuration.nix",
            "hosts/frigate/README.md",
            "README.md",
        ]
        self.assertEqual(
            _rendered_config_paths(changed),
            [
                "hosts/nxc/frigate/frigate-config.yml",
                "hosts/frigate/config.yml",
                "hosts/frigate/other/config.yaml",
            ],
        )

    def test_deployment_config_requires_second_review(self) -> None:
        # A YAML-only change used to skip every Nix check and every review gate.
        self.assertTrue(_requires_second_review(["hosts/nxc/frigate/frigate-config.yml"]))
        self.assertTrue(_requires_second_review(["hosts/nxc/frigate/configuration.nix"]))
        self.assertFalse(_requires_second_review(["README.md"]))

    def test_second_review_required_for_config_only_change(self) -> None:
        with self.assertRaises(NixPrError):
            _second_review_check(["hosts/nxc/frigate/frigate-config.yml"], None)

    def test_second_review_digest_matches_file(self) -> None:
        review = Path(self.repo_fixture.path) / "review.md"
        review.write_text("VERDICT: APPROVE\n", encoding="utf-8")
        check = _second_review_check(["hosts/nxc/frigate/frigate-config.yml"], review)
        self.assertIsNotNone(check)
        assert check is not None
        self.assertEqual(check["status"], "passed")
        self.assertEqual(check["digest"], hashlib.sha256(review.read_bytes()).hexdigest())

    def test_no_review_check_for_unrelated_change(self) -> None:
        self.assertIsNone(_second_review_check(["README.md"], None))

    def test_placeholders_render_to_inert_values(self) -> None:
        rendered = render_config_placeholders(
            'password: "{FRIGATE_MQTT_PASSWORD}"\nurl: rtsp://u:{FRIGATE_CAMERA_PASSWORD}@h/s\n'
        )
        self.assertNotIn("{FRIGATE_", rendered)
        self.assertIn("dummy-frigate_mqtt_password", rendered)
        self.assertIn("dummy-frigate_camera_password", rendered)

    def test_frigate_image_is_read_from_the_host_configuration(self) -> None:
        host_dir = Path(self.repo_fixture.path) / "hosts" / "demo" / "frigate"
        host_dir.mkdir(parents=True)
        (host_dir / "configuration.nix").write_text(
            '      image = "ghcr.io/blakeblackshear/frigate:9.9.9";\n', encoding="utf-8"
        )
        (host_dir / "frigate-config.yml").write_text("version: 9.9-0\n", encoding="utf-8")
        self.assertEqual(
            frigate_image(self.repo, "hosts/demo/frigate/frigate-config.yml"),
            "ghcr.io/blakeblackshear/frigate:9.9.9",
        )

    def test_frigate_image_is_read_from_a_shared_module(self) -> None:
        """The service may live in a module imported by configuration.nix."""
        host_dir = Path(self.repo_fixture.path) / "hosts" / "demo" / "frigate"
        host_dir.mkdir(parents=True)
        (host_dir / "configuration.nix").write_text(
            "{\n  imports = [ ./frigate-service.nix ];\n}\n", encoding="utf-8"
        )
        (host_dir / "frigate-service.nix").write_text(
            '      image = "ghcr.io/blakeblackshear/frigate:9.9.9";\n', encoding="utf-8"
        )
        (host_dir / "frigate-config.yml").write_text("version: 9.9-0\n", encoding="utf-8")
        self.assertEqual(
            frigate_image(self.repo, "hosts/demo/frigate/frigate-config.yml"),
            "ghcr.io/blakeblackshear/frigate:9.9.9",
        )

    def test_conflicting_image_references_are_rejected(self) -> None:
        host_dir = Path(self.repo_fixture.path) / "hosts" / "demo" / "frigate"
        host_dir.mkdir(parents=True)
        (host_dir / "configuration.nix").write_text(
            '      image = "ghcr.io/blakeblackshear/frigate:9.9.9";\n', encoding="utf-8"
        )
        (host_dir / "frigate-service.nix").write_text(
            '      image = "ghcr.io/blakeblackshear/frigate:9.9.8";\n', encoding="utf-8"
        )
        (host_dir / "frigate-config.yml").write_text("version: 9.9-0\n", encoding="utf-8")
        with self.assertRaises(NixPrError):
            frigate_image(self.repo, "hosts/demo/frigate/frigate-config.yml")

    def test_missing_image_reference_is_reported(self) -> None:
        host_dir = Path(self.repo_fixture.path) / "hosts" / "demo" / "frigate"
        host_dir.mkdir(parents=True)
        (host_dir / "configuration.nix").write_text("{}", encoding="utf-8")
        (host_dir / "frigate-config.yml").write_text("version: 9.9-0\n", encoding="utf-8")
        with self.assertRaises(NixPrError):
            frigate_image(self.repo, "hosts/demo/frigate/frigate-config.yml")

    def test_image_reference_cannot_smuggle_a_shell_command(self) -> None:
        """The image is interpolated into a root shell command on the target host."""
        host_dir = Path(self.repo_fixture.path) / "hosts" / "demo" / "frigate"
        host_dir.mkdir(parents=True)
        (host_dir / "configuration.nix").write_text(
            '      image = "ghcr.io/blakeblackshear/frigate:0.18.2$(touch /root/pwned)";\n',
            encoding="utf-8",
        )
        (host_dir / "frigate-config.yml").write_text("version: 9.9-0\n", encoding="utf-8")
        with self.assertRaises(NixPrError):
            frigate_image(self.repo, "hosts/demo/frigate/frigate-config.yml")

    def test_unknown_placeholder_is_refused_rather_than_uploaded(self) -> None:
        with self.assertRaises(NixPrError):
            render_config_placeholders('other: "{SOME_OTHER_SERVICE_TOKEN}"\n')

    def test_skip_is_recorded_rather_than_silently_passing(self) -> None:
        checks = _run_rendered_config_validation(
            self.repo, ["hosts/nxc/frigate/frigate-config.yml"], skip=True
        )
        self.assertEqual(len(checks), 1)
        self.assertEqual(checks[0]["status"], "skipped")
        self.assertEqual(checks[0]["reason"], "--skip-rendered-config")

    def test_no_check_when_no_deployment_config_changed(self) -> None:
        self.assertEqual(_run_rendered_config_validation(self.repo, ["README.md"], skip=False), [])

    def test_configs_without_a_validator_are_named_not_implied(self) -> None:
        path = Path(self.repo_fixture.path) / "hosts" / "demo" / "other" / "settings.yml"
        path.parent.mkdir(parents=True)
        path.write_text("a: 1\n", encoding="utf-8")
        checks = _run_rendered_config_validation(self.repo, ["hosts/demo/other/settings.yml"], skip=False)
        self.assertEqual(len(checks), 1)
        self.assertEqual(checks[0]["status"], "no-validator")
        self.assertEqual(checks[0]["files"], ["hosts/demo/other/settings.yml"])


class SubprocessDecodingTests(unittest.TestCase):
    """Build logs can carry raw bytes; nix-pr must not crash decoding them."""

    def test_non_utf8_output_is_replaced_not_raised(self) -> None:
        completed = _run_subprocess(
            ["sh", "-c", "printf 'ok\\n'; printf '\\213\\n' >&2"],
            cwd=Path("/"),
            check=False,
        )
        self.assertEqual(completed.returncode, 0)
        self.assertEqual(completed.stdout, "ok\n")
        self.assertIn("\ufffd", completed.stderr)
        self.assertIsInstance(completed.stderr, str)

    def test_failure_still_raises_with_decoded_stderr(self) -> None:
        with self.assertRaises(CommandError) as raised:
            _run_subprocess(
                ["sh", "-c", "printf '\\213bad\\n' >&2; exit 1"],
                cwd=Path("/"),
            )
        self.assertEqual(raised.exception.returncode, 1)
        self.assertIn("\ufffd", raised.exception.stderr)

    def test_input_text_is_still_forwarded(self) -> None:
        completed = _run_subprocess(
            ["sh", "-c", "cat"], cwd=Path("/"), input_text="hello\n", check=False
        )
        self.assertEqual(completed.stdout, "hello\n")


class ImpureHostSelectionTests(unittest.TestCase):
    """rescue bakes in a host file at eval time, so it must be evaluated --impure."""

    def setUp(self) -> None:
        self.repo_fixture = TemporaryGitRepository()
        self.repo = Repository(self.repo_fixture.path)
        (self.repo_fixture.path / "flake.nix").write_text("{}", encoding="utf-8")
        (self.repo_fixture.path / "hosts" / "rescue").mkdir(parents=True)
        (self.repo_fixture.path / "hosts" / "rescue" / "configuration.nix").write_text(
            "{}", encoding="utf-8"
        )
        (self.repo_fixture.path / "hosts" / "demo").mkdir()
        (self.repo_fixture.path / "hosts" / "demo" / "configuration.nix").write_text(
            "{}", encoding="utf-8"
        )
        self.commands: list[list[str]] = []

    def tearDown(self) -> None:
        self.repo_fixture.close()

    def _run(self) -> None:
        self.repo.runner = self._record  # type: ignore[attr-defined]
        _run_nix_validation(
            self.repo,
            ["hosts/rescue/configuration.nix"],
            hosts=["rescue", "demo"],
            all_hosts=False,
        )

    def _record(self, command, **kwargs):  # noqa: ANN001
        self.commands.append(list(command))
        return subprocess.CompletedProcess(list(command), 0, "", "")

    def test_rescue_is_evaluated_impurely_and_others_purely(self) -> None:
        with mock.patch("nix_pr._host_key_readable", return_value=True):
            self._run()
        evals = [c for c in self.commands if "eval" in c]
        builds = [c for c in self.commands if "build" in c]
        self.assertEqual(len(evals), 2)
        self.assertEqual(len(builds), 2)
        rescue_evals = [c for c in evals if any("rescue" in a for a in c)]
        demo_evals = [c for c in evals if any("demo" in a for a in c)]
        self.assertTrue(rescue_evals and all("--impure" in c for c in rescue_evals))
        self.assertTrue(demo_evals and all("--impure" not in c for c in demo_evals))
        rescue_builds = [c for c in builds if any("rescue" in a for a in c)]
        self.assertTrue(rescue_builds and all("--impure" in c for c in rescue_builds))

    def test_rescue_is_skipped_when_the_key_is_not_readable(self) -> None:
        with mock.patch("nix_pr._host_key_readable", return_value=False):
            checks = _run_nix_validation(
                self.repo,
                ["hosts/rescue/configuration.nix"],
                hosts=["rescue"],
                all_hosts=False,
            )
        host_checks = [c for c in checks if "host" in c]
        self.assertEqual(len(host_checks), 1)
        self.assertEqual(host_checks[0]["status"], "skipped")
        self.assertIn("not readable", host_checks[0]["reason"])
        self.assertEqual([c for c in self.commands if "eval" in c or "build" in c], [])


if __name__ == "__main__":
    unittest.main()
