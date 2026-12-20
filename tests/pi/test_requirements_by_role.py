"""Each Pi installs only the Python packages its job uses (Nov 16 2026).
A meter needs the microphone and sound-model packages but not Playwright (unless it still files its own 311 reports); the 311 filer needs
Playwright but not numpy, sounddevice, scipy or the sound model. The requirements are split to match (requirements.txt = every Pi,
-meter, -meter-optional, -311) and setup.sh picks the files by ROLE and FILE_311.
This test checks the lists against what the code really imports (so a new import can't be forgotten) and runs setup.sh's own
file-picking logic for each kind of Pi."""
import ast, os, re, subprocess, sys

SRC = "/MHNP/src"
read = lambda name: open(os.path.join(SRC, name), encoding="utf-8").read()
PKG_OF = {"dotenv": "python-dotenv", "ai_edge_litert": "ai-edge-litert"}          # import name -> package name when they differ
ALTERNATIVES = {"tflite_runtime", "tensorflow"}                                    # tried one after another inside try/except in siren_detector.py

def packages(name):
    """{package: version} from one requirements file; every line must be pinned with ==."""
    out = {}
    for line in read(name).splitlines():
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        m = re.fullmatch(r"([A-Za-z0-9_.\-]+)==([0-9][0-9A-Za-z.\-]*)", line)
        assert m, f"{name}: '{line}' is not pinned with =="
        out[m.group(1).lower()] = m.group(2)
    return out

base, meter, optional, f311 = (set(packages(n)) for n in
    ("requirements.txt", "requirements-meter.txt", "requirements-meter-optional.txt", "requirements-311.txt"))
assert base == {"requests", "python-dotenv", "smbus2"}, base
assert meter == {"numpy", "sounddevice"}, meter
assert optional == {"scipy", "ai-edge-litert"}, optional
assert f311 == {"playwright"}, f311
assert not (base & meter) and not (base & f311) and not (meter & f311) and not (optional & (base | meter | f311)), "a package is listed in two files"
print("requirement files: base, meter, optional and 311 hold the expected packages, all pinned")

# --- what the code imports -------------------------------------------------------------------------------------------
LOCAL = {"main", "siren_detector", "denver_311", "local_feed", "pulse"}
def third_party(tree):
    """(always, sometimes): third-party packages imported at the top level of the file / imported inside a try, if or function."""
    always, sometimes = set(), set()
    def mod_of(n):
        mods = [a.name for a in n.names] if isinstance(n, ast.Import) else [n.module or ""]
        return {m.split(".")[0] for m in mods}
    for node in ast.walk(tree):
        if isinstance(node, (ast.Import, ast.ImportFrom)) and not (isinstance(node, ast.ImportFrom) and node.level):
            for m in mod_of(node):
                if m in sys.stdlib_module_names or m in LOCAL or m in ALTERNATIVES or m == "__future__":
                    continue
                (always if node in tree.body else sometimes).add(PKG_OF.get(m, m).lower())
    return always, sometimes

main_always, main_some = third_party(ast.parse(read("main.py")))
siren_always, siren_some = third_party(ast.parse(read("siren_detector.py")))
d311_always, d311_some = third_party(ast.parse(read("denver_311.py")))
assert main_always <= base, f"main.py imports at the top, for every Pi, packages outside requirements.txt: {main_always - base}"
assert not (main_some - base), f"main.py imports (inside a block) a package no list covers: {main_some - base}"
assert siren_always <= meter, f"siren_detector.py imports at the top packages outside requirements-meter.txt: {siren_always - meter}"
assert siren_some <= optional | meter, f"siren_detector.py imports a package no meter list covers: {siren_some - meter - optional}"
assert d311_always <= f311 | base, f"denver_311.py imports at the top packages outside requirements-311.txt: {d311_always - f311 - base}"
assert "playwright" in d311_always, "expected denver_311.py to need playwright"
assert not (main_always | main_some) & (meter | f311), "main.py must not import numpy, sounddevice or playwright itself: the filer and non-filing meters would break"
print("the code's imports are covered by the right lists (the filer needs no microphone packages, a non-filing meter needs no Playwright)")

# --- setup.sh really picks the right files ---------------------------------------------------------------------------
setup = read("setup.sh")
r = subprocess.run(["bash", "-n", os.path.join(SRC, "setup.sh")], capture_output=True, text=True)
assert r.returncode == 0, r.stderr
needs = re.search(r"^needs_browser\(\) \{.*\}$", setup, re.M); assert needs, "needs_browser() not found in setup.sh"
a = setup.index("REQ_FILES=(requirements.txt)"); b = setup.index("CORE_PIP_ARGS=(); HAVE_REQS=1")
picker = setup[a:b]
def files_for(role, file_311):
    script = f'env_get() {{ [ "$1" = FILE_311 ] && printf %s "{file_311}"; true; }}\nROLE={role}\n{needs.group(0)}\n{picker}\nprintf "%s\\n" "${{REQ_FILES[@]}}"\n'
    r = subprocess.run(["bash", "-c", script], capture_output=True, text=True); assert r.returncode == 0, r.stderr
    return r.stdout.split()
cases = {
    ("filer", ""):  ["requirements.txt", "requirements-311.txt"],
    ("meter", "0"): ["requirements.txt", "requirements-meter.txt"],                       # a Pi Zero / new meter: measures only
    ("meter", ""):  ["requirements.txt", "requirements-meter.txt", "requirements-311.txt"],  # an older meter that still files its own reports
    ("meter", "1"): ["requirements.txt", "requirements-meter.txt", "requirements-311.txt"],
}
for (role, f311_value), want in cases.items():
    got = files_for(role, f311_value)
    assert got == want, f"ROLE={role} FILE_311='{f311_value}': installs {got}, expected {want}"
print("setup.sh: filer = base + 311; meter FILE_311=0 = base + meter; a meter that files = base + meter + 311")

# the browser step and the package check follow the same rule; the optional list is only for meters
assert re.search(r"^if needs_browser; then\n    vpy -m playwright install chromium", setup, re.M), "the Chromium step should use needs_browser"
assert 'if [ "$ROLE" != "filer" ]; then\n    if [ -f "$TARGET_DIR/requirements-meter-optional.txt" ]' in setup, "optional packages should be meter-only"
assert 'list="$list numpy:numpy sounddevice:sounddevice scipy:scipy ai_edge_litert.interpreter:ai-edge-litert"' in setup
assert 'if needs_browser; then list="$list playwright:playwright"; fi' in setup
print("setup.sh: browser, optional packages and the package check follow the same role rule")
