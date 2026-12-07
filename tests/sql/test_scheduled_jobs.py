"""scheduled_jobs.sql: structure checks (no database needed).

pg_cron jobs are not in the nightly backup, so sql/scheduled_jobs.sql is the one place that puts all of them back after a
restore. These checks keep it honest: every job has a name, a schedule and a command; the names match the list in PART 2 of
whats_installed.sql (so the check there and the file agree); every command calls a function that the file named in its comment
really creates; and where that owning file also schedules the job itself, it uses the same schedule and command.
"""
import re

jobs_sql = open("/MHNP/src/scheduled_jobs.sql").read()
installed = open("/MHNP/src/whats_installed.sql").read()

# `-- owner.sql: what it does` comment, then the schedule call on the next non-empty line
pairs = re.findall(r"^-- (\w+\.sql): [^\n]*\n(?:--[^\n]*\n)*select cron\.schedule\('([\w-]+)', '([^']+)', '([^']+)'\);", jobs_sql, re.M)
assert len(pairs) == 13, f"expected 13 jobs with an owner-file comment, found {len(pairs)}"
names = [p[1] for p in pairs]
assert len(set(names)) == len(names), "a job name appears twice"
assert len(re.findall(r"^select cron\.schedule\(", jobs_sql, re.M)) == 13, "a cron.schedule call is missing its owner comment"

# whats_installed PART 2: ('job', 'file', 'what') rows
part2 = installed.split("PART 2: scheduled jobs", 1)[1].split("PART 3", 1)[0]
listed = re.findall(r"^\s*\('([\w-]+)',\s*'(\w+\.sql)',", part2, re.M)
assert sorted(n for n, _ in listed) == sorted(names), f"whats_installed lists {sorted(n for n, _ in listed)}, scheduled_jobs.sql has {sorted(names)}"
owner_in_list = dict(listed)

for owner, name, schedule, command in pairs:
    assert owner_in_list[name] == owner, f"{name}: owner file is {owner} here but {owner_in_list[name]} in whats_installed"
    fn = re.match(r"select public\.(\w+)\(", command)
    assert fn, f"{name}: command is not a public function call: {command}"
    src = open(f"/MHNP/src/{owner}").read()
    assert re.search(rf"function public\.{fn.group(1)}\(", src), f"{name}: {owner} does not create public.{fn.group(1)}()"
    # the owner file's own (uncommented) schedule call, if it has one, must agree
    for line in src.splitlines():
        m = re.match(rf"\s*select cron\.schedule\('{name}', '([^']+)', '([^']+)'\)", line)
        if m:
            assert (m.group(1), m.group(2)) == (schedule, command), f"{name}: {owner} schedules {m.groups()}, scheduled_jobs.sql has {(schedule, command)}"
    assert re.fullmatch(r"[\d*/,\-]+( [\d*/,\-]+){4}", schedule), f"{name}: odd schedule {schedule}"

assert "pg_cron" in jobs_sql and "pg_net" in jobs_sql, "header must say to turn on pg_cron and pg_net first"
print(f"scheduled_jobs.sql: {len(pairs)} jobs match whats_installed and their owner files")
