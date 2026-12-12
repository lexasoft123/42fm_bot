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
        with patch.object(skills.grounded_recall,"answer",return_value={"sources":[],"answer":""}) as answer:
            skills.lookup(db,api,20,"bank",p)
            self.assertEqual(p["question"],answer.call_args.args[2])
            ids = [r[0] for r in answer.call_args.args[3]]
            self.assertEqual(1,ids[0])
            self.assertTrue(set(ids).isdisjoint({2,3,4}))
            for mismatch in [dict(origin=9),dict(reply_author_message_id=8),dict(forum_thread_id=4)]:
                self.assertEqual([],skills.lookup(db,api,20,"bank",dict(p,**mismatch))["sources"])
            answer.assert_called_once()
            api.request.assert_called_once()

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
