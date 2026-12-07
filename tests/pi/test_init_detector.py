import sys, types, os, tempfile, pathlib, logging
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("def make_result")[0])      # loads main with the same stubs
class Old:                       # the siren_detector.py from before capture existed: no capture_features argument
    made = []
    def __init__(self, model_path="yamnet.tflite"): Old.made.append(("old", model_path)); self.model_loaded = True
class New:
    made = []
    def __init__(self, model_path="yamnet.tflite", capture_features=None): New.made.append((model_path, capture_features)); self.model_loaded = True; self.capture_features = bool(capture_features)
class Broken:
    def __init__(self, model_path="yamnet.tflite", capture_features=None): raise RuntimeError("model file is corrupt")
class NoModel:
    def __init__(self, model_path="yamnet.tflite", capture_features=None): self.model_loaded = False
records = []
class H(logging.Handler):
    def emit(self, r): records.append((r.levelname, r.getMessage()))
main.log.addHandler(H())
def init_with(cls, capture):
    mod = types.ModuleType("siren_detector"); mod.SirenDetector = cls; saved = sys.modules.get("siren_detector"); sys.modules["siren_detector"] = mod
    main.AUDIO_CAPTURE = capture; main.siren_detector = None; records.clear()
    try: main.init_siren_detector()
    finally: sys.modules["siren_detector"] = saved
    return main.siren_detector
# capture OFF (the default): an OLD siren_detector.py must keep working, which is the case the first version broke
Old.made.clear(); d = init_with(Old, False); assert isinstance(d, Old) and Old.made == [("old", str(main.BASE_DIR / "yamnet.tflite"))], "an old detector is built with no new arguments"
assert not any(l == "ERROR" for l, _ in records) and not any("AUDIO_CAPTURE" in m for _, m in records)
print("capture off + OLD siren_detector.py: the classifier starts normally (before the fix this was 'Siren detector failed to initialise' and 'audio: n/a' on every event)")
New.made.clear(); d = init_with(New, False); assert isinstance(d, New) and New.made == [(str(main.BASE_DIR / "yamnet.tflite"), None)] and d.capture_features is False
print("capture off + new siren_detector.py: starts, capture off")
# capture ON with the new file: capture on, and the log says so
New.made.clear(); d = init_with(New, True); assert d.capture_features is True and New.made[0][1] is True and any("AUDIO_CAPTURE is ON" in m for _, m in records)
# capture ON with an OLD file: classification continues, capture is off, and the log explains exactly what to do
Old.made.clear(); d = init_with(Old, True); assert isinstance(d, Old) and d is not None
msgs = [m for l, m in records if l == "WARNING"]; assert any("older version without capture support" in m and "Copy the new siren_detector.py" in m for m in msgs) and not any("AUDIO_CAPTURE is ON" in m for m in msgs), msgs
print("capture ON + OLD siren_detector.py: the classifier still starts; the log says to copy the new file and that capture is off")
# real failures still show up as failures
d = init_with(Broken, True); assert d is None and any(l == "ERROR" and "failed to initialise" in m for l, m in records); d = init_with(Broken, False); assert d is None
d = init_with(NoModel, False); assert d is not None and any("YAMNet model not loaded" in m for _, m in records)
print("a real error (corrupt model) still reports 'failed to initialise'; a missing model still warns 'YAMNet model not loaded'")
main.AUDIO_CAPTURE = False; main.siren_detector = None
print("ALL INIT CHECKS OK")
