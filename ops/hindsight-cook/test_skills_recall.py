"""Regression for the worker's first-pass source shortlist."""
import sys
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "lib/hindsight_mirror"))
import skills


class RecallShortlistTest(unittest.TestCase):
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
