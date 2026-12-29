"""How many average cars equal one loud vehicle, in sound energy, at 50 ft. Run: python hundred_cars.py"""
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent / "federal-bass-gap"))
import federal_bass_gap as fed

CAR_MPH = 35
# From this project's meters, before calibration (see README.md)
LOUD_DBA = 88.0      # typical counted vehicle at 85 dBA or more
RUMBLE_DBC = 86.5    # typical counted rumble, at the moment its dBA is loudest


def times(ours, car):
    return 10 ** ((ours - car) / 10)


if __name__ == "__main__":
    dba, dbc, _ = fed.average_vehicle("Au", "Cruise", "Avg", CAR_MPH)
    print(f"Average car at {CAR_MPH} mph, 50 ft: {dba:.1f} dBA, {dbc:.1f} dBC")
    print(f"Loud vehicle, {LOUD_DBA} dBA: {times(LOUD_DBA, dba):.0f} cars")
    print(f"Rumble, {RUMBLE_DBC} dBC: {times(RUMBLE_DBC, dbc):.0f} cars")
