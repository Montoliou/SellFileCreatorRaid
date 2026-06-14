#!/usr/bin/env python3
"""Return lightweight signatures for RSL Helper account databases.

The account watcher uses these counts to match the live RSL Helper WebSocket
snapshot to one local um*_RslHelper.db file without modifying any database.
"""

from __future__ import annotations

import json
import os
import sqlite3
import sys
from pathlib import Path


def table_count(conn: sqlite3.Connection, table: str) -> int | None:
    row = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
        (table,),
    ).fetchone()
    if not row:
        return None
    return int(conn.execute(f'SELECT COUNT(*) FROM "{table}"').fetchone()[0])


def signature(path: Path) -> dict[str, object]:
    account_id = path.name.split("_", 1)[0]
    item: dict[str, object] = {
        "accountId": account_id,
        "path": str(path),
        "name": path.name,
        "bytes": path.stat().st_size,
        "mtime": path.stat().st_mtime,
    }
    conn = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    try:
        item["artifacts"] = table_count(conn, "Artifacts")
        item["inboxArtifacts"] = table_count(conn, "InboxArtifacts")
        item["champions"] = table_count(conn, "Champs")
        item["lastUsed"] = table_count(conn, "LastUsedArtifacts")
    finally:
        conn.close()
    return item


def main(argv: list[str]) -> int:
    if not argv:
        print("Usage: account-db-signature.py <db> [<db> ...]", file=sys.stderr)
        return 2

    result = []
    for raw in argv:
        path = Path(raw)
        if not path.exists() or not path.is_file():
            result.append({"path": raw, "error": "not_found"})
            continue
        try:
            result.append(signature(path))
        except Exception as exc:  # noqa: BLE001 - CLI should report all DBs.
            result.append({"path": str(path), "name": path.name, "error": str(exc)})

    json.dump(result, sys.stdout, ensure_ascii=False)
    sys.stdout.write(os.linesep)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
