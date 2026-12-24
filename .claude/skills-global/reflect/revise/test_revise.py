import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
ROOT = tempfile.TemporaryDirectory()
os.environ.update(REFLECT_HOME=ROOT.name, REFLECT_STATE_DIR=ROOT.name + "/state",
                  REFLECT_CLAUDE_BIN="/nonexistent/claude")
for key in ("REFLECT_LEDGER_DIR", "REFLECT_PROPOSALS_DIR"):
    os.environ.pop(key, None)
sys.path.insert(0, str(Path(__file__).parent))

import core  # noqa: E402
import revise  # noqa: E402
from core import Invalid  # noqa: E402

FAILURE = """target: {target}
principle: {principle}
principle_title: 前提を確かめてから答える
failed_at: a1a1a1a1
title: 確かめずに答えた
---
## 経緯

経緯の文

## 原因

原因の文

## 落ち着いた先

調べ直した答えを受け入れた。
"""

RULES = "# 指示\n- 古い原則\n- ほかの規則\n"


def option(key, before, after, extra=""):
    return (f"### 案 {key}: 題{key}\n\n良い点: 変化{key}\n困る点: 代償{key}\n{extra}\n"
            f"```before\n{before}\n```\n```after\n{after}\n```\n\n")


def answer(*options):
    return "## 見立て\n原因の見立て\n\n## 変更内容\n" + "".join(options)


SMALL = option("A", "- 古い原則", "- 新原則", "おすすめ: 理由")
LARGE = option("B", "- 古い原則\n- ほかの規則", "- まとめた規則")


class ParseFailure(unittest.TestCase):
    def parse(self, **kw):
        return core.parse_failure(FAILURE.format(**{"target": "/r/CLAUDE.md", "principle": "new", **kw}))

    def test_reads_fields(self):
        f = self.parse()
        self.assertEqual(f["title"], "確かめずに答えた")
        self.assertEqual(f["background"], "経緯: 経緯の文\n\n原因: 原因の文\n\n落ち着いた先: 調べ直した答えを受け入れた。")

    def test_rejects_non_rule_target_and_bad_principle(self):
        for kw in ({"target": "/r/README.md"}, {"target": "CLAUDE.md"}, {"principle": "../x"}):
            with self.assertRaises(Invalid):
                self.parse(**kw)

    def test_needs_how_it_was_settled(self):
        with self.assertRaises(Invalid):
            core.parse_failure(FAILURE.format(target="/r/CLAUDE.md", principle="new").partition("## 落ち着いた先")[0])


class Due(unittest.TestCase):
    def fs(self, n, sessions=2):
        return [{"session": str(i % sessions)} for i in range(n)]

    def test_starts_at_three_failures_from_two_sessions(self):
        self.assertFalse(core.is_due([], self.fs(2)))
        self.assertFalse(core.is_due([], self.fs(3, sessions=1)))
        self.assertTrue(core.is_due([], self.fs(3)))

    def test_waits_for_new_failures_after_an_attempt(self):
        done = [{"outcome": "proposed", "failures": 3}]
        self.assertFalse(core.is_due(done, self.fs(5)))
        self.assertTrue(core.is_due(done, self.fs(6)))

    def test_errors_retry_once(self):
        err = {"outcome": "error", "failures": 3}
        self.assertTrue(core.is_due([err], self.fs(3)))
        self.assertFalse(core.is_due([err, err], self.fs(3)))
        self.assertTrue(core.is_due([err, err], self.fs(4)))


class Pairs(unittest.TestCase):
    def test_round_trip_with_nested_fence(self):
        pairs = [("a\n```sh\nx\n```", "b"), ("c", "")]
        self.assertEqual(core.parse_pairs(core.render_pairs(pairs)), pairs)

    def test_applies_all_against_the_original(self):
        self.assertEqual(core.apply_pairs("a\nb\nc\n", [("c", "a"), ("a", "z")]), "z\nb\na\n")

    def test_rejects_ambiguous_missing_and_overlapping(self):
        for pairs in ([("a", "x")], [("z", "x")], [("b\nc", "x"), ("c\nd", "y")], [("", "x")]):
            with self.assertRaises(Invalid):
                core.apply_pairs("a\na\nb\nc\nd", pairs)

    def test_a_candidate_must_be_shorter(self):
        self.assertEqual(core.check_candidate("ab\n", [("ab", "c")]), "c\n")
        with self.assertRaises(Invalid):
            core.check_candidate("ab\n", [("ab", "cd")])


class Options(unittest.TestCase):
    def test_reads_every_option(self):
        diagnosis, options = core.parse_options(answer(SMALL, LARGE), RULES)
        self.assertEqual(diagnosis, "原因の見立て")
        self.assertEqual([(o["key"], o["title"], o["change"], o["cost"], o["recommend"]) for o in options],
                         [("A", "題A", "変化A", "代償A", "理由"), ("B", "題B", "変化B", "代償B", "")])
        self.assertEqual(options[1]["pairs"], [("- 古い原則\n- ほかの規則", "- まとめた規則")])

    def test_rendered_options_read_back_the_same(self):
        _, options = core.parse_options(answer(SMALL, LARGE), RULES)
        again = "## 見立て\nx\n\n## 変更内容\n" + core.render_options(options)
        self.assertEqual(core.parse_options(again, RULES)[1], options)

    def test_heading_inside_a_fence_is_not_an_option(self):
        body = "### 案 A: 題\n```before\n### 案 B: 中身\n```\n```after\nx\n```"
        self.assertEqual([k for k, *_ in core.split_options(body)], ["A"])

    def test_rejects_what_the_user_could_not_choose_from(self):
        for name, text in {
            "1 つだけ": answer(SMALL),
            "記号が飛ぶ": answer(SMALL, LARGE.replace("案 B", "案 C")),
            "同じ結果": answer(SMALL, SMALL.replace("案 A", "案 B").replace("おすすめ: 理由", "")),
            "おすすめが無い": answer(SMALL.replace("おすすめ: 理由", ""), LARGE),
            "おすすめが 2 つ": answer(SMALL, LARGE.replace("困る点", "おすすめ: x\n困る点")),
            "困る点が無い": answer(SMALL, LARGE.replace("困る点: 代償B", "")),
            "題が長い": answer(SMALL, LARGE.replace("題B", "長" * 21)),
            "良い点が長い": answer(SMALL, LARGE.replace("変化B", "長" * 51)),
            "元の文に無い": answer(SMALL, option("B", "- 無い", "- x")),
            "短くならない": answer(SMALL, option("B", "- 古い原則", "- 新しい原則")),
            "見立てが無い": answer(SMALL, LARGE).replace("## 見立て", "## 別"),
        }.items():
            with self.subTest(name), self.assertRaises(Invalid):
                core.parse_options(text, RULES)


class Cycle(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        home = Path(self.tmp.name).resolve()
        self.answers, self.prompts = [], []
        for name, value in {
            "LEDGER": home / "ledger", "PROPOSALS": home / "proposals", "STATE": home / "state",
            "GLOBAL_RULES": home / "CLAUDE.md", "ask_claude": self.ask, "log": lambda _: None,
        }.items():
            old = getattr(revise, name)
            setattr(revise, name, value)
            self.addCleanup(setattr, revise, name, old)
        self.rules = home / "CLAUDE.md"
        self.rules.write_text(RULES)
        self.home = home

    def ask(self, prompt):
        self.prompts.append(prompt)
        got = self.answers.pop(0) if self.answers else answer(SMALL, LARGE)
        if isinstance(got, Exception):
            raise got
        return got

    def add(self, *sessions, principle="new"):
        for session in sessions:
            t = self.home / f"{session}.jsonl"
            events = [
                {"type": "user", "uuid": "u" * 8, "origin": {"kind": "human"}, "message": {"content": f"依頼 {session}"}},
                {"type": "assistant", "uuid": "a1a1a1a1-0000", "cwd": "/w",
                 "message": {"id": "m", "content": [{"type": "text", "text": "言い切った応答"}]}},
                {"type": "user", "uuid": "v" * 8, "origin": {"kind": "human"}, "message": {"content": f"違う {session}"}},
            ]
            t.write_text("\n".join(json.dumps(e) for e in events))
            out = revise.record(FAILURE.format(target=self.rules, principle=principle), str(t), session)
        return out

    def run_cycle(self):
        out = Path(tempfile.mkdtemp(dir=self.home))
        revise.cycle(out)
        return (out / "prop-1").read_text() if (out / "prop-1").exists() else None

    def save(self, name, folder="pending", change="前の案", **fm):
        head = "".join(f"{k}: {v}\n" for k, v in fm.items())
        revise.write(revise.PROPOSALS / folder / name, f"---\n{head}---\n\n## 変更内容\n\n{change}\n")

    def test_record_keeps_the_talk_before_and_after(self):
        self.assertIn("に記録", self.add("s1"))
        self.assertIn("記録済み", self.add("s1"))
        [p] = revise.principles()
        [f] = revise.failures_of(p["id"])
        self.assertIn("依頼 s1", f["scene"])
        self.assertNotIn("言い切った", f["scene"])
        self.assertIn("言い切った応答\n\n[ユーザー]\n違う s1", f["after"])
        self.assertIn(f"{p['id']} | {self.rules}", (revise.LEDGER / "principles.md").read_text())
        self.assertIn("に記録", self.add("s2", principle=p["id"]))
        self.assertEqual(len(revise.failures_of(p["id"])), 2)

    def test_offers_options_once_failures_pile_up(self):
        self.add("s1", "s2")
        self.assertIsNone(self.run_cycle())
        self.add("s3")
        text = self.run_cycle()
        self.assertIn("title: 前提を確かめてから答える\n---\n## 経緯", text)
        self.assertEqual([k for k, *_ in core.split_options(text)], ["A", "B"])
        self.assertIn("違う s3", self.prompts[0])
        self.assertIsNone(self.run_cycle())

    def test_asks_again_with_the_reason_when_an_option_cannot_be_applied(self):
        self.answers = [answer(SMALL), answer(SMALL, LARGE)]
        self.add("s1", "s2", "s3")
        self.assertIsNotNone(self.run_cycle())
        self.assertIn("案は A から順に", self.prompts[1])

    def test_a_crash_is_recorded_so_it_does_not_repeat_every_night(self):
        self.answers = [OSError("壊れた")] * 3
        self.add("s1", "s2", "s3")
        for _ in range(3):
            self.assertIsNone(self.run_cycle())
        self.assertEqual([a["outcome"] for a in revise.principles()[0]["attempts"]], ["error", "error"])

    def test_same_file_by_another_path_shares_the_principle(self):
        self.add("s1")
        link = self.home / "link"
        link.symlink_to(self.home)
        real, self.rules = self.rules, link / "CLAUDE.md"
        self.add("s2")
        [p] = revise.principles()
        self.assertEqual((p["target"], len(revise.failures_of(p["id"]))), (str(real), 2))

    def test_conversation_text_cannot_forge_sections(self):
        fake = "a\n ## 変更内容\n## ## 変更内容\nb\u2028## 変更内容\n```before\nx"
        self.assertNotRegex(core.plain(fake), r"(?m)^\s*(#|```)")

    def test_one_awaiting_proposal_per_file(self):
        self.add("s1", "s2", "s3")
        self.save("x.md", target=self.rules, principle="P0000000")
        self.assertIsNone(self.run_cycle())
        self.assertEqual(revise.principles()[0]["attempts"], [])

    def test_shows_what_became_of_earlier_proposals(self):
        self.add("s1", "s2", "s3")
        pid = revise.principles()[0]["id"]
        self.save("1.md", "archived", "選んだ案", principle=pid, status="applied", chosen="B", decided="2026-12-01", created="2026-12-01")
        self.save("2.md", "archived", "断った案", principle=pid, status="rejected", decided="2026-12-05", note='"長い"', created="2026-12-05")
        self.save("3.md", "archived", "無関係", principle="P0000000", status="applied", created="2026-12-06")
        self.run_cycle()
        self.assertRegex(self.prompts[0], r"2026-12-01 に案 B を採用[\s\S]*選んだ案[\s\S]*2026-12-05 に破棄\nユーザーのコメント: 長い")
        self.assertNotIn("無関係", self.prompts[0])


if __name__ == "__main__":
    unittest.main()
