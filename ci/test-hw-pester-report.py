"""Check that Pester failures fail CI after the summary and reports are written."""

import io
import json
import os
import runpy
import tempfile
import zipfile
from contextlib import chdir
from pathlib import Path
from unittest.mock import Mock, patch

reporter = runpy.run_path(str(Path(__file__).with_name("report-hw-pester.py")))
main = reporter["main"]
deployment = "fc1de714-25b0-4ff0-b18c-5d6bf4c87a13"
pool = "win11-64-24h2-hw-alpha"
ronin_branch = "relops-2699-alpha-gw-from-master"
ronin_hash = "dd99586f"

for status, run_id in (("passed", ""), ("failed", ""), ("failed", "1"), ("timeout", ""), ("error", "")):
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as archive:
        archive.writestr("result.json", json.dumps({
            "deployment_id": deployment,
            "pool": pool,
            "ronin_branch": ronin_branch if status != "timeout" else "",
            "ronin": ronin_hash,
            "status": status,
        }))
        if status in {"passed", "failed"}:
            result = "<failure/>" if status == "failed" else ""
            archive.writestr(
                "junit.xml",
                f'<testsuite><testcase name="runner &lt; ready">{result}</testcase>'
                '<testcase name="driver"><skipped/></testcase></testsuite>',
            )
    run = {"id": 1, "path": ".github/workflows/collect.yml", "head_branch": "main", "event": "workflow_dispatch"}
    get = Mock(side_effect=[
        json.dumps(run if run_id else {"workflow_runs": [run]}).encode(),
        b'{"artifacts":[{"id":2,"expired":false}]}',
        data.getvalue(),
    ])
    env = {"COLLECTOR_READ_TOKEN": "fixture", "COLLECTOR_RUN_ID": run_id, "GITHUB_STEP_SUMMARY": "summary.md"}
    with tempfile.TemporaryDirectory() as directory, chdir(directory):
        with patch.dict(os.environ, env), patch.dict(main.__globals__, {"get": get}):
            try:
                main()
            except SystemExit as error:
                assert status == "failed" and str(error) == "Pester tests failed in 1 deployment(s)."
            else:
                assert status != "failed", "A failing report should fail the workflow"
        if run_id:
            get.assert_any_call("/runs/1", "fixture")
            assert get.call_count == 3, "The hook should only fetch the selected run and artifact"
        summary = Path("summary.md").read_text()
        assert f"| {deployment} | {pool} | {reporter['status_label'](status)} |" in summary
        assert summary.index("## Test results") > summary.index("| Outcome |")
        branch = "unknown branch" if status == "timeout" else ronin_branch
        assert f"Ronin <code>{branch}</code> @ <code>{ronin_hash}</code>" in summary
        if status in {"passed", "failed"}:
            assert f"/ci/pester-status/{status}.svg) · <code>runner &lt; ready</code>" in summary
            assert "**Skipped** · <code>driver</code>" in summary
        else:
            assert "No individual test results recorded." in summary
        report = Path("hw-pester-reports") / deployment
        assert (report / "result.json").is_file()
        assert (report / "junit.xml").is_file() == (status in {"passed", "failed"})

invalid_run = Mock(return_value=b'{"path":".github/workflows/other.yml"}')
with patch.dict(os.environ, {"COLLECTOR_READ_TOKEN": "fixture", "COLLECTOR_RUN_ID": "2"}):
    with patch.dict(main.__globals__, {"get": invalid_run}):
        try:
            main()
        except SystemExit as error:
            assert "Expected a dispatch of the collector workflow" in str(error)
        else:
            raise AssertionError("An unrelated run must be rejected")
invalid_run.assert_called_once_with("/runs/2", "fixture")

passing = "c1969594-f283-4341-80e7-2eaedb92d6c2"
failed_junit = (
    b'<testsuite><testcase name="first in XML"/>'
    b'<testcase name="intentional failure"><failure/></testcase></testsuite>'
)
bundles = []
for identifier, outcome, junit in (
    (passing, "passed", b'<testsuite><testcase name="passing deployment"/></testsuite>'),
    (deployment, "failed", failed_junit),
):
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as archive:
        archive.writestr("result.json", json.dumps({
            "deployment_id": identifier, "pool": pool, "ronin": ronin_hash, "status": outcome,
        }))
        archive.writestr("junit.xml", junit)
    bundles.append(data.getvalue())
get = Mock(side_effect=[
    b'{"workflow_runs":[{"id":1},{"id":2}]}',
    b'{"artifacts":[{"id":3,"expired":false}]}', bundles[0],
    b'{"artifacts":[{"id":4,"expired":false}]}', bundles[1],
])
env = {"COLLECTOR_READ_TOKEN": "fixture", "COLLECTOR_RUN_ID": "", "GITHUB_STEP_SUMMARY": "summary.md"}
with tempfile.TemporaryDirectory() as directory, chdir(directory):
    with patch.dict(os.environ, env), patch.dict(main.__globals__, {"get": get}):
        try:
            main()
        except SystemExit as error:
            assert str(error) == "Pester tests failed in 1 deployment(s)."
        else:
            raise AssertionError("Expected a failure even when a newer deployment passed")
    summary = Path("summary.md").read_text()
    assert summary.index(f"| {deployment} |") < summary.index(f"| {passing} |")
    assert summary.index("### " + pool + " · " + deployment) < summary.index("### " + pool + " · " + passing)
    assert summary.index("<code>intentional failure</code>") < summary.index("<code>first in XML</code>")
