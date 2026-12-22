"""Checks a launcher makes before every start of stock CometBFT.

Only the manifest-pinned executable runs, exec'd from the sealed memfd it was hashed from, and
the pending-evidence store is deleted while Comet is stopped. Comet starts from the start the app
authenticated and published: its genesis document and, for a state-sync join, its trust root.
Stores that state sync left without the block above its height get stock's offline state-sync
height first. Loaded by path from start_etna_full_node.py and etna_validator.py.
"""
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import time

# Schema 2 also pins the validators' timeout_commit floor (read only by the supervisor).
COMET_MANIFEST_SCHEMA = 2
COMET_RELEASE = "v0.40.1"
COMET_SOURCE_COMMIT = "22a34944f1b94d090d8a485433716cea8029a596"
# Backends that keep stores at <db_dir>/<name>.db in stock cometbft-db v0.14.1.
COMET_DB_BACKENDS = ("goleveldb", "pebbledb")
READ_SETTINGS = {"db_dir": "data", "db_backend": "goleveldb", "genesis_file": "config/genesis.json"}
# `taiko-client abci` publishes each start it authenticated as <app store>/comet/, replacing the
# directory by rename and never changing it in place.
PUBLISHED_START = "comet"
PUBLISHED_GENESIS = "genesis.json"
PUBLISHED_TRUST_ROOT = "state-sync.json"
PUBLICATION_POLL = 1.0  # seconds between looks for a publication
# Stock stores whose presence means Comet has run on its genesis document.
COMET_CHAIN_STORES = ("blockstore.db", "state.db")
# Packaged beside etna-signer; marks stores that state sync left without the block above its height.
COMET_IMPORT = "etna-comet-import"
# The settings that carry the trust root, set only from the app's publication, and every
# CMT_* (or CMT*) spelling of them.
STATE_SYNC_SETTINGS = ("statesync.enable", "statesync.trust_height", "statesync.trust_hash")
STATE_SYNC_NAMES = frozenset(prefix + path.upper().replace(".", "_") for prefix in ("CMT_", "CMT")
                             for path in STATE_SYNC_SETTINGS)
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


def rooted(home, path):
    """Stock rootify: an absolute path as is, a relative one under the Comet home."""
    return Path(path) if os.path.isabs(path) else Path(home) / path


def read_at(directory, name):
    """The bytes of regular file `name` in the open `directory`, or None when it is absent."""
    try:
        descriptor = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    except FileNotFoundError:
        return None
    with os.fdopen(descriptor, "rb") as source:
        if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
            raise ValueError(f"published {name} is not a regular file")
        return source.read()


def state_sync_environment(raw):
    """The CMT_STATESYNC_* overrides that hand stock Comet the published trust root; with none
    published, state sync is off, so no operator-configured trust root is ever used.
    rpc_servers and trust_period stay operator configuration."""
    if raw is None:
        return {"CMT_STATESYNC_ENABLE": "false"}
    try:
        root = json.loads(raw)
    except ValueError as error:
        raise ValueError(f"published trust root: {error}") from error
    height, digest = (root.get("trust_height"), root.get("trust_hash")) if isinstance(root, dict) else (None, None)
    if (type(height) is not int or height < 1 or not isinstance(digest, str)
            or not re.fullmatch("[0-9A-F]{64}", digest) or set(root) != {"trust_height", "trust_hash"}):
        raise ValueError(f"published trust root is not a trust height and an upper-case 32-byte hex hash: {raw!r}")
    return {"CMT_STATESYNC_ENABLE": "true", "CMT_STATESYNC_TRUST_HEIGHT": str(height),
            "CMT_STATESYNC_TRUST_HASH": digest}


def comet_environment(environment, state_sync):
    """`environment` for Comet, with the published trust root's overrides in place of every
    spelling of those settings the caller had."""
    return {**{name: value for name, value in environment.items() if name not in STATE_SYNC_NAMES}, **state_sync}


def read_published_start(store):
    """The start the app last published under `store`, as (genesis bytes, Comet environment), or
    None while none is. The directory is read through one descriptor and must still be the
    published one afterwards: the app renames a start away before deleting it, so both files
    come from one start."""
    path = Path(store) / PUBLISHED_START
    try:
        directory = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except FileNotFoundError:
        return None
    try:
        genesis = read_at(directory, PUBLISHED_GENESIS)
        trust = read_at(directory, PUBLISHED_TRUST_ROOT)
        try:
            published = os.path.samestat(os.fstat(directory), os.lstat(path))
        except FileNotFoundError:
            published = False
    finally:
        os.close(directory)
    if not published or genesis is None:
        return None
    return genesis, state_sync_environment(trust)


def await_published_start(store, label, running=lambda: True):
    """Wait for the app's published start (see read_published_start); None once running() is
    false. The app publishes only after it authenticated the start against own finalized L1."""
    waiting = False
    while running():
        published = read_published_start(store)
        if published is not None:
            return published
        if not waiting:
            print(f"{label}_waiting_for_app_start: {Path(store) / PUBLISHED_START}", flush=True)
            waiting = True
        time.sleep(PUBLICATION_POLL)
    return None


def chain_stores(home, settings):
    """The stock chain stores Comet's db_dir holds; none before Comet first ran on a genesis."""
    db_dir = rooted(home, read_setting(settings, "db_dir"))
    return db_dir, [name for name in COMET_CHAIN_STORES if os.path.lexists(db_dir / name)]


def require_state_sync_keys(home, settings, state_sync):
    """Refuse a published trust root while config.toml lacks a key it overrides: stock Comet's
    Viper applies a CMT_* override only to a key config.toml has, so the join would silently skip
    state sync or fail to start. config.toml is the operator's and is never edited."""
    missing = [path for path in STATE_SYNC_SETTINGS if path not in settings]
    if state_sync.get("CMT_STATESYNC_ENABLE") == "true" and missing:
        raise ValueError(f"the app published a state-sync trust root, but {Path(home) / 'config/config.toml'} has no "
                         f"{', '.join(missing)}: stock CometBFT applies the launcher's CMT_STATESYNC_* overrides "
                         "only to keys config.toml has; add them under [statesync] with any value, as `cometbft init` "
                         "writes them")


def signer_binary():
    """The etna-signer to run, with etna-comet-import beside it: ETNA_SIGNER_BIN, else where
    `just signer` builds both."""
    return os.environ.get("ETNA_SIGNER_BIN") or str(Path(__file__).resolve().parents[1] / "target/etna-signer/etna-signer")


def mark_state_sync_height(home, settings, label, options):
    """With Comet stopped, run `etna-comet-import mark-state-sync-height` on goleveldb stores: if
    state sync bootstrapped them but no block above its height was saved, it sets stock's offline
    state-sync height, so stock resumes block sync above it instead of panicking, and otherwise
    changes nothing. A failure is logged and Comet starts as stock would. Stores it reports without
    the commit of their height, on which stock cannot start, are refused. `options` are the
    subprocess options that run it as the Comet identity."""
    db_dir = rooted(home, read_setting(settings, "db_dir"))
    if read_setting(settings, "db_backend") != "goleveldb" or not (db_dir / "state.db").is_dir():
        return
    command = [str(Path(signer_binary()).with_name(COMET_IMPORT)), "mark-state-sync-height", "--db-dir", str(db_dir)]
    try:
        done = subprocess.run(command, capture_output=True, timeout=120, **options)
        if done.returncode != 0:
            raise ValueError(done.stderr.decode(errors="replace").strip())
        report = json.loads(done.stdout)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"{label}_state_sync_height_unchecked: {error}", flush=True)
        return
    if not isinstance(report, dict):
        return
    if report.get("missing_commit") is True:
        raise ValueError(f"state sync stopped after CometBFT saved its state at {report.get('state_height')} in "
                         f"{db_dir} and before it saved the commit for it, so stock CometBFT cannot start there: "
                         "keep the signer state, move state.db and blockstore.db aside, and on a validator also "
                         f"{Path(home) / 'data/etna-store-instance'} so that the rebuilt stores get a fresh instance "
                         "ID, and start again to join by state sync")
    if report.get("marked") is True:
        print(f"{label}_state_sync_height_marked: {report.get('state_height')}", flush=True)


def install_genesis(home, settings, genesis, label):
    """Make the published genesis document Comet's genesis_file: install it if absent, keep an
    identical one, replace a different one only while Comet's db_dir holds no chain stores (as
    after `cometbft init`), and refuse otherwise."""
    path = rooted(home, read_setting(settings, "genesis_file"))
    try:
        current = path.read_bytes()
    except FileNotFoundError:
        current = None
    if current == genesis:
        return
    if current is not None:
        db_dir, held = chain_stores(home, settings)
        if held:
            raise ValueError(f"{path} differs from the genesis document the app published, and {db_dir} holds "
                             f"{', '.join(held)} of the chain it started: move CometBFT's data directory aside "
                             "before starting another chain")
    temporary = path.with_name(f".{path.name}.{os.getpid()}")
    descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o644)
    try:
        os.fchmod(descriptor, 0o644)  # Comet may run as another identity
        view = memoryview(genesis)
        while view:
            view = view[os.write(descriptor, view):]
        os.fsync(descriptor)
    finally:
        os.close(descriptor)
    os.replace(temporary, path)
    directory = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)
    print(f"{label}_genesis_installed: {path}", flush=True)
