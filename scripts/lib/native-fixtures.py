"""Install only the native fixture toolchain, preserving prior host state."""
import argparse
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile


def command(*args, **kwargs):
    package = args[0] == "apt-get"
    return subprocess.check_output(args, text=True, timeout=None if package else 30, start_new_session=package, **kwargs).strip()


@contextlib.contextmanager
def locked(path):
    descriptor = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.geteuid():
            raise ValueError("unqualified native fixture lock")
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(descriptor)


@contextlib.contextmanager
def deferred_signals():
    interrupted = []
    with contextlib.ExitStack() as handlers:
        for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            handlers.callback(signal.signal, number, signal.getsignal(number))
            signal.signal(number, lambda number, _frame: interrupted.append(number))
        yield interrupted


def verify_go(directory, version):
    go, formatter = directory / "bin/go", directory / "bin/gofmt"
    if not command(str(go), "version").startswith(f"go version go{version} "):
        raise ValueError("staged Go binary version differs")
    if command(str(go), "version", str(formatter)) != f"{formatter}: go{version}":
        raise ValueError("staged formatter identity differs")
    if command(str(formatter), input="package main\nfunc main(){ }\n") != "package main\n\nfunc main() {}":
        raise ValueError("staged formatter output differs")


def install_go(archive, version, digest, destination=Path("/usr/local/go")):
    with locked(destination.parent / ".burin-go-install.lock"), deferred_signals() as interrupted:
        with archive.open("rb") as source:
            if hashlib.file_digest(source, "sha256").hexdigest() != digest:
                raise ValueError("Go archive digest differs")
        try:
            info = destination.lstat()
        except FileNotFoundError:
            info = None
        if info is not None and not stat.S_ISDIR(info.st_mode):
            raise ValueError("redirected Go installation")
        staging = Path(tempfile.mkdtemp(prefix=".burin-go-", dir=destination.parent))
        previous = staging / "previous"
        committed = False
        try:
            with tarfile.open(archive) as source:
                source.extractall(staging, filter="data")
            candidate = staging / "go"
            if not stat.S_ISDIR(candidate.lstat().st_mode):
                raise ValueError("redirected staged Go installation")
            verify_go(candidate, version)
            if interrupted:
                raise InterruptedError("Go extraction settled after interruption")
            if info is not None:
                destination.rename(previous)
            try:
                candidate.rename(destination)
                verify_go(destination, version)
                if interrupted:
                    raise InterruptedError("Go installation settled after interruption")
            except BaseException:
                try:
                    if destination.exists():
                        shutil.rmtree(destination)
                    if previous.exists():
                        previous.rename(destination)
                except OSError as error:
                    raise ValueError(f"Go rollback retained previous installation at {previous}") from error
                raise
            committed = True
        finally:
            if committed or not previous.exists():
                shutil.rmtree(staging)


def postgres_tools(major):
    directory = Path(command("pg_config", "--bindir"))
    if not directory.is_absolute():
        raise ValueError("unqualified PostgreSQL binary directory")
    versions = {}
    for tool in ("postgres", "initdb", "pg_ctl", "psql", "createdb"):
        version = command(str(directory / tool), "--version")
        match = re.search(r"\(PostgreSQL\) (\d+)\.", version)
        if not match or int(match[1]) < major:
            raise ValueError(f"PostgreSQL {tool} requires version {major}+")
        versions[tool] = int(match[1])
    if len(set(versions.values())) != 1:
        raise ValueError("mixed PostgreSQL tool versions")
    return {"binaryDirectory": str(directory), "major": versions["postgres"], "tools": len(versions)}


def custody(root=Path("/")):
    for name in ("etc/postgresql", "var/lib/postgresql"):
        path = root / name
        try:
            info = path.lstat()
        except FileNotFoundError:
            continue
        if not stat.S_ISDIR(info.st_mode) or any(path.iterdir()):
            raise ValueError("configured PostgreSQL database or unmeasured storage")
    processes = command("ps", "-e", "-o", "comm=").splitlines()
    if not processes or any(Path(value.strip()).name in {"postgres", "postmaster"} for value in processes):
        raise ValueError("active or unmeasured PostgreSQL processes")
    units = command("systemctl", "list-units", "--all", "--type=service", "--plain", "--no-legend", "--no-pager")
    if not units:
        raise ValueError("empty system service census")
    for line in units.splitlines():
        fields = line.split()
        if len(fields) < 4:
            raise ValueError("incomplete system service census")
        if not fields[0].startswith("postgresql"):
            continue
        if fields[1] not in {"loaded", "masked"} or fields[2] not in {"inactive", "failed"}:
            raise ValueError("active or unmeasured PostgreSQL service")
    states = {}
    files = command("systemctl", "list-unit-files", "--type=service", "--no-legend", "--no-pager")
    if not files:
        raise ValueError("empty service file census")
    for line in files.splitlines():
        fields = line.split()
        if len(fields) not in (2, 3):
            raise ValueError("incomplete service file census")
        if not fields[0].startswith("postgresql"):
            continue
        if fields[1] not in {"disabled", "masked", "masked-runtime", "static", "indirect"}:
            raise ValueError("enabled or unmeasured PostgreSQL unit")
        states[fields[0]] = fields[1]
    return states


def snapshot(path):
    parent = Path(path.anchor)
    for component in path.parent.parts[1:]:
        parent /= component
        try:
            info = parent.lstat()
        except FileNotFoundError:
            break
        if not stat.S_ISDIR(info.st_mode):
            raise ValueError("redirected bootstrap configuration parent")
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.geteuid():
        raise ValueError("redirected bootstrap configuration")
    return path.read_bytes(), info


def restore(path, saved):
    if saved is None:
        path.unlink(missing_ok=True)
    else:
        data, info = saved
        path.write_bytes(data)
        os.chmod(path, stat.S_IMODE(info.st_mode))
        os.chown(path, info.st_uid, info.st_gid)
        os.utime(path, ns=(info.st_atime_ns, info.st_mtime_ns))


def links(root):
    found = {}
    def fail(error):
        raise error
    for directory in (root / "etc/systemd/system", *(root / "etc").glob("rc[0-6S].d")):
        for parent, folders, files in os.walk(directory, followlinks=False, onerror=fail):
            for name in folders + files:
                if re.fullmatch(r"postgresql(?:@.*)?\.service|[SK]\d\dpostgresql", name):
                    path = Path(parent) / name
                    if not stat.S_ISLNK(path.lstat().st_mode):
                        raise ValueError("configured PostgreSQL service override")
                    found[path] = os.readlink(path)
    return found


def restore_links(root, previous):
    # Restore boot links before releasing the top-level manual masks.
    for path, target in sorted(links(root).items(), key=lambda item: item[0].parent == root / "etc/systemd/system"):
        if previous.get(path) != target:
            path.unlink()
    for path, target in previous.items():
        if not path.is_symlink():
            path.symlink_to(target)


def install(major, root=Path("/")):
    before = custody(root)
    try:
        return postgres_tools(major), False
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    masks = [root / "etc/systemd/system" / name for name in ("postgresql.service", "postgresql@.service")]
    prior_links = links(root)
    if any(path in prior_links and prior_links[path] != "/dev/null" for path in masks):
        raise ValueError("configured PostgreSQL service override")
    for path in masks:
        state = root / "var/lib/systemd/deb-systemd-helper-masked" / path.name
        try:
            state.lstat()
        except FileNotFoundError:
            continue
        raise ValueError("package-managed PostgreSQL mask cannot be preserved")
    policy = root / "usr/sbin/policy-rc.d"
    cluster = root / "etc/postgresql-common/createcluster.conf"
    saved_policy, saved_cluster = snapshot(policy), snapshot(cluster)
    with deferred_signals() as interrupted, contextlib.ExitStack() as transaction:
        transaction.callback(command, "systemctl", "daemon-reload")
        transaction.callback(restore, policy, saved_policy)
        transaction.callback(restore, cluster, saved_cluster)
        transaction.callback(restore_links, root, prior_links)
        policy.write_text("#!/bin/sh\nexit 101\n")
        policy.chmod(0o755)
        cluster.parent.mkdir(parents=True, exist_ok=True)
        cluster.write_text("create_main_cluster = false\n")
        for path in masks:
            if path not in prior_links:
                path.symlink_to("/dev/null")
        command("systemctl", "daemon-reload")
        environment = dict(os.environ, DEBIAN_FRONTEND="noninteractive", UCF_FORCE_CONFFOLD="1", NEEDRESTART_MODE="l")
        if interrupted:
            raise InterruptedError("package preparation settled after interruption")
        command("apt-get", "update", env=environment)
        if interrupted:
            raise InterruptedError("package update settled after interruption")
        command("apt-get", "install", "-y", "--no-install-recommends", f"postgresql-{major}", f"postgresql-client-{major}", "libpq-dev", env=environment)
        custody(root)
    after = custody(root)
    if any(after.get(name) != value for name, value in before.items()) or links(root) != prior_links:
        raise ValueError("PostgreSQL service state was not preserved")
    if interrupted:
        raise InterruptedError("package transaction settled after interruption")
    return postgres_tools(major), True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("check", "guard", "install", "install-go"))
    parser.add_argument("value")
    parser.add_argument("version", nargs="?")
    parser.add_argument("digest", nargs="?")
    args = parser.parse_args()
    if args.mode == "install-go":
        if os.geteuid() != 0 or not args.version or not args.digest:
            raise ValueError("Go installation requires root, version and digest")
        install_go(Path(args.value), args.version, args.digest)
        print(json.dumps({"schema": "burin.native_fixture_go.v1", "decision": "qualified", "version": args.version}))
        return
    major = int(args.value)
    if major < 1:
        raise ValueError("invalid PostgreSQL major")
    if args.mode == "check":
        result = postgres_tools(major)
    elif args.mode == "guard":
        result = {"services": custody()}
    else:
        if os.geteuid() != 0:
            raise ValueError("native fixture installation requires root")
        with locked("/run/lock/burin-native-fixtures.lock"):
            tools, installed = install(major)
        result = dict(tools, installed=installed)
    print(json.dumps(dict(schema="burin.native_fixture_postgres.v1", decision="eligible" if args.mode == "guard" else "qualified", **result), sort_keys=True))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError, tarfile.TarError) as error:
        print(json.dumps({"schema": "burin.native_fixture_postgres.v1", "decision": "failed", "reason": str(error) if type(error) is ValueError else type(error).__name__}, sort_keys=True))
        sys.exit(1)
