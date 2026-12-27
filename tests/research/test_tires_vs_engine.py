"""The tire and engine shares (research/tires-vs-engine): the script still gives the numbers its README and the website state."""
import importlib.util, pathlib, sys

src = pathlib.Path("/MHNP/src")


def load(folder, name):
    spec = importlib.util.spec_from_file_location(name, src / folder / f"{name}.py")
    module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
    return module


tve, fbg = load("tires-vs-engine", "tires_vs_engine"), load("federal-bass-gap", "federal_bass_gap")
readme = (src / "tires-vs-engine" / "README.md").read_text(encoding="utf-8")
flat = " ".join(readme.split())

for f in tve.BANDS_HZ:
    assert abs(tve.a_weight(f) - fbg.a_weight(f)) < 1e-9 and abs(tve.c_weight(f) - fbg.c_weight(f)) < 1e-9, "same weightings in both scripts"
for vehicle, (_, ar, br, ap, bp) in tve.TABLE_F1.items():
    assert all(len(x) == 8 for x in (ar, br, ap, bp) if x), vehicle

a, c, _ = tve.split("Car", 30)
assert (round(100 * a), round(100 * c)) == (82, 40), ("the website's chart", a, c)
assert f"| Share of the dBA | {a:.0%} | {1 - a:.0%} |" in readme and f"| Share of the dBC | {c:.0%} | {1 - c:.0%} |" in readme
for vehicle in tve.TABLE_F1:
    gaps = [tve.split(vehicle, mph)[2] for mph in (20, 30, 45)]
    assert f"| {vehicle} | " + " | ".join(f"{g:.1f}" for g in gaps) + " |" in readme, (vehicle, gaps)
assert f"Tires are {tve.split('Heavy truck', 30)[0]:.0%} of a heavy truck's dBA at 30 mph" in flat

# the federal split of the same car: the part of equation 42 that grows with speed is the tires
share = []
for throttle in ("Cruise", "Full"):
    A, B, C = fbg.CONSTANTS["Au", throttle, "Avg"][:3]
    tires, engine = 30 ** (A / 10) * 10 ** (B / 10), 10 ** (C / 10)
    share.append(tires / (tires + engine))
assert f"tires are {share[0]:.0%} of an average car's dBA at a steady 30 mph and {share[1]:.0%} at full throttle" in flat, share

# the rumble comparison: its car levels are the federal script's, and the README states the results
steady, full = (fbg.average_vehicle("Au", t, "Avg", 30)[1] for t in ("Cruise", "Full"))
assert abs(steady - tve.CAR_STEADY_DBC) < 0.01 and abs(full - tve.CAR_FULL_THROTTLE_DBC) < 0.01, (steady, full)
x_steady, x_full, tire_part = tve.rumble_vs_car()
assert (round(x_steady), round(x_full), round(x_steady / x_full), round(100 * tire_part)) == (43, 12, 3, 1), (x_steady, x_full, tire_part)
assert f"| Average car, steady | {steady:.1f} | 1 |" in readme and f"| Average car, full throttle | {full:.1f} | 3 times |" in readme
assert f"| Typical rumble we count | {tve.OUR_RUMBLE_DBC} | 43 times |" in readme
print("ok")
