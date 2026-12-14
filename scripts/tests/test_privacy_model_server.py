"""Real privacy fixture HTTP and Linux owner-exit regressions."""
import contextlib
import ctypes
import importlib.util
import io
import json
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import urllib.request

FIXTURE = Path(__file__).resolve().parents[2] / 'Tests/Fixtures/privacy-model-server.py'
spec = importlib.util.spec_from_file_location('privacy_fixture', FIXTURE)
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


class ParentWatchTests(unittest.TestCase):
    def test_parent_gone_before_arm_never_opens_a_replacement_owner(self):
        with patch.object(sys, 'platform', 'linux'), patch.object(os, 'getppid', return_value=1):
            with patch.object(os, 'pidfd_open', create=True) as opening:
                with self.assertRaisesRegex(RuntimeError, 'before fixture startup'):
                    fixture.watch_parent(99)
                opening.assert_not_called()

    def test_parent_changes_during_arm_closes_the_pinned_handle(self):
        with patch.object(sys, 'platform', 'linux'), patch.object(os, 'getppid', side_effect=[99, 98]):
            with patch.object(os, 'pidfd_open', return_value=9, create=True) as opening:
                with patch.object(os, 'close') as closing:
                    with self.assertRaisesRegex(RuntimeError, 'arming fixture custody'):
                        fixture.watch_parent(99)
                    opening.assert_called_once_with(99)
                    closing.assert_called_once_with(9)

    def test_unavailable_parent_watch_refuses_instead_of_serving_unowned(self):
        with patch.object(sys, 'platform', 'linux'), patch.object(os, 'getppid', return_value=99):
            with patch.object(os, 'pidfd_open', side_effect=ProcessLookupError, create=True):
                with self.assertRaises(ProcessLookupError):
                    fixture.watch_parent(99)

    def test_nonlinux_keeps_the_existing_server_path(self):
        for platform in ('darwin', 'win32'):
            with self.subTest(platform=platform), patch.object(sys, 'platform', platform):
                with patch.object(os, 'pidfd_open', create=True) as opening:
                    self.assertIsNone(fixture.watch_parent(99))
                    opening.assert_not_called()

    @unittest.skipUnless(os.name == 'posix', 'selector pipe control requires POSIX')
    def test_owner_exit_after_arm_refuses_endpoint_publication(self):
        reader, writer = os.pipe()
        os.close(writer)
        try:
            with fixture.LoopbackServer(('127.0.0.1', 0), fixture.Handler) as server:
                output = io.StringIO()
                with contextlib.redirect_stdout(output):
                    fixture.serve(server, reader)
                self.assertEqual(output.getvalue(), '')
        finally:
            os.close(reader)


class FixtureProcessTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.receipt = Path(self.directory.name) / 'requests.json'

    def line(self, stream):
        line = bytearray()
        while not line.endswith(b'\n'):
            self.assertEqual(select.select([stream], [], [], 10)[0], [stream], 'fixture event did not arrive')
            byte = os.read(stream.fileno(), 1)
            self.assertTrue(byte, 'fixture exited before its event')
            line.extend(byte)
        return line.decode().strip()

    def requests(self, endpoint):
        self.assertTrue(endpoint.startswith('http://127.0.0.1:'))
        with urllib.request.urlopen(endpoint + '/v1/models', timeout=10) as response:
            self.assertEqual(json.load(response)['data'][0]['id'], 'llama-3.3-70b-versatile')
        for stream in (False, True):
            request = urllib.request.Request(endpoint + '/v1/chat/completions',
                data=json.dumps({'stream': stream}).encode(), headers={'Content-Type': 'application/json'})
            with urllib.request.urlopen(request, timeout=10) as response:
                body = response.read().decode()
                self.assertIn('privacy transport fired', body)
                if stream:
                    self.assertIn('data: [DONE]', body)
        self.assertEqual(json.loads(self.receipt.read_text()), ['/v1/chat/completions'] * 2)

    @unittest.skipUnless(os.name == 'posix', 'native fixture callers use POSIX pipes')
    def test_actual_fixture_serves_requests_and_honors_normal_termination(self):
        child = subprocess.Popen([sys.executable, str(FIXTURE), str(self.receipt), str(os.getpid())],
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            self.requests(self.line(child.stdout))
            child.terminate()
            self.assertEqual(child.wait(timeout=10), -signal.SIGTERM)
            self.assertEqual(child.stderr.read(), '')
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=10)
            child.stdout.close()
            child.stderr.close()

    @unittest.skipUnless(sys.platform == 'linux', 'owner pidfd custody is Linux-specific')
    def test_actual_fixture_refuses_a_replaced_owner_before_creating_a_receipt(self):
        child = subprocess.run([sys.executable, str(FIXTURE), str(self.receipt), str(os.getpid() + 1)],
                               capture_output=True, text=True, timeout=10)
        self.assertNotEqual(child.returncode, 0)
        self.assertIn('owning test exited before fixture startup', child.stderr)
        self.assertEqual(child.stdout, '')
        self.assertFalse(self.receipt.exists())

    @unittest.skipUnless(sys.platform == 'linux', 'owner pidfd custody is Linux-specific')
    def test_actual_serving_fixture_exits_and_is_reaped_after_owning_process_is_killed(self):
        # Adopt this test's orphan so the regression cannot leave its own zombie.
        libc = ctypes.CDLL(None, use_errno=True)
        previous = ctypes.c_int()
        self.assertEqual(libc.prctl(37, ctypes.byref(previous)), 0)
        self.assertEqual(libc.prctl(36, 1), 0)
        self.addCleanup(libc.prctl, 36, previous.value)
        program = Path(self.directory.name) / 'owner.py'
        program.write_text('''import os, subprocess, sys, threading
def launch():
    child = subprocess.Popen([sys.executable, sys.argv[1], sys.argv[2], str(os.getpid())], stdout=subprocess.PIPE, text=True)
    print(child.pid, flush=True)
    print(child.stdout.readline().strip(), flush=True)
thread = threading.Thread(target=launch)
thread.start()
thread.join()
print("launcher-thread-exited", flush=True)
sys.stdin.buffer.read(1)
''')
        owner = subprocess.Popen([sys.executable, str(program), str(FIXTURE), str(self.receipt)],
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        pinned, child_pid = None, None
        try:
            child_pid = int(self.line(owner.stdout))
            pinned = os.pidfd_open(child_pid)
            endpoint = self.line(owner.stdout)
            self.assertEqual(self.line(owner.stdout), 'launcher-thread-exited')
            self.requests(endpoint)
            owner.kill()
            self.assertEqual(owner.wait(timeout=10), -signal.SIGKILL)
            self.assertEqual(select.select([pinned], [], [], 10)[0], [pinned], 'fixture outlived its owner')
            reaped, status = os.waitpid(child_pid, 0)
            self.assertEqual(reaped, child_pid)
            child_pid = None
            self.assertEqual(os.waitstatus_to_exitcode(status), 0)
        finally:
            if owner.poll() is None:
                owner.kill()
                owner.wait(timeout=10)
            if child_pid is not None and pinned is not None:
                signal.pidfd_send_signal(pinned, signal.SIGKILL)
                self.assertEqual(select.select([pinned], [], [], 10)[0], [pinned])
                os.waitpid(child_pid, 0)
            if pinned is not None:
                os.close(pinned)
            owner.stdin.close()
            owner.stdout.close()


if __name__ == '__main__':
    unittest.main(verbosity=2)
