# "As much noise as 100 ordinary cars"

The site says that our monitors on Federal Blvd hear single vehicles, each putting out as much noise as 100 ordinary cars at once.
This page shows where that comes from, and where it does not apply.

```bash
python hundred_cars.py      # Python 3, nothing to install
```

| At 50 ft | Level | Same sound energy as |
|---|---|---|
| Average car at a steady 35 mph (federal model) | 65.7 dBA, 72.1 dBC | 1 car |
| Typical vehicle we count at 85 dBA or more | about 88 dBA | about 170 cars, stated as 100 |
| Typical rumble we count (85 dBC or more, bass gap over 15) | 86.5 dBC | about 27 cars |

**The 100 is about the vehicles that are loud in dBA.** It does not describe the rumbles. A rumble stands out mostly in the bass,
so it is compared in dBC, and there it is a smaller multiple.

## The steps

1. **The average car:** the FHWA Traffic Noise Model's "automobile" (two axles, four tires, so SUVs, pickups and vans are included),
   cruising at 35 mph. The arithmetic is in [`../federal-bass-gap`](../federal-bass-gap). The dBC is worked out by us from the
   model's A-weighted bands.
2. **Our vehicles:** the typical (middle) counted vehicle. About 88 dBA is from both monitors, December 18 to 27, 2026, sirens left out.
   86.5 dBC is the middle of the 235 rumbles used in `../federal-bass-gap`, December 21 to 23.
3. **Cars needed** = 10 ^ ((our level - car level) / 10). Every 10 dB is ten times the sound energy.
4. **Rounding down:** 170 is stated as 100, to allow for the meters reading high.

## What this does not show

- **It is sound energy, not loudness.** To the ear, the loud one is about four to five times as loud as an average car, not 100 times.
- **These figures use December 2026 readings, taken before the January 1, 2027 calibration.** Both may move.
- **It does not say how often.** The multiple describes a typical counted vehicle, not traffic as a whole.
- **It depends on the car's speed.** Against a car at 30 mph, both multiples are larger (the rumble is 43 times).
- **Why any one vehicle was loud.** A reading cannot show that an exhaust was modified.
