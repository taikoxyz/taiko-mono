"""Run the native Go commands in a private Linux filesystem and network namespace."""

import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

BASE_ENV = {"PATH": "/usr/bin:/bin", "LC_ALL": "C", "TZ": "UTC"}
GO_ENV = {
    **BASE_ENV,
    "CGO_ENABLED": "0",
    "GOCACHE": "/tmp/build-cache",
    "GOENV": "off",
    "GOMODCACHE": "/tmp/module-cache",
    "GOPATH": "/tmp/scratch/gopath",
    "GOPROXY": "off",
    "GOROOT": "/tmp/go",
    "GOSUMDB": "off",
    "GOTOOLCHAIN": "local",
    "GOVCS": "*:off",
    "GOWORK": "off",
    "TMPDIR": "/tmp/scratch",
}
SYSTEM_DIRECTORIES = ("/usr", "/bin", "/lib", "/lib64")
DEVICES = ("null", "zero", "random", "urandom")
COMMAND_TIMEOUT = 240


def run(sdk, cache, work, build_cache, scratch, arguments, stdout, stderr):
    with tempfile.TemporaryDirectory(prefix="native-jail-", dir=scratch.parent) as directory:
        root = Path(directory)
        config = root / "launch.json"
        config.write_text(json.dumps({
            "read": {"/tmp/go": str(sdk), "/tmp/module-cache": str(cache), "/tmp/native": str(work)},
            "write": {"/tmp/build-cache": str(build_cache), "/tmp/scratch": str(scratch)},
            "arguments": arguments,
        }))
        command = [
            "/usr/bin/unshare", "--user", "--map-root-user", "--mount", "--net", "--pid",
            "--fork", "--kill-child=KILL", sys.executable, "-I", "-S", "-B",
            str(Path(__file__).resolve()), str(config),
        ]
        with subprocess.Popen(
            command, env=BASE_ENV, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr,
            start_new_session=True,
        ) as child:
            try:
                return child.wait(timeout=COMMAND_TIMEOUT)
            except BaseException as error:
                try:
                    os.killpg(child.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                child.wait()
                if isinstance(error, subprocess.TimeoutExpired):
                    print("isolated Go command timed out", file=stderr, flush=True)
                    return 124
                raise


def _mount(*arguments):
    subprocess.run(
        ["/usr/bin/mount", *map(str, arguments)],
        check=True, env=BASE_ENV, stdin=subprocess.DEVNULL,
    )


def _bind(root, source, target, flags):
    source = Path(source)
    destination = root / target.lstrip("/")
    destination.parent.mkdir(parents=True, exist_ok=True)
    if source.is_dir():
        destination.mkdir()
    else:
        destination.touch()
    _mount("--bind", source, destination)
    _mount("-o", f"remount,bind,{flags}", destination)


def _inside(config):
    config = Path(config)
    root = config.parent
    spec = json.loads(config.read_text())
    _mount("--make-rprivate", "/")
    _mount("--bind", root, root)
    for directory in ("tmp", "dev", "proc", "etc"):
        (root / directory).mkdir()
    _mount("-t", "tmpfs", "-o", "mode=1777,nosuid,nodev", "tmpfs", root / "tmp")
    for directory in SYSTEM_DIRECTORIES:
        if Path(directory).exists():
            _bind(root, Path(directory).resolve(), directory, "ro,nosuid,nodev")
    for device in DEVICES:
        path = f"/dev/{device}"
        _bind(root, path, path, "ro,nosuid")
    for destination, source in spec["read"].items():
        _bind(root, source, destination, "ro,nosuid,nodev")
    for destination, source in spec["write"].items():
        _bind(root, source, destination, "rw,nosuid,nodev")
    (root / "etc/passwd").write_text("root:x:0:0:root:/nonexistent:/bin/false\n")
    (root / "etc/group").write_text("root:x:0:\n")
    (root / "etc/nsswitch.conf").write_text("passwd: files\ngroup: files\nhosts: files\n")
    (root / "dev/fd").symlink_to("/proc/self/fd")
    _mount("-t", "proc", "-o", "nosuid,nodev,noexec", "proc", root / "proc")
    config.unlink()
    _mount("-o", "remount,bind,ro,nosuid,nodev", root)
    os.chroot(root)
    os.chdir("/tmp/native/test")
    command = [
        "/usr/bin/setpriv", "--no-new-privs", "--bounding-set=-all", "--inh-caps=-all",
        "--ambient-caps=-all", "--", "/tmp/go/bin/go", *spec["arguments"],
    ]
    os.execve(command[0], command, GO_ENV)


if __name__ == "__main__":
    _inside(sys.argv[1])
