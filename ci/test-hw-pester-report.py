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

for status in ("passed", "failed", "timeout", "error"):
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as archive:
        archive.writestr("result.json", json.dumps({
            "deployment_id": deployment,
            "pool": pool,
            "status": status,
        }))
        if status in {"passed", "failed"}:
            archive.writestr("junit.xml", "<testsuite/>")
    get = Mock(side_effect=[
        b'{"workflow_runs":[{"id":1}]}',
        b'{"artifacts":[{"id":2,"expired":false}]}',
        data.getvalue(),
    ])
    env = {"COLLECTOR_READ_TOKEN": "fixture", "GITHUB_STEP_SUMMARY": "summary.md"}
    with tempfile.TemporaryDirectory() as directory, chdir(directory):
        with patch.dict(os.environ, env), patch.dict(main.__globals__, {"get": get}):
            try:
                main()
            except SystemExit as error:
                assert status == "failed" and str(error) == "Pester tests failed in 1 deployment(s)."
            else:
                assert status != "failed", "A failing report should fail the workflow"
        assert f"| {deployment} | {pool} | {status} |" in Path("summary.md").read_text()
        report = Path("hw-pester-reports") / deployment
        assert (report / "result.json").is_file()
        assert (report / "junit.xml").is_file() == (status in {"passed", "failed"})
