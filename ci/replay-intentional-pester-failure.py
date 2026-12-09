"""Replay observed Pester outcomes from a harmless, intentionally failing assertion."""

import io
import json
import os
import runpy
import zipfile
from pathlib import Path
from unittest.mock import Mock, patch

main = runpy.run_path(str(Path(__file__).with_name("report-hw-pester.py")))["main"]
reports = []
for deployment, status, cases in (
    ("c1969594-f283-4341-80e7-2eaedb92d6c2", "passed", '<testcase name="passes the control assertion"/>'),
    ("fc1de714-25b0-4ff0-b18c-5d6bf4c87a13", "failed",
     '<testcase name="passes the control assertion"/>'
     '<testcase name="fails the intentional assertion"><failure/></testcase>'),
):
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w") as archive:
        archive.writestr("result.json", json.dumps({
            "deployment_id": deployment,
            "pool": "win11-64-24h2-hw-alpha",
            "ronin_branch": "relops-2699-alpha-gw-from-master",
            "ronin": "dd99586f",
            "status": status,
        }))
        archive.writestr("junit.xml", f"<testsuite>{cases}</testsuite>")
    reports.append(buffer.getvalue())

get = Mock(side_effect=[
    b'{"workflow_runs":[{"id":1},{"id":2}]}',
    b'{"artifacts":[{"id":3,"expired":false}]}', reports[0],
    b'{"artifacts":[{"id":4,"expired":false}]}', reports[1],
])
try:
    with patch.dict(main.__globals__, {"get": get}):
        main()
finally:
    summary = Path(os.environ["GITHUB_STEP_SUMMARY"])
    Path("hw-pester-reports/summary.md").write_bytes(summary.read_bytes())
