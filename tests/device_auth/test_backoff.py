import os, sys, logging
S=os.environ["S"]; sys.path[:0]=[S+"/stubs","/MHNP/src"]
os.environ.update(SUPABASE_URL="", SUPABASE_KEY="", DEVICE_TOKEN="")
import main
clock = [0.0]; waits = []; opens = []
class FakeTime:
    def __getattr__(self, n): return getattr(__import__("time"), n)
    def monotonic(self): return clock[0]
    def sleep(self, s):
        if s >= 1: waits.append(round(s))
        clock[0] += s
main.time = FakeTime()
PLAN = {"fail_until_open": 4}   # sensor gives garbage until its 4th open, then good readings
class FakeSensor:
    def __init__(self, *a): self.open_ = False
    @property
    def is_open(self): return self.open_
    def open(self):
        opens.append(clock[0]); self.open_ = True
    def close(self): self.open_ = False
    def read_fast(self):
        if len(opens) >= 30: raise SystemExit   # stop the test
        return (62.0, 75.0) if len(opens) >= PLAN["fail_until_open"] else None
main.SoundSensor = FakeSensor
main.gate_step_calls = 0
class Gate:
    def step(self, *a, **k):
        main.gate_step_calls += 1
        if main.gate_step_calls >= 5: raise SystemExit
        return [], False
main.make_event_gate = lambda: Gate()
msgs = []
class H(logging.Handler):
    def emit(self, r): msgs.append(r.getMessage())
main.log.addHandler(H())
try: main.sensor_loop()
except SystemExit: pass
print("waits before reconnects:", waits)
print("seconds between opens:", [round(b - a) for a, b in zip(opens, opens[1:])])
print([m for m in msgs if "reconnect" in m or "recovered" in m])
assert waits == [5, 10, 10], waits
assert any("recovered after 3" in m for m in msgs)
assert [main.sensor_retry_wait(n) for n in range(1, 8)] == [5, 10, 10, 10, 10, 10, 10]
# A sensor that stays missing for hours (a Zero with only the microphone) keeps counting reconnects. Past ~1,024 the wait
# used to overflow (2 ** n no longer fits a float), killing the sensor thread: mhnp-03, Nov 8 2026, every ~3 hours.
assert [main.sensor_retry_wait(n) for n in (1024, 1025, 5000, 10 ** 6)] == [10, 10, 10, 10]
print("PASS")
