#!/usr/bin/env python3
"""Minimal App Store Connect API client for TestFlight distribution.

Stdlib only — the ES256 JWT is signed by shelling out to `openssl`, so there is
nothing to pip install. Credentials come from the environment:

    ASC_KEY_ID      the 10-char key ID
    ASC_ISSUER_ID   the team issuer UUID (omit for an individual key)
    ASC_KEY_PATH    path to the AuthKey_XXXXXXXXXX.p8 file

Commands:
    app        --bundle-id ID
    wait       --bundle-id ID --platform IOS|TV_OS --build-number N
    distribute --bundle-id ID --platform IOS|TV_OS --build-number N --group NAME
    next-build --bundle-id ID            one more than the highest build uploaded
    internal-group --bundle-id ID --group NAME [--tester EMAIL ...]
                                         make an internal group that gets every build
"""

import argparse
import base64
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

API = "https://api.appstoreconnect.apple.com"


# --- auth ---------------------------------------------------------------


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def der_to_raw(der: bytes) -> bytes:
    """ECDSA signature: openssl emits DER, JWS wants raw r||s."""
    if der[0] != 0x30:
        raise ValueError("not a DER SEQUENCE")
    idx = 2 if der[1] < 0x80 else 2 + (der[1] & 0x7F)

    def read_int(i):
        if der[i] != 0x02:
            raise ValueError("expected DER INTEGER")
        length = der[i + 1]
        return int.from_bytes(der[i + 2 : i + 2 + length], "big"), i + 2 + length

    r, idx = read_int(idx)
    s, _ = read_int(idx)
    return r.to_bytes(32, "big") + s.to_bytes(32, "big")


def make_token() -> str:
    key_id = os.environ.get("ASC_KEY_ID")
    key_path = os.environ.get("ASC_KEY_PATH")
    issuer = os.environ.get("ASC_ISSUER_ID", "").strip()
    if not key_id or not key_path:
        sys.exit("ASC_KEY_ID and ASC_KEY_PATH must be set (see README.md)")
    key_path = os.path.expanduser(key_path)
    if not os.path.isabs(key_path):
        # Relative paths in asc.env are relative to the repo root, not the cwd.
        repo_root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
        key_path = os.path.join(repo_root, key_path)
    if not os.path.exists(key_path):
        sys.exit(f"private key not found: {key_path}")

    now = int(time.time())
    header = {"alg": "ES256", "kid": key_id, "typ": "JWT"}
    payload = {"iat": now, "exp": now + 1200, "aud": "appstoreconnect-v1"}
    if issuer:
        payload["iss"] = issuer
    else:
        # Individual keys identify the user via `sub` instead of an issuer.
        payload["sub"] = "user"

    signing_input = ".".join(
        b64url(json.dumps(part, separators=(",", ":")).encode())
        for part in (header, payload)
    ).encode()

    proc = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", key_path, "-binary"],
        input=signing_input,
        capture_output=True,
    )
    if proc.returncode != 0:
        sys.exit(f"openssl could not sign with {key_path}:\n{proc.stderr.decode()}")

    return f"{signing_input.decode()}.{b64url(der_to_raw(proc.stdout))}"


# --- transport ----------------------------------------------------------

_TOKEN = None
_TOKEN_EXPIRES = 0.0


def auth_token() -> str:
    """Tokens are good for 20 minutes; a processing wait can outlast one."""
    global _TOKEN, _TOKEN_EXPIRES
    if _TOKEN is None or time.time() > _TOKEN_EXPIRES:
        _TOKEN = make_token()
        _TOKEN_EXPIRES = time.time() + 900
    return _TOKEN


def request(method: str, path: str, body=None, params=None):
    url = path if path.startswith("http") else API + path
    if params:
        url += "?" + urllib.parse.urlencode(params)

    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", f"Bearer {auth_token()}")
    if data:
        req.add_header("Content-Type", "application/json")

    try:
        with urllib.request.urlopen(req) as resp:
            raw = resp.read()
            return json.loads(raw) if raw else {}, resp.status
    except urllib.error.HTTPError as err:
        raw = err.read().decode(errors="replace")
        try:
            detail = json.loads(raw)
        except ValueError:
            detail = raw
        return detail, err.code


def get(path, params=None):
    body, status = request("GET", path, params=params)
    if status >= 400:
        sys.exit(f"GET {path} failed ({status}): {json.dumps(body, indent=2)}")
    return body


def errors_of(body):
    if isinstance(body, dict):
        return [e.get("detail") or e.get("title") or "" for e in body.get("errors", [])]
    return [str(body)]


# --- resources ----------------------------------------------------------


def find_app(bundle_id: str) -> dict:
    body = get("/v1/apps", {"filter[bundleId]": bundle_id, "limit": 10})
    apps = body.get("data", [])
    if not apps:
        sys.exit(f"no App Store Connect app with bundle ID {bundle_id}")
    return apps[0]


def find_build(app_id: str, platform: str, build_number: str):
    body = get(
        "/v1/builds",
        {
            "filter[app]": app_id,
            "filter[version]": build_number,
            "filter[preReleaseVersion.platform]": platform,
            "sort": "-uploadedDate",
            "limit": 1,
        },
    )
    data = body.get("data", [])
    return data[0] if data else None


def wait_for_build(app_id, platform, build_number, timeout, poll=30):
    deadline = time.time() + timeout
    seen = False
    while True:
        build = find_build(app_id, platform, build_number)
        if build:
            state = build["attributes"].get("processingState")
            if not seen:
                print(f"  build {build_number} ({platform}) found: {state}", flush=True)
                seen = True
            if state == "VALID":
                return build
            if state in ("FAILED", "INVALID"):
                sys.exit(f"build {build_number} ({platform}) finished as {state}")
        if time.time() >= deadline:
            sys.exit(
                f"timed out after {timeout}s waiting for build {build_number} "
                f"({platform}) to finish processing"
            )
        remaining = int(deadline - time.time())
        print(
            f"  {'processing' if seen else 'not visible yet'}… "
            f"({remaining}s left)",
            flush=True,
        )
        time.sleep(poll)


def find_group(app_id: str, name: str) -> dict:
    # Filtering by name server-side is unreliable across API versions, so pull
    # the app's groups and match locally.
    body = get("/v1/betaGroups", {"filter[app]": app_id, "limit": 200})
    for group in body.get("data", []):
        if group["attributes"].get("name") == name:
            return group
    available = [g["attributes"].get("name") for g in body.get("data", [])]
    sys.exit(f"no beta group named {name!r}. Groups on this app: {available}")


def set_export_compliance(build, uses_encryption: bool):
    current = build["attributes"].get("usesNonExemptEncryption")
    if current is not None:
        return f"already answered ({current})"
    body, status = request(
        "PATCH",
        f"/v1/builds/{build['id']}",
        {
            "data": {
                "type": "builds",
                "id": build["id"],
                "attributes": {"usesNonExemptEncryption": uses_encryption},
            }
        },
    )
    if status >= 400:
        sys.exit(f"could not set export compliance: {errors_of(body)}")
    return f"set to {uses_encryption}"


def set_whats_new(build_id: str, text: str, locale="en-US"):
    body = get(f"/v1/builds/{build_id}/betaBuildLocalizations")
    existing = next(
        (
            loc
            for loc in body.get("data", [])
            if loc["attributes"].get("locale") == locale
        ),
        None,
    )
    if existing:
        payload = {
            "data": {
                "type": "betaBuildLocalizations",
                "id": existing["id"],
                "attributes": {"whatsNew": text},
            }
        }
        resp, status = request(
            "PATCH", f"/v1/betaBuildLocalizations/{existing['id']}", payload
        )
    else:
        payload = {
            "data": {
                "type": "betaBuildLocalizations",
                "attributes": {"whatsNew": text, "locale": locale},
                "relationships": {
                    "build": {"data": {"type": "builds", "id": build_id}}
                },
            }
        }
        resp, status = request("POST", "/v1/betaBuildLocalizations", payload)
    if status >= 400:
        sys.exit(f"could not set What's New: {errors_of(resp)}")


def add_to_group(group_id: str, build_id: str, patience: float = 600, poll: float = 30):
    # A build fresh out of processing can be VALID, listed and taking What's New,
    # yet unknown to the group: "There is no resource of type 'builds' with id …".
    # Build 79 (2026-10-20) got that for about three and a half minutes on both
    # platforms, so it is waited out rather than failed on.
    deadline = time.monotonic() + patience
    while True:
        resp, status = request(
            "POST",
            f"/v1/betaGroups/{group_id}/relationships/builds",
            {"data": [{"type": "builds", "id": build_id}]},
        )
        if status < 400:
            return "added"
        messages = " ".join(errors_of(resp)).lower()
        if "already" in messages or status == 409:
            return "already in group"
        if "no resource of type 'builds'" in messages and time.monotonic() < deadline:
            print("  group doesn't see the build yet…", flush=True)
            time.sleep(poll)
            continue
        sys.exit(f"could not add build to group: {errors_of(resp)}")


def submit_for_beta_review(build_id: str):
    resp, status = request(
        "POST",
        "/v1/betaAppReviewSubmissions",
        {
            "data": {
                "type": "betaAppReviewSubmissions",
                "relationships": {
                    "build": {"data": {"type": "builds", "id": build_id}}
                },
            }
        },
    )
    if status < 400:
        return "submitted for Beta App Review"
    messages = " ".join(errors_of(resp)).lower()
    if "another build" in messages:
        # One build of a version per platform can be in review at a time, so this
        # one waits for the other's review to finish ("Another build in the same
        # train is already in beta review"; its "already" isn't this build's).
        return ("NOT submitted: another build of this version is still in Beta App "
                "Review. Once it is done, submit this one: tools/release/asc.py "
                "distribute --bundle-id … --platform … --build-number … --group …")
    if "already" in messages or status == 409:
        return "already submitted for Beta App Review"
    # Not fatal: Apple auto-submits in some configurations, and a build that is
    # already approved rejects a fresh submission.
    return f"beta review not submitted ({errors_of(resp)})"


# --- commands -----------------------------------------------------------


def cmd_app(args):
    app = find_app(args.bundle_id)
    print(json.dumps({"id": app["id"], **app["attributes"]}, indent=2))


def cmd_wait(args):
    app = find_app(args.bundle_id)
    build = wait_for_build(app["id"], args.platform, args.build_number, args.timeout)
    print(build["id"])


def cmd_next_build(args):
    """One more than the highest build number App Store Connect has for the app."""
    app = find_app(args.bundle_id)
    highest = 0
    url, params = "/v1/builds", {"filter[app]": app["id"], "fields[builds]": "version", "limit": 200}
    while url:
        body = get(url, params)
        for build in body.get("data", []):
            try:
                highest = max(highest, int(build["attributes"].get("version", "0")))
            except ValueError:
                pass
        url, params = body.get("links", {}).get("next"), None
    print(highest + 1)


def cmd_internal_group(args):
    """Makes an internal group that receives every build, and adds testers to it.

    Internal testers are people on the App Store Connect team, so each email must
    belong to one. Safe to run again: it finds the group if it's there already.
    """
    app = find_app(args.bundle_id)
    body = get("/v1/betaGroups", {"filter[app]": app["id"], "limit": 200})
    group = next((g for g in body.get("data", []) if g["attributes"].get("name") == args.group), None)
    if group:
        print(f"group {args.group!r} exists")
    else:
        body, status = request("POST", "/v1/betaGroups", {
            "data": {
                "type": "betaGroups",
                "attributes": {"name": args.group, "isInternalGroup": True, "hasAccessToAllBuilds": True},
                "relationships": {"app": {"data": {"type": "apps", "id": app["id"]}}},
            }
        })
        if status >= 400:
            sys.exit(f"couldn't make group {args.group!r} ({status}): {errors_of(body)}")
        group = body["data"]
        print(f"made internal group {args.group!r}")

    for email in args.tester or []:
        body, status = request("POST", "/v1/betaTesters", {
            "data": {
                "type": "betaTesters",
                "attributes": {"email": email},
                "relationships": {"betaGroups": {"data": [{"type": "betaGroups", "id": group["id"]}]}},
            }
        })
        if status < 400:
            print(f"  added {email}")
        elif status == 409:
            print(f"  {email}: already a tester ({'; '.join(errors_of(body))})")
        else:
            sys.exit(f"couldn't add {email} ({status}): {errors_of(body)}")


def cmd_distribute(args):
    app = find_app(args.bundle_id)
    print(f"App: {app['attributes'].get('name')} ({app['id']})")

    print(f"Waiting for build {args.build_number} ({args.platform}) to process…")
    build = wait_for_build(app["id"], args.platform, args.build_number, args.timeout)
    print(f"  processing complete: build {build['id']}")

    print(
        "  export compliance: "
        + set_export_compliance(build, args.uses_non_exempt_encryption)
    )

    if args.whats_new:
        set_whats_new(build["id"], args.whats_new)
        print("  What's New set")

    group = find_group(app["id"], args.group)
    is_external = not group["attributes"].get("isInternalGroup", False)
    if group["attributes"].get("hasAccessToAllBuilds"):
        # "TestFlight Internal" is set to receive every build, so there is
        # nothing to add: the build reached its testers when it turned VALID.
        print(f"  group {args.group!r} (internal, every build): has it already")
    else:
        print(f"  group {args.group!r} ({'external' if is_external else 'internal'}): "
              + add_to_group(group["id"], build["id"]))

    if is_external and not args.no_review:
        print("  " + submit_for_beta_review(build["id"]))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    p = sub.add_parser("app", help="look up an app record by bundle ID")
    p.add_argument("--bundle-id", required=True)
    p.set_defaults(func=cmd_app)

    p = sub.add_parser("wait", help="wait for a build to finish processing")
    p.add_argument("--bundle-id", required=True)
    p.add_argument("--platform", required=True, choices=["IOS", "TV_OS", "MAC_OS", "VISION_OS"])
    p.add_argument("--build-number", required=True)
    p.add_argument("--timeout", type=int, default=3600)
    p.set_defaults(func=cmd_wait)

    p = sub.add_parser("distribute", help="wait, then add the build to a TestFlight group")
    p.add_argument("--bundle-id", required=True)
    p.add_argument("--platform", required=True, choices=["IOS", "TV_OS", "MAC_OS", "VISION_OS"])
    p.add_argument("--build-number", required=True)
    p.add_argument("--group", required=True)
    p.add_argument("--whats-new")
    p.add_argument("--timeout", type=int, default=3600)
    p.add_argument("--no-review", action="store_true",
                   help="skip the Beta App Review submission for external groups")
    p.add_argument("--uses-non-exempt-encryption", action="store_true",
                   help="answer YES to the export compliance question (default NO)")
    p.set_defaults(func=cmd_distribute)

    p = sub.add_parser("next-build", help="print one more than the highest uploaded build number")
    p.add_argument("--bundle-id", required=True)
    p.set_defaults(func=cmd_next_build)

    p = sub.add_parser("internal-group", help="make an internal group that gets every build")
    p.add_argument("--bundle-id", required=True)
    p.add_argument("--group", required=True)
    p.add_argument("--tester", action="append", help="email of a team member to add (repeatable)")
    p.set_defaults(func=cmd_internal_group)

    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
