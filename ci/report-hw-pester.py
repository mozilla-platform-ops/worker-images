"""Publish a rolling summary of recent Pester reports from the public collector."""

import datetime
import html
import io
import json
import os
import re
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path
from uuid import UUID

COLLECTOR = "mozilla-platform-ops/hw-win-pester-collector"
API = f"https://api.github.com/repos/{COLLECTOR}/actions"
MAX_REPORT_BYTES = 65536


def get(path, token=None):
    request = urllib.request.Request(
        API + path,
        headers={
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    if token:
        request.add_unredirected_header("Authorization", f"Bearer {token}")
    with urllib.request.urlopen(request, timeout=30) as response:
        return response.read()


def test_results(junit):
    for case in ET.fromstring(junit).iter("testcase"):
        name = html.escape(" ".join(case.get("name", "").split()))
        if case.find("failure") is not None or case.find("error") is not None:
            result = "Failed"
        elif case.find("skipped") is not None:
            result = "Skipped"
        else:
            result = "Passed"
        yield f"- **{result}** · <code>{name}</code>"


def main():
    token = os.environ["COLLECTOR_READ_TOKEN"]
    if not token:
        raise SystemExit("HW_PESTER_COLLECTOR_READ_TOKEN is required to download artifacts.")

    collector_run_id = os.environ.get("COLLECTOR_RUN_ID", "")
    selected_run = None
    if collector_run_id:
        if not re.fullmatch(r"[1-9][0-9]{0,19}", collector_run_id):
            raise SystemExit("Invalid collector run ID.")
        selected_run = json.loads(get(f"/runs/{collector_run_id}", token))
        if (
            selected_run["path"] != ".github/workflows/collect.yml"
            or selected_run["head_branch"] != "main"
            or selected_run["event"] != "workflow_dispatch"
        ):
            raise SystemExit("Expected a dispatch of the collector workflow on main.")

    since = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=1)
    query = urllib.parse.urlencode({
        "branch": "main",
        "event": "workflow_dispatch",
        "status": "completed",
        "created": f">{since:%Y-%m-%dT%H:%M:%SZ}",
    })
    rows = []
    details = []
    failures = 0
    seen = set()
    page = 1
    while True:
        runs = [selected_run] if selected_run else json.loads(
            get(f"/workflows/collect.yml/runs?{query}&per_page=100&page={page}", token)
        )["workflow_runs"]
        for run in runs:
            run_id = int(run["id"])
            artifacts = json.loads(get(f"/runs/{run_id}/artifacts?name=pester-report", token))
            for artifact in artifacts["artifacts"]:
                if artifact["expired"]:
                    continue
                artifact_id = int(artifact["id"])
                with zipfile.ZipFile(io.BytesIO(get(f"/artifacts/{artifact_id}/zip", token))) as archive:
                    if any(info.file_size > MAX_REPORT_BYTES for info in archive.infolist()):
                        raise ValueError("Collector artifact exceeds the size limit")
                    report = json.loads(archive.read("result.json"))
                    deployment = str(UUID(report["deployment_id"]))
                    if deployment in seen:
                        continue
                    status = report["status"]
                    pool = report["pool"]
                    if (
                        status not in {"passed", "failed", "timeout", "error"}
                        or not re.fullmatch(r"[a-z0-9-]{1,100}", pool)
                    ):
                        raise ValueError("Invalid collector metadata")
                    directory = Path("hw-pester-reports") / deployment
                    directory.mkdir(parents=True, exist_ok=True)
                    for name in ("result.json", "junit.xml"):
                        if name in archive.namelist():
                            (directory / name).write_bytes(archive.read(name))
                    branch = html.escape(report.get("ronin_branch") or "unknown branch")
                    revision = html.escape(report["ronin"])
                    details.append(f"### {pool} · {deployment}\n\nRonin <code>{branch}</code> @ <code>{revision}</code>")
                    results = list(test_results(archive.read("junit.xml"))) if "junit.xml" in archive.namelist() else []
                    details.append("\n".join(results) or "No individual test results recorded.")
                    seen.add(deployment)
                    if status == "failed":
                        failures += 1
                    url = f"https://github.com/{COLLECTOR}/actions/runs/{run_id}"
                    rows.append(f"| {deployment} | {pool} | {status} | [Run]({url}) |")
        if len(runs) < 100:
            break
        page += 1

    with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as summary:
        heading = "Windows hardware Pester report" if selected_run else "Windows hardware Pester reports in the last 24 hours"
        summary.write(f"## {heading}\n\n")
        if rows:
            summary.write("| Deployment | Pool | Outcome | Collector |\n| --- | --- | --- | --- |\n")
            summary.write("\n".join(rows) + "\n")
        else:
            summary.write("No reports found.\n")
        if details:
            summary.write("\n## Test results\n\n")
            summary.write("\n\n".join(details) + "\n")

    if selected_run and not rows:
        raise SystemExit(f"Collector run {collector_run_id} has no Pester report artifact.")
    if failures:
        raise SystemExit(f"Pester tests failed in {failures} deployment(s).")


if __name__ == "__main__":
    main()
