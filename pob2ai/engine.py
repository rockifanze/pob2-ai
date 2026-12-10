"""Drive PoB's calculation engine through headless LuaJIT workers.

Each Worker is one LuaJIT process running engine/worker.lua inside the
vendored PathOfBuilding-PoE2/src directory. LuaJIT is single-threaded, so a
WorkerPool runs several processes and fans independent calculations out to
them (for example node-power batches).
"""
from __future__ import annotations

import json
import os
import subprocess
import threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
POB_DIR = Path(os.environ.get("POB2AI_POB_DIR", ROOT / "vendor" / "PathOfBuilding-PoE2"))
POB_SRC = POB_DIR / "src"
LUAJIT = Path(os.environ.get("POB2AI_LUAJIT", ROOT / "tools" / "luajit-pob" / "luajit.exe"))
WORKER_LUA = ROOT / "engine" / "worker.lua"


class EngineError(RuntimeError):
    pass


class Worker:
    def __init__(self, log_path: Path | None = None) -> None:
        if not LUAJIT.exists():
            raise EngineError(f"{LUAJIT} missing; run: python scripts/setup_luajit.py")
        env = dict(os.environ)
        env["LUA_PATH"] = f"{POB_DIR / 'runtime' / 'lua'}/?.lua;{POB_DIR / 'runtime' / 'lua'}/?/init.lua;;"
        env["LUA_CPATH"] = f"{LUAJIT.parent}/?.dll;;"
        self._log = open(log_path, "ab") if log_path else subprocess.DEVNULL
        self.proc = subprocess.Popen(
            [str(LUAJIT), str(WORKER_LUA)],
            cwd=POB_SRC,
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self._log,
        )
        self._lock = threading.Lock()
        self._next_id = 1
        hello = self._read()
        if not hello.get("result", {}).get("ready"):
            raise EngineError(f"worker failed to start: {hello}")
        self.tree_version = hello["result"].get("treeVersion")

    def _read(self) -> dict[str, Any]:
        line = self.proc.stdout.readline()
        if not line:
            raise EngineError(f"worker exited (code {self.proc.poll()}); see the worker log")
        return json.loads(line)

    def call(self, method: str, **params: Any) -> Any:
        with self._lock:
            rid = self._next_id
            self._next_id += 1
            msg = json.dumps({"id": rid, "method": method, "params": params}, ensure_ascii=False)
            self.proc.stdin.write(msg.encode("utf-8") + b"\n")
            self.proc.stdin.flush()
            resp = self._read()
        if resp.get("id") != rid:
            raise EngineError(f"protocol desync: sent {rid}, got {resp.get('id')}")
        if "error" in resp:
            raise EngineError(resp["error"])
        return resp.get("result")

    def close(self) -> None:
        if self.proc.poll() is None:
            self.proc.stdin.close()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        if self._log is not subprocess.DEVNULL:
            self._log.close()

    def __enter__(self) -> "Worker":
        return self

    def __exit__(self, *exc: object) -> None:
        self.close()


class WorkerPool:
    """N workers holding the same build; batch work is split across them."""

    def __init__(self, size: int, log_dir: Path | None = None) -> None:
        with ThreadPoolExecutor(size) as ex:  # boot in parallel (~3 s each)
            self.workers = list(ex.map(
                lambda i: Worker(log_dir / f"worker{i}.log" if log_dir else None), range(size)))
        self._ex = ThreadPoolExecutor(size)

    def broadcast(self, method: str, **params: Any) -> list[Any]:
        return list(self._ex.map(lambda w: w.call(method, **params), self.workers))

    def primary(self) -> Worker:
        return self.workers[0]

    def node_power(self, **params: Any) -> dict[str, Any]:
        """Split node-power across workers by node-id shard, then merge."""
        n = len(self.workers)
        shard_params = [dict(params, all=True, top=0, shard=i, shards=n) for i in range(n)]
        parts = list(self._ex.map(lambda wp: wp[0].call("node_power", **wp[1]),
                                  zip(self.workers, shard_params)))
        rows = [r for p in parts for r in (p.get("all") or [])]
        key = params.get("sort", "perPoint")
        rows.sort(key=lambda r: r[key], reverse=True)
        return {
            "stat": parts[0]["stat"], "base": parts[0]["base"], "mode": parts[0]["mode"],
            "candidates": sum(p["candidates"] for p in parts),
            "calcCalls": sum(p["calcCalls"] for p in parts),
            "seconds": max(p["seconds"] for p in parts),
            "top": rows[: params.get("top", 20)],
        }

    def eval_sets(self, **params: Any) -> dict[str, Any]:
        """Split eval_sets across workers by shard, then concatenate rows."""
        n = len(self.workers)
        if n == 1:
            return self.workers[0].call("eval_sets", **params)
        parts = list(self._ex.map(lambda i: self.workers[i].call("eval_sets", **dict(params, shard=i, shards=n)),
                                  range(n)))
        return {
            "kind": parts[0]["kind"], "base": parts[0]["base"],
            "rows": [r for p in parts for r in p["rows"]],
            "calcCalls": sum(p["calcCalls"] for p in parts),
            "fastCalls": sum(p["fastCalls"] for p in parts),
            "seconds": max(p["seconds"] for p in parts),
        }

    def close(self) -> None:
        for w in self.workers:
            w.close()
        self._ex.shutdown()
