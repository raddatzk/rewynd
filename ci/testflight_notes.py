#!/usr/bin/env python3
"""Sets "What to Test" of an uploaded build in TestFlight, via the App Store Connect API.

Waits until App Store Connect has the build, then creates or updates its beta build
localization. Only the standard library and the system's openssl are used.

Environment: ASC_KEY_PATH, ASC_KEY_ID, ASC_ISSUER_ID.
Usage: testflight_notes.py <bundle id> <version> <build number> <notes file> [locale]
"""
import base64
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

API = "https://api.appstoreconnect.apple.com/v1"
WAIT_SECONDS = 40 * 60
POLL_SECONDS = 30


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def der_to_raw(der: bytes) -> bytes:
    """ECDSA signature from openssl (DER) to the raw r||s form JWT wants."""
    assert der[0] == 0x30
    i = 2 if der[1] < 0x80 else 2 + (der[1] & 0x7F)
    parts = []
    for _ in range(2):
        assert der[i] == 0x02
        length = der[i + 1]
        value = der[i + 2:i + 2 + length].lstrip(b"\x00")
        parts.append(value.rjust(32, b"\x00"))
        i += 2 + length
    return b"".join(parts)


def token() -> str:
    now = int(time.time())
    header = {"alg": "ES256", "kid": os.environ["ASC_KEY_ID"], "typ": "JWT"}
    payload = {"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 15 * 60, "aud": "appstoreconnect-v1"}
    signing_input = f"{b64url(json.dumps(header).encode())}.{b64url(json.dumps(payload).encode())}"
    der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", os.environ["ASC_KEY_PATH"]],
                         input=signing_input.encode(), capture_output=True, check=True).stdout
    return f"{signing_input}.{b64url(der_to_raw(der))}"


def call(method: str, path: str, body: dict | None = None) -> dict:
    request = urllib.request.Request(
        path if path.startswith("http") else API + path, method=method,
        data=json.dumps(body).encode() if body else None,
        headers={"Authorization": f"Bearer {token()}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            data = response.read()
            return json.loads(data) if data else {}
    except urllib.error.HTTPError as error:
        # The API's error text, never the token.
        raise SystemExit(f"{method} {path.split('?')[0]} failed: {error.code} {error.read().decode()[:500]}")


def main() -> None:
    bundle_id, version, build, notes_file = sys.argv[1:5]
    locale = sys.argv[5] if len(sys.argv) > 5 else "en-US"
    with open(notes_file, encoding="utf-8") as f:
        notes = f.read().strip()[:4000]
    if not notes:
        print("No notes, nothing to set.")
        return

    apps = call("GET", "/apps?" + urllib.parse.urlencode({"filter[bundleId]": bundle_id}))["data"]
    if not apps:
        raise SystemExit(f"No app with bundle id {bundle_id} in App Store Connect")
    app_id = apps[0]["id"]

    query = urllib.parse.urlencode({
        "filter[app]": app_id, "filter[version]": build, "filter[preReleaseVersion.version]": version,
        "fields[builds]": "processingState",
    })
    deadline = time.time() + WAIT_SECONDS
    build_id = None
    while time.time() < deadline:
        builds = call("GET", "/builds?" + query)["data"]
        if builds:
            state = builds[0]["attributes"].get("processingState")
            build_id = builds[0]["id"]
            print(f"Build {version} ({build}): {state}")
            if state in ("VALID", "PROCESSING"):
                break
            if state in ("FAILED", "INVALID"):
                raise SystemExit("App Store Connect could not process the build")
        else:
            print(f"Waiting for App Store Connect to list build {version} ({build}) …")
        time.sleep(POLL_SECONDS)
    if not build_id:
        raise SystemExit("The build did not show up in App Store Connect in time")

    existing = call("GET", f"/builds/{build_id}/betaBuildLocalizations")["data"]
    match = next((item for item in existing if item["attributes"].get("locale") == locale), None)
    if match:
        call("PATCH", f"/betaBuildLocalizations/{match['id']}", {"data": {
            "type": "betaBuildLocalizations", "id": match["id"], "attributes": {"whatsNew": notes}}})
    else:
        call("POST", "/betaBuildLocalizations", {"data": {
            "type": "betaBuildLocalizations",
            "attributes": {"locale": locale, "whatsNew": notes},
            "relationships": {"build": {"data": {"type": "builds", "id": build_id}}}}})
    print(f"What to Test set for {locale}.")


if __name__ == "__main__":
    main()
