"""What the average vehicle measures in dBC, worked out from the federal Traffic Noise Model (TNM 3.2).

Prints the vehicle rows of the bass-gap table on milehighnoiseproject.org, plus the checks behind it. README.md here explains
the method and its limits. Needs only Python 3:

    python federal_bass_gap.py

Source: FHWA Traffic Noise Model 3.2 Technical Manual (FHWA-HEP-24-015), equations 42 and 43 (page 64) and Table 15 (page 66).
https://rosap.ntl.bts.gov/view/dot/73526/dot_73526_DS1.pdf
FHWA publishes the constants and the dBA. The dBC and the gap are this project's arithmetic, not federal figures.
"""
from math import log10, sqrt

# Table 15, every row, as printed. Vehicle (Au = car, pickup or SUV; MT = medium truck; HT = heavy truck; MC = motorcycle),
# throttle, pavement (Avg = average of DGAC and PCC; DGAC = dense asphalt; OGAC = open asphalt; PCC = concrete; All = every
# pavement), then the 17 constants: A B C D1 D2 E1 E2 F1 F2 G1 G2 H1 H2 I1 I2 J1 J2.
TABLE_15 = """
Au Full Avg 41.740807 1.148546 67 -7516.580054 -9.7623 16460.1 11.65932 -14823.9 -1.233347 7009.474786 -4.327918 -1835.189815 2.579086 252.418543 -0.573822 -14.268316 0.045682
Au Cruise Avg 41.740807 1.148546 50.128316 -7516.580054 -9.7623 16460.1 11.65932 -14823.9 -1.233347 7009.474786 -4.327918 -1835.189815 2.579086 252.418543 -0.573822 -14.268316 0.045682
Au Full DGAC 41.740807 0.494698 67 -7313.985627 -19.697019 16009.5 34.363901 -14414.4 -22.462943 6814.317463 6.093141 -1783.723974 -0.252834 245.299562 -0.170266 -13.86487 0.022131
Au Cruise DGAC 41.740807 0.494698 50.128316 -7313.985627 -19.697019 16009.5 34.363901 -14414.4 -22.462943 6814.317463 6.093141 -1783.723974 -0.252834 245.299562 -0.170266 -13.86487 0.022131
Au Full OGAC 41.740807 -1.065026 67 -9549.987851 -146.173482 21064 340.622686 -19060.8 -324.802942 9032.990872 161.886578 -2363.810485 -44.454426 324.077238 6.378783 -18.21167 -0.373971
Au Cruise OGAC 41.740807 -1.065026 50.128316 -9549.987851 -146.173482 21064 340.622686 -19060.8 -324.802942 9032.990872 161.886578 -2363.810485 -44.454426 324.077238 6.378783 -18.21167 -0.373971
Au Full PCC 41.740807 3.520004 67 -2027.8376 -70.674562 3728.329033 155.109567 -2768.001364 -138.780925 1030.541403 64.525774 -195.32456 -16.430316 16.418899 2.17435 -0.339616 -0.117021
Au Cruise PCC 41.740807 3.520004 50.128316 -2027.8376 -70.674562 3728.329033 155.109567 -2768.001364 -138.780925 1030.541403 64.525774 -195.32456 -16.430316 16.418899 2.17435 -0.339616 -0.117021
MT Full Avg 33.918713 20.591046 74 -8997.974274 96.301703 19015.4 -196.241744 -16587 162.56952 7627.874332 -70.394575 -1950.412341 16.876826 263.093464 -2.132793 -14.645109 0.111404
MT Cruise Avg 33.918713 20.591046 68.002978 -1238.353632 -68.218944 2532.436947 151.781493 -2124.165806 -140.388413 919.784302 68.545463 -215.745405 -18.551234 25.909788 2.634001 -1.244253 -0.153272
MT Full DGAC 33.918713 19.903775 74 -8997.974274 96.301703 19015.4 -196.241744 -16587 162.56952 7627.874332 -70.394575 -1950.412341 16.876826 263.093464 -2.132793 -14.645109 0.111404
MT Cruise DGAC 33.918713 19.903775 68.002978 -230.440015 -82.783198 172.725033 186.80143 131.655819 -174.718246 -207.664798 86.12481 95.139145 -23.513441 -18.96669 3.366475 1.407549 -0.197472
MT Full OGAC 33.918713 19.345214 74 -8997.974274 96.301703 19015.4 -196.241744 -16587 162.56952 7627.874332 -70.394575 -1950.412341 16.876826 263.093464 -2.132793 -14.645109 0.111404
MT Cruise OGAC 33.918713 19.345214 68.002978 -234.711357 -103.147894 162.036132 244.033651 133.970948 -237.867685 -196.613672 121.527971 87.517298 -34.222359 -17.12562 5.031804 1.253128 -0.301914
MT Full PCC 33.918713 22.141611 74 -8997.974274 96.301703 19015.4 -196.241744 -16587 162.56952 7627.874332 -70.394575 -1950.412341 16.876826 263.093464 -2.132793 -14.645109 0.111404
MT Cruise PCC 33.918713 22.141611 68.002978 -139.27717 -132.207111 97.357937 296.574807 65.350117 -273.981431 -104.555273 132.85439 47.637332 -35.600554 -9.424641 4.997542 0.689877 -0.287335
HT Full Avg 35.87985 21.019665 80 -6864.586846 -94.379848 14368.7 226.701375 -12459.2 -220.015419 5710.525999 110.518825 -1458.340416 -30.365892 196.811136 4.33716 -10.977676 -0.252197
HT Cruise Avg 35.87985 21.019665 74.298135 1468.440649 -235.319117 -3852.393214 537.981518 3886.430673 -502.160068 -1986.858782 244.714955 549.002247 -65.686556 -78.239429 9.217734 4.509121 -0.529106
HT Full DGAC 35.87985 20.358498 80 -6864.586846 -94.379848 14368.7 226.701375 -12459.2 -220.015419 5710.525999 110.518825 -1458.340416 -30.365892 196.811136 4.337165 -10.977676 -0.252197
HT Cruise DGAC 35.87985 20.358498 74.298135 -290.277032 -196.828915 156.854882 450.144699 151.082001 -420.250062 -168.033708 204.806845 60.772941 -54.968445 -9.681901 7.711617 0.570105 -0.442469
HT Full OGAC 35.87985 19.107151 80 -6864.586846 -94.379848 14368.7 226.701375 -12459.2 -220.015419 5710.525999 110.518825 -1458.340416 -30.365892 196.811136 4.337165 -10.977676 -0.252197
HT Cruise OGAC 35.87985 19.107151 74.298135 -258.941348 -255.205946 135.514216 587.489921 132.973712 -552.824216 -151.366531 272.102657 57.66924 -73.912732 -9.928293 10.514055 0.649271 -0.612569
HT Full PCC 35.87985 21.822818 80 -6864.586846 -94.379848 14368.7 226.701375 -12459.2 -220.015419 5710.525999 110.518825 -1458.340416 -30.365892 196.811136 4.337165 -10.977676 -0.252197
HT Cruise PCC 35.87985 21.822818 74.298135 87.378338 -224.132311 -497.410428 509.705253 579.584033 -473.326603 -298.5689960 229.5809 78.021585 -61.374037 -10.058424 8.58403 0.498685 -0.49149
Bus Full Avg 23.47953 38.006238 74 4621.365424 -123.140566 -11601.5 284.796174 11535.3 -267.623062 -5896.461017 130.822488 1645.797051 -35.139019 -238.929963 4.927783 14.139828 -0.2825557
Bus Cruise Avg 23.47953 38.006238 68.002978 4621.365424 -123.140566 -11601.5 284.796174 11535.3 -267.623062 -5896.461017 130.822488 1645.797051 -35.139019 -238.929963 4.927783 14.139828 -0.2825557
Bus Full DGAC 23.47953 37.318967 74 4621.365424 -123.140566 -11601.5 284.796174 11535.3 -267.623062 -5896.461017 130.822488 1645.797051 -35.139019 -238.929963 4.927783 14.139828 -0.2825557
Bus Cruise DGAC 23.47953 37.318967 68.002978 4621.365424 -123.140566 -11601.5 284.796174 11535.3 -267.623062 -5896.461017 130.822488 1645.797051 -35.139019 -238.929963 4.927783 14.139828 -0.2825557
Bus Full OGAC 23.47953 36.760406 74 4621.365424 -123.140566 -11601.5 284.796174 11535.3 -267.623062 -5896.461017 130.822488 1645.797051 -35.139019 -238.929963 4.927783 14.139828 -0.2825557
Bus Cruise OGAC 23.47953 36.760406 68.002978 4621.365424 -123.140566 -11601.5 284.796174 11535.3 -267.623062 -5896.461017 130.822488 1645.797051 -35.139019 -238.929963 4.927783 14.139828 -0.2825557
Bus Full PCC 23.47953 39.556803 74 4621.365424 -123.140566 -11601.5 284.796174 11535.3 -267.623062 -5896.461017 130.822488 1645.797051 -35.139019 -238.929963 4.927783 14.139828 -0.2825557
Bus Cruise PCC 23.47953 39.556803 68.002978 4621.365424 -123.140566 -11601.5 284.796174 11535.3 -267.623062 -5896.461017 130.822488 1645.797051 -35.139019 -238.929963 4.927783 14.139828 -0.2825557
MC Full All 41.022542 10.013879 67 7546.65902 -8.870177 -17396 7.899209 16181.8 2.526152 -7828.632535 -5.314462 2085.468458 2.344913 -290.816544 -0.435913 16.614043 0.03005
MC Cruise All 41.022542 10.013879 56.086099 7546.65902 -8.870177 -17396 7.899209 16181.8 2.526152 -7828.632535 -5.314462 2085.468458 2.344913 -290.816544 -0.435913 16.614043 0.03005
"""
CONSTANTS = {tuple(r.split()[:3]): [float(x) for x in r.split()[3:]] for r in TABLE_15.strip().splitlines()}

# Third-octave bands, 50 Hz to 10 kHz: the range of the federal spectra.
BANDS_HZ = [50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600, 2000, 2500, 3150, 4000, 5000, 6300,
            8000, 10000]
SPEEDS_MPH = (30, 35, 40)      # city speeds, for the "largest average gap" and the bass test
SHOWN = [("Car, pickup or SUV", "Au", "Cruise"), ("Motorcycle", "MC", "Cruise"), ("Bus", "Bus", "Cruise"),
         ("Medium truck", "MT", "Cruise"), ("Heavy truck", "HT", "Cruise"), ("Heavy truck, full throttle", "HT", "Full")]


def a_weight(f):
    """The A-weighting adjustment at f Hz, in dB (IEC 61672-1)."""
    r = 12194**2 * f**4 / ((f**2 + 20.6**2) * sqrt((f**2 + 107.7**2) * (f**2 + 737.9**2)) * (f**2 + 12194**2))
    return 20 * log10(r) + 2.00


def c_weight(f):
    """The C-weighting adjustment at f Hz, in dB (IEC 61672-1)."""
    return 20 * log10(12194**2 * f**2 / ((f**2 + 20.6**2) * (f**2 + 12194**2))) + 0.06


def add_up(levels):
    """Add sound levels in dB by energy."""
    return 10 * log10(sum(10 ** (x / 10) for x in levels))


def model_dba(k, mph):
    """Equation 42: the average loudest dBA of a passing vehicle, 50 ft from the lane."""
    a, b, c = k[:3]
    return 10 * log10(mph ** (a / 10) * 10 ** (b / 10) + 10 ** (c / 10))


def model_bands(k, mph):
    """Equation 43: the same moment by pitch. The levels are A-weighted. Also returns how far they miss the model's own dBA."""
    dba = model_dba(k, mph)
    raw = [dba + sum((k[3 + 2 * i] + k[4 + 2 * i] * mph) * log10(f) ** i for i in range(7)) for f in BANDS_HZ]
    miss = add_up(raw) - dba
    return [x - miss for x in raw], miss       # scaled so the bands add up to the model's dBA exactly


def dba_dbc(bands_a):
    """A-weighted bands -> (dBA, dBC): take the A adjustment off each band, put the C adjustment on, add them up."""
    return add_up(bands_a), add_up(x - a_weight(f) + c_weight(f) for f, x in zip(BANDS_HZ, bands_a))


def average_vehicle(vehicle, throttle, pavement, mph):
    """(dBA, dBC, bass gap) of the average vehicle."""
    a, c = dba_dbc(model_bands(CONSTANTS[vehicle, throttle, pavement], mph)[0])
    return a, c, c - a


def site_table(mph=30):
    return [(name, *average_vehicle(v, t, "All" if v == "MC" else "Avg", mph)) for name, v, t in SHOWN]


def every_case():
    return [(key, mph) for key in CONSTANTS for mph in SPEEDS_MPH]


def largest_gap(extra_bass=0.0, low=50, high=160):
    """The largest average gap of any vehicle, throttle, pavement and city speed, with low to high Hz raised by extra_bass dB."""
    return max((gap_with(key, mph, extra_bass, low, high), key, mph) for key, mph in every_case())


def gap_with(key, mph, extra_bass, low=50, high=160):
    bands = [x + (extra_bass if low <= f <= high else 0) for f, x in zip(BANDS_HZ, model_bands(CONSTANTS[key], mph)[0])]
    a, c = dba_dbc(bands)
    return c - a


def bass_error_needed(low=50, high=160, target=15.0):
    """How many dB too low the model's bass (low to high Hz) would have to be for some average vehicle to reach the target gap.
    Infinity if even 40 dB isn't enough: at 160 Hz alone, dBA turns the sound down by less than 15 dB, so no error there can do it."""
    tenths = 0
    while largest_gap(tenths / 10, low, high)[0] < target:
        tenths += 1
        if tenths > 400:
            return float("inf")
    return tenths / 10


if __name__ == "__main__":
    print("Average vehicle, 30 mph, 50 ft, average pavement")
    print(f"{'':28s}{'dBA':>7s}{'dBC':>7s}{'gap':>7s}")
    for name, a, c, gap in site_table():
        print(f"{name:28s}{a:7.1f}{c:7.1f}{gap:7.1f}")
    gap, key, mph = largest_gap()
    print(f"\nLargest average gap, every vehicle, throttle and pavement at 30 to 40 mph: {gap:.1f} dB ({' '.join(key)}, {mph} mph)")
    for label, keep in (("average pavement and motorcycles", ("Avg", "All")), ("every pavement", None)):
        worst = max(abs(model_bands(CONSTANTS[k], m)[1]) for k, m in every_case() if keep is None or k[2] in keep)
        print(f"Check: the bands add back to the model's own dBA within {worst:.2f} dB ({label})")
    print(f"The model's bass (50 to 160 Hz) would have to be {bass_error_needed():.1f} dB too low for any average to reach a gap of 15")
    one = min(bass_error_needed(f, f) for f in BANDS_HZ if f <= 160)
    print(f"Only 63 to 125 Hz: {bass_error_needed(63, 125):.1f} dB. Any single band: at least {one:.1f} dB")
