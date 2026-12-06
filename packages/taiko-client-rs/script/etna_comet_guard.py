"""Checks a launcher makes before every start of stock CometBFT.

Only the manifest-pinned executable runs, exec'd from the sealed memfd it was hashed from
(CONS-3.1-1), and the pending-evidence store is deleted while Comet is stopped (CONS-3.1-10).
Loaded by path from start_etna_full_node.py and etna_validator.py.
"""
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import sys

# Schema 2 also pins the validators' timeout_commit floor (read only by the supervisor).
COMET_MANIFEST_SCHEMA = 2
COMET_RELEASE = "v0.40.1"
COMET_SOURCE_COMMIT = "22a34944f1b94d090d8a485433716cea8029a596"
# Backends that keep stores at <db_dir>/<name>.db in stock cometbft-db v0.14.1.
COMET_DB_BACKENDS = ("goleveldb", "pebbledb")
READ_SETTINGS = {"db_dir": "data", "db_backend": "goleveldb"}
# MFD_EXEC (Linux 6.3) keeps a memfd executable under vm.memfd_noexec = 1; older kernels refuse it.
MFD_EXEC = getattr(os, "MFD_EXEC", 0x10)
EXECUTABLE_SEALS = (getattr(fcntl, "F_SEAL_SEAL", 0) | getattr(fcntl, "F_SEAL_SHRINK", 0)
                    | getattr(fcntl, "F_SEAL_GROW", 0) | getattr(fcntl, "F_SEAL_WRITE", 0))


def comet_platform():
    """This host's platform as the deployment manifest names it, such as linux/amd64."""
    machine = os.uname().machine.lower()
    return f"{sys.platform}/{dict(x86_64='amd64', aarch64='arm64').get(machine, machine)}"


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as source:
        for block in iter(lambda: source.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def load_manifest():
    """The deployment manifest for CometBFT v0.40.1 at its source commit; others are refused."""
    path = Path(os.environ.get("ETNA_COMET_MANIFEST", str(Path(__file__).resolve().parents[1] / "comet-manifest.json")))
    try:
        manifest = json.loads(path.read_bytes())
    except (OSError, ValueError) as error:
        raise ValueError(f"CometBFT deployment manifest {path}: {error}") from error
    if (not isinstance(manifest, dict) or manifest.get("schema") != COMET_MANIFEST_SCHEMA
            or manifest.get("release") != COMET_RELEASE or manifest.get("source_commit") != COMET_SOURCE_COMMIT
            or not isinstance(manifest.get("platforms"), dict)):
        raise ValueError(f"{path} is not a schema {COMET_MANIFEST_SCHEMA} manifest for CometBFT {COMET_RELEASE} {COMET_SOURCE_COMMIT}")
    return manifest


def executable_path(descriptor):
    """The path that execs the open file `descriptor` itself, never a name resolved again."""
    return f"/proc/self/fd/{descriptor}"


def sealed_memfd():
    """A fresh close-on-exec memfd that can be sealed and executed."""
    flags = os.MFD_CLOEXEC | os.MFD_ALLOW_SEALING
    try:
        return os.memfd_create("cometbft", flags | MFD_EXEC)
    except OSError as error:
        if error.errno != errno.EINVAL:
            raise
        return os.memfd_create("cometbft", flags)


def sealed_comet_executable(manifest, name):
    """An open, sealed memfd copy of executable `name` whose digest the manifest pins, so the
    bytes hashed are exactly the bytes started; needs Linux memfd_create."""
    platform = comet_platform()
    entry = manifest["platforms"].get(platform)
    if not isinstance(entry, dict) or not isinstance(entry.get("sha256"), str) or len(entry["sha256"]) != 64:
        reason = manifest.get("unsupported_platforms", {}).get(platform, "the manifest names no executable for it")
        raise ValueError(f"no official CometBFT {COMET_RELEASE} executable for {platform}: {reason} (CONS-3.1-1)")
    found = name if os.sep in name else shutil.which(name)
    if found is None:
        raise ValueError(f"CometBFT executable {name} not found")
    executable = Path(found).resolve(strict=True)
    if not hasattr(os, "memfd_create") or not EXECUTABLE_SEALS:
        raise ValueError(f"starting exactly the hashed CometBFT executable needs Linux memfd_create and sealing, "
                         f"not available on {platform} (CONS-3.1-1)")
    source = os.open(executable, os.O_RDONLY | os.O_CLOEXEC)
    try:
        if not stat.S_ISREG(os.fstat(source).st_mode):
            raise ValueError(f"CometBFT executable {executable} is not a regular file")
        sealed = sealed_memfd()
        try:
            digest = hashlib.sha256()
            while chunk := os.read(source, 1 << 20):
                digest.update(chunk)
                view = memoryview(chunk)
                while view:
                    view = view[os.write(sealed, view):]
            fcntl.fcntl(sealed, fcntl.F_ADD_SEALS, EXECUTABLE_SEALS)
        except BaseException:
            os.close(sealed)
            raise
    finally:
        os.close(source)
    if digest.hexdigest() != entry["sha256"]:
        os.close(sealed)
        raise ValueError(f"CometBFT executable {executable} has sha256 {digest.hexdigest()}, not the {platform} "
                         f"digest {entry['sha256']} the deployment manifest pins (CONS-3.1-1)")
    return sealed


def config_values(config):
    """Every value config.toml gives each Viper path; one path can have several spellings."""
    found = {}

    def walk(table, prefix=""):
        for key, value in table.items():
            path = prefix + key.lower()
            found.setdefault(path, []).append(value)
            if isinstance(value, dict):
                walk(value, path + ".")
    walk(config)
    return found


def env_values(path):
    """Every nonempty CMT_* (or CMT*) override of a string setting."""
    suffix = path.upper().replace(".", "_").replace("-", "_")
    return [(name, os.environ[name]) for name in ("CMT_" + suffix, "CMT" + suffix) if os.environ.get(name, "")]


def read_setting(settings, path):
    """The one value stock Comet uses for an unpinned string setting; disagreeing candidates refuse."""
    values = (settings.get(path) or [READ_SETTINGS[path]]) + [value for _, value in env_values(path)]
    if len({repr(value) for value in values}) != 1 or not all(isinstance(value, str) and value for value in values):
        raise ValueError(f"CometBFT {path} is ambiguous or invalid across config.toml and CMT_* overrides: "
                         f"{sorted({repr(value) for value in values})}")
    return values[0]


def evidence_store(home, settings):
    """Stock cometbft-db's evidence pool store, <db_dir>/evidence.db under the Comet home."""
    if read_setting(settings, "db_backend") not in COMET_DB_BACKENDS:
        raise ValueError(f"CometBFT db_backend must be one of {COMET_DB_BACKENDS}")
    db_dir = read_setting(settings, "db_dir")
    return (Path(db_dir) if os.path.isabs(db_dir) else Path(home) / db_dir) / "evidence.db"


def remove_pending_evidence(store, label):
    """Durably delete the pending-evidence store, refusing a symlink; CometBFT must be stopped."""
    try:
        metadata = os.lstat(store)
    except FileNotFoundError:
        return
    if stat.S_ISLNK(metadata.st_mode):
        raise ValueError(f"pending-evidence store {store} must not be a symlink")
    if stat.S_ISDIR(metadata.st_mode):
        shutil.rmtree(store)
    else:
        os.unlink(store)
    directory = os.open(Path(store).parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)
    print(f"{label}_pending_evidence_removed: {store}", flush=True)
