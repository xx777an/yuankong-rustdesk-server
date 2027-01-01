#!/usr/bin/env python3
"""Build / decode RustDesk-style invite config string. No third-party deps."""
import base64
import json
import sys


def encode(host: str, relay: str, api: str, key: str) -> str:
    payload = json.dumps(
        {"host": host, "relay": relay, "api": api, "key": key},
        separators=(",", ":"),
    ).encode("utf-8")
    b64 = base64.urlsafe_b64encode(payload).decode("ascii")
    return "config=" + b64[::-1]


def decode(invite: str) -> dict:
    if invite.startswith("config="):
        invite = invite[len("config="):]
    raw = invite[::-1]
    raw += "=" * ((4 - len(raw) % 4) % 4)
    return json.loads(base64.urlsafe_b64decode(raw).decode("utf-8"))


def main() -> int:
    if len(sys.argv) >= 5 and sys.argv[1] == "encode":
        print(encode(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]))
    elif len(sys.argv) >= 3 and sys.argv[1] == "decode":
        print(json.dumps(decode(sys.argv[2]), ensure_ascii=False, indent=2))
    else:
        print("usage: gen_invite.py encode <host> <relay> <api> <key>", file=sys.stderr)
        print("       gen_invite.py decode <invite>", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
