from __future__ import annotations

import hashlib
import re
from datetime import datetime, timedelta

FAILURES_TO_START = 3
SESSIONS_TO_START = 2
MAX_FAILURES = 8
KEYS = "ABC"
MIN_OPTIONS = 2
MAX_TITLE = 20
MAX_POINT = 50


class Invalid(ValueError):
    """モデルの返した文章が、決めた形になっていない。"""


_RULE_FILE = re.compile(r"(^|/)(SKILL|CLAUDE|CLAUDE\.local)\.md$|/\.claude/(rules|output-styles)/.+\.md$")


def is_rule_file(path: str) -> bool:
    return bool(_RULE_FILE.search(path))


def section(body: str, heading: str) -> str:
    m = re.search(rf"^## {re.escape(heading)}[ \t]*\n(.*?)(?=^## |\Z)", body, re.M | re.S)
    return m.group(1).strip() if m else ""


def parse_failure(text: str) -> dict:
    head, sep, body = text.partition("\n---\n")
    if not sep:
        raise Invalid("ヘッダと本文を分ける --- が無い")
    fields = dict(re.findall(r"^(\w+):[ \t]*(.*?)[ \t]*$", head, re.M))
    for key in ("target", "principle", "failed_at", "title"):
        if not fields.get(key):
            raise Invalid(f"{key} が空")
    if fields["principle"] == "new" and not fields.get("principle_title"):
        raise Invalid("principle: new には principle_title が要る")
    if fields["principle"] != "new" and not re.fullmatch(r"P[0-9a-f]{7}", fields["principle"]):
        raise Invalid(f"principle が台帳の id でも new でもない: {fields['principle']}")
    if not re.fullmatch(r"[0-9a-f][0-9a-f-]{5,35}", fields["failed_at"]):
        raise Invalid(f"failed_at が uuid でない: {fields['failed_at']}")
    if not fields["target"].startswith("/") or not is_rule_file(fields["target"]):
        raise Invalid(f"target が規則を書くファイルの絶対パスでない: {fields['target']}")
    notes = {h: section(body, h) for h in ("経緯", "原因", "落ち着いた先")}
    empty = [h for h, t in notes.items() if not t]
    if empty:
        raise Invalid(f"「## {empty[0]}」が空")
    return {
        **{k: fields[k] for k in ("target", "principle", "failed_at", "title")},
        "principle_title": fields.get("principle_title", ""),
        "background": "\n\n".join(f"{h}: {t}" for h, t in notes.items()),
    }


def principle_id(target: str, title: str) -> str:
    return "P" + hashlib.sha1(f"{target}\n{title}".encode()).hexdigest()[:7]


def is_due(attempts: list, failures: list) -> bool:
    settled = [a for a in attempts if a["outcome"] != "error"]
    recent_errors = 0
    for a in reversed(attempts):
        if a["outcome"] != "error":
            break
        recent_errors += 1
    if recent_errors >= 2 and attempts[-1]["failures"] == len(failures):
        return False
    if len(failures) < FAILURES_TO_START or len({f["session"] for f in failures}) < SESSIONS_TO_START:
        return False
    return not settled or len(failures) - settled[-1]["failures"] >= FAILURES_TO_START


def within_week(dates: list, now: datetime) -> int:
    return sum(1 for d in dates if now - datetime.fromisoformat(d) < timedelta(days=7))


_FENCE = re.compile(r"^(`{3,})(.*)$")


def parse_pairs(text: str) -> list:
    blocks, tag, width, buf = [], None, 0, []
    for line in text.split("\n"):
        m = _FENCE.match(line.strip())
        if tag is None:
            if m:
                tag, width, buf = m.group(2).strip(), len(m.group(1)), []
        elif m and not m.group(2) and len(m.group(1)) >= width:
            blocks.append((tag, "\n".join(buf)))
            tag = None
        else:
            buf.append(line)
    if tag is not None:
        raise Invalid("フェンスが閉じていない")
    blocks = [b for b in blocks if b[0] in ("before", "after")]
    tags = [b[0] for b in blocks]
    if not blocks or tags != ["before", "after"] * (len(blocks) // 2):
        raise Invalid("before と after の組になっていない")
    return [(blocks[i][1], blocks[i + 1][1]) for i in range(0, len(blocks), 2)]


def apply_pairs(text: str, pairs: list) -> str:
    spans = []
    for before, after in pairs:
        if not before.strip():
            raise Invalid("before が空")
        n = text.count(before)
        if n != 1:
            raise Invalid(f"before が元の文面に {n} か所ある（1 か所に決まる範囲を写す）: {before[:60]}")
        at = text.index(before)
        spans.append((at, at + len(before), after))
    spans.sort()
    for a, b in zip(spans, spans[1:]):
        if b[0] < a[1]:
            raise Invalid("before の範囲が重なっている")
    for start, end, after in reversed(spans):
        text = text[:start] + after + text[end:]
    return text


def check_candidate(current: str, pairs: list) -> str:
    new = apply_pairs(current, pairs)
    if new == current:
        raise Invalid("元の文面から変わっていない")
    growth = len(new) - len(current)
    if growth >= 0:
        raise Invalid(f"元の文面より短くなっていない（{growth} 字増）。細かい指示を足さず、単純な原則に減らす")
    return new


_OPTION = re.compile(r"^### 案 ([A-Z])[:：][ \t]*(.*\S)[ \t]*$")


def split_options(text: str) -> list:
    out, width = [], 0
    for line in text.split("\n"):
        fence = _FENCE.match(line.strip())
        head = None if width else _OPTION.match(line)
        if head:
            out.append((head.group(1), head.group(2), []))
            continue
        if width:
            if fence and not fence.group(2) and len(fence.group(1)) >= width:
                width = 0
        elif fence:
            width = len(fence.group(1))
        if out:
            out[-1][2].append(line)
    return [(key, title, "\n".join(lines)) for key, title, lines in out]


def _field(body: str, name: str) -> str:
    m = re.search(rf"^{name}[:：][ \t]*(.*\S)", body.split("```", 1)[0], re.M)
    return m.group(1) if m else ""


def parse_options(text: str, current: str) -> tuple:
    diagnosis = section(text, "見立て")
    if not diagnosis:
        raise Invalid("「## 見立て」が無い")
    options, results = [], {}
    for key, title, body in split_options(text):
        try:
            pairs = parse_pairs(body)
            new = check_candidate(current, pairs)
        except Invalid as e:
            raise Invalid(f"案 {key}: {e}") from e
        if new in results:
            raise Invalid(f"案 {results[new]} と案 {key} の書き換え後が同じ")
        results[new] = key
        option = {"key": key, "title": title, "pairs": pairs, "change": _field(body, "良い点"),
                  "cost": _field(body, "困る点"), "recommend": _field(body, "おすすめ")}
        if not option["change"] or not option["cost"]:
            raise Invalid(f"案 {key} に「良い点:」か「困る点:」の行が無い")
        for name, value, limit in (("題", title, MAX_TITLE), ("良い点", option["change"], MAX_POINT),
                                   ("困る点", option["cost"], MAX_POINT), ("おすすめ", option["recommend"], MAX_POINT)):
            if len(value) > limit:
                raise Invalid(f"案 {key} の「{name}」が {len(value)} 字ある（{limit} 字以内にする）")
        options.append(option)
    keys = "".join(o["key"] for o in options)
    if len(keys) < MIN_OPTIONS or not KEYS.startswith(keys):
        raise Invalid(f"案は A から順に {MIN_OPTIONS}〜{len(KEYS)} 個書く（いまは「{keys}」）")
    if sum(bool(o["recommend"]) for o in options) != 1:
        raise Invalid("「おすすめ:」の行は、ちょうど 1 つの案に書く")
    return diagnosis, options


def plain(text: str) -> str:
    # 会話から来た文が、提案の節や変更内容として読まれないようにする
    lines = (re.sub(r"^\s*(#+\s*)+", "", line) for line in text.splitlines())
    return "\n".join(line for line in lines if not re.match(r"\s*`{3,}", line))


def render_pairs(pairs: list) -> str:
    out = []
    for before, after in pairs:
        longest = max((len(r) for r in re.findall(r"`+", before + "\n" + after)), default=0)
        fence = "`" * max(3, longest + 1)
        out.append(f"{fence}before\n{before}\n{fence}\n\n{fence}after\n{after}\n{fence}")
    return "\n\n".join(out)


def render_options(options: list) -> str:
    out = []
    for o in options:
        lines = [f"良い点: {o['change']}", f"困る点: {o['cost']}"]
        if o["recommend"]:
            lines.append(f"おすすめ: {o['recommend']}")
        out.append(f"### 案 {o['key']}: {o['title']}\n\n" + "\n".join(lines) + "\n\n" + render_pairs(o["pairs"]))
    return "\n\n".join(out)
