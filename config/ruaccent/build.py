"""Rebuild the read-only stress index with Python 3 (standard library)."""
import gzip
import hashlib
import json
import re
import sqlite3
import urllib.request
import zlib
from pathlib import Path

SOURCE = "https://huggingface.co/ruaccent/accentuator/resolve/b78ae5ea1e62beaf138bed1865cd8c3b0b5ca855/dictionary/"


def load(name, sha):
    with urllib.request.urlopen(SOURCE + name + ".json.gz", timeout=90) as response:
        data = response.read()
    if hashlib.sha256(data).hexdigest() != sha:
        raise ValueError(f"{name} checksum mismatch")
    return json.loads(gzip.decompress(data))


ambiguous = set(load("omographs", "04a9e81c68d65f65ba493fe0110f99e79087548c2beeec3032e2b66e28706f36"))
ambiguous.update(load("yo_homographs", "c4ee777bbbab87f9eac838f370ad92974e079d02b21903e480c54b5f0c8c60d1"))
forms = load("accents", "aa460ebba90de00fbbf3d41d121961f605b98667e45efb7920f127473b15515e")
# Bound lookup memory to one compressed prefix at a time. Store character offsets after vowels.
vowels = re.compile("[аеиоуыэюя]")
buckets = {}
for word, value in forms.items():
    if word in ambiguous or not re.fullmatch("[а-я]+", word) or len(vowels.findall(word)) < 2:
        continue
    index = value.find("+")
    if index < 0 or value.replace("+", "", 1) != word or not vowels.match(word, index):
        continue
    buckets.setdefault(word[:4], {})[word[4:]] = index + 1

assert sum(map(len, buckets.values())) > 2_000_000
dest = Path(__file__).with_name("stress.sqlite3")
temp = dest.with_suffix(".tmp")
with sqlite3.connect(temp) as db:
    db.execute("PRAGMA page_size=1024")
    db.execute("CREATE TABLE stress(prefix TEXT PRIMARY KEY, forms BLOB NOT NULL) WITHOUT ROWID")
    for prefix, entries in sorted(buckets.items()):
        raw = json.dumps(entries, ensure_ascii=False, separators=(",", ":"), sort_keys=True).encode()
        db.execute("INSERT INTO stress VALUES (?, ?)", (prefix, zlib.compress(raw, 9)))
db.close()
temp.replace(dest)
print(sum(map(len, buckets.values())), "forms")
