"""Untrusted pull requests cannot reach release credentials, the persistent runner or trusted caches."""
import json
from pathlib import Path
import re
import shutil
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
ACTIONS = ROOT / ".github/actions"
# Jobs run on GitHub-hosted runners unless the repository names one of its own
# pools in these variables. The public repository sets none of them.
RUNNER_VARIABLES = {
    "IXWAY_LINUX_RUNNER": "ubuntu-24.04",
    "IXWAY_DOCKER_RUNNER": "ubuntu-24.04",
    "IXWAY_TIMING_RUNNER": "ubuntu-24.04",
    "IXWAY_ARM_RUNNER": "ubuntu-24.04-arm",
}
HOSTED_RUNNERS = set(RUNNER_VARIABLES.values())
# The private repository points this variable at its persistent arm64 runner.
PERSISTENT_RUNNER = "vars.IXWAY_ARM_RUNNER"
# These exercise the private pools themselves, so they stay out of the public export.
PRIVATE_POOL_WORKFLOWS = {"arc-smoke.yml", "private-evaluation.yml", "qualification-evidence.yml"}
# Maintainer-only workflows the curated public source may leave out. When one is
# present, every expectation below holds for it exactly as written; when it is
# absent, only the expectations that name it are dropped.
OPTIONAL_WORKFLOWS = PRIVATE_POOL_WORKFLOWS | {"benchmark-ci.yml", "notify-cloud.yml"}
COMPARISON = re.compile(r"[\w.]+\s*==\s*'[^']*'")
MAIN_GUARDS = {
    "github.ref == 'refs/heads/main'",
    "github.ref == format('refs/heads/{0}', github.event.repository.default_branch)",
}
PULL_REQUEST_EVENTS = {"pull_request", "pull_request_target"}
CACHE_ACTIONS = {"actions/cache", "actions/cache/restore", "actions/cache/save"}
SETUP_CACHES = {"actions/setup-node", "actions/setup-python"}
# Keys that keep fork and Dependabot runs apart from trusted ones even before
# GitHub's ref scoping: the isolation switch, or a per-ref lineage.
SEPARATED_KEYS = ("env.CI_ISOLATED_CACHE", "github.ref_name")
# Every job token that can write, and what it can write. Add a row only with a
# main-only guard; a job that mints an OIDC token also needs an environment.
WRITERS = {
    ("actions-storage-maintenance.yml", "caches"): {"actions"},
    ("nightly.yml", "amd64"): {"packages"},
    ("nightly.yml", "arm64"): {"packages"},
    ("nightly.yml", "packages"): {"packages"},
    ("nightly.yml", "publish"): {"contents", "id-token", "packages"},
    ("promote.yml", "promote"): {"contents", "id-token", "packages"},
    ("qualification-evidence.yml", "collect"): {"id-token"},
    ("wolfi-platform.yml", "build"): {"packages"},
}
# Every `uses:` in the repository's workflows and local actions is one of: a
# remote action or reusable workflow at a full commit SHA, a Docker image at a
# digest (each with its release tag as a # comment on the same line), a local
# reusable workflow in the inventory, or a local action directory with metadata.
WORKFLOW_SUFFIXES = (".yml", ".yaml")
METADATA = ("action.yml", "action.yaml")
COMMIT = re.compile(r"[A-Za-z0-9][\w.-]*/[\w.-]+(?:/[\w.\-/]+)?@[0-9a-f]{40}")
IMAGE = re.compile(r"docker://[\w.\-/:]+@sha256:[0-9a-f]{64}")
TAG_COMMENT = re.compile(r"""^\s*(?:-\s+)?uses:\s*(?:'[^']*'|"[^"]*"|[^\s#'"]+)\s+#\s*\S""")
USES_KEY = re.compile(r"""^\s*(?:-\s+)?(?:uses|'uses'|"uses")\s*:""")
# A secret named in an expression: by dot or index, or the whole context.
EXPRESSION = re.compile(r"\$\{\{(.*?)\}\}", re.S)
SECRET = re.compile(r"""\bsecrets\b(?:\s*\.\s*([A-Za-z_][\w-]*)|\s*\[\s*'([^']*)'\s*\]|\s*\[\s*"([^"]*)"\s*\])?""", re.I)
KEY = re.compile(r"""(?P<key>[\w.\-/]+|'[^']*'|"[^"]*")\s*:(?:\s+(?P<value>.*))?""")


def present(workflow):
    """False only for an optional workflow that this checkout leaves out."""
    return workflow not in OPTIONAL_WORKFLOWS or (WORKFLOWS / workflow).is_file()


def runner_choices(runs_on):
    """The labels a runs-on value can name, each runner variable it reads with its default, and how many it reads."""
    text = " ".join(str(runs_on).split())
    if not text.startswith("${{"):
        return {text}, [], 0
    text = COMPARISON.sub("", text)
    defaults = re.findall(r"vars\.(\w+)\s*\|\|\s*'([^']*)'", text)
    return set(re.findall(r"'([^']*)'", text)), defaults, text.count("vars.")


class Yaml:
    """The block YAML subset these workflows use. Anything else raises rather than misparsing."""

    def __init__(self, text):
        self.lines = text.splitlines()
        self.raw = list(self.lines)
        self.index = 0
        # (line number, source line, parsed value) for every `uses:` key, at any depth.
        self.uses = []

    @classmethod
    def load(cls, path):
        return cls.read(path)[0]

    @classmethod
    def read(cls, path):
        """The document and every `uses:` it contains, each with its own source line."""
        parser = cls(path.read_text())
        document = parser.node(0)
        parser.skip()
        if parser.index != len(parser.lines):
            raise ValueError(f"{path}:{parser.index + 1}: unexpected indentation")
        return document, parser.uses

    def skip(self):
        while self.index < len(self.lines):
            text = self.lines[self.index].strip()
            if text and not text.startswith("#") and text != "---":
                return
            self.index += 1

    def indent(self):
        line = self.lines[self.index]
        return len(line) - len(line.lstrip(" "))

    def item(self):
        text = self.lines[self.index].strip()
        return text == "-" or text.startswith("- ")

    def at(self, indent, item):
        self.skip()
        return self.index < len(self.lines) and self.indent() == indent and self.item() == item

    def node(self, indent):
        self.skip()
        if self.index == len(self.lines) or self.indent() < indent:
            return None
        return self.sequence(self.indent()) if self.item() else self.mapping(self.indent())

    def sequence(self, indent):
        items = []
        while self.at(indent, True):
            rest = self.lines[self.index].strip()[1:].lstrip()
            column = len(self.lines[self.index]) - len(rest)
            if not rest:
                self.index += 1
                items.append(self.node(indent + 1))
            elif KEY.fullmatch(rest) and not rest.startswith(("'", '"')):
                self.lines[self.index] = " " * column + rest
                items.append(self.mapping(column))
            else:
                self.index += 1
                items.append(self.scalar(rest, indent))
        return items

    def mapping(self, indent):
        result = {}
        while self.at(indent, False):
            match = KEY.fullmatch(self.lines[self.index].strip())
            if not match:
                raise ValueError(f"line {self.index + 1}: unsupported YAML")
            key = match["key"].strip("'\"")
            if key in result:
                raise ValueError(f"line {self.index + 1}: duplicate key {key}")
            line = self.index
            self.index += 1
            value = match["value"]
            if key == "uses":
                self.uses.append((line + 1, self.raw[line], None if value is None else self.scalar(value, indent)))
                result[key] = self.uses[-1][2]
                continue
            if value is None or value.startswith("#"):
                self.skip()
                nested = self.index < len(self.lines) and (
                    self.indent() > indent or self.indent() == indent and self.item())
                result[key] = self.node(self.indent()) if nested else None
            else:
                result[key] = self.scalar(value, indent)
        return result

    def scalar(self, value, indent):
        if value[0] in "|>":
            return self.block(value, indent)
        if value[0] in "&*!" or value[0] == "{" and value.split("#")[0].strip() != "{}":
            raise ValueError(f"line {self.index}: unsupported YAML")
        if value[0] == "{":
            return {}
        if value[0] == "[":
            body, closed, comment = value[1:].partition("]")
            if not closed or comment.strip() and not comment.strip().startswith("#"):
                raise ValueError(f"line {self.index}: unsupported flow sequence")
            items = re.findall(r"""\s*('(?:[^']|'')*'|"(?:[^"\\]|\\.)*"|[^,]+)\s*(?:,|$)""", body)
            return [self.quoted(item.strip()) for item in items]
        if value[0] in "'\"":
            match = re.match(r"""('(?:[^']|'')*'|"(?:[^"\\]|\\.)*")\s*(#.*)?$""", value)
            if not match:
                raise ValueError(f"line {self.index}: unterminated quoted scalar")
            return self.quoted(match[1])
        words = [re.split(r"\s+#", value, maxsplit=1)[0].rstrip()]
        while self.index < len(self.lines) and self.lines[self.index].strip() and self.indent() > indent \
                and not self.lines[self.index].strip().startswith("#"):
            words.append(self.lines[self.index].strip())
            self.index += 1
        return " ".join(words)

    @staticmethod
    def quoted(text):
        if text.startswith("'"):
            return text[1:-1].replace("''", "'")
        return json.loads(text) if text.startswith('"') else text

    def block(self, header, indent):
        style, chomp = header[0], re.sub(r"\s+#.*", "", header[1:]).strip()
        if chomp not in {"", "-"}:
            raise ValueError(f"line {self.index}: unsupported block scalar header")
        lines, content = [], None
        while self.index < len(self.lines):
            line = self.lines[self.index]
            if line.strip():
                current = len(line) - len(line.lstrip(" "))
                content = current if content is None else content
                if current <= indent or current < content:
                    break
            lines.append(line[content:] if line.strip() else "")
            self.index += 1
        while lines and not lines[-1]:
            lines.pop()
        if style == ">":
            text = re.sub(r"(?<=[^\n])\n(?=[^\n ])", " ", "\n".join(lines))
            text = re.sub(r"\n(\n+)", r"\1", text)
        else:
            text = "\n".join(lines)
        return text if chomp == "-" or not lines else text + "\n"


def metadata(directory):
    """A local action's metadata file: exactly one of action.yml and action.yaml."""
    found = [directory / name for name in METADATA if (directory / name).is_file()]
    return found[0] if len(found) == 1 else None


def reference(root, path, raw, uses):
    """Classify one `uses:` value: (local action metadata or None, problem or None)."""
    if not isinstance(uses, str) or not uses:
        return None, "unrecognised reference"
    if uses.startswith("./"):
        target = (root / uses[2:]).resolve()
        if root.resolve() not in target.parents:
            return None, "local reference outside the checkout"
        if target.suffix in WORKFLOW_SUFFIXES:
            ok = target.parent == (root / ".github/workflows").resolve() and target.is_file()
            return None, None if ok else "local workflow not found in .github/workflows"
        found = metadata(target) if target.is_dir() else None
        return (found, None) if found else (None, "local action without action.yml or action.yaml")
    pinned = IMAGE.fullmatch(uses) if uses.startswith("docker://") else COMMIT.fullmatch(uses)
    if not pinned:
        return None, "pin it to a full commit SHA (or an image digest)"
    return None, None if TAG_COMMENT.match(raw) else "add the release tag as a # comment on this line"


class Inventory:
    """Every workflow under .github/workflows (*.yml and *.yaml) and every local action
    they or .github/actions reach, with each `uses:` classified. Anything that cannot be
    classified is a problem, reported with its file and line."""

    def __init__(self, root=ROOT):
        root = Path(root).resolve()
        workflows = sorted(path for path in (root / ".github/workflows").glob("*")
                           if path.suffix in WORKFLOW_SUFFIXES and path.is_file())
        self.workflows, self.actions, self.problems, read = {}, {}, [], {}
        pending = list(workflows)
        for directory in sorted((root / ".github/actions").glob("*")):
            if directory.is_dir():
                found = metadata(directory)
                if found:
                    pending.append(found)
                else:
                    self.problems.append(f"{directory.relative_to(root)}: no action.yml or action.yaml")
        while pending:
            path = pending.pop(0)
            if path in read:
                continue
            read[path] = document, uses = Yaml.read(path)
            where = path.relative_to(root)
            keys = sum(bool(USES_KEY.match(line)) for line in path.read_text().splitlines())
            if keys != len(uses):
                self.problems.append(f"{where}: {keys} uses: lines but {len(uses)} read as references")
            for line, raw, value in uses:
                found, problem = reference(root, path, raw, value)
                if problem:
                    self.problems.append(f"{where}:{line}: {problem}: {value}")
                if found:
                    pending.append(found)
        for path, (document, _uses) in read.items():
            if path in workflows:
                self.workflows[path.name] = document
            else:
                self.actions["./" + str(path.parent.relative_to(root))] = document


def workflows():
    return Inventory().workflows


def events(workflow):
    trigger = workflow["on"]
    return {trigger} if isinstance(trigger, str) else set(trigger)


def listed(value):
    return [value] if isinstance(value, str) else list(value or [])


def pull_request_reachable(flows):
    """Workflows a pull request runs, directly or through local reusable workflows."""
    reachable = {name for name, flow in flows.items() if events(flow) & PULL_REQUEST_EVENTS}
    pending = list(reachable)
    while pending:
        for job in flows[pending.pop()]["jobs"].values():
            called = job.get("uses", "").removeprefix("./.github/workflows/")
            if called in flows and called not in reachable:
                reachable.add(called)
                pending.append(called)
    return reachable


def writes(workflow, job):
    granted = job.get("permissions", workflow.get("permissions"))
    if isinstance(granted, str):
        return {"write-all"} if granted == "write-all" else set()
    return {scope for scope, level in (granted or {}).items() if level == "write"}


def strings(value):
    if isinstance(value, dict):
        for item in value.values():
            yield from strings(item)
    elif isinstance(value, list):
        for item in value:
            yield from strings(item)
    elif isinstance(value, str):
        yield value


def secret_names(workflow, job):
    """Each secret a job's expressions name, lowercased: by dot or by index with either
    quote. None stands for the whole context (`toJSON(secrets)`, `secrets: inherit`)."""
    names = {None} if job.get("secrets") == "inherit" else set()
    for text in strings([workflow.get("env"), job]):
        for expression in EXPRESSION.findall(text):
            for match in SECRET.finditer(expression):
                name = match[1] or match[2] or match[3]
                names.add(name.lower() if name else None)
    return names


def privileges(workflow, job):
    held = {f"{scope}: write" for scope in writes(workflow, job)}
    if "environment" in job:
        held.add("environment")
    if secret_names(workflow, job):
        held.add("secrets")
    return held


def conjuncts(condition):
    """Split a condition into its top-level && terms, ignoring quoted text and parentheses."""
    text = " ".join(re.sub(r"^\$\{\{(.*)\}\}$", r"\1", (condition or "").strip(), flags=re.S).split())
    terms, depth, start, quoted = [], 0, 0, False
    for position, character in enumerate(text):
        if character == "'":
            quoted = not quoted
        elif not quoted and character in "()":
            depth += 1 if character == "(" else -1
        elif not quoted and depth == 0 and text.startswith("&&", position):
            terms.append(text[start:position])
            start = position + 2
    return [term.strip() for term in [*terms, text[start:]] if term.strip()]


def compared(terms, field):
    """The values a term restricts `field` to, when it is only a disjunction of equalities."""
    for term in terms:
        matches = [re.fullmatch(rf"{re.escape(field)} == '([^']+)'", option.strip())
                   for option in term.strip("() ").split("||")]
        if all(matches):
            return {match[1] for match in matches}
    return set()


def main_only(jobs, name):
    """The job runs only from the default branch: its own guard, or a guarded job it needs."""
    condition = jobs[name].get("if", "")
    terms = conjuncts(condition)
    if MAIN_GUARDS & set(terms):
        return True
    # always(), cancelled() and failure() drop the implicit success() over needs.
    bypass = re.search(r"\b(always|cancelled|failure)\(\)", condition)
    return any(main_only(jobs, need) and (not bypass or f"needs.{need}.result == 'success'" in terms)
               for need in listed(jobs[name].get("needs")))


def caches(steps):
    """Yield each cache key or setup-action cache setting these steps use, through local actions."""
    ids = {}
    for step in steps or []:
        ids[step.get("id")] = step
        action, settings = step.get("uses", "").split("@")[0], step.get("with") or {}
        if action in CACHE_ACTIONS:
            key = settings["key"]
            restored = re.fullmatch(r"\$\{\{ steps\.([\w-]+)\.outputs\.cache-primary-key \}\}", key)
            yield ids[restored[1]]["with"]["key"] if restored else key
        elif action in SETUP_CACHES and settings.get("cache"):
            yield settings["cache"]
        elif action.startswith("./") and not action.endswith(WORKFLOW_SUFFIXES):
            yield from caches(Yaml.load(metadata(ROOT / action[2:]))["runs"].get("steps"))


def privileged(workflow, job):
    """A job that can write, deploys to an environment or reads a secret other than GITHUB_TOKEN."""
    secrets = secret_names(workflow, job) - {"github_token"}
    return bool(writes(workflow, job) or "environment" in job or secrets)


def privileged_jobs(flows):
    """Jobs that hold privileges themselves, and every job of a local reusable workflow
    a privileged job calls: a called workflow runs with its caller's permissions and
    secrets, whatever its own definition declares."""
    held = {(name, job_name) for name, flow in flows.items()
            for job_name, job in flow["jobs"].items() if privileged(flow, job)}
    pending = sorted(held)
    while pending:
        name, job_name = pending.pop()
        called = flows[name]["jobs"][job_name].get("uses", "")
        target = called.removeprefix("./.github/workflows/")
        if called.startswith("./.github/workflows/") and target in flows:
            for called_job in flows[target]["jobs"]:
                if (target, called_job) not in held:
                    held.add((target, called_job))
                    pending.append((target, called_job))
    return held


def scripts():
    inventory = Inventory()
    for name, flow in inventory.workflows.items():
        for job_name, job in flow["jobs"].items():
            for step in job.get("steps") or []:
                yield f"{name}: {job_name}", step.get("run", "")
    for name, action in inventory.actions.items():
        for step in action["runs"].get("steps") or []:
            yield name, step.get("run", "")


class TrustBoundaryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.inventory = Inventory()
        cls.flows = cls.inventory.workflows
        cls.reachable = pull_request_reachable(cls.flows)

    def jobs(self, names=None):
        for name in sorted(names or self.flows):
            for job_name, job in self.flows[name]["jobs"].items():
                yield name, job_name, job

    def test_pull_requests_never_run_with_base_repository_privileges(self):
        expected = {name for name in ("ci.yml", "pr-title.yml", "private-evaluation.yml") if present(name)}
        self.assertTrue(expected <= self.reachable)
        for name, flow in self.flows.items():
            with self.subTest(workflow=name):
                self.assertNotIn("pull_request_target", events(flow))
                # A repository default must not decide what a job may write.
                self.assertIn("permissions", flow)
        for name, job_name, job in self.jobs(self.reachable):
            with self.subTest(workflow=name, job=job_name):
                self.assertEqual(privileges(self.flows[name], job), set())
                uses = job.get("uses", "./.github/workflows/")
                self.assertTrue(uses.startswith("./.github/workflows/"), "remote reusable workflow")

    def test_jobs_run_on_github_hosted_runners_unless_the_repository_names_a_pool(self):
        for name, job_name, job in self.jobs(set(self.flows) - PRIVATE_POOL_WORKFLOWS):
            if "uses" not in job:
                with self.subTest(workflow=name, job=job_name):
                    labels, defaults, reads = runner_choices(job["runs-on"])
                    self.assertLessEqual(labels, HOSTED_RUNNERS)
                    # Every variable falls back to its hosted label when unset.
                    self.assertEqual(len(defaults), reads)
                    for variable, default in defaults:
                        self.assertEqual(RUNNER_VARIABLES.get(variable), default, variable)

    def test_persistent_runner_never_serves_pull_requests_or_keeps_credentials(self):
        persistent = [(name, job_name, job) for name, job_name, job in self.jobs()
                      if PERSISTENT_RUNNER in json.dumps(job.get("runs-on"))]
        self.assertTrue(persistent)
        for name, job_name, job in persistent:
            with self.subTest(workflow=name, job=job_name):
                self.assertNotIn(name, self.reachable)
                checkouts = [step for step in job["steps"] if step.get("uses", "").startswith("actions/checkout@")]
                self.assertTrue(checkouts)
                for step in checkouts:
                    self.assertEqual((step.get("with") or {}).get("persist-credentials"), "false")

    def test_only_the_reviewed_release_and_maintenance_jobs_can_write(self):
        held = {(name, job_name): scopes for name, job_name, job in self.jobs()
                if (scopes := writes(self.flows[name], job))}
        self.assertEqual(held, {job: scopes for job, scopes in WRITERS.items() if present(job[0])})
        for (name, job_name), scopes in held.items():
            if "id-token" in scopes:
                with self.subTest(workflow=name, job=job_name):
                    # The OIDC subject then names the environment that cloud trust policies admit.
                    self.assertIn("environment", self.flows[name]["jobs"][job_name])

    def test_every_reference_is_pinned_or_local(self):
        self.assertEqual(self.inventory.problems, [])

    def test_the_inventory_reads_every_workflow_and_local_action(self):
        on_disk = {path.name for path in WORKFLOWS.glob("*") if path.suffix in WORKFLOW_SUFFIXES}
        self.assertEqual(set(self.flows), on_disk)
        self.assertTrue({f"./.github/actions/{path.name}" for path in ACTIONS.glob("*") if path.is_dir()}
                        <= set(self.inventory.actions))

    def test_reusable_workflows_run_with_their_callers_privileges(self):
        held = privileged_jobs(self.flows)
        for name, job_name, job in self.jobs():
            called = job.get("uses", "").removeprefix("./.github/workflows/")
            if (name, job_name) in held and called in self.flows:
                for called_job in self.flows[called]["jobs"]:
                    with self.subTest(caller=f"{name}: {job_name}", called=f"{called}: {called_job}"):
                        self.assertIn((called, called_job), held)

    def test_jobs_that_read_secrets_run_in_an_environment(self):
        # A repository secret reaches any branch a writer dispatches from; an
        # environment's deployment branch policy does not.
        readers = [(name, job_name, job) for name, job_name, job in self.jobs()
                   if "secrets" in privileges(self.flows[name], job)]
        self.assertTrue(readers)
        for name, job_name, job in readers:
            with self.subTest(workflow=name, job=job_name):
                self.assertIn("environment", job)

    def test_privileged_jobs_run_only_from_main_or_a_verified_workflow_run(self):
        privileged = {(name, job_name) for name, job_name, job in self.jobs()
                      if privileges(self.flows[name], job)}
        expected = set(WRITERS) | {("notify-cloud.yml", "notify"), ("prepare-release.yml", "prepare")}
        self.assertTrue({job for job in expected if present(job[0])} <= privileged)
        for name, job_name in sorted(privileged):
            with self.subTest(workflow=name, job=job_name):
                self.assertNotIn(name, self.reachable)
                if events(self.flows[name]) == {"workflow_run"}:
                    continue  # Guarded by the triggering-run checks below.
                self.assertTrue(main_only(self.flows[name]["jobs"], job_name), "needs a main-only guard")

    def test_workflow_run_consumers_verify_the_triggering_run(self):
        consumers = {name: flow for name, flow in self.flows.items() if "workflow_run" in events(flow)}
        # notify-cloud.yml is the only consumer; without it there is nothing to verify.
        if present("notify-cloud.yml"):
            self.assertIn("notify-cloud.yml", consumers)
        for name, flow in consumers.items():
            trigger = flow["on"]["workflow_run"]
            self.assertEqual(trigger.get("branches"), ["main"], name)
            for job_name, job in flow["jobs"].items():
                with self.subTest(workflow=name, job=job_name):
                    terms = conjuncts(job.get("if"))
                    self.assertIn("github.event.workflow_run.head_repository.full_name == github.repository", terms)
                    accepted = compared(terms, "github.event.workflow_run.event")
                    self.assertTrue(accepted)
                    self.assertFalse(accepted & PULL_REQUEST_EVENTS)
                    # A pull request can add a workflow with the same display name; only the path is unique.
                    paths = compared(terms, "github.event.workflow_run.path")
                    self.assertTrue(paths)
                    files = {path.removeprefix(".github/workflows/") for path in paths}
                    self.assertTrue(files <= set(self.flows) - self.reachable)
                    self.assertEqual({self.flows[file]["name"] for file in files}, set(trigger["workflows"]))

    def test_pull_request_caches_keep_fork_and_dependabot_runs_apart(self):
        for name in sorted(self.reachable):
            flow = self.flows[name]
            for job_name, job in flow["jobs"].items():
                for key in caches(job.get("steps")):
                    with self.subTest(workflow=name, job=job_name, key=key):
                        self.assertTrue(any(separator in key for separator in SEPARATED_KEYS))
                        if "CI_ISOLATED_CACHE" in key:
                            self.assertNotIn("CI_ISOLATED_CACHE", job.get("env") or {})
                            switch = " ".join(flow["env"]["CI_ISOLATED_CACHE"].split())
                            self.assertIn("github.event.pull_request.head.repo.full_name == github.repository", switch)
                            self.assertIn("github.event.pull_request.user.login != 'dependabot[bot]'", switch)

    def test_run_scripts_take_event_and_input_values_from_the_environment(self):
        for location, script in scripts():
            for expression in re.findall(r"\$\{\{\s*(.*?)\s*\}\}", script):
                with self.subTest(location=location, expression=expression):
                    self.assertTrue(expression.startswith("matrix."), "pass it through env instead")


class PinRuleTests(unittest.TestCase):
    """The reference rule on small trees, so a regression shows without editing the real workflows."""

    SHA = "0123456789abcdef0123456789abcdef01234567"
    DIGEST = "sha256:" + "ab" * 32
    PINNED = f"actions/checkout@{SHA} # v7"
    CALLER = ("name: Caller\non: workflow_dispatch\npermissions:\n  contents: read\njobs:\n"
              "  build:\n    permissions:\n      contents: read\n      packages: write\n    uses: {call}\n")
    # A called workflow that declares no permissions of its own.
    CALLEE = "name: Called\non: workflow_call\njobs:\n  inner:\n    runs-on: ubuntu-24.04\n    steps:\n{steps}"
    ENTRY = "name: Entry\non: workflow_dispatch\npermissions:\n  contents: read\njobs:\n" \
            "  build:\n    runs-on: ubuntu-24.04\n    steps:\n{steps}"
    COMPOSITE = "name: Local\nruns:\n  using: composite\n  steps:\n{steps}"

    @staticmethod
    def steps(*lines):
        return "".join(f"      - {line}\n" for line in lines)

    @staticmethod
    def composite_steps(*lines):
        return "".join(f"    - {line}\n" for line in lines)

    def problems(self, files):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / ".github/workflows").mkdir(parents=True)
            for name, text in files.items():
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_text(text)
            return Inventory(root).problems

    def assertFlagged(self, problems, where):
        self.assertTrue(any(problem.startswith(where) for problem in problems), problems)

    def test_a_yaml_callee_of_a_privileged_caller_is_checked(self):
        files = {".github/workflows/caller.yml": self.CALLER.format(call="./.github/workflows/native.yaml"),
                 ".github/workflows/native.yaml": self.CALLEE.format(steps=self.steps("uses: actions/checkout@v7"))}
        self.assertFlagged(self.problems(files), ".github/workflows/native.yaml:7")
        files[".github/workflows/native.yaml"] = self.CALLEE.format(steps=self.steps(f"uses: {self.PINNED}"))
        self.assertEqual(self.problems(files), [])

    def test_a_yaml_entry_point_is_checked(self):
        files = {".github/workflows/entry.yaml": self.ENTRY.format(steps=self.steps("uses: actions/checkout@v7"))}
        self.assertFlagged(self.problems(files), ".github/workflows/entry.yaml:9")

    def test_a_composite_outside_github_actions_is_followed(self):
        unpinned = self.COMPOSITE.format(steps=self.composite_steps("uses: actions/checkout@v7"))
        direct = {".github/workflows/entry.yml": self.ENTRY.format(steps=self.steps("uses: ./ci/setup")),
                  "ci/setup/action.yml": unpinned}
        self.assertFlagged(self.problems(direct), "ci/setup/action.yml:5")
        nested = {".github/workflows/entry.yml": self.ENTRY.format(steps=self.steps("uses: ./.github/actions/outer")),
                  ".github/actions/outer/action.yml": self.COMPOSITE.format(
                      steps=self.composite_steps("uses: ./ci/inner")),
                  "ci/inner/action.yml": unpinned}
        self.assertFlagged(self.problems(nested), "ci/inner/action.yml:5")

    def test_action_yaml_metadata_is_read(self):
        files = {".github/workflows/entry.yml": self.ENTRY.format(steps=self.steps("uses: ./ci/setup")),
                 "ci/setup/action.yaml": self.COMPOSITE.format(steps=self.composite_steps("uses: actions/checkout@v7"))}
        self.assertFlagged(self.problems(files), "ci/setup/action.yaml:5")

    def test_a_local_reference_that_does_not_resolve_fails(self):
        for uses in ("./ci/missing", "./.github/workflows/missing.yml", "./docs"):
            with self.subTest(uses=uses):
                files = {".github/workflows/entry.yml": self.ENTRY.format(steps=self.steps(f"uses: {uses}")),
                         "docs/readme.md": "no metadata\n"}
                self.assertFlagged(self.problems(files), ".github/workflows/entry.yml:9")

    def test_a_quoted_pin_is_read_with_its_own_comment(self):
        quoted = f"uses: 'actions/checkout@{self.SHA}' # v7"
        files = {".github/workflows/entry.yml": self.ENTRY.format(steps=self.steps(quoted))}
        self.assertEqual(self.problems(files), [])
        # A second quoted occurrence without a comment fails, whatever else the file holds.
        files[".github/workflows/entry.yml"] = self.ENTRY.format(steps=self.steps(
            f"uses: {self.PINNED}", quoted, f'uses: "actions/checkout@{self.SHA}"'))
        self.assertEqual([problem.split(": ")[0] for problem in self.problems(files)],
                         [".github/workflows/entry.yml:11"])

    def test_docker_images_are_pinned_by_digest(self):
        for uses, ok in ((f"docker://rhysd/actionlint@{self.DIGEST} # 1.7.12", True),
                         ("docker://rhysd/actionlint:1.7.12", False),
                         (f"docker://rhysd/actionlint@{self.DIGEST}", False)):
            with self.subTest(uses=uses):
                files = {".github/workflows/entry.yml": self.ENTRY.format(steps=self.steps(f"uses: {uses}"))}
                self.assertEqual(self.problems(files) == [], ok)

    def test_remote_references_need_a_full_commit(self):
        for ref in ("main", "v7", "v7.0.2", self.SHA[:7], self.SHA[:39]):
            for uses in (f"actions/checkout@{ref}", f"Ixway-Labs/ixway/.github/workflows/called.yml@{ref}"):
                with self.subTest(uses=uses):
                    files = {".github/workflows/entry.yml": self.ENTRY.format(steps=self.steps(f"uses: {uses} # v7")),
                             ".github/workflows/caller.yml": self.CALLER.format(call=f"{uses} # v1")}
                    problems = self.problems(files)
                    self.assertFlagged(problems, ".github/workflows/entry.yml:9")
                    self.assertFlagged(problems, ".github/workflows/caller.yml:10")

    def test_a_full_commit_needs_its_tag_comment(self):
        files = {".github/workflows/caller.yml": self.CALLER.format(
            call=f"Ixway-Labs/ixway/.github/workflows/called.yml@{self.SHA}")}
        self.assertFlagged(self.problems(files), ".github/workflows/caller.yml:10")
        files[".github/workflows/caller.yml"] = self.CALLER.format(
            call=f"Ixway-Labs/ixway/.github/workflows/called.yml@{self.SHA} # v1")
        self.assertEqual(self.problems(files), [])

    def test_nightly_calling_the_native_workflow_at_a_branch_fails(self):
        nightly = (WORKFLOWS / "nightly.yml").read_text().splitlines(keepends=True)
        local = "    uses: ./.github/workflows/wolfi-platform.yml\n"
        calls = [number for number, line in enumerate(nightly, 1) if line == local]
        self.assertTrue(calls, "nightly.yml no longer calls the native workflow locally")
        for number in calls:
            with self.subTest(line=number), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                shutil.copytree(ROOT / ".github", root / ".github")
                edited = list(nightly)
                edited[number - 1] = local.replace("./.github", "Ixway-Labs/ixway/.github")[:-1] + "@main\n"
                (root / ".github/workflows/nightly.yml").write_text("".join(edited))
                self.assertFlagged(Inventory(root).problems, f".github/workflows/nightly.yml:{number}")


class SecretTests(unittest.TestCase):
    """Every spelling of a secrets reference except GITHUB_TOKEN makes a job privileged."""

    WORKFLOW = {"permissions": {"contents": "read"}}

    def job(self, value, at="env"):
        if at == "env":
            return {"runs-on": "ubuntu-24.04", "env": {"VALUE": value}}
        if at == "step":
            return {"runs-on": "ubuntu-24.04", "steps": [{"run": "true", "env": {"VALUE": value}}]}
        return {"uses": "./.github/workflows/called.yml", "secrets": {"value": value}}

    def test_named_secrets_are_privileged_by_dot_and_by_index(self):
        for value in ("${{ secrets.TOKEN }}", "${{ secrets['TOKEN'] }}", '${{ secrets["TOKEN"] }}',
                      "${{ toJSON(secrets) }}", "${{ secrets[format('{0}', 'TOKEN')] }}"):
            for at in ("env", "step", "forwarded"):
                with self.subTest(value=value, at=at):
                    self.assertTrue(privileged(self.WORKFLOW, self.job(value, at)))
                    self.assertIn("secrets", privileges(self.WORKFLOW, self.job(value, at)))

    def test_github_token_alone_is_not_privileged(self):
        for value in ("${{ secrets.GITHUB_TOKEN }}", "${{ secrets['GITHUB_TOKEN'] }}",
                      '${{ secrets["GITHUB_TOKEN"] }}', "${{ secrets.github_token }}"):
            for at in ("env", "step", "forwarded"):
                with self.subTest(value=value, at=at):
                    self.assertFalse(privileged(self.WORKFLOW, self.job(value, at)))

    def test_inherited_secrets_are_privileged(self):
        job = {"uses": "./.github/workflows/called.yml", "secrets": "inherit"}
        self.assertTrue(privileged(self.WORKFLOW, job))

    def test_the_word_outside_an_expression_is_not_a_secret(self):
        self.assertFalse(privileged(self.WORKFLOW, self.job("no secrets here")))


if __name__ == "__main__":
    unittest.main()
