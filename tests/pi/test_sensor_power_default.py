"""setup.sh gives a Pi Zero the sensor power switch (Nov 24 2026).
On a Pi Zero build the sensor's 3.3 V is wired to GPIO 17 (pin 11), so setup writes SENSOR_POWER_GPIO="17" to .env and the monitor
can switch a stuck sensor off and on by itself (meter-01, a Pi 4 with the sensor on the 3.3 V pin, read zeros for two hours on
Nov 24 2026 until it was unplugged). This runs setup.sh's own picker for each case, checks a GPIO already in .env (even an empty one)
is kept, that the fan never takes the sensor's pin, and that check_meter.sh reports the switch."""
import os, re, subprocess, tempfile

SRC = "/MHNP/src"
read = lambda name: open(os.path.join(SRC, name), encoding="utf-8").read()
setup = read("setup.sh")
r = subprocess.run(["bash", "-n", os.path.join(SRC, "setup.sh")], capture_output=True, text=True)
assert r.returncode == 0, r.stderr

helpers = setup[setup.index("set_env() {"):setup.index("\n}\n", setup.index("env_get() {")) + 3]
a = setup.index('PI_MODEL_FILE="${PI_MODEL_FILE:-')
b = setup.index("esac\n", a) + len("esac\n")
picker = setup[a:b]

def run(model, role="meter", env_lines=None, given=None):
    """(exit code, .env text, output) after the picker runs on a Pi of this model."""
    with tempfile.TemporaryDirectory() as d:
        env_file, model_file = os.path.join(d, ".env"), os.path.join(d, "model")
        open(model_file, "w").write(model + "\0")
        open(env_file, "w").write("".join(l + "\n" for l in (env_lines or [])))
        pre = f"unset SENSOR_POWER_GPIO\nexport SENSOR_POWER_GPIO={given}\n" if given is not None else "unset SENSOR_POWER_GPIO\n"
        script = f'set -euo pipefail\nENV_FILE="{env_file}"\nPI_MODEL_FILE="{model_file}"\nROLE={role}\n{pre}{helpers}\n{picker}'
        r = subprocess.run(["bash", "-c", script], capture_output=True, text=True)
        return r.returncode, open(env_file).read(), r.stdout + r.stderr

ZERO, PI4 = "Raspberry Pi Zero 2 W Rev 1.0", "Raspberry Pi 4 Model B Rev 1.5"

code, env, out = run(ZERO)
assert code == 0 and 'SENSOR_POWER_GPIO="17"' in env and "GPIO 17" in out, (code, env, out)
code, env, _ = run(PI4)
assert code == 0 and "SENSOR_POWER_GPIO" not in env, env                       # a Pi 4 (meter-01) is left alone
code, env, _ = run(ZERO, role="filer")
assert code == 0 and "SENSOR_POWER_GPIO" not in env, env                       # the 311 filer has no sensor
print("a Pi Zero meter gets SENSOR_POWER_GPIO=17; a Pi 4 and the 311 filer get nothing")

code, env, _ = run(ZERO, env_lines=['SENSOR_POWER_GPIO="27"'])
assert code == 0 and 'SENSOR_POWER_GPIO="27"' in env and '"17"' not in env, env
code, env, _ = run(ZERO, env_lines=['SENSOR_POWER_GPIO=""'])
assert code == 0 and env.count("SENSOR_POWER_GPIO") == 1 and '"17"' not in env, env   # "no switch" survives a re-run
code, env, _ = run(PI4, given="27")
assert code == 0 and 'SENSOR_POWER_GPIO="27"' in env, env
code, env, _ = run(ZERO, given="")
assert code == 0 and 'SENSOR_POWER_GPIO=""' in env, env
code, env, out = run(ZERO, given="pin11")
assert code != 0 and "must be a GPIO number" in out, (code, out)
print("a choice in .env is kept on re-runs (an empty one too); one given on the command line wins; a non-number is refused")

# main.py reads an empty value as "no switch"
assert re.search(r'SENSOR_POWER_GPIO = int\(os\.getenv\("SENSOR_POWER_GPIO"\)\) if os\.getenv\("SENSOR_POWER_GPIO", ""\)\.strip\(\) else None',
                 read("main.py")), "main.py must treat an empty SENSOR_POWER_GPIO as unset"
# pinctrl is installed only for a real pin number, not for SENSOR_POWER_GPIO=""
assert """grep -q '^SENSOR_POWER_GPIO="\\?[0-9]' "$ENV_FILE\"""" in setup, "the pinctrl install should look for a number"
# the fan never takes the sensor's pin
fan = setup[setup.index('if [ "${SKIP_FAN:-0}" = "1" ]; then'):]
assert re.search(r'elif \[ "\$\(env_get SENSOR_POWER_GPIO\)" = "\$FAN_GPIO" \]; then\s+echo "  Skipped', fan), "fan setup must skip a GPIO that powers the sensor"
assert setup.index("SENSOR_POWER=\"$(sensor_power_gpio)\"") < setup.index('if [ "${SKIP_FAN:-0}" = "1" ]; then'), "the switch must be chosen before the fan"
print("main.py, the pinctrl install and the fan all respect the switch")

chk = read("check_meter.sh")
assert subprocess.run(["bash", "-n", os.path.join(SRC, "check_meter.sh")]).returncode == 0
for needle in ("sensor power switch on GPIO", "did not fully lose power", "Power cycle confirmed", "no sensor power switch"):
    assert needle in chk, needle
assert "did not fully lose power" in read("main.py") and "Power cycle confirmed" in read("main.py"), "check_meter.sh greps for log lines main.py no longer writes"
print("check_meter.sh reports the switch and whether a power cycle really reset the sensor")
