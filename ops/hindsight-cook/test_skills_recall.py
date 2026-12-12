"""Regression for the worker's first-pass source shortlist."""
import sqlite3
import sys
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "lib/hindsight_mirror"))
import skills


class RecallShortlistTest(unittest.TestCase):
    def test_author_lookup_uses_verified_reply_edge_and_live_subject_links(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.row_factory = sqlite3.Row
        db.executescript("""
            CREATE TABLE messages(chat_id, message_id, reply_to_message_id, message_thread_id, role, user_uid);
            CREATE TABLE users(uid, name);
            CREATE TABLE knowledge(id, chat_id, topic, content, deleted_at);
            CREATE TABLE knowledge_subjects(knowledge_id, uid);
            INSERT INTO messages VALUES (20,8,7,3,'user',11),(20,7,NULL,3,'user',22);
            INSERT INTO knowledge VALUES (1,20,'эфир','Лада ведёт эфир.',NULL),
              (2,21,'другой чат','другое',NULL),(3,20,'удалено','устарело',1),(4,20,'сосед','Илья',NULL);
            INSERT INTO knowledge_subjects VALUES (1,22),(2,22),(3,22),(4,11);
        """)
        p = dict(question="Кто вёл эфир и когда?",mode="recall",origin=8,reply_author_message_id=7,
                 reply_author_question="Кто вёл эфир?",forum_thread_id=3)
        db.executemany("INSERT INTO knowledge VALUES (?,20,'другое','радио',NULL)",[(i,) for i in range(10,25)])
        db.executemany("INSERT INTO knowledge_subjects VALUES (?,22)",[(i,) for i in range(10,25)])
        api = Mock()
        api.request.return_value = {"results":[]}
        targeted = {"sources":[[1,skills.grounded_recall.fingerprint(db.execute("SELECT * FROM knowledge WHERE id=1").fetchone())]],
                    "answer":"Эфиры: зимний, весенний, летний и осенний."}
        with patch.object(skills.grounded_recall,"answer",return_value=targeted) as answer:
            self.assertEqual(targeted["answer"],skills.lookup(db,api,20,"bank",p)["answer"])
            self.assertEqual(p["question"],answer.call_args.args[2])
            ids = [r[0] for r in answer.call_args.args[3]]
            self.assertEqual(1,ids[0])
            self.assertTrue(set(ids).isdisjoint({2,3,4}))
            for mismatch in [dict(origin=9),dict(reply_author_message_id=8),dict(forum_thread_id=4)]:
                self.assertEqual([],skills.lookup(db,api,20,"bank",dict(p,**mismatch))["sources"])
            answer.assert_called_once()
            api.request.assert_called_once()

        candidate = dict(p, profile_candidate_reply_id=p["reply_author_message_id"])
        del candidate["reply_author_message_id"], candidate["reply_author_question"]
        with patch.object(skills.grounded_recall, "complete", return_value={"author_profile":True}), \
                patch.object(skills.grounded_recall, "answer", return_value=targeted), \
                patch.object(skills, "supported_profile", return_value=targeted) as profile:
            result = skills.lookup(db,api,20,"bank",candidate)
            self.assertEqual(targeted["answer"],result["answer"])
            profile.assert_called_once()

    def test_profile_evidence_includes_older_topics_beyond_ranked_matches(self):
        rows = [{"id":i,"topic":"спор" if i>40 else f"проект {i}"} for i in reversed(range(1,51))]
        evidence = skills.profile_evidence(rows, [(row["id"], "digest") for row in rows[:12]])
        keys = [row["id"] for row in evidence]
        self.assertIn(1,keys)
        self.assertIn(40,keys)
        self.assertEqual(len(keys),len(set(keys)))
        self.assertEqual(24,len(keys))

    def test_profile_keeps_lower_ranked_matches_if_topics_repeat(self):
        rows = [{"id":i, "topic":"эфир"} for i in range(12)]
        refs = [(row["id"], "digest") for row in rows]
        self.assertEqual(rows, skills.profile_evidence(rows, refs))

    def test_profile_keeps_only_individually_supported_claims_and_citations(self):
        rows = [{"id":1,"topic":"эфир","content":"Лада вела эфир."},
                {"id":2,"topic":"сцена","content":"Илья играл на сцене."}]
        infer = Mock(side_effect=[{"claims":[
            {"id":1,"text":"Лада вела эфир.","quote":"Лада вела эфир"},
            {"id":2,"text":"Лада играла на сцене.","quote":"Илья играл на сцене"},
            {"id":1,"text":"Лада живёт в Омске.","quote":"живёт в Омске"}]}, {"supported":[1]}])
        result = skills.supported_profile("Что известно о Ладе?", rows, infer)
        self.assertEqual("Лада вела эфир.", result["answer"])
        self.assertEqual([1], [r[0] for r in result["sources"]])
        self.assertEqual(2, len(infer.call_args.args[1]["claims"]))

    def test_profile_length_limits_keep_whole_verified_claims_with_matching_citations(self):
        for long_text in ["слово " * 56, "а" * 511, "второе " * 55]:
            rows = [{"id":n, "content":text.strip(),"topic":"эфир"} for n,text in
                    enumerate(["Первая запись.",long_text,"Третья запись."],1)]
            claims = [dict(id=r["id"], text=r["content"], quote=r["content"]) for r in rows]
            infer = Mock(side_effect=[{"claims":claims},{"supported":[1,2,3]}])
            result = skills.supported_profile("Что известно?",rows,infer)
            self.assertEqual("Первая запись. Третья запись.",result["answer"])
            self.assertEqual([1,3],[r[0] for r in result["sources"]])

    def test_explicit_reply_content_keeps_the_mentioned_person(self):
        api = Mock()
        api.request.return_value = {"results":[]}
        p = {"mode":"recall","question":"Что о нём известно?","recall_subject":"Анна: Сегодня выступал Илья"}
        with patch.object(skills.grounded_recall, "complete") as classify, \
                patch.object(skills.grounded_recall, "answer", return_value={"sources":[],"answer":""}):
            skills.lookup(None,api,20,"bank",p)
            classify.assert_not_called()
            self.assertIn("Сегодня выступал Илья",api.request.call_args.args[2]["query"])

    def test_limit_applies_to_distinct_validated_sources(self):
        api = Mock()
        api.request.return_value = {"results": [0, 1, 1, *range(2, 11)]}
        with patch.object(skills, "source", side_effect=lambda db, chat, n: [n, str(n)] if n else None), \
                patch.object(skills.grounded_recall, "answer", return_value={"sources": [], "answer": ""}) as answer:
            skills.lookup(None, api, 20, "bank", {"mode": "recall", "question": "Кто вёл эфир?"})
        self.assertEqual([[n, str(n)] for n in range(1, 9)], answer.call_args.args[3])
        api.request.assert_called_once()


if __name__ == "__main__":
    unittest.main()
