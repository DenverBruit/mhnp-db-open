"""A fake Supabase for the Pi tests: the device_* functions of sql/device_auth.sql (and the later files that replace some of them,
e.g. report_filer.sql: the 311 queue with device roles and claimed_by).

Use it as `main.sb`. It answers `sb.rpc(name, **args)` the way the database does (same checks, same status machine for 311 reports,
same True/False answers) and also `sb.request("POST", "rpc/<name>", json=...)`, so tests written either way work.

    import sys; sys.path.insert(0, "/MHNP/tests"); from fakedb import FakeDB
    db = FakeDB(); main.sb = db
    db.add_report(1)                        # a pending 311 report for meter-01
    ... run the Pi code ...
    db.reports[0]["status"], db.calls       # what the database now holds, and every call made (time, function, args)

Failure injection: db.fail_all (connection down), db.fail_fn = {"device_seen"} (those functions raise a connection error),
db.fail_status = {"device_report_step": 500} (HTTP error answer), db.fail_on(fn, predicate) for one specific call
(e.g. the 'submitting' save), db.token_ok = False (every call answers 403).
Time: pass clock=lambda: seconds to make timestamps and the call log follow a test's virtual clock.
The 311 filer: FakeDB(station=None, role="filer"). db.context_summary is what device_report_context answers for today's numbers.
"""
import json as _json
import time as _time

import requests

TOKEN = "t" * 40          # the database refuses tokens shorter than 32 characters


class Resp:
    """What `requests.Response` gives the Pi code: ok, status_code, text, headers, json(), raise_for_status()."""
    def __init__(self, status=200, body=None, text=None):
        self.status_code = status
        self.ok = status < 400
        self._body = body
        self.text = text if text is not None else ("" if body is None else _json.dumps(body))
        self.headers = {}

    def json(self):
        if self._body is None:
            raise ValueError("no JSON body")
        return self._body

    def raise_for_status(self):
        if not self.ok:
            raise requests.HTTPError("HTTP %d: %s" % (self.status_code, self.text), response=self)


class DBError(Exception):
    """A `raise exception` inside a database function: the API answers 400 with the message."""


class FakeDB:
    def __init__(self, station="meter-01", clock=None, serial="SERIAL", role="meter"):
        self.clock = clock or _time.time
        self.token = TOKEN
        self.token_ok = True
        self.serial = serial
        self.device = {"hardware_serial": serial, "station_id": station, "last_seen": None, "health": {}, "role": role}
        self.stations = {"meter-01": {"id": "meter-01", "name": "Federal Blvd Monitor", "address": "1234 Federal Blvd, Denver, CO 80211"}}
        self.context_summary = {"count": 0, "lf_count": 0, "peak_dba": 0, "busiest_hour": None, "date": "2026-11-07"}
        self.calibration = None
        self.reports = []                  # pending_reports rows: id, station_id, status, created_at, processed_at, message
        self.readings, self.minutes, self.passes, self.audio = [], [], [], []
        self.calls = []                    # (time, function, args without the token)
        self.fail_all = False
        self.fail_fn = set()
        self.fail_status = {}
        self._fail_on = []                 # (function, predicate(args) -> bool, exception or status)
        self._seq = 0
        self.history = []                  # (report id, status it moved to), in order

    # ----- test helpers -----------------------------------------------------------------------------------------------------
    def now(self):
        return float(self.clock())

    def add_report(self, id=None, station=None, status="pending", **extra):
        self._seq += 1
        row = {"id": self._seq if id is None else id, "station_id": station or self.device["station_id"], "status": status,
               "created_at": self.now() + self._seq * 1e-6, "processed_at": None, "message": None, "claimed_by": None}
        row.update(extra)
        self.reports.append(row)
        return row

    def report(self, id):
        return next(r for r in self.reports if str(r["id"]) == str(id))

    def fail_on(self, fn, predicate=lambda a: True, exc=None, status=None):
        """Make calls of `fn` that satisfy predicate(args) fail: with a connection error (default) or an HTTP status."""
        self._fail_on.append((fn, predicate, exc, status))

    def fail_on_clear(self):
        self._fail_on.clear()

    def count(self, fn):
        return sum(1 for _, f, _ in self.calls if f == fn)

    def times(self, fn):
        return [t for t, f, _ in self.calls if f == fn]

    def status_log(self, id):
        """Every status the report went through (including the first one), oldest first."""
        return [s for i, s in self.history if str(i) == str(id)]

    # ----- the Supabase interface the Pi uses ---------------------------------------------------------------------------------
    def rpc(self, function, *, timeout=8, **args):
        return self.request("POST", "rpc/" + function, json={"p_token": self.token, **args}, timeout=timeout)

    def request(self, method, path, **kw):
        if not path.startswith("rpc/"):
            raise AssertionError("the Pi should only use the device_* functions, not %s %s" % (method, path))
        fn = path[4:]
        args = dict(kw.get("json") or {})
        token = args.pop("p_token", None)
        self.calls.append((self.now(), fn, args))
        if self.fail_all or fn in self.fail_fn:
            raise requests.ConnectionError("down")
        if fn in self.fail_status:
            return Resp(self.fail_status[fn], {"message": "injected failure"})
        for f, pred, exc, status in self._fail_on:
            if f == fn and pred(args):
                if status:
                    return Resp(status, {"message": "injected failure"})
                raise exc or requests.ConnectionError("down")
        impl = getattr(self, "_" + fn, None)
        if impl is None:
            return Resp(404, {"message": "Could not find the function public.%s" % fn})
        if not self.token_ok or token != self.token or token is None or len(token) < 32:
            return Resp(403, {"message": "invalid device token"})
        try:
            out = impl(**args)
        except DBError as e:
            return Resp(400, {"message": str(e)})
        except TypeError as e:                                   # an argument the real function does not have
            return Resp(404, {"message": "no function %s with these arguments: %s" % (fn, e)})
        return Resp(204, None, "") if out is None else Resp(200, out)

    # ----- the functions (same rules as the SQL) --------------------------------------------------------------------------------
    def _need_station(self):
        if self.device["station_id"] is None:
            raise DBError("device %s has no station assigned" % self.serial)
        return self.device["station_id"]

    def _device_station(self):
        sid = self.device["station_id"]
        return {"hardware_serial": self.serial, "station_id": sid, "station": self.stations.get(sid) if sid else None,
                "calibration": self.calibration}

    def _device_seen(self, p_health=None):
        self.device["last_seen"] = self.now()
        if p_health:
            self.device["health"] = dict(p_health)
        return None

    def _device_push_reading(self, p_row):
        sid = self._need_station()
        if p_row.get("timestamp") is None or p_row.get("dba") is None or p_row.get("dbc") is None:
            raise DBError("timestamp, dba and dbc are required")
        if not (0 <= float(p_row["dba"]) <= 160 and 0 <= float(p_row["dbc"]) <= 160):
            raise DBError("level out of range")
        key = (sid, p_row["timestamp"], p_row.get("event_class"))
        if any(k == key for k, _ in self.readings):
            return False                                           # a copy of a stored reading
        self.readings.append((key, dict(p_row, station_id=sid)))
        return True

    def _device_push_audio_sample(self, p_row):
        self.audio.append(dict(p_row, station_id=self._need_station()))
        return None

    def _device_push_minutes(self, p_rows):
        sid = self._need_station()
        if not isinstance(p_rows, list) or len(p_rows) > 200:
            raise DBError("p_rows must be an array of at most 200 minutes")
        n = 0
        for r in p_rows:
            if r.get("minute_start") is None or not 1 <= (r.get("n") or 0) <= 400:
                continue
            if any(m["station_id"] == sid and m["minute_start"] == r["minute_start"] for m in self.minutes):
                continue
            self.minutes.append(dict(r, station_id=sid)); n += 1
        return n

    def _device_push_passes(self, p_rows):
        sid = self._need_station()
        if not isinstance(p_rows, list) or len(p_rows) > 500:
            raise DBError("p_rows must be an array of at most 500 passes")
        n = 0
        for r in p_rows:
            if r.get("start_at") is None or any(p["station_id"] == sid and p["start_at"] == r["start_at"] for p in self.passes):
                continue
            self.passes.append(dict(r, station_id=sid)); n += 1
        return n

    # ----- 311 queue (report_filer.sql): a meter only its own station's reports, the filer every station's; only the Pi that claimed
    # a report moves it on. Rows claimed before claimed_by existed (None) belong to their station's meter.
    def _may_file(self, sid):
        d = self.device
        return d["role"] == "filer" or (d["station_id"] is not None and d["station_id"] == sid)

    def _mine(self, r):
        d = self.device
        return r.get("claimed_by") == self.serial or (r.get("claimed_by") is None and d["role"] == "meter")

    def _device_reports_recover(self):
        d = self.device
        def recoverable(r):
            return (r.get("claimed_by") == self.serial
                    or (r.get("claimed_by") is None and d["role"] == "meter" and r["station_id"] == d["station_id"]))
        for r in self.reports:
            if r["status"] == "submitting" and recoverable(r):
                r["status"], r["processed_at"] = "unconfirmed", self.now()
                r["message"] = ("The Pi restarted while submitting this report. The case may or may not exist: "
                                "check before filing again.")
        for r in self.reports:
            if r["status"] == "processing" and recoverable(r):
                r["status"], r["claimed_by"] = "pending", None
        return None

    def _device_pending_reports(self, p_limit=5):
        if self.device["role"] != "filer" and self.device["station_id"] is None:
            return []
        rows = sorted((r for r in self.reports if r["status"] == "pending" and self._may_file(r["station_id"])),
                      key=lambda r: r["created_at"])
        return [dict(r) for r in rows[:max(1, min(p_limit if p_limit is not None else 5, 20))]]

    def _device_report_step(self, p_id, p_from, p_to):
        if (p_from, p_to) not in (("pending", "processing"), ("processing", "submitting")):
            raise DBError("status change %s -> %s is not allowed" % (p_from, p_to))
        for r in self.reports:
            if str(r["id"]) != str(p_id) or r["status"] != p_from or not self._may_file(r["station_id"]):
                continue
            if p_from == "processing" and not self._mine(r):
                continue
            r["status"] = p_to
            if p_to == "processing":
                r["claimed_by"] = self.serial
            self.history.append((r["id"], p_to))
            return True
        return False

    def _device_report_finish(self, p_id, p_status, p_message="", p_case_number=None):
        if p_status not in ("completed", "failed", "unconfirmed", "rejected"):
            raise DBError("status %s is not an outcome" % p_status)
        for r in self.reports:
            if (str(r["id"]) == str(p_id) and r["status"] in ("processing", "submitting")
                    and self._may_file(r["station_id"]) and self._mine(r)):
                r["status"], r["processed_at"], r["message"] = p_status, self.now(), (p_message or "")[:300]
                case = (p_case_number or "").strip()[:40]
                r["case_number"] = case if (p_status == "completed" and case) else None
                self.history.append((r["id"], p_status))
                return True
        return False

    def _device_report_context(self, p_id):
        for r in self.reports:
            if str(r["id"]) == str(p_id) and r["status"] in ("processing", "submitting") and r.get("claimed_by") == self.serial:
                sid = r["station_id"]
                done = sum(1 for x in self.reports if x["station_id"] == sid and x["status"] == "completed")
                return {"station_id": sid, "station": self.stations.get(sid), "completed_today": done,
                        "summary": dict(self.context_summary)}
        raise DBError("report %s is not being filed by this Pi" % p_id)

    def _device_completed_count(self, p_since=None):
        sid = self.device["station_id"]
        n = 0
        for r in self.reports:
            if r["station_id"] != sid or r["status"] != "completed":
                continue
            if p_since is None or (r["processed_at"] or 0) >= _to_epoch(p_since):
                n += 1
        return n


def _to_epoch(v):
    if isinstance(v, (int, float)):
        return float(v)
    from datetime import datetime
    return datetime.fromisoformat(str(v).replace("Z", "+00:00")).timestamp()
