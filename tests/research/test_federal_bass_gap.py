"""The bass-gap comparison (research/federal-bass-gap): the script still gives the numbers its README and the website state."""
import importlib.util, pathlib, re

here = pathlib.Path("/MHNP/src/federal-bass-gap")
spec = importlib.util.spec_from_file_location("fbg", here / "federal_bass_gap.py")
fbg = importlib.util.module_from_spec(spec); spec.loader.exec_module(fbg)
readme = (here / "README.md").read_text(encoding="utf-8")

assert len(fbg.CONSTANTS) == 34 and all(len(k) == 17 for k in fbg.CONSTANTS.values()), "Table 15: 34 rows of 17 constants"
assert abs(fbg.a_weight(1000)) < 0.01 and abs(fbg.c_weight(1000)) < 0.01, "both weightings are 0 at 1 kHz"
assert abs(fbg.a_weight(100) + 19.1) < 0.1 and abs(fbg.c_weight(50) + 1.3) < 0.1, "and match the published tables in the bass"

table = fbg.site_table()
assert [(round(a), round(c), round(g)) for _, a, c, g in table] == \
    [(63, 70, 7), (71, 78, 7), (74, 80, 6), (73, 81, 8), (77, 84, 7), (81, 87, 7)], f"the website's table: {table}"
for name, a, c, g in table:
    assert f"| {name} | {a:.1f} | {c:.1f} | {g:.1f} |" in readme, f"README row: {name}"

assert f"the largest average gap is {fbg.largest_gap()[0]:.1f} dB" in readme.replace("\n", " ")
assert f"it takes {fbg.bass_error_needed():.1f} dB before any average reaches a gap of 15" in readme.replace("\n", " ")
narrow, one = fbg.bass_error_needed(63, 125), min(fbg.bass_error_needed(f, f) for f in fbg.BANDS_HZ if f <= 160)
assert f"{narrow:.1f} dB across 63 to 125 Hz, or at least {one:.1f} dB in any single band" in readme.replace("\n", " "), (narrow, one)
miss = {avg: max(abs(fbg.model_bands(fbg.CONSTANTS[k], m)[1]) for k, m in fbg.every_case() if not avg or k[2] in ("Avg", "All"))
        for avg in (True, False)}
assert re.search(rf"up to {miss[True]:.2f} dB on average pavement and {miss[False]:.2f} dB", readme), miss
print("ok")
