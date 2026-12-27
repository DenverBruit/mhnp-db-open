"""How much of an average vehicle's sound is tires and how much is engine and exhaust, in dBA and in dBC.

Prints the figures behind the "A typical car can't explain these rumbles" card on milehighnoiseproject.org. README.md here explains the method and
its limits. Needs only Python 3:

    python tires_vs_engine.py

Source: the European Union's official traffic noise model (CNOSSOS-EU), Delegated Directive (EU) 2021/1226, table F-1.
https://eur-lex.europa.eu/legal-content/EN/TXT/HTML/?uri=CELEX:32021L1226
The directive publishes the levels by pitch. The dBC, the shares and the gaps are this project's arithmetic, not official figures.
"""
from math import log10, sqrt

BANDS_HZ = [63, 125, 250, 500, 1000, 2000, 4000, 8000]      # octave bands
REFERENCE_KMH = 70
KMH_PER_MPH = 1.609344

# Table F-1: tires (rolling noise) A and B, then engine and exhaust (propulsion noise) A and B, for each band above.
TABLE_F1 = {
    "Car": (1, [83.1, 89.2, 87.7, 93.1, 100.1, 96.7, 86.8, 76.2], [30.0, 41.5, 38.9, 25.7, 32.5, 37.2, 39.0, 40.0],
            [97.9, 92.5, 90.7, 87.2, 84.7, 88.0, 84.4, 77.1], [-1.3, 7.2, 7.7, 8.0, 8.0, 8.0, 8.0, 8.0]),
    "Medium truck or bus": (2, [88.7, 93.2, 95.7, 100.9, 101.7, 95.1, 87.8, 83.6], [30.0, 35.8, 32.6, 23.8, 30.1, 36.2, 38.3, 40.1],
            [105.5, 100.2, 100.5, 98.7, 101.0, 97.8, 91.2, 85.0], [-1.9, 4.7, 6.4, 6.5, 6.5, 6.5, 6.5, 6.5]),
    "Heavy truck": (3, [91.7, 96.2, 98.2, 104.9, 105.1, 98.5, 91.1, 85.6], [30.0, 33.5, 31.3, 25.4, 31.8, 37.1, 38.6, 40.6],
            [108.8, 104.2, 103.5, 102.9, 102.6, 98.5, 93.8, 87.5], [0.0, 3.0, 4.6, 5.0, 5.0, 5.0, 5.0, 5.0]),
    # The model gives two-wheelers no tire part: its rolling coefficients are all 0 and it counts engine sound only.
    "Motorcycle": ("4b", None, None,
            [99.9, 101.9, 96.7, 94.4, 95.2, 94.7, 92.1, 88.6], [3.2, 5.9, 11.9, 11.6, 11.5, 12.6, 11.1, 12.0]),
}

# dBC at 50 ft when the dBA is loudest. The two cars are the federal averages worked out in ../federal-bass-gap (30 mph, average
# pavement); the rumble is our own typical one there (the middle of 235).
CAR_STEADY_DBC, CAR_FULL_THROTTLE_DBC, OUR_RUMBLE_DBC = 70.17, 75.54, 86.5


def a_weight(f):
    """The A-weighting adjustment at f Hz, in dB (IEC 61672-1)."""
    r = 12194**2 * f**4 / ((f**2 + 20.6**2) * sqrt((f**2 + 107.7**2) * (f**2 + 737.9**2)) * (f**2 + 12194**2))
    return 20 * log10(r) + 2.00


def c_weight(f):
    """The C-weighting adjustment at f Hz, in dB (IEC 61672-1)."""
    return 20 * log10(12194**2 * f**2 / ((f**2 + 20.6**2) * (f**2 + 12194**2))) + 0.06


def energy(bands, weight):
    """The bands' sound energy after a weighting, added up."""
    return sum(10 ** ((x + weight(f)) / 10) for f, x in zip(BANDS_HZ, bands))


def split(vehicle, mph):
    """At a steady speed: the tires' share of the dBA and of the dBC (0 to 1), and the bass gap (dBC minus dBA) of the whole vehicle."""
    _, ar, br, ap, bp = TABLE_F1[vehicle]
    v = mph * KMH_PER_MPH
    engine = [a + b * (v - REFERENCE_KMH) / REFERENCE_KMH for a, b in zip(ap, bp)]
    tires = [a + b * log10(v / REFERENCE_KMH) for a, b in zip(ar, br)] if ar else None
    share, total = {}, {}
    for name, weight in (("dBA", a_weight), ("dBC", c_weight)):
        t = energy(tires, weight) if tires else 0.0
        total[name] = t + energy(engine, weight)
        share[name] = t / total[name]
    return share["dBA"], share["dBC"], 10 * log10(total["dBC"] / total["dBA"])


def rumble_vs_car():
    """How our typical rumble compares with the average car: energy ratios in dBC, and the share the car's tires could account for."""
    times = lambda low: 10 ** ((OUR_RUMBLE_DBC - low) / 10)
    return times(CAR_STEADY_DBC), times(CAR_FULL_THROTTLE_DBC), split("Car", 30)[1] / times(CAR_STEADY_DBC)


if __name__ == "__main__":
    print(f"{'Average vehicle':22s}{'speed':>8s}{'tires, dBA':>12s}{'tires, dBC':>12s}{'gap':>7s}")
    for vehicle in TABLE_F1:
        for mph in (20, 30, 45):
            a, c, gap = split(vehicle, mph)
            print(f"{vehicle:22s}{mph:4d} mph{a:12.0%}{c:12.0%}{gap:7.1f}")
    steady, full, tires = rumble_vs_car()
    print(f"\nOur typical rumble has {steady:.0f} times the dBC energy of the average car at a steady 30 mph, and {full:.0f} times at full throttle")
    print(f"The average car's tires would be {tires:.1%} of it")
