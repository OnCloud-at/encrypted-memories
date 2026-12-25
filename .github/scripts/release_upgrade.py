#!/usr/bin/env python3
"""Select published upgrade sources and validate a deliberate release override."""

import argparse
from datetime import datetime, timedelta
import json
import html
import math
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from xcodegen_project import ios_deployment_target, load


class UpgradeError(ValueError):
    """Release metadata or upgrade evidence cannot authorize an upload."""


SOURCE_WINDOW = timedelta(days=70)
CASE_LIMIT = 48

# A hosted job stops after 180 minutes. A job may plan at most this long, which keeps a margin for a slow runner.
JOB_BUDGET_MINUTES = 165
# One hosted cold export/import sample, run 43908282083. These are floors, not variance margins.
COLD_PROVISION_MINUTES = 236 / 60
COLD_PROVISION_GIB = 8573672 / 1048576
CONFIG = json.loads(Path(__file__).with_name("release_upgrade_config.json").read_text())
FIXTURES = Path(__file__).resolve().parents[2] / "Packages/EncryptedMemoriesKit/Tests/UpgradeFixtureTests/Fixtures/releases.json"
# The PR simulator still uses its own minimum versions in the configuration.
# Release jobs use these three capacity estimates in order, independently of the OS numbers.
ROWS = CONFIG["configurations"]
BUILD_ACTION = Path(__file__).resolve().parents[1] / "actions/prepare-apple-build/action.yml"
XCODE_VERSION = load(BUILD_ACTION.read_text())["inputs"]["xcode-version"]["default"]
XCODE_MAJOR = int(XCODE_VERSION.split(".")[0])
RUNNER = f"xcode-{XCODE_MAJOR}"
OLDER_IOS = ("iOS", str(XCODE_MAJOR - 1), "iPhone")


def configurations(major, extras, minimum):
    older, newer, mac = ROWS
    pins, skipped = {}, []
    for version, capacity in ((major - 1, older), (major, newer)):
        if version < minimum:
            skipped.append(f"iOS {version} is below the deployment target of iOS {minimum}.")
        else:
            pins["iOS", str(version), "iPhone"] = capacity
    for label in dict.fromkeys([f"xcode-{major}", *extras]):
        match = re.fullmatch(r"xcode-([1-9][0-9]*)", label)
        if match and int(match[1]) >= major:
            pins["macOS", match[1], None] = mac
        else:
            skipped.append(f"{html.escape(label)} before assigning points. Use an xcode-N label for Xcode {major} or later.")
    return pins, skipped


PINS, SKIPPED = configurations(XCODE_MAJOR, CONFIG["extra_macos_runners"], ios_deployment_target()[0])
CONFIGURATIONS = tuple(PINS)


def runner(platform, os_version):
    return f"xcode-{os_version}" if platform == "macOS" else RUNNER


# A job needs: builds + cases = BUILD_MINUTES_PER_SOURCE x sources + CASE_MINUTES x sources x points of the job.
# Measured on the hosted runner (v1.1.0-rc.1, run 38202469938, two sources, and v1.1.0, run 38307297868, one source):
#   iOS case: mean 6.6 to 7.6 minutes per job (slowest job mean 454 s), slowest single case 653 s (10.9 minutes).
#   iOS builds and set-up: 9.6 minutes for one source, 18.5 and 25.6 minutes for two sources (9 to 13 per source).
#   macOS case: mean 48 to 59 seconds (slowest single case 115 s); builds and set-up: 8.0 minutes for one source,
#   about 25 minutes for two sources (up to 13 per source).
# The constants are estimates from the job means of these two releases (cache-miss builds in the two-source run): iOS case
# 8.0, macOS case 1.5, builds 12.0 minutes per source. The measured maxima are higher: a build and set-up residual of up to
# 12.8 (iOS) and 12.4 (macOS) minutes per source, a slowest point mean of 9.2 minutes per iOS case (model.installRecord:
# 653 and 455 seconds), and a slowest single case of 10.9 minutes. The check at 165 minutes keeps a margin against the
# estimate only; a job that concentrates slow points, or a slower runner, can use more of its 180-minute timeout.
# The disk bounds a job below the time budget. Each case ends with `simctl delete` of its simulator, and macOS moves that
# device's data into `Deleting-<uuid>` directories of TMPDIR that a system process empties asynchronously (#1008). The
# journey keeps nothing in TMPDIR. A hosted runner under load emptied them too slowly: in run 41098205915 a shard grew
# TMPDIR from 0 to 8.6 GiB and lost 10.9 GiB of free disk over its 24 cases (about 0.5 GiB per case; #498 measured up to
# 0.9 GiB per case), starting from 26.0 to 26.5 GiB free after the builds. About 28 cases therefore fill the disk, and
# the time budget plans fewer: at most 19, 16, 15 or 12 cases per job for one to four sources.
BUILD_MINUTES_PER_SOURCE = {"iOS": 12.0, "macOS": 12.0}
CASE_MINUTES = {"iOS": 8.0, "macOS": 1.5}
# Four complete iOS 27 jobs in runs 48475330496 and 48549966225 averaged 8.28 to 9.65 minutes per case.
# Show the effect of a slower Mac separately. The sample covers one release.
SLOW_IOS_CASE_MINUTES = 10
# A release with one source would fit one iOS job (about 108 planned minutes). Two jobs halve the wall-clock time of the
# gate for about one more build of runner time.
MIN_IOS_JOBS = 2
# GitHub accepts at most 256 jobs from one matrix.
MAX_MATRIX_JOBS = 256
# The journey prints its points at once; a longer run is a hang, not a slow list.
LIST_POINTS_TIMEOUT_SECONDS = 30

TAG = re.compile(r"v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-(beta|rc)\.([1-9][0-9]*))?\Z")


def published_release(payload):
    tag = payload.get("tag_name", "")
    match = TAG.fullmatch(tag)
    if not match:
        raise UpgradeError("Invalid app release tag")
    prerelease = payload.get("prerelease")
    if type(prerelease) is not bool or prerelease != (match[4] is not None):
        raise UpgradeError(f"Prerelease flag disagrees with {tag}")
    if payload.get("draft") is not False or not payload.get("published_at"):
        raise UpgradeError(f"Release {tag} is not published")
    try:
        timestamp = datetime.fromisoformat(payload["published_at"].replace("Z", "+00:00"))
        if timestamp.tzinfo is None:
            raise ValueError("Timestamp has no time zone")
    except (TypeError, ValueError) as error:
        raise UpgradeError(f"Invalid publication time for {tag}") from error
    version = tuple(int(match[i]) for i in (1, 2, 3))
    # A stable release follows every beta and release candidate of its version.
    order = (*version, {"beta": 0, "rc": 1, None: 2}[match[4]], int(match[5] or 0))
    return tag, version, match[4], order, timestamp


def predecessors(target, history):
    """The parsed target and every release published before it."""
    target_tag, _, _, target_order, target_time = published_release(target)
    if not isinstance(history, list):
        raise UpgradeError("Release history must contain every API page")
    releases = {}
    for payload in history:
        if payload.get("draft") is True or not payload.get("published_at"):
            continue
        # Model releases in this repository are not app upgrade sources.
        if not payload.get("tag_name", "").startswith("v"):
            continue
        parsed = published_release(payload)
        if parsed[0] in releases:
            raise UpgradeError(f"Duplicate published release tag {parsed[0]}")
        releases[parsed[0]] = parsed
    if releases.get(target_tag) != published_release(target):
        raise UpgradeError("Target release is absent or differs from the complete release history")
    return releases[target_tag], [r for r in releases.values() if r[3] < target_order and r[4] <= target_time]


def select_sources(target, history):
    (_, _, target_channel, _, target_time), earlier = predecessors(target, history)
    cutoff = target_time - SOURCE_WINDOW
    stable = sorted((r for r in earlier if r[2] is None), key=lambda r: r[3])
    stable = [r for r in stable if r[4] >= cutoff or r == stable[-1]]
    result = [r[0] for r in stable]
    if target_channel is not None:
        betas = [r for r in earlier if r[2] == "beta" and r[4] >= cutoff]
        if betas:
            result.append(max(betas, key=lambda r: (r[4], r[3]))[0])
    return result


def select_plan(target, history, points):
    if not {"iOS", "macOS"} <= {key[0] for key in CONFIGURATIONS}:
        raise UpgradeError("The upgrade plan requires at least one iOS slot and one macOS slot")
    sources = select_sources(target, history)
    limit = CASE_LIMIT // len(points)
    if limit < 1:
        raise UpgradeError("The case limit cannot hold one complete source")
    omitted = sources[:-limit]
    if type(target.get("id")) is not int or target["id"] <= 0:
        raise UpgradeError("A published release ID is required to rotate the upgrade points")
    rotation = target["id"] % len(CONFIGURATIONS)
    plan = {"sources": sources[-limit:], "untested": omitted, "rotation": rotation}
    earlier = predecessors(target, history)[1]
    # The package tests open the recorded on-disk states of these releases on every merge.
    # The coverage line is only a warning, so an unreadable list never blocks a release.
    try:
        catalog = json.loads(FIXTURES.read_text())
        recorded = {record["tag"] for record in catalog["releases"]}
        oldest = tuple(int(part) for part in catalog["minimumPublicRelease"][1:].split("."))
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return plan | {"fixtures_unreadable": True}
    others = sorted((r for r in earlier
                     if r[2] is None and r[1] >= oldest and r[0] not in sources[-limit:]), key=lambda r: r[3])
    return plan | {"fixture_only": [r[0] for r in others if r[0] in recorded],
            "uncovered": [r[0] for r in others if r[0] not in recorded]}


def journey_points(journey):
    """The interruption points of the journey: its one list."""
    try:
        result = subprocess.run([sys.executable, str(journey), "--list-points"], capture_output=True, text=True,
                                timeout=LIST_POINTS_TIMEOUT_SECONDS)
    except subprocess.TimeoutExpired as error:
        raise UpgradeError(
            f"The journey did not list its interruption points within {LIST_POINTS_TIMEOUT_SECONDS} seconds") from error
    except OSError as error:
        raise UpgradeError(f"The journey could not be started: {error}") from error
    points = result.stdout.split()
    if result.returncode or not points or len(set(points)) != len(points):
        raise UpgradeError(f"The journey lists no usable interruption points: {result.stderr.strip()[-200:]}")
    return points


def job_minutes(platform, source_count, point_count):
    return BUILD_MINUTES_PER_SOURCE[platform] * source_count + CASE_MINUTES[platform] * source_count * point_count


def job_cost(platform, sources, points, capacity):
    minutes = job_minutes(platform, sources, points) + capacity["provision_minutes"]
    peak = capacity["peak_gib"] + capacity["case_gib"] * (sources * points)
    return minutes, peak


def job_fits(platform, sources, points, capacity):
    minutes, peak = job_cost(platform, sources, points, capacity)
    return minutes <= JOB_BUDGET_MINUTES and peak <= capacity["available_gib"]


def shard_count(platform, source_count, point_count, provisioning, *, additional=False):
    """The fewest jobs of one configuration so that each job, with every source, fits the time budget and the disk limit.

    The full group supplies the minimum iOS parallelism. Additional jobs only need to fit their budgets."""
    if not provisioning:
        raise UpgradeError("Provisioning capacity is required for each job")
    if any(isinstance(value, bool) or not isinstance(value, int) or value < 1
           for value in (source_count, point_count)):
        raise UpgradeError("Source and interruption point counts must be positive integers")
    key = validate_configuration(provisioning)
    if key[0] != platform:
        raise UpgradeError("Provisioning platform does not match the requested platform")
    minimum = max(1, min(MIN_IOS_JOBS, point_count)) if platform == "iOS" and not additional else 1
    for count in range(minimum, point_count + 1):
        largest = math.ceil(point_count / count)
        if job_fits(platform, source_count, largest, provisioning):
            return count
    minimum_minutes = job_minutes(platform, source_count, 1) + provisioning["provision_minutes"]
    if minimum_minutes > JOB_BUDGET_MINUTES:
        raise UpgradeError(f"One interruption point of {source_count} sources needs {minimum_minutes:.0f} minutes on {platform}, more than the {JOB_BUDGET_MINUTES} minutes that a job may plan")
    raise UpgradeError(f"One interruption point of {source_count} sources exceeds the disk budget on {platform}")


def upgrade_matrix(sources, points, override=None, *, rotation=0):
    """Distribute the ordered points. Use rotation=None to budget all points per system."""
    if not points:
        raise UpgradeError("There is no interruption point to plan")
    for name, values in (("source", sources), ("interruption point", points)):
        if (not isinstance(values, (list, tuple)) or
                any(not isinstance(value, str) or not value.strip() or value != value.strip() or
                    any(character.isspace() for character in value) for value in values) or
                len(set(values)) != len(values)):
            raise UpgradeError(f"Invalid or duplicate {name}")
    provisioning = validate_provisioning(override)
    include = []
    for index, key in enumerate(CONFIGURATIONS):
        assigned = points if rotation is None else points[(index - rotation) % len(CONFIGURATIONS)::len(CONFIGURATIONS)]
        if assigned:
            include.extend(group_jobs(key, provisioning[key], sources, assigned))
    if len(include) > MAX_MATRIX_JOBS:
        raise UpgradeError(f"The plan needs {len(include)} jobs, more than the {MAX_MATRIX_JOBS} that GitHub accepts")
    return {"include": include}


def source_batches(platform, sources, capacity):
    """Split only when even the smallest job cannot hold every source."""
    n = len(sources)
    if n > 1 and all(TAG.fullmatch(tag) for tag in sources):
        for count in range(1, n + 1):
            if not job_fits(platform, math.ceil(n / count), 1, capacity):
                continue
            # End with a largest batch so the last release, possibly a beta, has a stable partner.
            batches = [sources[i * n // count:(i + 1) * n // count] for i in range(count)]
            if all(any("-" not in tag for tag in batch) for batch in batches):
                return batches
            break
    return [sources]  # shard_count reports the original limit if no valid split fits.


def job_inputs(sources, points, count):
    """Build fewer historical apps within the original job count and case limit."""
    size, extra = divmod(len(points), count)

    def boundary(index):
        return index * size + min(index, extra)

    n = len(sources)
    by_source = (n > 1 and all(TAG.fullmatch(tag) for tag in sources)
                 and all("-" not in tag for tag in sources[:-1]))
    paired = by_source and "-" in sources[-1]
    index = 0
    while index < count:
        # Combine W slices and give each of W jobs an equal share of the releases.
        # Each job then has at most W * largest slice * (sources / W) cases.
        width = min(n, count - index) if by_source else 1
        start = boundary(index)
        if n % width or (paired and (width != n or (boundary(index + width) - start) % 2)):
            width = 1
        index += width
        assigned = points[start:boundary(index)]
        if width == 1:
            yield sources, assigned
        elif paired:
            # The beta needs a stable source for the Keychain comparison. Its two jobs split the points.
            for tag in sources[:-2]:
                yield [tag], assigned
            middle = len(assigned) // 2
            yield sources[-2:], assigned[:middle]
            yield sources[-2:], assigned[middle:]
        else:
            stride = n // width
            for offset in range(0, n, stride):
                yield sources[offset:offset + stride], assigned


def group_jobs(key, config, sources, points):
    platform, os_version, device = key
    batches = source_batches(platform, sources, config)
    inputs = []
    for batch in batches:
        count = shard_count(platform, max(1, len(batch)), len(points), config, additional=len(batches) > 1)
        inputs.extend(job_inputs(batch, points, count))
    for index, (tags, assigned) in enumerate(inputs, 1):
        source_count = max(1, len(tags))
        cache_group = "full" if len(tags) == len(sources) else "-".join(tags)
        job = {"platform": platform, "os": os_version, "device": device, "sources": " ".join(tags), "group": cache_group,
               "shard": f"{index}-of-{len(inputs)}", "points": " ".join(assigned)}
        job["runner"] = runner(platform, os_version)
        if key == OLDER_IOS:
            job["download"] = next((r["runtime_version"] for r in ROWS if r.get("os") == os_version), os_version + ".0")
        job["available_gib"] = config["available_gib"]
        job["planned_minutes"], job["planned_peak_gib"] = job_cost(platform, source_count, len(assigned), config)
        job["capacity_evidence"] = config["evidence"]
        job["capacity_source"] = config["source"]
        yield job


def unbudgeted_matrix(points):
    """One job per configuration when a deliberate override cannot plan the journey."""
    return {"include": [{"platform": platform, "os": os_version, "device": device,
                         "runner": runner(platform, os_version),
                         "shard": "1-of-1", "points": " ".join(points)}
                        for platform, os_version, device in CONFIGURATIONS]}


def validate_configuration(item):
    if not isinstance(item, dict):
        raise UpgradeError("Invalid provisioning configuration")
    if item.get("platform") not in ("iOS", "macOS"):
        raise UpgradeError("The provisioning field platform must be \"iOS\" or \"macOS\"")
    if not isinstance(item.get("os"), str):
        raise UpgradeError("The provisioning field os must be a JSON string, for example \"26\"")
    if (item["platform"] == "macOS") != (item.get("device") is None):
        raise UpgradeError("The provisioning field device must be null for macOS and a device name for iOS")
    key = (item["platform"], item["os"], item["device"])
    if key not in CONFIGURATIONS:
        raise UpgradeError("Unknown provisioning configuration")
    for field in ("provision_minutes", "available_gib", "peak_gib", "case_gib"):
        value = item.get(field)
        try:
            valid = not isinstance(value, bool) and isinstance(value, (int, float)) and math.isfinite(value) and value > 0
        except OverflowError:
            valid = False
        if not valid:
            raise UpgradeError(f"Invalid or unknown provisioning {field} for {key}")
    if key == OLDER_IOS and (item["provision_minutes"] < COLD_PROVISION_MINUTES or item["peak_gib"] < COLD_PROVISION_GIB):
        raise UpgradeError(f"Provisioning capacity for {key} is below the measured iOS 26 sample")
    permitted = {"platform", "os", "device", "provision_minutes", "available_gib", "peak_gib", "case_gib", "evidence",
                 "source"}
    if set(item) - permitted:
        raise UpgradeError(f"Capacity inputs cannot override a checked-in pin for {key}")
    if not isinstance(item.get("evidence"), str) or not item["evidence"].strip():
        raise UpgradeError(f"Invalid or unknown provisioning evidence for {key}")
    return key


CAPACITY_FIELDS = ("provision_minutes", "available_gib", "peak_gib", "case_gib")
# "measured": measured on this configuration. "measured on another runtime": measured on a runtime that the pin replaced.
BASES = frozenset({"measured", "measured on another runtime", "estimated"})
PINNED_SOURCE = "release_upgrade_config.json"
OVERRIDE_SOURCE = "RELEASE_UPGRADE_PROVISIONING"


def pinned_capacity(key):
    """The checked-in capacity of one configuration, with the basis of each number (see BASES)."""
    capacity = PINS[key].get("capacity")
    if (not isinstance(capacity, dict) or not isinstance(capacity.get("basis"), dict) or
            set(capacity["basis"]) != set(CAPACITY_FIELDS) or
            not set(capacity["basis"].values()) <= BASES):
        raise UpgradeError(f"Provisioning capacity is required for {key} in release_upgrade_config.json")
    item = {"platform": key[0], "os": key[1], "device": key[2], "evidence": capacity.get("evidence")}
    item.update({field: capacity.get(field) for field in CAPACITY_FIELDS})
    validate_configuration(item)
    item["source"] = PINNED_SOURCE + " (" + ", ".join(f"{field} {capacity['basis'][field]}" for field in CAPACITY_FIELDS) + ")"
    return item


def validate_provisioning(override=None):
    """The capacity of every configuration: the checked-in values, replaced by the optional override objects."""
    if override is not None and not isinstance(override, list):
        raise UpgradeError("The provisioning override must be a JSON array")
    supplied = {}
    for item in override or []:
        if isinstance(item, dict) and "source" in item:
            raise UpgradeError("The provisioning override cannot set its own source")
        key = validate_configuration(item)
        if key in supplied:
            raise UpgradeError("Duplicate provisioning configuration")
        supplied[key] = dict(item, source=OVERRIDE_SOURCE + " (all numbers supplied)")
    return {key: supplied.get(key) or pinned_capacity(key) for key in CONFIGURATIONS}


def plan_matrix(sources, points, overridden, provisioning=None, *, rotation=0):
    # `provisioning` is the optional RELEASE_UPGRADE_PROVISIONING override; None uses the checked-in capacity.
    """The matrix and a note. A deliberate override keeps its escape path: a plan that does not fit falls back."""
    try:
        return upgrade_matrix(sources, points, provisioning, rotation=rotation), None
    except UpgradeError as error:
        if not overridden:
            raise
        return unbudgeted_matrix(points), (
            f"Override: {error}. The report lists each configuration with all its points.")


def validate_override(event, ref, tag, confirmation, reason):
    if not confirmation and not reason:
        return False
    if event != "workflow_dispatch" or ref != "refs/heads/main":
        raise UpgradeError("Only a manual run from main can override the upgrade check")
    if confirmation != tag or not reason.strip():
        raise UpgradeError("An override requires the exact release tag and a nonempty reason")
    if len(reason) > 500 or any(ord(c) < 32 for c in reason):
        raise UpgradeError("The override reason must be one printable line of at most 500 characters")
    return True


UPGRADE_JOB_PREFIX = "Test installed upgrades on "
# The timeout-minutes of the upgrade job in testflight-internal.yml; the workflow test compares both values.
JOB_TIMEOUT_MINUTES = 180
# A job that ran this close to its limit hit the limit: a retry would only wait for the same timeout again.
TIMEOUT_MARGIN_MINUTES = 5
NOT_FAILED = ("success", "skipped", "neutral")
# What the check-run annotations of a job say when it ended without a failed step. Real records: a lost runner (run
# 38193953552) says the first text, a full runner disk (run 38181793360) says the second. The third is the warning of the
# runner itself when its disk is nearly full; it comes from the source of the runner and appears at the warning level.
LOST_RUNNER_TEXT = "The hosted runner lost communication with the server."
NOT_ACQUIRED = "The job was not acquired by Runner of type hosted even after multiple attempts"
CAPACITY_NOTICE = "Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times."
BUILD_JOBS = ("Build iOS", "Build macOS")
# How often a release run is re-run automatically for lost or unassigned runners before a maintainer has to look.
MAX_RUNNER_RETRIES = 15
DISK_FULL_TEXTS = ("No space left on device", "running out of disk space")
ANNOTATION_READ_SECONDS = 60


def job_run_minutes(job):
    def moment(key):
        return datetime.fromisoformat(job[key].replace("Z", "+00:00"))
    return (moment("completed_at") - moment("started_at")).total_seconds() / 60


def annotation_kind(annotations):
    """`disk-full`, `lost-runner` or `unknown`, from the check-run annotations of a job that ended without a failed step.

    A full or nearly full runner disk, at every annotation level, wins over every other text.
    The runner loss must be the only failure. Warnings and notices can accompany it.
    Annotations that are not a list of objects with a text, an empty list and every other text are `unknown`."""
    if not isinstance(annotations, list) or not all(isinstance(note, dict) and isinstance(note.get("message"), str)
                                                    for note in annotations):
        return "unknown"
    if any(text in note["message"] for note in annotations for text in DISK_FULL_TEXTS):
        return "disk-full"
    # GitHub cannot lose an assigned runner and fail to assign it to the same job.
    if any(note["message"] == NOT_ACQUIRED for note in annotations):
        return "unknown"
    failures = [note for note in annotations if note.get("annotation_level") not in ("notice", "warning")]
    if (len(failures) == 1 and failures[0].get("annotation_level") == "failure"
            and failures[0]["message"].startswith(LOST_RUNNER_TEXT)):
        return "lost-runner"
    return "unknown"


def read_annotations(job_id):
    """The check-run annotations of a job through `gh` (needs the `checks: read` scope). Every failure raises."""
    repository = os.environ["GITHUB_REPOSITORY"]
    completed = subprocess.run(
        ["gh", "api", "--paginate", "--slurp", f"repos/{repository}/check-runs/{job_id}/annotations?per_page=100"],
        capture_output=True, text=True, timeout=ANNOTATION_READ_SECONDS)
    if completed.returncode:
        raise UpgradeError(f"The annotations of job {job_id} could not be read")
    return [note for page in json.loads(completed.stdout) for note in page]


def unassigned_runner(job, notes):
    # A queue timestamp is not a start signal. The optional notice also occurs on superseded jobs.
    if not isinstance(notes, list) or not all(isinstance(note, dict) for note in notes):
        return False
    messages = [(note.get("annotation_level"), note.get("message")) for note in notes]
    failure = ("failure", NOT_ACQUIRED)
    notice = ("notice", CAPACITY_NOTICE)
    return (job.get("status") == "completed" and job.get("conclusion") == "cancelled"
            and type(job.get("runner_id")) is int and job["runner_id"] == 0
            and job.get("runner_name") in (None, "") and job.get("steps") == []
            and any(job.get("labels") == [runner(platform, major)] for platform, major, _ in CONFIGURATIONS)
            and messages in ([failure], [failure, notice], [notice, failure]))


def step_problem(steps):
    """Return a reason to block a retry, or None if no step failed and the records are readable."""
    if not isinstance(steps, list) or not all(isinstance(step, dict) for step in steps):
        return "unreadable"
    if any(step.get("conclusion") == "failure" for step in steps):
        return "step-failed"
    # When a runner disconnects, GitHub can leave current and pending steps open (job 150721376545).
    if not all((step.get("status") == "completed" and step.get("conclusion") in (*NOT_FAILED, "cancelled"))
               or (step.get("status") in ("in_progress", "pending") and "conclusion" in step and step["conclusion"] is None)
               for step in steps):
        return "unreadable"
    return None


def classify_job(job, annotations_of):
    """Why a job of the release run did not succeed, from its job record (the jobs answer of the GitHub API).

    `unassigned-runner` is a cancelled build or upgrade with proof that no hosted Mac acquired it.
    `lost-runner` is a job of the upgrade gate that ended without a failed step and before its time limit, whose
    annotations say that the hosted runner lost communication with the server. The other kinds are never retried:
    `step-failed` (the journey or a setup step failed), `timeout`, `not-failure` (the job was cancelled or timed out, not
    failed), `disk-full` (the runner disk was full or nearly full: a capacity problem that a retry would only hide),
    `unknown` (no step failed, but the annotations do not name a lost runner or cannot be read), `other-job` (a job
    outside the upgrade gate) and `unreadable` (a missing field, or an end before the start).
    `annotations_of` takes the id of the job and returns its annotations; it is called only when the record alone cannot
    decide."""
    cancelled_build = job.get("name") in BUILD_JOBS and job.get("conclusion") == "cancelled"
    if not cancelled_build and not str(job.get("name")).startswith(UPGRADE_JOB_PREFIX):
        return "other-job"
    steps = job.get("steps")
    try:
        minutes = job_run_minutes(job)
    except (KeyError, TypeError, AttributeError, ValueError):
        return "unreadable"
    if minutes < 0:
        return "unreadable"
    problem = step_problem(steps)
    if problem:
        return problem
    if job.get("conclusion") == "cancelled" and not steps and type(job.get("id")) is int:
        try:
            if unassigned_runner(job, annotations_of(job["id"])):
                return "unassigned-runner"
        except (UpgradeError, OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
            return "unknown"
    if minutes >= JOB_TIMEOUT_MINUTES - TIMEOUT_MARGIN_MINUTES:
        return "timeout"
    if job.get("conclusion") != "failure":
        return "not-failure"
    job_id = job.get("id")
    if type(job_id) is not int:
        return "unknown"
    try:
        return annotation_kind(annotations_of(job_id))
    except (UpgradeError, OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
        return "unknown"


def classify_failed_jobs(jobs, annotations_of):
    """(name, kind) of every finished job that did not succeed. A job that still runs is not a failure."""
    return [(job.get("name"), classify_job(job, annotations_of)) for job in jobs
            if job.get("status") == "completed" and job.get("conclusion") not in NOT_FAILED]


NOT_RETRIED = {
    "unassigned-runner": "GitHub did not assign a hosted runner to {name}",
    "step-failed": "a step failed in {name}",
    "timeout": "{name} ran into its time limit",
    "not-failure": "{name} did not conclude with a failure",
    "disk-full": "the runner disk of {name} was full",
    "unknown": "{name} ended without a failed step, and its annotations do not name a lost runner",
    "other-job": "{name} is not a job of the upgrade gate",
    "unreadable": "the record of {name} is unreadable",
}


def retry_decision(failed, run_attempt):
    """Whether only runners are missing from this attempt, so that a re-run is safe, and the reason.

    `failed` is the list that `classify_failed_jobs` returns. A first attempt restarts jobs without a runner by job id
    (`retry_target`). A later attempt restarts only the failed jobs, so that jobs that passed do not run again."""
    if run_attempt > MAX_RUNNER_RETRIES:
        return False, f"The run is at attempt {run_attempt}; the limit of {MAX_RUNNER_RETRIES} re-runs is reached."
    if not failed:
        return False, "There is no failed job in this attempt."
    retried = ("lost-runner",) if run_attempt == 1 else ("lost-runner", "unassigned-runner")
    blocking = [NOT_RETRIED[kind].format(name=name) for name, kind in failed if kind not in retried]
    if blocking:
        return False, "Not retried: " + "; ".join(blocking) + "."
    return True, "Every failed job lost its runner or got none: no step failed and the annotations say so."


def distribution_ran(job):
    """An upload, distribution or submission job that GitHub did not skip."""
    return str(job.get("name")).startswith(("Upload ", "Submit ", "Add to internal ")) and job.get("conclusion") != "skipped"


def never_distributed(pages):
    """Whether the jobs of every attempt of the run are complete and none of them delivered anything."""
    jobs = [job for page in pages for job in page["jobs"]]
    return (bool(jobs) and all(page.get("total_count") == len(jobs) for page in pages)
            and len({job.get("id") for job in jobs}) == len(jobs) and not any(distribution_ran(job) for job in jobs))


def ready_for_release_retry(jobs):
    """Both --failed and a single job can restart dependent jobs. Stop after any distribution step."""
    names = set()
    for job in jobs:
        name = job.get("name")
        if (job.get("status") != "completed"
                or not isinstance(name, str) or not name or name in names
                or job.get("conclusion") not in ("success", "skipped", "failure", "cancelled")
                or type(job.get("id")) is not int or job["id"] <= 0):
            return False
        if distribution_ran(job):
            return False
        names.add(name)
    return len({job["id"] for job in jobs}) == len(jobs)


def retry_target(jobs, failed, run_attempt):
    """Return a job id for cancelled workers. --failed alone can leave those workers cancelled."""
    if run_attempt != 1 or not any(kind == "unassigned-runner" for _, kind in failed):
        return None
    if any(kind not in ("unassigned-runner", "lost-runner") for _, kind in failed):
        return None
    stages = {"build" if name in BUILD_JOBS else "upgrade" for name, _ in failed}
    if len(stages) != 1:
        return None
    if len(failed) == 1:
        return next(job["id"] for job in jobs if job["name"] == failed[0][0])
    # GitHub re-runs every dependent job. Select the nearest common parent, not the whole release.
    parent = "Validate StoreKit sandbox metadata" if "build" in stages else "Report installed upgrade scope"
    return next((job["id"] for job in jobs if job["name"] == parent and job["conclusion"] == "success"), None)


def matches_attempt(job, run_id, attempt):
    """Reject booleans and floating-point values even when Python compares them equal to an integer."""
    return (type(job.get("run_id")) is int and job["run_id"] == run_id > 0
            and type(job.get("run_attempt")) is int and job["run_attempt"] == attempt > 0)


def all_jobs_present(pages, jobs, run_id, attempt):
    """A live queue can still have running jobs. Require every page and distinct IDs for this attempt."""
    return (bool(jobs) and all(type(page.get("total_count")) is int and page["total_count"] == len(jobs) for page in pages)
            and all(type(job.get("id")) is int and job["id"] > 0 and matches_attempt(job, run_id, attempt) for job in jobs)
            and len({job["id"] for job in jobs}) == len(jobs))


def complete_snapshot(pages, jobs, run_id, attempt):
    """Authorize a workflow re-run only after every job has a final result."""
    return all_jobs_present(pages, jobs, run_id, attempt) and all(
        isinstance(job.get("name"), str) and bool(job["name"].strip())
        and job.get("status") == "completed" and job.get("conclusion") in ("success", "skipped", "failure", "cancelled", "timed_out")
        for job in jobs)


def report_classification(jobs, run_attempt, annotations_of, *, complete=True):
    by_name = {job.get("name"): job for job in jobs}
    failed = classify_failed_jobs(jobs, annotations_of)
    for name, kind in failed:
        if kind == "lost-runner":
            report(f"Infrastructure loss: {name} lost its runner. No step failed after {job_run_minutes(by_name[name]):.0f} minutes.")
        else:
            report(f"{name}: " + NOT_RETRIED[kind].format(name="this job") + ".")
    retry, reason = retry_decision(failed, run_attempt)
    ready = complete and ready_for_release_retry(jobs)
    target = retry_target(jobs, failed, run_attempt) if ready else None
    if target is not None:
        retry = True
        reason = f"GitHub did not assign a hosted runner. Re-run job {target} and its dependent jobs once."
    if retry and not ready:
        retry = False
        reason = "The jobs do not show a complete attempt before distribution. Do not retry."
    report(reason)
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            output.write(f"retry={str(retry).lower()}\n")
            if retry:
                output.write(f"retry_job={target if target is not None else 'failed'}\n")


def report(message):
    print(message, flush=True)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
            summary.write(message + "\n\n")


def newest_xcode(major, applications):
    """Prefer the declared release version. Exclude beta bundles."""
    choices = []
    for app in {path.resolve() for path in applications.glob("Xcode*.app")}:
        if "beta" in app.name.lower():
            continue
        developer = app / "Contents/Developer"
        try:
            version = subprocess.check_output(["xcodebuild", "-version"], env=dict(os.environ, DEVELOPER_DIR=str(developer)),
                                              text=True, timeout=30)
        except (OSError, subprocess.SubprocessError):
            continue
        match = re.fullmatch(r"Xcode (\d+(?:\.\d+)*)\nBuild version (\S+)", version.strip())
        if match and match[1].split(".")[0] == major:
            choices.append((match[1] == XCODE_VERSION, tuple(map(int, match[1].split("."))), match[2], developer))
    if not choices:
        raise UpgradeError(f"No usable installation of Xcode {major} (non-beta required)")
    return max(choices)[-1]


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "--developer-dir":
        try:
            print(newest_xcode(sys.argv[2].removeprefix("xcode-"), Path(sys.argv[3])))
        except UpgradeError as error:
            sys.exit(str(error))
        return
    if len(sys.argv) == 4 and sys.argv[1] == "--check-free-disk":
        try:
            minimum = float(sys.argv[3])
        except ValueError as error:
            raise UpgradeError("The free-disk minimum must be a positive number") from error
        if not math.isfinite(minimum) or minimum <= 0:
            raise UpgradeError("The free-disk minimum must be a positive number")
        available = shutil.disk_usage(sys.argv[2]).free / (1024 ** 3)
        if available < minimum:
            raise UpgradeError(f"Insufficient free disk: {available:.1f} GiB available, {minimum:.1f} GiB required")
        report(f"Free disk: {available:.1f} GiB; required minimum {minimum:.1f} GiB")
        return
    if len(sys.argv) in (4, 5) and sys.argv[1] == "--classify-jobs":
        try:
            pages = json.loads(Path(sys.argv[2]).read_text())
            jobs = [job for page in pages for job in page["jobs"]]
            if not isinstance(pages, list) or not all(isinstance(job, dict) for job in jobs):
                raise TypeError("expected a list of pages that hold lists of job records")
            attempt = int(sys.argv[3])
            # The jobs of every attempt: a later attempt does not list what an earlier one uploaded.
            history = json.loads(Path(sys.argv[4]).read_text()) if len(sys.argv) == 5 else []
            undelivered = never_distributed(history)
        except (AttributeError, KeyError, OSError, TypeError, ValueError) as error:
            raise UpgradeError(f"The jobs of the run could not be read: {error!r}") from error
        # The in-run diagnostic sees unfinished jobs. Only the separate retry workflow supplies RUN_ID.
        complete = "RUN_ID" not in os.environ or (
            undelivered and complete_snapshot(pages, jobs, int(os.environ["RUN_ID"]), attempt))
        report_classification(jobs, attempt, read_annotations, complete=complete)
        return
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--release", type=Path, required=True)
    parser.add_argument("--history", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--event", default="release")
    parser.add_argument("--ref", default="")
    parser.add_argument("--override-tag", default="")
    parser.add_argument("--override-reason", default="")
    parser.add_argument("--journey", type=Path,
                        default=Path(__file__).resolve().parents[2] / "scripts/upgrade-test/run_journey.py")
    args = parser.parse_args()
    for reason in SKIPPED:
        report(f"Skipped {reason}")
    target = json.loads(args.release.read_text())
    history = json.loads(args.history.read_text())
    overridden = validate_override(args.event, args.ref, target["tag_name"],
                                   args.override_tag, args.override_reason)
    try:
        points = journey_points(args.journey)
    except UpgradeError as error:
        if not overridden:
            raise
        # The journey steps are skipped by the override; the matrix only has to exist, so no cost is planned.
        report(f"Override: {error}. No journey will run.")
        selection = {"sources": select_sources(target, history), "untested": []}
        matrix, note = unbudgeted_matrix([]), None
    else:
        selection = select_plan(target, history, points)
        rotation = selection["rotation"]
        if len(CONFIGURATIONS) > len({point.partition(".")[0] for point in points}):
            report("There are more systems than task groups, so not every system runs every group in this release.")
        raw_provisioning = os.environ.get("UPGRADE_PROVISIONING")
        try:
            provisioning = json.loads(raw_provisioning) if raw_provisioning else None
        except json.JSONDecodeError as error:
            if not overridden:
                raise UpgradeError(f"Invalid provisioning JSON: {error}") from error
            report(f"Override: invalid provisioning JSON: {error}")
            provisioning = None
        matrix, note = plan_matrix(selection["sources"], points, overridden, provisioning, rotation=rotation)
    plan = {"target": target["tag_name"], **selection, "matrix": matrix,
            "overridden": overridden, "override_reason": args.override_reason}
    args.output.write_text(json.dumps(plan, indent=2) + "\n")
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            output.write(f"apple_runner={RUNNER}\n")
            output.write("upgrade_sources=" + json.dumps(selection["sources"]) + "\n")
            output.write("upgrade_overridden=" + str(overridden).lower() + "\n")
            # Retain the full coverage plan for the audit. Only schedule work that will run.
            scheduled = {"include": [{"runner": "ubuntu-24.04"}]} if overridden else matrix
            output.write("upgrade_matrix=" + json.dumps(scheduled, separators=(",", ":")) + "\n")
    report("Upgrade sources: " + ", ".join(selection["sources"]))
    if selection["untested"]:
        report(f"Case limit {CASE_LIMIT}: omitted {', '.join(selection['untested'])}.")
    if selection.get("fixtures_unreadable"):
        report("State fixture list unreadable: coverage not checked")
    if selection.get("fixture_only"):
        report("State fixtures only: " + ", ".join(selection["fixture_only"]))
    if selection.get("uncovered"):
        report("**Warning:** no installed upgrade and no state fixture: " + ", ".join(selection["uncovered"]))
    if "rotation" in selection:
        report(f"Rotate point assignments by {rotation} (release ID modulo {len(CONFIGURATIONS)}).")
    if note:
        report(note)
    report(("Omitted upgrade jobs: " if overridden else "Upgrade jobs: ") + ", ".join(f"{job['platform']} {job['os']} {job['device'] or 'host'} {job['shard']} ({len(job['points'].split())} points)"
                                         for job in matrix["include"]))
    for job in matrix["include"]:
        if "planned_minutes" in job:
            report(f"{job['platform']} {job['os']} ({job['runner']}) {job['shard']}: {job['sources']} — {job['points']}")
            report(f"Estimated {job['platform']} {job['os']} {job['device'] or 'host'} {job['shard']}: "
                   f"{job['planned_minutes']:.1f} minutes, {job['planned_peak_gib']:.1f} GiB peak, "
                   f"{job['available_gib']:.1f} GiB minimum free. Capacity source: {html.escape(job['capacity_source'])}. "
                   f"Evidence: {html.escape(job['capacity_evidence'])}")
    slow = [job["planned_minutes"] + (SLOW_IOS_CASE_MINUTES - CASE_MINUTES["iOS"])
            * len(job["sources"].split()) * len(job["points"].split()) for job in matrix["include"]
            if job["platform"] == "iOS" and job["os"] == str(XCODE_MAJOR) and "planned_minutes" in job]
    if slow and not overridden:
        report(f"At {SLOW_IOS_CASE_MINUTES} minutes per iOS {XCODE_MAJOR} case, the longest iOS {XCODE_MAJOR} job would need "
               f"{max(slow):.1f} minutes including builds and provisioning. The job timeout is {JOB_TIMEOUT_MINUTES} minutes.")
    if overridden:
        report("**Upgrade check deliberately overridden for " + target["tag_name"] + ":** "
               + html.escape(args.override_reason))
        report("**The upgrade gate is off for this release:** no installed-upgrade journey runs; one Linux job records the override.")


if __name__ == "__main__":
    try:
        main()
    except (UpgradeError, OSError, json.JSONDecodeError) as error:
        report(f"Release upgrade check failed: {error}")
        raise SystemExit(1)
