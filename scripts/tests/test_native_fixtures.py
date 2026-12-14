"""Exercise the privileged transaction against disposable package/service facts."""
import importlib.util
import hashlib
from pathlib import Path
import os
import re
import signal
import subprocess
import tempfile
import tarfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("native_fixtures", os.environ.get("NATIVE_FIXTURES_UNDER_TEST", Path(__file__).resolve().parents[1] / "lib/native-fixtures.py"))
owner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(owner)


class NativeFixtureTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name).resolve()
        for directory in ("etc/systemd/system", "usr/sbin", "etc/postgresql-common", "var/lib/postgresql"):
            (self.root / directory).mkdir(parents=True)
        self.policy = self.root / "usr/sbin/policy-rc.d"
        self.config = self.root / "etc/postgresql-common/createcluster.conf"
        self.policy.write_text("#!/bin/sh\nexit 0\n")
        self.policy.chmod(0o700)
        self.config.write_text("# original configuration\n")
        self.original = [(path.read_bytes(), path.stat().st_mode, path.stat().st_mtime_ns) for path in (self.policy, self.config)]
        self.present = False
        self.failed_install = False
        self.events = []
        self.states = "systemd-journald.service loaded active running Journal"
        self.processes = "init\npython3"
        self.tool_version = 16
        self.addCleanup(patch.stopall)
        patch.object(owner, "command", self.command).start()

    def command(self, *args, **kwargs):
        self.events.append(args)
        if args[0] == "ps":
            return self.processes
        if args[:2] == ("systemctl", "list-units"):
            return self.states
        if args[:2] == ("systemctl", "list-unit-files"):
            if (self.root / "etc/systemd/system/postgresql.service").is_symlink():
                return "systemd-journald.service static -\npostgresql.service masked -"
            return "systemd-journald.service static -" + ("\npostgresql.service disabled enabled" if self.present else "")
        if args[:2] == ("systemctl", "daemon-reload"):
            return ""
        if args[0] == "pg_config":
            return str(self.root / "usr/lib/postgresql/16/bin")
        if args[0].endswith(("/postgres", "/initdb", "/pg_ctl", "/psql", "/createdb")):
            if not self.present:
                raise FileNotFoundError(args[0])
            return f"{Path(args[0]).name} (PostgreSQL) {self.tool_version}.15"
        if args[0] == "apt-get":
            self.assertEqual(self.policy.read_text(), "#!/bin/sh\nexit 101\n")
            self.assertEqual(self.config.read_text(), "create_main_cluster = false\n")
            self.assertEqual(kwargs["env"]["UCF_FORCE_CONFFOLD"], "1")
            for name in ("postgresql.service", "postgresql@.service"):
                self.assertEqual(os.readlink(self.root / "etc/systemd/system" / name), "/dev/null")
            if args[1] == "install":
                self.assertEqual(args[2:], ("-y", "--no-install-recommends", "postgresql-16", "postgresql-client-16", "libpq-dev"))
                wants = self.root / "etc/systemd/system/multi-user.target.wants"
                wants.mkdir()
                (wants / "postgresql.service").symlink_to("/lib/systemd/system/postgresql.service")
                if self.failed_install:
                    raise subprocess.CalledProcessError(100, args)
                self.present = True
            return ""
        self.fail(f"unexpected authority operation {args}")

    def assert_restored(self):
        for path, expected in zip((self.policy, self.config), self.original):
            self.assertEqual((path.read_bytes(), path.stat().st_mode, path.stat().st_mtime_ns), expected)
        self.assertEqual(owner.links(self.root), {})
        self.assertFalse(any(event[:2] in {("systemctl", "start"), ("systemctl", "enable")} for event in self.events))

    def test_install_blocks_starts_default_cluster_and_boot_links_then_restores(self):
        tools, changed = owner.install(16, self.root)
        self.assertTrue(changed)
        self.assertEqual(tools["tools"], 5)
        self.assertEqual(tools["major"], 16)
        self.assert_restored()
        print("NATIVE_FIXTURE_TRANSACTION_REACHED")
        self.events.clear()
        self.assertFalse(owner.install(16, self.root)[1])
        self.assertFalse(any(event[0] == "apt-get" for event in self.events))

    def test_package_failure_restores_exact_configuration_and_boot_state(self):
        self.failed_install = True
        with self.assertRaises(subprocess.CalledProcessError):
            owner.install(16, self.root)
        self.assert_restored()

    def test_interruption_waits_for_package_completion_before_restoring_guards(self):
        execute = self.command
        def interrupted(*args, **kwargs):
            if args[:2] == ("apt-get", "install"):
                os.kill(os.getpid(), signal.SIGTERM)
            return execute(*args, **kwargs)
        with patch.object(owner, "command", interrupted), self.assertRaises(InterruptedError):
            owner.install(16, self.root)
        self.assertTrue(self.present)
        self.assert_restored()

    def test_preparation_interruption_does_not_start_package_work(self):
        execute = self.command
        def interrupted(*args, **kwargs):
            if args[:2] == ("systemctl", "daemon-reload"):
                os.kill(os.getpid(), signal.SIGTERM)
            return execute(*args, **kwargs)
        with patch.object(owner, "command", interrupted), self.assertRaises(InterruptedError):
            owner.install(16, self.root)
        self.assertFalse(any(event[0] == "apt-get" for event in self.events))
        self.assert_restored()

    def test_update_interruption_does_not_start_an_install(self):
        execute = self.command
        def interrupted(*args, **kwargs):
            if args[:2] == ("apt-get", "update"):
                os.kill(os.getpid(), signal.SIGTERM)
            return execute(*args, **kwargs)
        with patch.object(owner, "command", interrupted), self.assertRaises(InterruptedError):
            owner.install(16, self.root)
        self.assertFalse(any(event[:2] == ("apt-get", "install") for event in self.events))
        self.assert_restored()

    def test_measured_masked_inactive_service_is_safe_but_masked_active_is_not(self):
        for state in ("inactive", "failed"):
            self.states = f"postgresql.service masked {state} dead PostgreSQL"
            owner.custody(self.root)
        self.states = "postgresql.service masked active running PostgreSQL"
        with self.assertRaisesRegex(ValueError, "active or unmeasured"):
            owner.custody(self.root)

    def test_formatter_check_requires_both_binary_identity_and_formatted_bytes(self):
        script = Path(__file__).resolve().parents[1] / "bootstrap-linux-dev.sh"
        version = re.search(r'^GO_VERSION="([^"]+)"', script.read_text(), re.M)[1]
        directory = self.root / "bin"
        directory.mkdir()
        programs = {
            "python3": '#!/bin/sh\ncase "$2" in guard|check) exit 0;; *) exit 78;; esac\n',
            "go": '#!/bin/sh\nprintf "%s: go%s\\n" "$2" "$FIXTURE_GO_VERSION"\n',
            "gofmt": '#!/bin/sh\ncat >/dev/null\nprintf "%s\\n" "$FIXTURE_GO_OUTPUT"\n',
        }
        for name, source in programs.items():
            path = directory / name
            path.write_text(source)
            path.chmod(0o755)
        for identity, output, success in [("0.0.0", "package main\n\nfunc main() {}", False), (version, "unformatted", False), (version, "package main\n\nfunc main() {}", True)]:
            environment = dict(os.environ, PATH=f"{directory}:/usr/bin:/bin", FIXTURE_GO_VERSION=identity, FIXTURE_GO_OUTPUT=output)
            result = subprocess.run(["bash", str(script), "--check-native-fixtures"], env=environment, text=True, capture_output=True)
            self.assertEqual(result.returncode == 0, success, (identity, output, result.stderr))
            if success:
                self.assertIn('"schema":"burin.native_fixture_go.v1"', result.stdout)

    def test_missing_original_config_is_restored_to_absence(self):
        self.policy.unlink()
        self.config.unlink()
        owner.install(16, self.root)
        self.assertFalse(self.policy.exists())
        self.assertFalse(self.config.exists())

    def test_pg_config_alone_cannot_qualify_missing_server_binaries(self):
        self.assertTrue(self.command("pg_config", "--bindir"))
        with self.assertRaises(FileNotFoundError):
            owner.postgres_tools(16)
        self.present = True
        self.tool_version = 15
        with self.assertRaisesRegex(ValueError, "requires version 16"):
            owner.postgres_tools(16)

    def test_configured_active_and_unmeasured_databases_refuse_before_writes(self):
        for kind in ("configured", "process", "service", "unknown", "empty"):
            with self.subTest(kind=kind):
                configured = self.root / "var/lib/postgresql/16"
                if kind == "configured":
                    configured.mkdir()
                self.processes = "init\npostgres" if kind == "process" else "init"
                self.states = {"service": "postgresql.service loaded active running PostgreSQL", "unknown": "incomplete", "empty": ""}.get(kind, "systemd-journald.service loaded active running Journal")
                self.events.clear()
                with self.assertRaises(ValueError):
                    owner.install(16, self.root)
                self.assertFalse(any(event[0] == "apt-get" for event in self.events))
                self.assert_restored()
                if configured.exists():
                    configured.rmdir()

    def test_redirected_config_is_refused_before_package_or_service_write(self):
        self.config.unlink()
        self.config.symlink_to(self.policy)
        with self.assertRaisesRegex(ValueError, "redirected"):
            owner.install(16, self.root)
        self.assertFalse(any(event[0] == "apt-get" or event[:2] == ("systemctl", "daemon-reload") for event in self.events))


class GoInstallTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name).resolve()
        self.destination = self.root / "installed-go"
        self.destination.mkdir()
        (self.destination / "working-before").write_text("retained Go")
        candidate = self.root / "candidate/bin"
        candidate.mkdir(parents=True)
        for name, body in {
            "go": 'if [ "$#" = 1 ]; then printf "go version go1.26.1 linux/amd64\\n"; else printf "%s: go1.26.1\\n" "$2"; fi',
            "gofmt": 'cat >/dev/null; printf "package main\\n\\nfunc main() {}\\n"',
        }.items():
            path = candidate / name
            path.write_text("#!/bin/sh\n" + body + "\n")
            path.chmod(0o755)
        self.archive = self.root / "go.tar.gz"
        with tarfile.open(self.archive, "w:gz") as output:
            output.add(candidate.parent, arcname="go")
        self.digest = hashlib.sha256(self.archive.read_bytes()).hexdigest()

    def assert_preserved(self):
        self.assertEqual((self.destination / "working-before").read_text(), "retained Go")
        self.assertFalse(any(path.is_dir() for path in self.root.glob(".burin-go-*")))

    def test_extract_and_validate_before_replacing_the_working_installation(self):
        owner.install_go(self.archive, "1.26.1", self.digest, self.destination)
        owner.verify_go(self.destination, "1.26.1")
        self.assertFalse((self.destination / "working-before").exists())

    def test_digest_extraction_and_postswap_failure_preserve_working_go(self):
        with self.assertRaisesRegex(ValueError, "digest"):
            owner.install_go(self.archive, "1.26.1", "0" * 64, self.destination)
        self.assert_preserved()
        broken = self.root / "broken.tar.gz"
        broken.write_bytes(b"not an archive")
        with self.assertRaises(tarfile.TarError):
            owner.install_go(broken, "1.26.1", hashlib.sha256(broken.read_bytes()).hexdigest(), self.destination)
        self.assert_preserved()
        verify = owner.verify_go
        def fail(path, version):
            if path == self.destination:
                raise ValueError("fixture final executable failure")
            verify(path, version)
        with patch.object(owner, "verify_go", fail), self.assertRaisesRegex(ValueError, "final executable"):
            owner.install_go(self.archive, "1.26.1", self.digest, self.destination)
        self.assert_preserved()

    def test_interrupted_extraction_preserves_working_go_and_releases_lock(self):
        verify = owner.verify_go
        def interrupted(path, version):
            os.kill(os.getpid(), signal.SIGTERM)
            verify(path, version)
        with patch.object(owner, "verify_go", interrupted), self.assertRaises(InterruptedError):
            owner.install_go(self.archive, "1.26.1", self.digest, self.destination)
        self.assert_preserved()
        with owner.locked(self.root / ".burin-go-install.lock"):
            with self.assertRaises(BlockingIOError), owner.locked(self.root / ".burin-go-install.lock"):
                self.fail("concurrent Go installation was admitted")


if __name__ == "__main__":
    unittest.main()
