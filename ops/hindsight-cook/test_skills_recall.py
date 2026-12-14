"""Regression for the worker's first-pass source shortlist."""
import json
import multiprocessing
import socket
import sqlite3
import tempfile
import time
import sys
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "lib/hindsight_mirror"))
import skills


class RecallShortlistTest(unittest.TestCase):
    def test_native_facts_use_only_hindsight_retrieval_and_live_ranked_references(self):
        api = Mock()
        items = [{"document_id": "fact-4"}, {"document_id": "fact-6"}, {"document_id": "fact-4"}]
        api.request.return_value = {"results": items}
        with patch.object(skills, "source", side_effect=[[4, "hash"], None, [4, "hash"]]) as source, \
                patch.object(skills.grounded_recall, "answer", side_effect=AssertionError("No inference")):
            result = skills.fact_search(Mock(), api, 20, "test-bank", "Ночной эфир Мира FM")
        self.assertEqual({"status": "ok", "chat_id": 20, "sources": [[4, "hash"]]}, result)
        self.assertEqual([20, 20, 20], [call.args[1] for call in source.call_args_list])
        self.assertEqual(("POST", "test-bank/memories/recall"), api.request.call_args.args[:2])
        self.assertEqual("Ночной эфир Мира FM", api.request.call_args.args[2]["query"])

    def test_inline_worker_enrollment_deadline_and_recovery(self):
        def fixture_lookup(db, api, chat, bank, request):
            if request["question"] == "slow":
                time.sleep(5)
            return {"status": "ok", "chat_id": chat, "answer": bank, "sources": []}

        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "recall.sock"
            with patch.object(skills.sqlite3, "connect", return_value=Mock()), \
                    patch.object(skills, "lookup", side_effect=fixture_lookup):
                worker = multiprocessing.get_context("fork").Process(target=skills.serve_inline, args=(20, "test-bank", path))
                worker.start()
                try:
                    deadline = time.monotonic() + 2
                    while not path.exists() and time.monotonic() < deadline:
                        time.sleep(0.01)

                    def read(chat=20, question="ordinary", seconds=1):
                        with socket.socket(socket.AF_UNIX) as client:
                            client.settimeout(2)
                            client.connect(str(path))
                            request = dict(mode="recall", question=question, chat_id=chat, expires=time.time()+seconds)
                            client.sendall(json.dumps(request).encode() + b"\n")
                            return json.loads(client.makefile("rb").readline())

                    self.assertEqual("unavailable", read(chat=21)["status"])
                    self.assertEqual("unavailable", read(seconds=-1)["status"])
                    self.assertEqual("unavailable", read(question="slow", seconds=0.1)["status"])
                    self.assertEqual("test-bank", read()["answer"])
                finally:
                    worker.terminate()
                    worker.join(2)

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
        for call in infer.call_args_list:
            self.assertEqual(rows, call.args[1]["facts"])


    def test_profile_length_limits_keep_whole_verified_claims_with_matching_citations(self):
        for long_text in ["слово " * 56, "а" * 511, "второе " * 55]:
            rows = [{"id":n, "content":text.strip(),"topic":"эфир"} for n,text in
                    enumerate(["Первая запись.",long_text,"Третья запись."],1)]
            claims = [dict(id=r["id"], text=r["content"], quote=r["content"]) for r in rows]
            infer = Mock(side_effect=[{"claims":claims},{"supported":[1,2,3]}])
            result = skills.supported_profile("Что известно?",rows,infer)
            self.assertEqual("Первая запись. Третья запись.",result["answer"])
            self.assertEqual([1,3],[r[0] for r in result["sources"]])

    def test_named_profile_combines_chat_scoped_live_mentions_with_name_lookup(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.row_factory = sqlite3.Row
        db.executescript("""
            CREATE TABLE knowledge(id, chat_id, topic, content, deleted_at);
            INSERT INTO knowledge VALUES (1,20,'Ладу','Ведёт эфир.',NULL),
              (2,21,'Ладу','Соседний чат.',NULL),(3,20,'Ладу','Удалено.',1),
              (4,20,'другое','Ладушка.',NULL);
        """)
        api = Mock()
        api.request.return_value = {"results":[4]}
        unrelated = db.execute("SELECT id,topic,content FROM knowledge WHERE id=4").fetchone()
        with patch.object(skills, "source", return_value=[4,skills.grounded_recall.fingerprint(unrelated)]), \
                patch.object(skills.grounded_recall, "complete", return_value={"kind":"profile","mention":"Ладу"}), \
                patch.object(skills, "supported_profile", return_value={"sources":[], "answer":""}) as profile:
            skills.lookup(db,api,20,"bank",dict(mode="recall",question="Расскажи про Ладу",named_profile=True))
            profile.assert_not_called()
            self.assertEqual({1,4},{r["id"] for r in skills.matching_identity_rows(db,20,"Ладу")})
            self.assertEqual("Ладу", api.request.call_args_list[0].args[2]["query"])
            self.assertIn("Telegram-ник", api.request.call_args_list[1].args[2]["query"])

    def test_profile_handle_needs_a_cited_link_and_a_same_chat_member(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.executescript("""
            CREATE TABLE users(uid,name);
            CREATE TABLE messages(chat_id,user_uid,role);
            INSERT INTO users VALUES (12,'white_radio');
            INSERT INTO messages VALUES (20,12,'user');
        """)
        row = dict(id=9,topic="Ник",content="Лада в этом чате — @white_radio.")
        link = dict(id=9,quote=row["content"],endpoint="@white_radio")
        infer = Mock(side_effect=[link,{"supported":True}])
        self.assertEqual((12,"white_radio",[[9,skills.grounded_recall.fingerprint(row)]]),
                         skills.resolve_profile_handle(db,20,"Кто такая Лада?","Лада",[row],infer))
        for chat,decision in [(21,link),(20,dict(link,quote="не из записи")),(20,dict(link,endpoint="@other"))]:
            self.assertIsNone(skills.resolve_profile_handle(db,chat,"Кто такая Лада?","Лада",[row],Mock(return_value=decision)))
        self.assertIsNone(skills.resolve_profile_handle(db,20,"Кто такая Лада?","Лада",[row],
                          Mock(side_effect=[link,{"supported":False}])))

    def test_dossier_reply_to_bot_uses_recipient_only_when_identity_is_confirmed(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.executescript("""
            CREATE TABLE messages(chat_id, message_id, reply_to_message_id, message_thread_id, role, user_uid, body);
            CREATE TABLE users(uid,name,first_name);
            INSERT INTO users VALUES (12,'white_radio','Lada'),(13,'green_radio','Mira');
            INSERT INTO messages VALUES (20,1,NULL,4,'user',12,'Привет'),
                (20,2,1,4,'bot',NULL,'Привет, Лада'),(20,3,2,4,'user',13,'Досье на Ладу'),
                (21,1,NULL,4,'user',13,'Привет');
        """)
        ctx = dict(origin=3, profile_candidate_reply_id=2, forum_thread_id=4)
        confirm = Mock(return_value={"recipient":True})
        self.assertEqual((12,'white_radio'), skills.profile_reply_recipient(db,20,ctx,'Досье на Ладу',confirm))
        self.assertIsNone(skills.profile_reply_recipient(db,20,ctx,'Досье на Миру',Mock(return_value={"recipient":False})))
        for chat, params in [(21,ctx),(20,dict(ctx,forum_thread_id=7)),(20,dict(ctx,origin=1))]:
            self.assertIsNone(skills.profile_reply_recipient(db,chat,params,'Досье на Ладу',confirm))
        confirm.assert_called_once()

    def test_confirmed_recipient_without_linked_records_falls_back_to_live_mentions(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.row_factory = sqlite3.Row
        db.executescript("""
            CREATE TABLE knowledge(id, chat_id, topic, content, deleted_at);
            CREATE TABLE knowledge_subjects(knowledge_id, uid);
            INSERT INTO knowledge VALUES (9,20,'Эфир','Ладу пригласили вести эфир.',NULL),
              (10,21,'Ладу пригласили','Другой чат.',NULL);
        """)
        question = "Расскажи про Ладу"
        def infer(prompt, payload):
            if prompt == skills.PROFILE_CLAIMS:
                self.assertEqual([9], [f["id"] for f in payload["facts"]])
                return {"claims":[{"id":9,"quote":"Ладу пригласили вести эфир.","text":"Ладу пригласили вести эфир."}]}
            if prompt == skills.PROFILE_CHECK:
                return {"supported":[1]}
            return {"kind":"profile","mention":"Ладу"}
        with patch.object(skills,"profile_reply_recipient",return_value=(11,"radio_host")), \
                patch.object(skills.grounded_recall,"complete",side_effect=infer):
            result = skills.lookup(db, Mock(), 20, "bank", dict(mode="recall", question=question,named_profile=True))
        self.assertEqual([9], [ref[0] for ref in result["sources"]])
        self.assertEqual("Ладу пригласили вести эфир.",result["answer"])

    def test_verified_identity_expands_only_its_profile_and_keeps_link_citation(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.row_factory = sqlite3.Row
        db.executescript("""
            CREATE TABLE knowledge(id, chat_id, topic, content, deleted_at);
            CREATE TABLE knowledge_subjects(knowledge_id, uid);
            CREATE TABLE users(uid,name);
            CREATE TABLE messages(chat_id,user_uid,role);
            INSERT INTO users VALUES (12,'white_radio'),(13,'green_radio');
            INSERT INTO messages VALUES (20,12,'user'),(20,13,'user');
            INSERT INTO knowledge VALUES (8,20,'Сова','Сова — @white_radio.',NULL),
                (9,20,'Эфир','Ведёт утренний эфир.',NULL),(10,20,'Новости','Ведёт новости.',NULL);
            INSERT INTO knowledge_subjects VALUES (9,12),(10,13);
        """)
        api = Mock()
        api.request.return_value = {"results":[]}
        responses = [{"kind":"profile","mention":"Сова"},
                     {"endpoint":"@white_radio","id":8,"quote":"Сова — @white_radio."},
                     {"supported":True}, {"claims":[{"id":9,"text":"Ведёт утренний эфир.","quote":"Ведёт утренний эфир."}]},
                     {"supported":[1]}]
        with patch.object(skills.grounded_recall,"complete",side_effect=responses) as infer:
            result = skills.lookup(db,api,20,"bank",dict(mode="recall",question="Сова — что известно?",named_profile=True))
        self.assertEqual([8,9],[ref[0] for ref in result["sources"]])
        self.assertEqual([9],[f["id"] for f in infer.call_args.args[1]["facts"]])

        db.execute("DELETE FROM knowledge_subjects WHERE uid=12")
        db.execute("UPDATE knowledge SET content='@white_radio ведёт утренний эфир.' WHERE id=9")
        responses[3]["claims"][0]["quote"] = "@white_radio ведёт утренний эфир."
        with patch.object(skills.grounded_recall,"complete",side_effect=responses):
            result = skills.lookup(db,api,20,"bank",dict(mode="recall",question="Сова — что известно?",named_profile=True))
        self.assertEqual([8,9],[ref[0] for ref in result["sources"]])

    def test_unresolved_nickname_asks_for_subject_without_quoting_speculation(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.row_factory = sqlite3.Row
        db.execute("CREATE TABLE knowledge(id,chat_id,topic,content,deleted_at)")
        db.execute("INSERT INTO knowledge VALUES(1,20,'Сова','Кто-то считает, что Сова работает на радио.',NULL)")
        api = Mock()
        api.request.return_value = {"results":[]}
        decisions = [{"kind":"profile","mention":"Сову"},{"endpoint":"@radio_host","id":1}]
        with patch.object(skills.grounded_recall,"complete",side_effect=decisions):
            result = skills.lookup(db,api,20,"bank",dict(mode="recall",question="Досье на Сову",named_profile=True))
        self.assertEqual("profile_subject",result["clarification"])
        self.assertEqual([],result["sources"])
        self.assertFalse(result.get("answer"))

    def test_identity_conflicts_across_case_forms_and_beyond_the_shortlist(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.row_factory = sqlite3.Row
        db.execute("CREATE TABLE knowledge(id,chat_id,topic,content,deleted_at)")
        db.executemany("INSERT INTO knowledge VALUES(?,20,'Радио',?,NULL)",
                       [(1,"Сова — @first_host."),(2,"Сову называют @second_host.")])
        api = Mock()
        api.request.return_value = {"results":[]}
        def disagree(prompt, payload):
            if "facts" not in payload:
                return {"kind":"profile","mention":"Сову"}
            self.assertEqual({1,2},{row["id"] for row in payload["facts"]})
            return {}
        args = dict(mode="recall",question="Расскажи про Сову",named_profile=True)
        with patch.object(skills.grounded_recall,"complete",side_effect=disagree), \
                patch.object(skills,"supported_profile") as writer:
            self.assertFalse(skills.lookup(db,api,20,"bank",args)["sources"])
            db.executemany("INSERT INTO knowledge VALUES(?,20,'Эфир','Совой звали ведущего.',NULL)",
                           [(i,) for i in range(3,26)])
            api.reset_mock()
            self.assertFalse(skills.lookup(db,api,20,"bank",args)["sources"])
            api.request.assert_not_called()
            writer.assert_not_called()

    def test_two_hop_identity_requires_every_quote_and_returns_both_fingerprints(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.row_factory = sqlite3.Row
        db.executescript("""
            CREATE TABLE knowledge(id,chat_id,topic,content,deleted_at);
            CREATE TABLE users(uid,name);
            CREATE TABLE messages(chat_id,user_uid,role);
            INSERT INTO knowledge VALUES (1,20,'Ник','Сова — это Маяк.',NULL),
              (2,20,'Другой ник','Маяк — @radio_host.',NULL),
              (3,21,'Иной чат','Маяк — @someone_else.',NULL);
            INSERT INTO users VALUES (12,'radio_host');
            INSERT INTO messages VALUES (20,12,'user');
        """)
        first = {"endpoint":"Маяк","id":1,"quote":"Сова — это Маяк."}
        second = {"endpoint":"@radio_host","id":2,"quote":"Маяк — @radio_host."}
        def run(last):
            infer = Mock(side_effect=[first,{"supported":True},last,{"supported":True}])
            return skills.resolve_profile_handle(db,20,"Расскажи про Сову","Сову",
                                                  skills.matching_identity_rows(db,20,"Сову"),infer)
        uid,handle,refs = run(second)
        self.assertEqual((12,"radio_host"),(uid,handle))
        self.assertEqual([1,2],[ref[0] for ref in refs])
        self.assertIsNone(run(dict(second,quote="@radio_host")))
        db.execute("UPDATE knowledge SET deleted_at=1 WHERE id=2")
        self.assertIsNone(run(second))

    def test_stage_name_collision_needs_a_separate_cited_account_link(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.row_factory = sqlite3.Row
        db.executescript("""
            CREATE TABLE knowledge(id,chat_id,topic,content,deleted_at);
            CREATE TABLE users(uid,name);
            CREATE TABLE messages(chat_id,user_uid,role);
            INSERT INTO knowledge VALUES(1,20,'Сцена','Сова выступает под именем Raven.',NULL),
                (2,20,'Радио','@raven ведёт эфир.',NULL);
            INSERT INTO users VALUES(12,'raven'),(13,'radio_host');
            INSERT INTO messages VALUES(20,12,'user'),(20,13,'user');
        """)
        def resolve(decisions):
            return skills.resolve_profile_handle(db,20,"Кто такая Сова?","Сова",
                skills.matching_identity_rows(db,20,"Сова"),Mock(side_effect=decisions))
        first = [{"endpoint":"Raven","id":1},{"supported":True}]
        self.assertIsNone(resolve([{"endpoint":"@Raven","id":1}]))
        self.assertIsNone(resolve(first + [{"endpoint":"@raven","id":2}]))
        db.execute("INSERT INTO knowledge VALUES(3,20,'Ник','Raven подписан в Telegram как @radio_host.',NULL)")
        uid,handle,refs = resolve(first + [{"endpoint":"@radio_host","id":3},{"supported":True}])
        self.assertEqual((13,"radio_host"),(uid,handle))
        self.assertEqual([1,3],[r[0] for r in refs])

    def test_direct_handle_precedes_alias_cutoff_and_requires_unique_chat_member(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.row_factory = sqlite3.Row
        db.executescript("""
            CREATE TABLE knowledge(id,chat_id,topic,content,deleted_at);
            CREATE TABLE knowledge_subjects(knowledge_id, uid);
            CREATE TABLE users(uid,name);
            CREATE TABLE messages(chat_id,user_uid,role);
            INSERT INTO users VALUES(12,'radio_host'),(13,'RADIO_HOST');
            INSERT INTO messages VALUES(20,12,'user'),(21,13,'user');
            INSERT INTO knowledge VALUES(40,20,'Эфир','Ведёт новости.',NULL);
            INSERT INTO knowledge_subjects VALUES(40,12);
        """)
        db.executemany("INSERT INTO knowledge VALUES(?,20,'Упоминание','@radio_host в чате.',NULL)",
                       [(n,) for n in range(25)])
        db.execute("INSERT INTO knowledge VALUES(41,20,'Эфир','Ведёт прогноз.',NULL)")
        db.execute("INSERT INTO knowledge_subjects VALUES(41,12)")
        api = Mock()
        params = dict(question="Досье на @Radio_Host", mode="recall", named_profile=True)
        with patch.object(skills.grounded_recall,"complete",return_value={"kind":"profile","mention":"Radio_Host"}), \
                patch.object(skills,"supported_profile",return_value={"answer":"Ведёт новости.","sources":[[40,"hash"]]}) as profile:
            result = skills.lookup(db,api,20,"bank",params)
            self.assertEqual([41,40],[r["id"] for r in profile.call_args.args[1]])
            self.assertEqual([[40,"hash"]],result["sources"])
            self.assertEqual("profile_reply",skills.lookup(db,api,22,"bank",params)["clarification"])
            db.execute("INSERT INTO messages VALUES(20,13,'user')")
            self.assertEqual("profile_reply",skills.lookup(db,api,20,"bank",params)["clarification"])
            profile.assert_called_once()
            api.request.assert_not_called()

        db.execute("DELETE FROM messages WHERE user_uid=13")
        db.execute("DELETE FROM knowledge")
        with patch.object(skills.grounded_recall,"complete",return_value={"kind":"profile","mention":"Radio_Host"}):
            result = skills.lookup(db,api,20,"bank",params)
            self.assertEqual([],result["sources"])
            self.assertNotIn("clarification",result)

    def test_profile_tool_accepts_a_handle_only_followup(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.row_factory = sqlite3.Row
        db.executescript("""
            CREATE TABLE knowledge(id,chat_id,topic,content,deleted_at);
            CREATE TABLE knowledge_subjects(knowledge_id,uid);
            CREATE TABLE users(uid,name);
            CREATE TABLE messages(chat_id,user_uid,role);
            INSERT INTO users VALUES(12,'radio_host');
            INSERT INTO messages VALUES(20,12,'user');
            INSERT INTO knowledge VALUES(40,20,'Эфир','Ведёт новости.',NULL);
            INSERT INTO knowledge_subjects VALUES(40,12);
        """)
        result = {"sources":[[40,"hash"]],"answer":"Ведёт новости."}
        api = Mock()
        with patch.object(skills.grounded_recall,"complete") as classify, \
                patch.object(skills,"supported_profile",return_value=result):
            reply = skills.lookup(db,api,20,"bank",dict(mode="recall",named_profile=True,question="@radio_host"))
            self.assertEqual(result["sources"],reply["sources"])
            classify.assert_not_called()
            api.request.assert_not_called()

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
