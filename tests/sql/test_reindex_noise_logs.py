"""reindex_noise_logs.sql: structure checks (no database needed).

The file only rebuilds the indexes of noise_logs. These checks keep it that way: one REINDEX of that one table, nothing that
deletes, drops, truncates or changes rows, the size checks are read-only, and whats_installed.sql reports on it.
"""
import re

sql = open("/MHNP/src/reindex_noise_logs.sql").read()
installed = open("/MHNP/src/whats_installed.sql").read()
live = "\n".join(l for l in sql.splitlines() if not l.lstrip().startswith("--"))   # the statements that actually run
stmts = [s.strip().lower() for s in live.split(";") if s.strip()]

assert [s for s in stmts if s.startswith("reindex")] == ["reindex table public.noise_logs"], "exactly one REINDEX, of public.noise_logs"
assert "concurrently" not in live.lower(), "CONCURRENTLY cannot run inside the SQL editor's transaction"
assert not re.search(r"\b(delete|drop|truncate|update|insert|alter|vacuum|create|grant|revoke)\b", live, re.I), "no statement may change data or structure"
others = [s for s in stmts if not s.startswith("reindex")]
assert len(others) == 2 and all(s.startswith("select") for s in others), "the two size checks are plain selects"

# whats_installed reports the index size and flags it when swollen
assert "reindex_noise_logs.sql" in installed, "whats_installed.sql must know the file"
assert re.search(r"pg_indexes_size\('public\.noise_logs'\)", installed), "whats_installed.sql must report the noise_logs index size"
print("ok")
