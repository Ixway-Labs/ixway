import json
import os
from pathlib import Path
import re
import tempfile
import unittest
from unittest.mock import patch

from ci_contract import ALL, SDK, main, matches, plan, selection, verify

ROOT = Path(__file__).resolve().parents[1]


class WorkflowRoutingTests(unittest.TestCase):
    def test_source_and_title_jobs_select_their_runner_pool_independently_of_the_event(self):
        def pool(variable):
            return "${{ vars.%s || 'ubuntu-24.04' }}" % variable

        docker = {"ordinary", "distributed", "upgrade", "types", "stress", "browser", "tools"}
        linux = (ALL | {"plan", "gate", "compatibility"}) - docker - {"timing"}
        expected = dict.fromkeys(linux, pool("IXWAY_LINUX_RUNNER")) | dict.fromkeys(docker, pool("IXWAY_DOCKER_RUNNER"))
        expected["timing"] = pool("IXWAY_TIMING_RUNNER")

        for filename, runners in (("ci.yml", expected), ("pr-title.yml", {"title": pool("IXWAY_LINUX_RUNNER")})):
            with self.subTest(workflow=filename):
                workflow = (ROOT / ".github/workflows" / filename).read_text()
                jobs = re.split(r"^  ([\w-]+):\n", workflow.split("\njobs:\n", 1)[1], flags=re.M)
                self.assertEqual(set(jobs[1::2]), set(runners))
                for job, body in zip(jobs[1::2], jobs[2::2], strict=True):
                    self.assertEqual(re.findall(r"^    runs-on: (.+)$", body, re.M), [runners[job]], job)
                self.assertIn("\n  pull_request:\n", workflow)
                self.assertNotIn("\n  pull_request_target:", workflow)


class MergeContractTests(unittest.TestCase):
    def test_classification_expands_on_unknown_or_shared_files(self):
        self.assertEqual(selection(["docs/research/results.md"]), set())
        self.assertEqual(selection(["sdk/connect/tests/test_connect.py"]), {"connect"})
        self.assertEqual(selection(["docs/configure/instance.md"]), ALL)
        self.assertEqual(selection(["sdk/conformance/gateway.json"]), ALL)
        self.assertEqual(selection([".github/workflows/ci.yml"]), ALL)
        self.assertIn("upgrade", selection(["priv/repo/migrations/1_upgrade.exs"]))
        for path in ("lib/ixway/application.ex", "lib/ixway/shared_runtime/inference_service.ex",
                     "lib/ixway_web/shared_inference_endpoint.ex", "test/support/shared_inference_pooler.ex",
                     "test/plumbline/api/ixway/shared_runtime/adapter_test.exs",
                     "test/plumbline/behavior/shared_runtime_context_test.exs"):
            self.assertIn("upgrade", selection([path]))
        self.assertIn("javascript", selection(["lib/ixway_web/router.ex"]))
        self.assertIn("distributed", selection(["lib/ixway/observe.ex"]))
        self.assertIn("timing", selection(["lib/ixway/gateway/stream.ex"]))

    def test_plumbline_contracts_run_in_the_owning_source_jobs(self):
        self.assertEqual(selection(["sdk/elixir/test/plumbline/standard.lock"]), {"elixir_sdk"})
        self.assertIn("ordinary", selection(["test/plumbline/standard.lock"]))
        self.assertIn("timing", selection(["test/plumbline/behavior/gateway_fallback_test.exs"]))
        workflow = (ROOT / ".github/workflows/ci.yml").read_text()
        ordinary = workflow.split("\n  ordinary:", 1)[1].split("\n  distributed:", 1)[0]
        sdk = workflow.split("\n  elixir_sdk:", 1)[1].split("\n  python_sdk:", 1)[0]
        migration = selection(["priv/repo/migrations/add_models.exs"])
        self.assertIn("ordinary", migration)
        self.assertNotIn("types", migration)
        self.assertIn("needs: [plan, compile, types]", ordinary)
        self.assertIn("!cancelled() && needs.compile.result == 'success'", ordinary)
        self.assertIn("needs.types.result == 'success' || needs.types.result == 'skipped'", ordinary)
        self.assertIn("contains(fromJSON(needs.plan.outputs.required), 'ordinary')", ordinary)
        self.assertIn("uses: ./.github/actions/gateway-plt", ordinary)
        plumbline = ordinary.split("- id: tests", 1)[1].split("- uses:", 1)[0]
        self.assertIn('PLUMBLINE_BUILD_PATH=$(mktemp -d "', plumbline)
        self.assertIn("export PLUMBLINE_BUILD_PATH", plumbline)
        self.assertIn('cp -a _build/test/. "$PLUMBLINE_BUILD_PATH/"', plumbline)
        self.assertNotIn("unset IXWAY_CI_COMPILED_WORKSPACE", plumbline)
        self.assertNotIn("export MIX_BUILD_PATH", plumbline)
        self.assertIn("mix test.plumbline", plumbline)
        self.assertIn("MIX_TEST_DATABASE_PREFIX: ixway_local_consumer_", ordinary)
        self.assertIn("scripts/local_inference_walkthrough.exs --smoke", ordinary)
        self.assertNotIn("mix test.parallel", ordinary)
        self.assertIn("test -s test/plumbline/standard.lock", sdk)
        self.assertIn("mix plumbline.ci", sdk)

    def test_optional_local_bench_selects_its_contract_tests(self):
        paths = ["scripts/bench", "bench/local/journeys_test.exs", "scripts/test_workload_local_bench.py"]
        self.assertEqual(selection(paths), {"tools"})
        self.assertEqual(selection(paths + ["lib/ixway/observe.ex"]), {"tools"} | selection(["lib/ixway/observe.ex"]))

    def test_changelog_adds_documentation_and_release_checks(self):
        changelog = {"compile", "docs", "tools"}
        self.assertEqual(selection(["CHANGELOG.md"]), changelog)
        for package, lane in SDK.items():
            with self.subTest(package=package):
                paths = [f"sdk/{package}/README.md", "CHANGELOG.md"]
                self.assertEqual(selection(paths), changelog | {lane})
        for shared in ("sdk/conformance/client_contract.json", "mix.exs", "unknown/input"):
            with self.subTest(shared=shared):
                self.assertEqual(selection(["CHANGELOG.md", shared]), ALL)

    def test_documentation_selects_its_consumers(self):
        docs = {"compile", "docs"}
        for path in ("README.md", "AGENTS.md", "docs/testing.md", "docs/adr/architecture-decisions.md",
                     "docs/api.md", "docs/providers-ollama.md", "docs/performance.md"):
            with self.subTest(path=path):
                self.assertEqual(selection([path]), docs)
        for path in ("docs/configure/instance.md", "docs/performance.json", "priv/routing/classifier/prompt.md"):
            with self.subTest(path=path):
                self.assertEqual(selection([path]), ALL)

    def test_repository_metadata_and_workflow_checks_compose_with_source_changes(self):
        metadata = [".github/dependabot.yml", ".github/PULL_REQUEST_TEMPLATE.md", "CONTRIBUTING.md"]
        self.assertEqual(selection(metadata), set())
        workflows = [".github/workflows/nightly.yml", ".github/workflows/promote.yml", ".github/actionlint.yaml"]
        self.assertEqual(selection(metadata + workflows), {"tools"})
        self.assertEqual(selection(workflows + ["docs/testing.md"]), {"tools", "compile", "docs"})
        source = ["lib/ixway/observe.ex"]
        self.assertEqual(selection(source + metadata + workflows), selection(source) | {"tools"})
        for path in (".github/workflows/new.yml", ".github/workflows/ci.yml", ".github/workflows/full-qualification.yml",
                     ".github/actions/ci-beam/action.yml", "scripts/ci_contract.py", "mix.lock"):
            with self.subTest(path=path):
                self.assertEqual(selection(metadata + [path]), ALL)

    def test_client_interfaces_select_all_sdk_checks_in_source_and_tests(self):
        for path in (
            "lib/ixway/client_contract.ex",
            "test/ixway_web/api_contract_coverage_test.exs",
            "lib/ixway_web/router.ex",
            "lib/ixway_web/controllers/economics_controller.ex",
            "test/ixway_web/controllers/execution_annotation_controller_test.exs",
            "lib/ixway_web/plugs/gateway.ex",
            "lib/ixway_web/mcp/transport.ex",
            "test/ixway/gateway/model_catalog_test.exs",
            "lib/ixway/dialect/responses.ex",
            "lib/ixway/egress/stream_end.ex",
        ):
            with self.subTest(path=path):
                self.assertTrue(set(SDK.values()) <= selection([path]))

    def test_internal_paths_keep_their_gateway_checks_without_selecting_sdks(self):
        for path, required in (
            ("lib/ixway_web/live/api_keys_live.ex", {"browser", "javascript"}),
            ("lib/ixway_web/live/configure/providers_area.ex", {"browser", "javascript"}),
            ("test/ixway_web/live/mcp_live_test.exs", {"browser", "javascript"}),
            ("lib/ixway/gateway/routing_scorer.ex", {"timing", "stress"}),
            ("test/ixway/providers/nvidia_test.exs", {"types", "distributed"}),
        ):
            with self.subTest(path=path):
                selected = selection([path])
                self.assertTrue((required | {"compile", "ordinary"}) <= selected)
                self.assertTrue(selected.isdisjoint(SDK.values()))
                self.assertEqual(selection([path, "sdk/python/ixway_doctor.py"]), selected | {"python_sdk"})

    @patch.dict(os.environ, GITHUB_EVENT_NAME="pull_request")
    def test_draft_and_ready_select_different_work_on_the_same_head(self):
        pr = {"base": {"sha": "base"}, "head": {"sha": "head"}}
        with patch("ci_contract.check_signoffs") as signoffs, patch("ci_contract.changed", return_value=ALL):
            draft = plan({"pull_request": dict(pr, draft=True)}, False)
            self.assertEqual(draft, {"tools", "javascript", "python_sdk", "connect", "typescript"})
            self.assertEqual(plan({"pull_request": dict(pr, draft=False)}, False), ALL)
            self.assertEqual(signoffs.call_count, 2)
        self.assertEqual(plan({}, True), ALL)

    def test_draft_gate_never_issues_a_merge_receipt(self):
        with tempfile.TemporaryDirectory() as directory:
            event = Path(directory, "event.json")
            event.write_text(json.dumps({"pull_request": {"draft": True}}))
            needs = {lane: {"result": "skipped"} for lane in ALL}
            needs.update(plan={"result": "success"}, tools={"result": "success"})
            with patch("sys.argv", ["ci_contract.py", "gate"]), patch.dict(
                os.environ, GITHUB_EVENT_NAME="pull_request", GITHUB_EVENT_PATH=str(event),
                REQUIRED='["tools"]', NEEDS=json.dumps(needs), RUNNER_TEMP=directory,
            ):
                main()
                self.assertFalse(Path(directory, "receipt.json").exists())

    def test_ready_pr_receipt_is_bound_to_the_tested_tree_for_each_source(self):
        needs = {lane: {"result": "skipped"} for lane in ALL}
        needs.update(plan={"result": "success"}, tools={"result": "success"})
        for repo, author in (("org/gateway", "maintainer"), ("contributor/gateway", "contributor"),
                             ("org/gateway", "dependabot[bot]")):
            with self.subTest(repo=repo, author=author), tempfile.TemporaryDirectory() as directory:
                event = Path(directory, "event.json")
                event.write_text(json.dumps({"pull_request": {
                    "number": 3, "draft": False, "base": {"sha": "base"},
                    "head": {"sha": "head", "repo": {"full_name": repo}}, "user": {"login": author},
                }}))
                with patch("sys.argv", ["ci_contract.py", "gate"]), patch.dict(
                    os.environ, GITHUB_EVENT_NAME="pull_request", GITHUB_EVENT_PATH=str(event),
                    REQUIRED='["tools"]', NEEDS=json.dumps(needs), RUNNER_TEMP=directory,
                    GITHUB_RUN_ID="42", GITHUB_RUN_ATTEMPT="2",
                ), patch("ci_contract.git", side_effect=["workflow", "synthetic", "tree"]):
                    main()
                self.assertEqual(json.loads(Path(directory, "receipt.json").read_text()), {
                    "schema": 1, "workflow_blob": "workflow", "required": ["tools"], "pr": 3,
                    "base": "base", "head": "head", "tested": "synthetic", "tree": "tree",
                    "run": 42, "attempt": 2,
                })

    def test_gate_requires_all_selected_jobs_and_the_classifier(self):
        needs = {lane: {"result": "skipped"} for lane in ALL}
        needs.update(plan={"result": "success"}, ordinary={"result": "success"})
        verify({"ordinary"}, needs)
        with self.assertRaises(ValueError):
            verify({"ordinary", "missing"}, needs)
        for result in ("skipped", "failure", "cancelled"):
            with self.subTest(result=result), self.assertRaises(ValueError):
                verify({"ordinary"}, dict(needs, ordinary={"result": result}))
        with self.assertRaises(ValueError):
            verify({"ordinary"}, dict(needs, plan={"result": "failure"}))
        with self.assertRaises(ValueError):
            verify({"ordinary"}, {k: v for k, v in needs.items() if k != "types"})

    @patch.dict(os.environ, GITHUB_EVENT_NAME="push", GITHUB_REPOSITORY="fixture/repo", GITHUB_SHA="main")
    def test_main_only_skips_source_jobs_for_proven_equivalence(self):
        for evidence, expected in [(True, set()), (False, ALL), (ValueError("bad receipt"), ALL)]:
            with self.subTest(evidence=evidence), patch("ci_contract.equivalent", side_effect=[evidence]) as compare:
                self.assertEqual(plan({"before": "base"}, False), expected)
                compare.assert_called_once_with("main", "base", "fixture/repo")

    def test_main_reuse_checks_source_identity_and_successful_run_attempt(self):
        repo = {"full_name": "org/gateway"}
        base, head, synthetic, merge, tree = ("b", "h", "s", "m", "t")
        record = dict(schema=1, workflow_blob="workflow", required=["docs"], pr=3, base=base, head=head, tested=synthetic, tree=tree, run=4, attempt=2)
        pr = dict(number=3, base={"ref": "main"}, head={"sha": head, "repo": repo},
                  merge_commit_sha=merge, merged=True)
        run = dict(id=4, run_attempt=2, head_sha=head, head_repository=repo, conclusion="success",
                   event="pull_request", path=".github/workflows/ci.yml")
        commit = dict(tree={"sha": tree}, parents=[{"sha": base}, {"sha": head}])
        tested, landed = dict(commit, sha=synthetic), dict(commit, sha=merge)
        args = [record, run, pr, tested, landed, base, "workflow", {"docs"}]
        self.assertTrue(matches(*args))
        for index, changes in [
            (0, {"workflow_blob": "other"}), (0, {"required": []}), (0, {"attempt": 1}), (0, {"pr": 9}), (0, {"run": 8}),
            (1, {"event": "push"}), (1, {"conclusion": "failure"}),
            (1, {"path": ".github/workflows/unrelated.yml"}), (2, {"merged": False}),
            (3, {"tree": {"sha": "other"}}), (4, {"parents": [{"sha": head}]}),
        ]:
            other = args.copy()
            other[index] = dict(other[index], **changes)
            with self.subTest(index=index, changes=changes):
                self.assertFalse(matches(*other))
