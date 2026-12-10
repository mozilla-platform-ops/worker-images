# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.

"""Authenticate Claude reporting jobs with their GitHub Actions identity."""

import os

import requests


def _github_identity_token() -> str:
    response = requests.get(
        os.environ["ACTIONS_ID_TOKEN_REQUEST_URL"],
        params={"audience": "https://api.anthropic.com"},
        headers={
            "Authorization": f"Bearer {os.environ['ACTIONS_ID_TOKEN_REQUEST_TOKEN']}"
        },
        timeout=30,
    )
    response.raise_for_status()
    token = response.json()["value"]
    if not isinstance(token, str) or not token.strip():
        raise ValueError("GitHub did not return an OIDC token")
    return token


def claude_client(timeout: int):
    rule_id = os.environ.get("ANTHROPIC_FEDERATION_RULE_ID")
    if not rule_id and not os.environ.get("ANTHROPIC_API_KEY"):
        return None

    import anthropic

    if not rule_id:
        return anthropic.Anthropic(timeout=timeout)

    return anthropic.Anthropic(
        timeout=timeout,
        credentials=anthropic.WorkloadIdentityCredentials(
            # Hardware jobs can wait hours before asking Claude for a summary.
            identity_token_provider=_github_identity_token,
            federation_rule_id=rule_id,
            organization_id=os.environ["ANTHROPIC_ORGANIZATION_ID"],
            service_account_id=os.environ["ANTHROPIC_SERVICE_ACCOUNT_ID"],
            workspace_id=os.environ["ANTHROPIC_WORKSPACE_ID"],
        ),
    )
