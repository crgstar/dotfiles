#!/usr/bin/env python3
"""規則を書くファイルの失敗を台帳に溜め、方向の違う書き換え案を並べた提案にする。

  revise.py record --transcript <jsonl> --session <id> < REFLECT-FAILURE の中身
  revise.py cycle --out <dir>
  revise.py redo --principle <id> --note <text> --out <dir>
  revise.py status

提案は <dir>/prop-1 に REFLECT-PROPOSAL の中身の形で書く。pending への保存とサニタイズ監査は
呼び出し元の run-headless.sh が行う。stdout は朝サマリにそのまま載る。
設計: ~/dotfiles/.local/reflect-revise-design.md
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

import core
import prompts
from core import Invalid

HOME = Path(os.environ.get("REFLECT_HOME") or Path.home())
LEDGER = Path(os.environ.get("REFLECT_LEDGER_DIR") or HOME / "dotfiles/.local/reflect-ledger")
PROPOSALS = Path(os.environ.get("REFLECT_PROPOSALS_DIR") or HOME / "dotfiles/.local/reflect-proposals")
STATE = Path(os.environ.get("REFLECT_STATE_DIR") or HOME / ".local/state/reflect")
CLAUDE = os.environ.get("REFLECT_CLAUDE_BIN") or str(HOME / ".local/bin/claude")
GLOBAL_RULES = HOME / "dotfiles/.claude/CLAUDE.md"
MODEL = os.environ.get("REFLECT_REVISE_MODEL") or "claude-opus-5-6"
EFFORT = "medium"
REVISE_WEEKLY = int(os.environ.get("REFLECT_REVISE_WEEKLY") or 3)
MAX_TRIES = 3
PAST_SHOWN = 3
EXTRACT = Path(__file__).resolve().parent.parent / "extract/reflect-extract.mjs"


def log(msg: str) -> None:
    print(f"[{datetime.now():%Y-%m-%d %H:%M:%S}] revise: {msg}", file=sys.stderr, flush=True)


def read_json(path: Path, default):
    return json.loads(path.read_text()) if path.exists() else default


def read_text(path: Path) -> str:
    return path.read_text() if path.exists() else ""


def write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp")
    tmp.write_text(text)
    tmp.replace(path)


def write_json(path: Path, value) -> None:
    write(path, json.dumps(value, ensure_ascii=False, indent=1) + "\n")


def principles() -> list:
    return [read_json(p, None) for p in sorted((LEDGER / "principles").glob("P*.json"))]


def failures_of(pid: str) -> list:
    out = []
    for meta in (LEDGER / "failures").glob("*/meta.json"):
        m = read_json(meta, None)
        if m["principle"] == pid:
            files = {k: read_text(meta.parent / f"{k}.md").strip() for k in ("scene", "after", "background")}
            out.append({**m, **files})
    return sorted(out, key=lambda m: m["recorded"])


def write_index() -> None:
    rows = [f"- {p['id']} | {p['target']} | {p['title']} | 失敗 {len(failures_of(p['id']))} 件" for p in principles()]
    write(LEDGER / "principles.md", "\n".join(rows) + "\n")


def canonical_target(target: str) -> str:
    # ~/.claude/CLAUDE.md は setup.sh が作り直す生成物なので、生成元に読み替える。
    # ほかは実体のパスに揃える。~/.claude/skills/ 経由と実体の両方で書かれ、同じ原則が割れるため
    return os.path.realpath(GLOBAL_RULES if target == str(HOME / ".claude/CLAUDE.md") else target)


def record(text: str, transcript: str, session: str) -> str:
    f = core.parse_failure(text)
    target = canonical_target(f["target"])
    if not Path(target).is_file():
        raise Invalid(f"target が無い: {target}")
    if f["principle"] == "new":
        pid = core.principle_id(target, f["principle_title"])
        entry = {"id": pid, "target": target, "title": f["principle_title"], "attempts": []}
    else:
        pid = f["principle"]
        entry = read_json(LEDGER / "principles" / f"{pid}.json", None)
        if entry is None or entry["target"] != target:
            raise Invalid(f"台帳に {pid} が無いか、target が違う")
    got = subprocess.run(
        ["node", str(EXTRACT), "scene", transcript, "--uuid", f["failed_at"]], capture_output=True, text=True
    )
    if got.returncode != 0:
        raise Invalid(f"会話を切り出せない: {got.stderr.strip()[:200]}")
    scene = json.loads(got.stdout)
    fid = f"{session[:8]}-{scene['response'][:8]}-{pid}"
    home = LEDGER / "failures" / fid
    if (home / "meta.json").exists():
        return f"台帳: 記録済み {fid}"
    write(home / "scene.md", scene["before"])
    write(home / "after.md", scene["after"])
    write(home / "background.md", f["background"])
    if not (LEDGER / "principles" / f"{pid}.json").exists():
        write_json(LEDGER / "principles" / f"{pid}.json", entry)
    # meta.json があるものを記録済みとみなすので、最後に書く
    write_json(home / "meta.json", {
        "id": fid, "principle": pid, "title": f["title"], "session": session,
        "recorded": datetime.now().isoformat(timespec="microseconds"),
    })
    write_index()
    return f"台帳: {pid} に記録 — {f['title']}（{entry['title']}）"


def ask_claude(prompt: str) -> str:
    cmd = [CLAUDE, "-p", "--setting-sources", "", "--strict-mcp-config", "--tools", "",
           "--no-session-persistence", "--model", MODEL, "--effort", EFFORT, "--output-format", "json"]
    with tempfile.TemporaryDirectory(prefix="reflect-revise-") as cwd:
        p = subprocess.run(cmd, input=prompt, capture_output=True, text=True, cwd=cwd, timeout=1800,
                           env={**os.environ, "REFLECT_HEADLESS": "1"})
    try:
        d = json.loads(p.stdout)
    except ValueError:
        d = {}
    row = {"at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), "kind": "revise-write", "rc": p.returncode}
    row.update({k: d.get(k) for k in (
        "subtype", "is_error", "num_turns", "duration_ms", "duration_api_ms", "total_cost_usd", "usage")})
    row["model_usage"] = d.get("modelUsage")
    STATE.mkdir(parents=True, exist_ok=True)
    with open(STATE / "usage.jsonl", "a") as f:
        f.write(json.dumps(row, ensure_ascii=False) + "\n")
    if p.returncode != 0 or d.get("is_error") or not d.get("result"):
        raise RuntimeError(f"claude の呼び出しに失敗した（exit={p.returncode}）: {str(d.get('result') or p.stderr)[:200]}")
    return d["result"]


def frontmatter(text: str) -> dict:
    return dict(re.findall(r"^(\w+):[ \t]*(.*?)[ \t]*$", text.split("\n---\n", 1)[0], re.M))


def past_proposals(pid: str) -> list:
    files = [f for d in ("archived", "pending") for f in (PROPOSALS / d).glob("*.md")]
    found = []
    for f in files:
        text = f.read_text()
        fm = frontmatter(text)
        if fm.get("principle") != pid:
            continue
        day = fm.get("decided") or "日付なし"
        result = {
            "applied": f"{day} に案 {fm['chosen']} を採用" if fm.get("chosen") else f"{day} に採用",
            "rejected": f"{day} に破棄",
        }.get(fm.get("status"), "採用せず、作り直しを頼まれた")
        found.append((fm.get("created", ""), f.name, {
            "result": result, "note": (fm.get("note") or "").strip('"'),
            "change": text.partition("\n## 変更内容\n")[2].strip()}))
    return [p for *_, p in sorted(found, key=lambda x: x[:2])[-PAST_SHOWN:]]


def revise(principle: dict, note: str) -> str:
    target = Path(principle["target"])
    current = target.read_text()
    failures = failures_of(principle["id"])[-core.MAX_FAILURES:]
    siblings = [f"{p['title']}（{len(failures_of(p['id']))} 件）" for p in principles()
                if p["target"] == principle["target"] and p["id"] != principle["id"]]
    is_global = principle["target"] == canonical_target(str(GLOBAL_RULES))
    prompt = prompts.writer(principle, current, failures, past_proposals(principle["id"]), siblings,
                            "" if is_global else read_text(GLOBAL_RULES), note)
    ask = prompt
    for left in reversed(range(MAX_TRIES)):
        text = ask_claude(ask)
        try:
            diagnosis, options = core.parse_options(text, current)
            break
        except Invalid as e:
            if not left:
                raise
            log(f"{principle['id']}: 返事を使えないので書き直させる（{e}）")
            ask = f"{prompt}\n\n<前の返事>\n{text}\n</前の返事>\n\n前の返事はそのまま使えませんでした: {e}\n直して、全体を決めた形で返してください。"
    kind = {"SKILL.md": "skill", "CLAUDE.md": "claude-md", "CLAUDE.local.md": "claude-md"}.get(target.name, "other")
    background = "\n".join(f"- {f['title']}" for f in failures)
    return (
        f"target: {target}\nkind: {kind}\ntitle: {principle['title']}\n---\n"
        f"## 経緯\n\n{core.plain(background)}\n\n## 理由\n\n{core.plain(diagnosis)}\n\n"
        f"## 変更内容\n\n{core.render_options(options)}\n"
    )


def awaiting(target: str) -> bool:
    for f in (PROPOSALS / "pending").glob("*.md"):
        fm = frontmatter(f.read_text())
        if fm.get("principle") and canonical_target(fm.get("target", "")) == target:
            return True
    return False


def attempt(principle: dict, note: str, out: Path) -> bool:
    log(f"{principle['id']}: 案を作る（{principle['title']}）")
    path = LEDGER / "principles" / f"{principle['id']}.json"
    entry = {"date": datetime.now().isoformat(timespec="seconds"), "outcome": "error", "detail": "途中で止まった",
             "failures": len(failures_of(principle["id"]))}
    # 始める前に記録する。途中で落ちても週の上限に数え、毎晩やり直し続けないため
    write_json(path, {**principle, "attempts": principle["attempts"] + [entry]})
    try:
        text = revise(principle, note)
        entry.update(outcome="proposed", detail="")
    except Exception as e:
        text = ""
        entry.update(detail=f"{type(e).__name__}: {e}")
    write_json(path, {**principle, "attempts": principle["attempts"] + [entry]})
    log(f"{principle['id']}: {entry['outcome']} {entry['detail']}")
    if not text:
        print(f"案を作れなかった: {principle['title']}（{principle['target']}）— {entry['detail']}")
        return False
    write(out / "prop-1", text)
    write(out / "prop-1.principle", principle["id"] + "\n")
    return True


def cycle(out: Path) -> None:
    every = principles()
    if core.within_week([a["date"] for p in every for a in p["attempts"]], datetime.now()) >= REVISE_WEEKLY:
        return
    due = []
    for p in every:
        fs = failures_of(p["id"])
        if Path(p["target"]).is_file() and core.is_due(p["attempts"], fs) and not awaiting(p["target"]):
            due.append((len(fs), p))
    if due:
        attempt(max(due, key=lambda d: d[0])[1], "", out)


def status() -> None:
    for p in principles():
        fs = failures_of(p["id"])
        last = p["attempts"][-1] if p["attempts"] else None
        print(f"{p['id']} 失敗 {len(fs)} 件 {'次に取り組む' if core.is_due(p['attempts'], fs) else '待ち'} "
              f"{p['title']}（{p['target']}）" + (f" 前回: {last['outcome']} {last['detail']}" if last else ""))


def main() -> int:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("record")
    p.add_argument("--transcript", required=True)
    p.add_argument("--session", required=True)
    p = sub.add_parser("cycle")
    p.add_argument("--out", required=True, type=Path)
    p = sub.add_parser("redo")
    p.add_argument("--principle", required=True)
    p.add_argument("--note", default="")
    p.add_argument("--out", required=True, type=Path)
    sub.add_parser("status")
    a = ap.parse_args()
    if a.cmd == "record":
        try:
            print(record(sys.stdin.read(), a.transcript, a.session))
        except Invalid as e:
            print(f"台帳 失敗: {e}")
            return 1
    elif a.cmd == "cycle":
        cycle(a.out)
    elif a.cmd == "redo":
        entry = read_json(LEDGER / "principles" / f"{a.principle}.json", None)
        if entry is None:
            print("この提案は作り直せない（台帳に原則が無い）")
            return 1
        return 0 if attempt(entry, a.note, a.out) else 1
    else:
        status()
    return 0


if __name__ == "__main__":
    sys.exit(main())
