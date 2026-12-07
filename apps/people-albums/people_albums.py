#!/usr/bin/env python3
"""One Immich album per named person, kept in sync with face tagging.

Every INTERVAL_S seconds, for each person with a name who isn't hidden: find (or create) their album and make it hold
exactly the photos they're tagged in (timeline + archive): tagging adds, untagging or reassigning a face removes. An
album renamed with its person; one whose person loses their name, is hidden, or is merged away is deleted (only the
album, never photos). Albums it manages are marked by "person:<id>" in their description, so a hand-made album with
the same name is left alone. Anything added to a person album by hand is removed on the next run.
Env: IMMICH_URL (e.g. http://immich_server:2283), IMMICH_API_KEY (permissions: person.read, asset.read, album.read,
album.create, album.update, album.delete, albumAsset.create, albumAsset.delete), INTERVAL_S, DRY_RUN=1.
"""

import json
import os
import re
import time
import urllib.error
import urllib.request

URL = os.environ.get("IMMICH_URL", "http://immich_server:2283").rstrip("/") + "/api"
KEY = os.environ["IMMICH_API_KEY"]
INTERVAL_S = int(os.environ.get("INTERVAL_S", "900"))
DRY_RUN = os.environ.get("DRY_RUN") == "1"
MARK = re.compile(r"person:([0-9a-f-]{36})")
BATCH = 500


def call(method: str, path: str, body=None):
    req = urllib.request.Request(
        URL + path,
        method=method,
        data=None if body is None else json.dumps(body).encode(),
        headers={"x-api-key": KEY, "Content-Type": "application/json", "Accept": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=60) as r:
        data = r.read()
    return json.loads(data) if data else None


def write(method: str, path: str, body=None):
    if DRY_RUN:
        return {"id": "dry-run"} if method == "POST" else None
    return call(method, path, body)


def people() -> list[dict]:
    out, page = [], 1
    while True:
        r = call("GET", f"/people?withHidden=true&size=1000&page={page}")
        out += r["people"]
        if not r.get("hasNextPage"):
            return out
        page += 1


def assets(filter: dict) -> set[str]:
    ids, cursor = set(), None
    while True:
        body = {"filter": filter, "size": 1000}
        if cursor:
            body["cursor"] = cursor
        r = call("POST", "/search/metadata", body)["assets"]
        ids |= {a["id"] for a in r["items"]}
        cursor = r.get("nextCursor")
        if not cursor:
            return ids


def chunks(ids: set[str]):
    ids = sorted(ids)
    for i in range(0, len(ids), BATCH):
        yield ids[i : i + BATCH]


def sync() -> None:
    wanted = {p["id"]: p for p in people() if p["name"].strip() and not p["isHidden"] and not p.get("sharedBy")}
    managed = {}
    for a in call("GET", "/albums?isOwned=true"):
        m = MARK.search(a.get("description") or "")
        if m:
            managed[m.group(1)] = a

    for pid, a in managed.items():
        if pid not in wanted:
            print(f"delete album {a['albumName']!r} (person gone, unnamed or hidden)")
            write("DELETE", f"/albums/{a['id']}")

    for pid, p in wanted.items():
        name = p["name"].strip()
        have = assets({"personIds": {"any": [pid]}, "visibility": {"in": ["timeline", "archive"]}})
        a = managed.get(pid)
        if a is None:
            print(f"create album {name!r} with {len(have)}")
            a = write("POST", "/albums", {"albumName": name, "description": f"Everyone tagged as {name}, kept in sync from face tagging. person:{pid}"})
            inside = set()
        else:
            if a["albumName"] != name:
                print(f"rename album {a['albumName']!r} -> {name!r}")
                write("PATCH", f"/albums/{a['id']}", {"albumName": name})
            inside = assets({"albumIds": {"any": [a["id"]]}, "visibility": {"in": ["timeline", "archive", "hidden"]}})
        add, remove = have - inside, inside - have
        if add or remove:
            print(f"{name}: +{len(add)} -{len(remove)} ({len(have)} photos)")
        for ids in chunks(add):
            write("PUT", f"/albums/{a['id']}/assets", {"ids": ids})
        for ids in chunks(remove):
            write("DELETE", f"/albums/{a['id']}/assets", {"ids": ids})


def main() -> None:
    while True:
        try:
            sync()
        except urllib.error.HTTPError as e:
            print(f"error: {e.code} {e.reason}: {e.read()[:300]!r}")
        except Exception as e:  # keep running; the next pass retries
            print(f"error: {e!r}")
        if DRY_RUN or INTERVAL_S <= 0:
            return
        time.sleep(INTERVAL_S)


if __name__ == "__main__":
    main()
