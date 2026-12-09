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

main = runpy.run_path(str(Path(__file__).with_name("report-hw-pester.py")))["main"]
deployment = "fc1de714-25b0-4ff0-b18c-5d6bf4c87a13"
pool = "win11-64-24h2-hw-alpha"

for status, run_id in (("passed", ""), ("failed", ""), ("failed", "1"), ("timeout", ""), ("error", "")):
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as archive:
        archive.writestr("result.json", json.dumps({
            "deployment_id": deployment,
            "pool": pool,
            "status": status,
        }))
        if status in {"passed", "failed"}:
            archive.writestr("junit.xml", "<testsuite/>")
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
        assert f"| {deployment} | {pool} | {status} |" in Path("summary.md").read_text()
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
