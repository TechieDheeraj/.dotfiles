#!/usr/bin/env python3
"""Offline CLI/handoff regression tests. Never build, install, or contact real Herdr.

Run: python3 -m unittest discover -s omarchy/system/tests -v
"""

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "herdr-fork.sh"
SOURCE = SCRIPT.read_text()
# Load the real argument parser and functions, but never the install/status flow.
FUNCTIONS = SOURCE.split("# --- status ", 1)[0]

MOCK_HERDR = r'''
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
config = json.loads(os.environ["TEST_HERDR_CONFIG"])
selected = None
if args[:1] == ["--session"]:
    selected, args = args[1], args[2:]
target = selected or os.environ.get("HERDR_SESSION", "default")
with open(os.environ["TEST_HERDR_CALLS"], "a") as log:
    log.write(json.dumps({"args": sys.argv[1:], "target": target,
        "env": {key: os.environ.get(key) for key in
            ("HERDR_SESSION", "HERDR_SOCKET_PATH", "HERDR_CLIENT_SOCKET_PATH")}}) + "\n")
sessions = config.get("sessions", [{"name": "default", "running": True}])
if args == ["session", "list", "--json"]:
    if config.get("list_failure"):
        sys.exit("session discovery failed")
    print(config.get("raw_list", json.dumps({"sessions": sessions})))
elif args == ["api", "schema", "--json"]:
    if config.get("schema_failure"):
        sys.exit(1)
    print(json.dumps({"protocol": 99}))
elif args == ["status", "server"]:
    if target in config.get("status_failure", []):
        sys.exit("status unavailable")
    transferred = Path(os.environ["TEST_HERDR_TRANSFERRED"])
    done = transferred.read_text().splitlines() if transferred.exists() else []
    if target in done and target in config.get("confirmation_failure", []):
        sys.exit("replacement status unavailable")
    running = any(s["name"] == target and s["running"] for s in sessions)
    if running:
        print("status: running\nversion: fork-test")
    else:
        print("status: not running")
elif args[:2] == ["server", "live-handoff"]:
    if target in config.get("handoff_failure", []):
        sys.exit("simulated handoff failure")
    with open(os.environ["TEST_HERDR_TRANSFERRED"], "a") as state:
        state.write(target + "\n")
    print("live handoff complete")
elif args == ["integration", "install", "claude"]:
    if config.get("claude_install_failure"):
        sys.exit("Claude settings could not be updated")
    print("Claude hook installed")
elif args == ["--version"]:
    print("herdr fork-test")
elif args == ["config", "check"]:
    print("config: ok")
else:
    sys.exit("UNEXPECTED COMMAND: " + repr(args))
'''


class HandoffTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="herdr-fork-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / "install with spaces"
        self.bin.mkdir()
        fake = self.bin / "herdr"
        fake.write_text("#!" + sys.executable + "\n" + MOCK_HERDR)
        fake.chmod(0o755)
        self.tools = self.root / "tools"
        self.tools.mkdir()
        (self.tools / "python3").symlink_to(sys.executable)
        # Exercise both platform branches without depending on host hash tools.
        for name in ("sha256sum", "shasum"):
            helper = self.tools / name
            helper.write_text("#!" + sys.executable + "\n"
                "import hashlib, pathlib, sys\n"
                "p = pathlib.Path(sys.argv[-1])\n"
                "print(hashlib.sha256(p.read_bytes()).hexdigest() + '  ' + str(p))\n")
            helper.chmod(0o755)
        self.log = self.root / "calls.jsonl"
        self.env = dict(os.environ)
        for key in ("HERDR_SESSION", "HERDR_SOCKET_PATH", "HERDR_CLIENT_SOCKET_PATH",
                    "BASH_ENV", "ENV", "HERDR_INSTALL_DIR"):
            self.env.pop(key, None)
        self.env.update({
            "HOME": str(self.root / "home"),
            "CLAUDE_CONFIG_DIR": "",
            "PATH": str(self.tools) + ":/usr/bin:/bin",
            "HERDR_INSTALL_DIR": str(self.bin),
            "TEST_HERDR_CALLS": str(self.log),
            "TEST_SOURCE": str(self.root / "source"),
            "TEST_HERDR_TRANSFERRED": str(self.root / "transferred"),
        })

    def run_script(self, args, config=None, env=None, os_name="Darwin", tail=None):
        run_env = dict(self.env)
        run_env["TEST_HERDR_CONFIG"] = json.dumps(config or {})
        run_env.update(env or {})
        # Mock platform detection; all external Herdr calls hit our temporary
        # executable. No process listing, config changes, or real socket access.
        prefix = 'uname() { printf "%s\\n" "' + os_name + '"; }\n'
        program = prefix + FUNCTIONS + "\nSRC=$TEST_SOURCE\nstale_pids() { return 0; }\n"
        program += tail or "live_handoff\n"
        return subprocess.run(
            ["/bin/bash", "-c", program, "herdr-fork-test", *args],
            env=run_env, text=True, capture_output=True, timeout=10,
        )

    def calls(self):
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def handoffs(self):
        return [call for call in self.calls() if "live-handoff" in call["args"]]

    def assert_ok(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_linux_default_is_user_bin_without_sudo_for_missing_directory(self):
        result = self.run_script([], os_name="Linux", env={"HERDR_INSTALL_DIR": ""},
            tail='printf "%s\\n%s\\n" "$DEST" "$SUDO"\n')
        self.assert_ok(result)
        self.assertEqual(result.stdout.splitlines(),
                         [str(Path(self.env["HOME"]) / ".local/bin/herdr"), ""])
        self.assertEqual(self.calls(), [])

    def test_linux_explicit_install_directory_still_wins(self):
        result = self.run_script([], os_name="Linux", tail='printf "%s\\n" "$DEST"\n')
        self.assert_ok(result)
        self.assertEqual(result.stdout.strip(), str(self.bin / "herdr"))

    def test_macos_default_still_follows_path_order(self):
        local = str(Path(self.env["HOME"]) / ".local/bin")
        for ordered, expected in [
            (local + ":/usr/local/bin", local),
            ("/usr/local/bin:" + local, "/usr/local/bin"),
        ]:
            result = self.run_script([], os_name="Darwin", env={
                "HERDR_INSTALL_DIR": "",
                "PATH": str(self.tools) + ":" + ordered + ":/usr/bin:/bin",
            }, tail='printf "%s\\n" "$DEST"\n')
            self.assert_ok(result)
            self.assertEqual(result.stdout.strip(), expected + "/herdr")

    def test_install_stamp_checks_both_destination_and_binary_contents(self):
        source = Path(self.env["TEST_SOURCE"])
        source.mkdir()
        tail = r'''
STAMP="$SRC/.installed-from"
HEAD_SHA=test-head
stamp_installation
installation_is_current || exit 90
cp "$DEST" "$DEST.other"
DEST="$DEST.other"
if installation_is_current; then exit 91; fi
DEST=${DEST%.other}
printf '\n# replaced by another installer\n' >> "$DEST"
if installation_is_current; then exit 92; fi
'''
        self.assert_ok(self.run_script([], tail=tail))

    def test_failed_staging_preserves_existing_binary(self):
        before = (self.bin / "herdr").read_bytes()
        result = self.run_script([], tail='BIN="$TEST_SOURCE/missing"\ninstall_binary\n')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.bin / "herdr").read_bytes(), before)
        self.assertEqual(list(self.bin.glob(".herdr-install.*")), [])

    def test_linux_migrates_legacy_install_and_symlink_before_handoff(self):
        main = SOURCE.split("# --- update + build ", 1)[1].split("\n", 1)[1]
        driver = r'''
check_prereqs() { :; }
ensure_src() { HEAD_SHA=test-head; }
read_toolchains() { RUST=test; ZIG_VERSION=test; }
resolve_zig() { :; }
mise() {
  if [[ $1 == x ]]; then
    mkdir -p "${BIN%/*}"
    cp "$TEST_NEW_BINARY" "$BIN"
  fi
}
pkg_installed() { return 1; }
pgrep() { return 1; }
''' + main
        new_binary = self.bin / "herdr"
        for scenario in ("legacy", "symlink", "previous_destination"):
            with self.subTest(scenario=scenario):
                home = self.root / scenario / "home"
                destination = home / ".local/bin/herdr"
                destination.parent.mkdir(parents=True)
                old_system = self.root / scenario / "system-herdr"
                shutil.copy2(new_binary, old_system)
                old_system.write_text(old_system.read_text() + "\n# obsolete copy\n")
                if scenario == "symlink":
                    destination.symlink_to(old_system)
                else:
                    shutil.copy2(old_system, destination)
                original_system = old_system.read_bytes()
                source = home / ".local/src/herdr-fork"
                source.mkdir(parents=True)
                stamp = source / ".installed-from"
                stamp.write_text("test-head\n")
                if scenario == "previous_destination":
                    stamp.write_text("test-head\n" + str(old_system) + "\n" +
                                     hashlib.sha256(original_system).hexdigest() + "\n")
                env = {"HOME": str(home), "HERDR_INSTALL_DIR": "",
                       "TEST_SOURCE": str(source), "TEST_NEW_BINARY": str(new_binary),
                       "PATH": str(destination.parent) + ":" + self.env["PATH"]}
                args = ["--handoff", "--session", "default", "--keep-build"]
                result = self.run_script(args, env=env, os_name="Linux", tail=driver)
                self.assert_ok(result)
                self.assertNotIn("Already current", result.stdout)
                self.assertFalse(destination.is_symlink())
                self.assertEqual(destination.read_bytes(), new_binary.read_bytes())
                self.assertEqual(old_system.read_bytes(), original_system)
                self.assertIn(str(destination), self.handoffs()[-1]["args"])
                self.assertEqual(stamp.read_text().splitlines(), ["test-head", str(destination),
                    hashlib.sha256(new_binary.read_bytes()).hexdigest()])
                again = self.run_script(args, env=env, os_name="Linux", tail=driver)
                self.assert_ok(again)
                self.assertIn("Already current", again.stdout)
                self.assertNotIn("Building (release)", again.stdout)

    def test_bash_history_installer_runs_from_selected_source(self):
        source = self.root / "source with spaces"
        scripts = source / "scripts"
        scripts.mkdir(parents=True)
        (scripts / "install-bash-history.py").write_text("print('history hook installed')\n")
        result = self.run_script([], env={"TEST_SOURCE": str(source)},
            tail='SRC="$TEST_SOURCE"\ninstall_bash_history\n')
        self.assert_ok(result)
        self.assertIn("history hook installed", result.stdout)
        self.assertEqual(self.calls(), [])

    def test_claude_hook_installed_for_existing_config_home(self):
        (self.root / "home/.claude").mkdir(parents=True)
        result = self.run_script([], tail="install_claude_integration\n")
        self.assert_ok(result)
        self.assertEqual([c["args"] for c in self.calls()],
                         [["integration", "install", "claude"]])

    def test_claude_hook_respects_custom_and_tilde_config_paths(self):
        for configured, directory in [
            (str(self.root / "custom claude"), self.root / "custom claude"),
            ("~/claude profile", self.root / "home/claude profile"),
            ("~", self.root / "home"),
        ]:
            with self.subTest(configured=configured):
                directory.mkdir(parents=True, exist_ok=True)
                self.log.unlink(missing_ok=True)
                result = self.run_script([], env={"CLAUDE_CONFIG_DIR": configured},
                                         tail="install_claude_integration\n")
                self.assert_ok(result)
                self.assertEqual([c["args"] for c in self.calls()],
                                 [["integration", "install", "claude"]])

    def test_no_claude_profile_is_a_noop(self):
        result = self.run_script([], tail="install_claude_integration\n")
        self.assert_ok(result)
        self.assertEqual(self.calls(), [])

    def test_claude_setup_failure_prevents_successful_handoff_claim(self):
        (self.root / "home/.claude").mkdir(parents=True)
        result = self.run_script(["--handoff"], {"claude_install_failure": True},
                                 tail="install_claude_integration\nlive_handoff\n")
        self.assertEqual(result.returncode, 1)
        self.assertIn("resume setup FAILED", result.stdout)
        self.assertEqual(self.handoffs(), [])

    def test_older_source_without_history_installer_still_works(self):
        result = self.run_script([], env={"TEST_SOURCE": str(self.root)},
            tail='SRC="$TEST_SOURCE"\ninstall_bash_history\n')
        self.assert_ok(result)

    def test_resume_migration_targets_same_session_and_propagates_pending(self):
        source = self.root / "source"
        scripts = source / "scripts"
        scripts.mkdir(parents=True)
        helper = scripts / "codex-session-handoff.py"
        helper.write_text("import sys\nprint('migration args:', repr(sys.argv[1:]))\nsys.exit(1)\n")
        result = self.run_script(
            ["--handoff", "--session", "coding_agents"],
            {"sessions": [{"name": "coding_agents", "running": True}]},
            {"TEST_SOURCE": str(source)},
            tail='SRC="$TEST_SOURCE"\nlive_handoff\n',
        )
        self.assertEqual(result.returncode, 1)
        self.assertEqual(len(self.handoffs()), 1)
        self.assertIn("'--session', 'coding_agents'", result.stdout)
        self.assertIn("server handoff succeeded", result.stdout)
        self.assertIn("resume setup PENDING", result.stdout)

    def test_named_session_overrides_inherited_sockets_on_both_platforms(self):
        for os_name in ("Darwin", "Linux"):
            with self.subTest(os_name=os_name):
                self.log.unlink(missing_ok=True)
                result = self.run_script(
                    ["--handoff", "--session", "coding_agents", "--keep-build"],
                    {"sessions": [{"name": "default", "running": False},
                                  {"name": "coding_agents", "running": True}]},
                    {"HERDR_SESSION": "wrong", "HERDR_SOCKET_PATH": "/tmp/wrong.sock",
                     "HERDR_CLIENT_SOCKET_PATH": "/tmp/wrong-client.sock"}, os_name,
                )
                self.assert_ok(result)
                call, = self.handoffs()
                self.assertEqual(call["target"], "coding_agents")
                self.assertTrue(all(value is None for value in call["env"].values()))
                self.assertEqual(call["args"], ["--session", "coding_agents", "server",
                    "live-handoff", "--import-exe", str(self.bin / "herdr"),
                    "--expected-protocol", "99"])

    def test_all_skips_stopped_default_and_handles_multiple_named_sessions(self):
        result = self.run_script(["--handoff", "--all-sessions"], {"sessions": [
            {"name": "default", "running": False},
            {"name": "coding_agents", "running": True},
            {"name": "work", "running": True},
        ]}, {"HERDR_SESSION": "wrong", "HERDR_SOCKET_PATH": "/tmp/wrong.sock"})
        self.assert_ok(result)
        self.assertEqual([c["target"] for c in self.handoffs()], ["coding_agents", "work"])
        self.assertIn("default: not running", result.stdout)
        self.assertIn("2 attempted; 1 stopped; 0 failed", result.stdout)
        for call in self.calls():
            if call["args"] == ["session", "list", "--json"] or "--session" in call["args"]:
                self.assertTrue(all(value is None for value in call["env"].values()))

    def test_all_includes_running_default(self):
        result = self.run_script(["--all-sessions", "--handoff"])
        self.assert_ok(result)
        self.assertEqual(self.handoffs()[0]["args"][:2], ["--session", "default"])

    def test_plain_handoff_preserves_inherited_target(self):
        result = self.run_script(["--handoff"], {"sessions": [
            {"name": "coding_agents", "running": True},
        ]}, {"HERDR_SESSION": "coding_agents", "HERDR_SOCKET_PATH": "/tmp/custom.sock"})
        self.assert_ok(result)
        call, = self.handoffs()
        self.assertNotIn("--session", call["args"])
        self.assertEqual(call["env"]["HERDR_SOCKET_PATH"], "/tmp/custom.sock")

    def test_plain_stopped_default_suggests_selector_without_handoff(self):
        result = self.run_script(["--handoff"], {"sessions": [
            {"name": "default", "running": False},
            {"name": "coding_agents", "running": True},
        ]})
        self.assert_ok(result)
        self.assertEqual(self.handoffs(), [])
        self.assertIn("--handoff --all-sessions", result.stdout)

    def test_failure_does_not_stop_later_sessions_or_claim_panes_survived(self):
        result = self.run_script(["--handoff", "--all-sessions"], {
            "sessions": [{"name": "first", "running": True},
                         {"name": "second", "running": True}],
            "handoff_failure": ["first"],
        })
        self.assertEqual(result.returncode, 1)
        self.assertEqual([c["target"] for c in self.handoffs()], ["first", "second"])
        self.assertIn("1 failed", result.stdout)
        self.assertNotIn("panes intact", result.stdout)

    def test_confirmation_failure_is_nonzero(self):
        result = self.run_script(["--handoff", "--session=default"], {
            "confirmation_failure": ["default"],
        })
        self.assertEqual(result.returncode, 1)
        self.assertIn("replacement server could not be confirmed", result.stdout)

    def test_status_failure_prevents_handoff(self):
        result = self.run_script(["--handoff"], {"status_failure": ["default"]})
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.handoffs(), [])

    def test_discovery_errors_never_fall_back_to_default(self):
        cases = [{"list_failure": True}, {"raw_list": "not JSON"},
                 {"raw_list": "[]"}, {"raw_list": '{"sessions": null}'},
                 {"sessions": [{"name": "default", "running": True},
                               {"name": "bad/name", "running": True}]},
                 {"sessions": [{"name": "default", "running": "true"}]},
                 {"sessions": [{"name": "default", "running": True}] * 2}]
        for config in cases:
            with self.subTest(config=config):
                self.log.unlink(missing_ok=True)
                result = self.run_script(["--handoff", "--all-sessions"], config)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(self.handoffs(), [])

    def test_unreachable_session_is_not_misreported_as_stopped(self):
        result = self.run_script(["--handoff", "--all-sessions"], {"sessions": [
            {"name": "broken", "running": False, "connection_error": "permission denied"},
            {"name": "work", "running": True},
        ]})
        self.assertEqual(result.returncode, 1)
        self.assertEqual([c["target"] for c in self.handoffs()], ["work"])
        self.assertIn("broken: cannot reach socket", result.stdout)

    def test_no_running_sessions_is_successful_noop(self):
        result = self.run_script(["--handoff", "--all-sessions"], {"sessions": [
            {"name": "default", "running": False},
        ]})
        self.assert_ok(result)
        self.assertEqual(self.handoffs(), [])

    def test_schema_failure_keeps_explicit_import_exe(self):
        result = self.run_script(["--handoff"], {"schema_failure": True})
        self.assert_ok(result)
        call, = self.handoffs()
        self.assertNotIn("--expected-protocol", call["args"])
        self.assertIn(str(self.bin / "herdr"), call["args"])

    def test_invalid_arguments_abort_before_any_binary_call(self):
        cases = [["--handoff", "--session"], ["--session=default"], ["--all-sessions"],
                 ["--handoff", "--session", "x", "--all-sessions"],
                 ["--handoff", "--session=one", "--session=two"],
                 ["build", "--handoff"], ["status", "--handoff"],
                 ["--handoff", "--typo"], ["status", "build"],
                 ["--handoff", "--session=../bad"], ["--handoff", "--session="],
                 ["--handoff", "--session", "--all-sessions"]]
        for args in cases:
            with self.subTest(args=args):
                result = self.run_script(args)
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertEqual(self.calls(), [])

    def test_combined_flags_and_existing_modes(self):
        for args, expected in [([], "install 0 0 0"), (["status"], "status 0 0 0"),
                               (["build"], "build 0 0 0"),
                               (["--force", "--keep-build", "--allow-running"], "install 1 1 1")]:
            with self.subTest(args=args):
                result = self.run_script(args, tail='printf "%s %s %s %s\\n" "$MODE" "$FORCE" "$KEEP" "$ALLOW_RUNNING"\n')
                self.assert_ok(result)
                self.assertEqual(result.stdout.strip(), expected)
                self.assertEqual(self.calls(), [])

    def test_help_documents_both_selectors_without_calling_binary(self):
        result = self.run_script(["--help"])
        self.assert_ok(result)
        self.assertIn("--session coding_agents", result.stdout)
        self.assertIn("--handoff --all-sessions", result.stdout)
        self.assertEqual(self.calls(), [])

    def test_already_current_path_still_hands_off(self):
        source = self.root / "fake-source"
        source.mkdir()
        (source / ".installed-from").write_text("test-head\n")
        tail = r'''
SRC=$TEST_SOURCE
STAMP="$SRC/.installed-from"
HEAD_SHA=test-head
stamp_installation
check_prereqs() { :; }
ensure_src() { HEAD_SHA=test-head; }
read_toolchains() { RUST=test; ZIG_VERSION=test; }
purge_artifacts() { printf 'MOCK cleanup only\n'; }
'''
        # Exercise the actual main-flow short circuit, stubbing fetching and
        # cleanup. The fake stamp guarantees we never reach the install path.
        tail += SOURCE.split("# --- update + build ", 1)[1].split("\n", 1)[1]
        result = self.run_script(["--handoff", "--all-sessions"],
                                 env={"TEST_SOURCE": str(source)}, tail=tail)
        self.assert_ok(result)
        self.assertIn("Already current", result.stdout)
        self.assertEqual(len(self.handoffs()), 1)
        self.assertIn("MOCK cleanup only", result.stdout)

    def test_switch_shallow_clone_and_handoff_the_requested_build(self):
        fork = self.root / "fork"
        fork.mkdir()
        self.env.update(HOME=str(self.root / "home"), HERDR_REPO=fork.as_uri(),
                        GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
                        TEST_SOURCE=str(self.root / "home/.local/src/herdr-fork"))

        def git(repo, *args):
            return subprocess.check_output(["git", "-C", str(repo), *args],
                                           env=self.env, text=True).strip()

        old, new = "feat_health_check", "feat_resume_session"
        git(fork, "init", "-q", "-b", old)
        git(fork, "config", "user.name", "test")
        git(fork, "config", "user.email", "test@example.invalid")
        (fork / ".gitignore").write_text("/target/\n")
        git(fork, "add", ".gitignore")
        git(fork, "commit", "-qm", "initial")
        git(fork, "commit", "--allow-empty", "-qm", "health check")
        self.assert_ok(self.run_script([], env={"HERDR_BRANCH": old}, tail="ensure_src"))
        src = Path(self.env["HOME"]) / ".local/src/herdr-fork"
        git(src, "fetch", "-q", "--depth=1", "origin")
        git(fork, "checkout", "-qb", new)
        git(fork, "commit", "--allow-empty", "-qm", "resume")
        tip = git(fork, "rev-parse", "HEAD")
        self.assertEqual(git(src, "rev-parse", "--is-shallow-repository"), "true")
        main = SOURCE[SOURCE.index("# --- status "):]
        status = self.run_script(["status"], env={"HERDR_BRANCH": new}, tail=main)
        self.assert_ok(status)
        self.assertRegex(status.stdout, r"remote HEAD\s+" + tip[:7])
        self.assertNotIn("origin/" + new, git(src, "branch", "-r"))

        # Legacy --keep-build artifacts have no commit stamp. This one cannot
        # pass config check, so a successful handoff requires a fresh build.
        binary = src / "target/release/herdr"
        binary.parent.mkdir(parents=True)
        binary.write_text("#!/bin/sh\nexit 91\n")
        binary.chmod(0o755)
        driver = r'''
check_prereqs() { :; }
read_toolchains() { RUST=test; ZIG_VERSION=test; }
resolve_zig() { :; }
mise() {
  if [[ $1 == x ]]; then
    cp "$DEST" "$BIN"
    printf '\n# fixture build %s\n' "$HEAD_SHA" >> "$BIN"
  fi
}
pkg_installed() { return 1; }
pgrep() { return 1; }
''' + main
        config = {"sessions": [{"name": "coding_agents", "running": True}]}
        args = ["--handoff", "--session", "coding_agents", "--keep-build"]

        def invoke(branch, flags):
            return self.run_script(flags, config, {"HERDR_BRANCH": branch}, tail=driver)

        for branch in (new, old):
            result = invoke(branch, args)
            self.assert_ok(result)
            sha = git(fork, "rev-parse", branch)
            self.assertEqual(git(src, "rev-parse", "HEAD"), sha)
            self.assertEqual(git(src, "rev-parse", "refs/remotes/origin/" + branch), sha)
            self.assertEqual(Path(str(binary) + ".built-from").read_text().strip(), sha)
            self.assertEqual((src / ".installed-from").read_text().splitlines(),
                [sha, str(self.bin / "herdr"),
                 hashlib.sha256((self.bin / "herdr").read_bytes()).hexdigest()])
            self.assertTrue((self.bin / "herdr").read_text().endswith("# fixture build " + sha + "\n"))
            self.assertIn("Building (release)", result.stdout)
            self.assertEqual(self.handoffs()[-1]["target"], "coding_agents")
        cached = invoke(old, ["build"])
        self.assert_ok(cached)
        self.assertNotIn("Building (release)", cached.stdout)
        self.assertNotEqual(invoke("no-such-branch", args).returncode, 0)
        self.assertEqual(git(src, "branch", "--show-current"), old)
        self.assertEqual(len(self.handoffs()), 2)


if __name__ == "__main__":
    unittest.main()
