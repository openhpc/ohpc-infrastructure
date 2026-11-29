# WSGI webhook handler for GitHub -> OBS integration
#
# Receives GitHub push webhooks, validates HMAC-SHA256 signatures and
# determines which OBS packages need rebuilding. The request is answered
# right away. A single worker thread runs the osc service remoterun /
# unlock commands afterwards, one push after the other.
#
# Deployed by Ansible to /srv/www/trigger/webhooks/webhooks.py
# Apache mod_wsgi calls the ``application`` callable directly.
#
# All logging goes to stderr (Apache error log).

import hashlib
import hmac
import json
import logging
import os
import queue
import re
import subprocess
import sys
import threading
import time
import traceback
import xml.etree.ElementTree as ET

# ---------------------------------------------------------------------------
# Logging — stderr only (captured by Apache error log)
# ---------------------------------------------------------------------------

logging.basicConfig(
    stream=sys.stderr,
    level=logging.DEBUG,
    format="%(asctime)s %(levelname)s %(message)s",
)
log = logging.getLogger("webhooks")

# ---------------------------------------------------------------------------
# Configuration — deferred so a broken config never kills the module import
# ---------------------------------------------------------------------------

_HERE = os.path.dirname(os.path.abspath(__file__))
_INIT_ERROR = None
CONFIG = None
SECRET = None
OBS_API = None
BRANCHES = {}

DEFAULT_COMPILER = "gnu15"
DEFAULT_MPI = "openmpi5"
COMPILER_DEPENDENT = set()
MPI_DEPENDENT = set()

OSC_TIMEOUT = 120
OSC_ATTEMPTS = 3
OSC_RETRY_PAUSE = 30
# A new Factory project or a newly locked one is noticed after this time
# without a restart of Apache.
VERSION_CACHE_SECONDS = 600

_VERSIONS = None
_VERSIONS_TIME = 0.0
_JOBS = queue.Queue()
_WORKER = None
_WORKER_LOCK = threading.Lock()


def _run_osc(*args):
    """Run an osc command and return (returncode, stdout, stderr).

    The OBS API regularly does not answer within OSC_TIMEOUT when the server
    is busy. The command is run again in that case. The return code is None
    if every attempt timed out.
    """
    cmd = ["osc", "-A", OBS_API] + list(args)
    for attempt in range(1, OSC_ATTEMPTS + 1):
        log.info("running: %s", " ".join(cmd))
        try:
            result = subprocess.run(  # noqa: UP022
                cmd,
                # The OBS server runs Python 3.6. Its subprocess.run() raises
                # TypeError for capture_output= and text=, which were added in
                # Python 3.7.
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                universal_newlines=True,  # noqa: UP021
                timeout=OSC_TIMEOUT,
                check=False,
            )
        except subprocess.TimeoutExpired:
            log.warning(
                "osc timed out after %d seconds (attempt %d of %d): %s",
                OSC_TIMEOUT,
                attempt,
                OSC_ATTEMPTS,
                " ".join(cmd),
            )
            if attempt < OSC_ATTEMPTS:
                time.sleep(OSC_RETRY_PAUSE)
            continue
        if result.returncode != 0:
            log.error(
                "osc failed (rc=%d): %s\nstderr: %s",
                result.returncode,
                " ".join(cmd),
                result.stderr,
            )
        else:
            log.debug("osc ok: %s\nstdout: %s", " ".join(cmd), result.stdout.strip())
        return result.returncode, result.stdout, result.stderr

    log.error("osc gave up after %d attempts: %s", OSC_ATTEMPTS, " ".join(cmd))
    return None, "", ""


def _is_project_locked(subproject):
    """Return True if the OBS project has <lock><enable/></lock>."""
    rc, stdout, _ = _run_osc("meta", "prj", subproject)
    if rc is None:
        # Treating a timeout as "unlocked" would send the rebuilds to a
        # released project whenever the OBS API is slow.
        raise RuntimeError(f"Timed out reading the meta data of {subproject}")
    if rc != 0:
        log.warning("cannot read meta for %s, assuming unlocked", subproject)
        return False
    try:
        root = ET.fromstring(stdout)
    except ET.ParseError:
        log.warning("cannot parse meta XML for %s, assuming unlocked", subproject)
        return False
    lock = root.find("lock")
    return bool(lock is not None and lock.find("enable") is not None)


def _discover_versions(branches_config):
    """Query OBS to find the latest Factory version for each branch.

    Runs ``osc ls`` once to get all projects, then filters for
    ``<Project>:<X.Y>:Factory`` patterns and picks the highest version.
    If a branch entry includes a ``version`` key it is used as-is
    (manual pin).
    """
    rc, stdout, _ = _run_osc("ls")
    if rc != 0:
        raise RuntimeError(
            "Failed to list OBS projects. Is osc configured and the OBS API reachable?"
        )

    all_projects = [p.strip() for p in stdout.splitlines() if p.strip()]
    result = {}

    for key, info in branches_config.items():
        project = info["project"]

        # Allow manual version pin
        if "version" in info:
            result[key] = dict(info)
            log.info("branch %s: using pinned version %s", key, info["version"])
            continue

        # Match <Project>:<X.Y>:Factory (skip update branches like 3.3.1)
        pattern = re.compile(r"^" + re.escape(project) + r":(\d+\.\d+):Factory$")
        versions = []
        for proj_name in all_projects:
            m = pattern.match(proj_name)
            if m:
                ver_str = m.group(1)
                ver_tuple = tuple(int(x) for x in ver_str.split("."))
                versions.append((ver_tuple, ver_str))

        if not versions:
            log.warning(
                "branch %s: no Factory subprojects found for %s, skipping", key, project
            )
            continue

        versions.sort(reverse=True)

        # Pick the highest version whose project is not locked
        latest = None
        for _, ver_str in versions:
            subproj = f"{project}:{ver_str}:Factory"
            if _is_project_locked(subproj):
                log.info("branch %s: skipping %s (locked)", key, subproj)
                continue
            latest = ver_str
            break

        if latest is None:
            log.warning(
                "branch %s: all Factory subprojects for %s are locked, skipping",
                key,
                project,
            )
            continue

        log.info(
            "branch %s: discovered latest %s:%s:Factory",
            key,
            project,
            latest,
        )
        # Preserve any per-branch overrides (e.g. default_compiler/default_mpi)
        # that came from the config alongside the discovered version.
        extra = {k: v for k, v in info.items() if k not in ("project", "version")}
        result[key] = {"project": project, "version": latest, **extra}

    return result


def _load_config():
    """Load configuration and secret without contacting OBS."""
    global CONFIG, SECRET, OBS_API, BRANCHES
    global DEFAULT_COMPILER, DEFAULT_MPI, COMPILER_DEPENDENT, MPI_DEPENDENT

    config_path = os.path.join(_HERE, "webhooks.json")
    if not os.path.isfile(config_path):
        raise FileNotFoundError(
            f"Webhook config file not found: {config_path}\n"
            "Deploy webhooks.json next to webhooks.py."
        )
    with open(config_path, "r") as fp:
        CONFIG = json.load(fp)

    secret_path = os.path.join(_HERE, "webhooks.secret")
    if not os.path.isfile(secret_path):
        raise FileNotFoundError(
            f"Webhook secret file not found: {secret_path}\n"
            "Create this file manually on the server with the GitHub "
            "webhook secret (mode 0600, owned by root).\n"
            "Example:\n"
            "  echo 'your-secret-here' > "
            "/srv/www/trigger/webhooks/webhooks.secret\n"
            "  chmod 0600 /srv/www/trigger/webhooks/webhooks.secret"
        )
    with open(secret_path, "r") as sf:
        secret_text = sf.read().strip()
    if not secret_text:
        raise ValueError(
            f"Webhook secret file is empty: {secret_path}\n"
            "The file must contain the GitHub webhook secret string."
        )
    SECRET = secret_text.encode("utf-8")

    OBS_API = CONFIG["obs_api"]
    DEFAULT_COMPILER = CONFIG.get("default_compiler", "gnu15")
    DEFAULT_MPI = CONFIG.get("default_mpi", "openmpi5")
    COMPILER_DEPENDENT = set(CONFIG.get("compiler_dependent", []))
    MPI_DEPENDENT = set(CONFIG.get("mpi_dependent", []))

    # Resolve the effective compiler/MPI family per branch, falling back to
    # the global defaults when a branch does not override them.
    BRANCHES = {}
    for bkey, binfo in CONFIG.get("branches", {}).items():
        # hdf5 and scotch are built per compiler on 2.x and per compiler and
        # MPI family on 3.x and 4.x. A branch therefore lists the packages
        # that it builds differently from the global lists.
        branch_compiler = set(binfo.get("compiler_dependent", []))
        branch_mpi = set(binfo.get("mpi_dependent", []))
        BRANCHES[bkey] = dict(
            binfo,
            compiler=binfo.get("default_compiler", DEFAULT_COMPILER),
            mpi=binfo.get("default_mpi", DEFAULT_MPI),
            compiler_dependent=(COMPILER_DEPENDENT | branch_compiler) - branch_mpi,
            mpi_dependent=(MPI_DEPENDENT | branch_mpi) - branch_compiler,
        )

    log.info("config loaded: obs_api=%s", OBS_API)
    for bkey, binfo in BRANCHES.items():
        log.info(
            "branch %s: project=%s compiler=%s mpi=%s",
            bkey,
            binfo["project"],
            binfo["compiler"],
            binfo["mpi"],
        )
    log.debug("global defaults: compiler=%s mpi=%s", DEFAULT_COMPILER, DEFAULT_MPI)
    log.debug("compiler_dependent packages: %s", sorted(COMPILER_DEPENDENT))
    log.debug("mpi_dependent packages: %s", sorted(MPI_DEPENDENT))


# Try to load config eagerly so errors show up at startup.  If it fails,
# store the error and report it on every request instead of crashing the
# module import (which mod_wsgi caches silently).
#
# The Factory versions are not discovered here. The osc calls for that take
# up to a minute on a busy server, and GitHub gives up on a delivery after
# 10 seconds.
try:
    _load_config()
except Exception:
    _INIT_ERROR = traceback.format_exc()
    log.exception("config load failed")


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _tag_package(category, package, branch_info):
    """Apply compiler/MPI family suffix based on package lists or category.

    Returns the tagged package name used in OBS.
    """
    compiler = branch_info["compiler"]
    mpi = branch_info["mpi"]
    if package in branch_info["compiler_dependent"]:
        tagged = f"{package}-{compiler}"
        log.debug(
            "tag %s/%s -> %s (compiler_dependent list)", category, package, tagged
        )
        return tagged
    if package in branch_info["mpi_dependent"]:
        tagged = f"{package}-{compiler}-{mpi}"
        log.debug("tag %s/%s -> %s (mpi_dependent list)", category, package, tagged)
        return tagged

    # Fall back to directory-based tagging
    if category == "serial-libs":
        tagged = f"{package}-{compiler}"
        log.debug("tag %s/%s -> %s (serial-libs dir)", category, package, tagged)
        return tagged
    if category == "parallel-libs":
        tagged = f"{package}-{compiler}-{mpi}"
        log.debug("tag %s/%s -> %s (parallel-libs dir)", category, package, tagged)
        return tagged

    log.debug("tag %s/%s -> %s (standalone)", category, package, package)
    return package


def _extract_packages(commits, branch_info):
    """Scan commit file lists and return a set of OBS package names."""
    packages = set()
    for commit in commits:
        sha = commit.get("id", "unknown")[:8]
        for key in ("added", "modified", "removed"):
            for path in commit.get(key, []):
                log.debug("commit %s: %s %s", sha, key, path)
                m = re.match(r"^components/([^/]+)/([^/]+)/", path)
                if m:
                    category, pkg = m.group(1), m.group(2)
                    packages.add(_tag_package(category, pkg, branch_info))
                # 2.x keeps the recipes in docs/recipes, 3.x and 4.x in docs/install
                elif re.match(r"^docs/(recipes|install)/", path):
                    packages.add("docs")
                elif re.match(r"^tests/", path):
                    packages.add("test-suite")
    log.debug("extracted packages: %s", sorted(packages))
    return packages


def _map_branch(ref):
    """Map a git ref like "refs/heads/3.x" to a configured branch or None."""
    if not ref or not ref.startswith("refs/heads/"):
        return None

    branch_name = ref.split("/", 2)[2]
    log.debug("_map_branch: ref=%s branch_name=%s", ref, branch_name)
    return branch_name if branch_name in BRANCHES else None


def _branch_versions():
    """Return the discovered Factory version of each branch.

    Only the worker thread calls this function.
    """
    global _VERSIONS, _VERSIONS_TIME

    age = time.monotonic() - _VERSIONS_TIME
    if _VERSIONS is not None and age < VERSION_CACHE_SECONDS:
        return _VERSIONS

    try:
        _VERSIONS = _discover_versions(BRANCHES)
        _VERSIONS_TIME = time.monotonic()
    except RuntimeError:
        if _VERSIONS is None:
            raise
        log.exception("version discovery failed, using the previous result")
    return _VERSIONS


def _subproject(branch_key):
    """Return the OBS Factory project of a branch or None."""
    info = _branch_versions().get(branch_key)
    if info is None:
        return None

    project = info["project"]
    version = info["version"]

    # Detect update branches like "3.4.1"
    update = re.match(r"^(\d+\.\d+)\.(\d+)$", version)
    if update:
        base, micro = update.group(1), update.group(2)
        return f"{project}:{base}:Update{micro}:Factory"
    return f"{project}:{version}:Factory"


def _unlock_package(subproject, package):
    """Unlock a package and remove the marker file."""
    log.info("unlocking %s/%s", subproject, package)
    _run_osc(
        "unlock",
        subproject,
        package,
        "-m",
        "obs-trigger: releasing first build",
    )
    _run_osc("rremove", "-f", subproject, package, "_obs_config_ready_for_build")


def _process_rebuilds(subproject, packages):
    """Trigger rebuilds and unlock packages."""
    for package in packages:
        log.info("triggering rebuild: %s %s", subproject, package)
        _run_osc("service", "remoterun", subproject, package)

        # Check for lock marker
        rc, stdout, _ = _run_osc("list", subproject, package)
        if rc != 0:
            continue
        if "_obs_config_ready_for_build" not in stdout:
            log.debug("no lock marker for %s/%s, skipping unlock", subproject, package)
            continue

        _unlock_package(subproject, package)

        # Check linked (child) packages
        rc, stdout, _ = _run_osc(
            "api",
            "-X",
            "POST",
            f"/source/{subproject}/{package}?cmd=showlinked",
        )
        if rc != 0 or not stdout:
            continue

        try:
            root = ET.fromstring(stdout)
        except ET.ParseError:
            log.error("failed to parse showlinked XML for %s", package)
            continue

        children = list(root.iter("package"))
        log.debug(
            "showlinked returned %d linked packages for %s", len(children), package
        )
        for elem in children:
            child_project = elem.get("project", "")
            child_name = elem.get("name", "")
            if child_project != subproject or not child_name:
                log.debug(
                    "skipping linked package %s/%s (wrong project)",
                    child_project,
                    child_name,
                )
                continue
            log.debug("checking child package %s/%s", subproject, child_name)

            rc2, child_stdout, _ = _run_osc(
                "list",
                subproject,
                child_name,
            )
            if rc2 == 0 and "_obs_config_ready_for_build" in child_stdout:
                _unlock_package(subproject, child_name)


def _worker():
    """Process the queued pushes one after the other."""
    while True:
        branch_key, packages = _JOBS.get()
        # An exception that ends this thread would leave every later push
        # in the queue forever.
        try:
            subproject = _subproject(branch_key)
            if subproject is None:
                log.error(
                    "no unlocked Factory project for branch %s, dropping %s",
                    branch_key,
                    packages,
                )
                continue
            log.info("processing: subproject=%s packages=%s", subproject, packages)
            _process_rebuilds(subproject, packages)
            log.info("finished: subproject=%s packages=%s", subproject, packages)
        except Exception:
            log.exception("rebuild of %s for branch %s failed", packages, branch_key)


def _enqueue(branch_key, packages):
    """Queue a push for the worker thread and start the thread if needed."""
    global _WORKER

    _JOBS.put((branch_key, packages))
    with _WORKER_LOCK:
        if _WORKER is None or not _WORKER.is_alive():
            _WORKER = threading.Thread(target=_worker, daemon=True)
            _WORKER.start()


# ---------------------------------------------------------------------------
# WSGI application
# ---------------------------------------------------------------------------


def application(environ, start_response):
    """WSGI entry point for mod_wsgi / Apache."""

    # If config failed to load, return the error on every request so it
    # is visible in both the HTTP response and the Apache error log.
    if _INIT_ERROR:
        log.error("returning 500 due to config error:\n%s", _INIT_ERROR)
        start_response(
            "500 Internal Server Error",
            [
                ("Content-Type", "text/plain"),
            ],
        )
        return [("webhooks.py failed to initialise.\n\n" + _INIT_ERROR).encode()]

    method = environ.get("REQUEST_METHOD", "GET")
    remote = environ.get("REMOTE_ADDR", "unknown")
    log.debug("request: method=%s remote=%s", method, remote)

    if method != "POST":
        start_response(
            "405 Method Not Allowed",
            [
                ("Content-Type", "application/json"),
                ("Allow", "POST"),
            ],
        )
        return [json.dumps({"error": "method not allowed"}).encode()]

    # Read request body
    try:
        length = int(environ.get("CONTENT_LENGTH", 0))
    except (ValueError, TypeError):
        length = 0
    body = environ["wsgi.input"].read(length)

    # Validate HMAC-SHA256
    sig_header = environ.get("HTTP_X_HUB_SIGNATURE_256", "")
    if not sig_header.startswith("sha256="):
        log.warning("missing or malformed X-Hub-Signature-256 header")
        start_response(
            "403 Forbidden",
            [
                ("Content-Type", "application/json"),
            ],
        )
        return [json.dumps({"error": "invalid signature"}).encode()]

    expected = hmac.new(SECRET, body, hashlib.sha256).hexdigest()
    if not hmac.compare_digest(expected, sig_header[7:]):
        log.warning("HMAC signature mismatch")
        start_response(
            "403 Forbidden",
            [
                ("Content-Type", "application/json"),
            ],
        )
        return [json.dumps({"error": "invalid signature"}).encode()]

    log.debug("HMAC signature validated successfully")

    # Handle ping
    event = environ.get("HTTP_X_GITHUB_EVENT", "ping")
    log.debug("event=%s", event)
    if event == "ping":
        start_response(
            "200 OK",
            [
                ("Content-Type", "application/json"),
            ],
        )
        return [json.dumps({"msg": "pong"}).encode()]

    # Parse payload
    try:
        payload = json.loads(body)
    except (json.JSONDecodeError, ValueError):
        log.warning("invalid JSON payload")
        start_response(
            "400 Bad Request",
            [
                ("Content-Type", "application/json"),
            ],
        )
        return [json.dumps({"error": "bad payload"}).encode()]

    # Only handle push events
    if event != "push":
        start_response(
            "200 OK",
            [
                ("Content-Type", "application/json"),
            ],
        )
        return [json.dumps({"status": "ignored", "event": event}).encode()]

    # Skip push-delete events
    if payload.get("deleted", False):
        log.info("skipping push-delete event")
        start_response(
            "200 OK",
            [
                ("Content-Type", "application/json"),
            ],
        )
        return [json.dumps({"status": "skipped_delete"}).encode()]

    # Map branch to OBS project
    ref = payload.get("ref", "")
    num_commits = len(payload.get("commits", []))
    pusher = payload.get("pusher", {}).get("name", "unknown")
    log.debug("push: ref=%s commits=%d pusher=%s", ref, num_commits, pusher)
    branch_key = _map_branch(ref)
    if not branch_key:
        log.info("ref %s does not map to a known branch", ref)
        start_response(
            "200 OK",
            [
                ("Content-Type", "application/json"),
            ],
        )
        return [
            json.dumps(
                {
                    "status": "ignored",
                    "reason": "unknown branch",
                    "ref": ref,
                }
            ).encode()
        ]

    # Determine changed packages, tagged with this branch's compiler/MPI
    commits = payload.get("commits", [])
    packages = sorted(_extract_packages(commits, BRANCHES[branch_key]))

    if not packages:
        log.info("no relevant packages changed in %s", ref)
        start_response(
            "200 OK",
            [
                ("Content-Type", "application/json"),
            ],
        )
        return [
            json.dumps(
                {
                    "status": "no_packages",
                    "ref": ref,
                }
            ).encode()
        ]

    log.info("queuing rebuilds: branch=%s packages=%s", branch_key, packages)
    _enqueue(branch_key, packages)

    start_response(
        "202 Accepted",
        [
            ("Content-Type", "application/json"),
        ],
    )
    return [
        json.dumps(
            {
                "status": "queued",
                "branch": branch_key,
                "packages": packages,
                "queue_length": _JOBS.qsize(),
            }
        ).encode()
    ]
