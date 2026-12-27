# Tires or engine: what dBA and dBC each pick up

The site says that on a typical car at a steady 30 mph, dBA mostly hears the tires, while dBC picks up more of the engine and exhaust.
It also says that neither a typical car's tires nor its engine can explain the rumbles we count. This page shows where both come from.
Run it yourself:

```bash
python tires_vs_engine.py      # Python 3, nothing to install
```

| Average car, steady 30 mph | Tires | Engine and exhaust |
|---|---|---|
| Share of the dBA | 82% | 18% |
| Share of the dBC | 40% | 60% |

These are shares of sound **energy**, not of how loud each part seems. **The dBC, the shares and the gaps below are our arithmetic,
not official figures.**

## Source

The European Union's official traffic noise model, CNOSSOS-EU:
[Delegated Directive (EU) 2021/1226](https://eur-lex.europa.eu/legal-content/EN/TXT/HTML/?uri=CELEX:32021L1226), table F-1. It is
the one source we found that lists tire noise and engine noise separately, by pitch.

## The steps

For each of eight octave bands (63 Hz to 8,000 Hz), with speed `v` in km/h:

1. **Tires:** `A_R + B_R * log10(v / 70)`.
2. **Engine and exhaust:** `A_P + B_P * (v - 70) / 70`. The model calls this propulsion noise.
3. **Weighting.** The published levels are unweighted. We add the fixed, published A- or C-weighting adjustment for each pitch
   (IEC 61672-1).
4. **Add up** the energy of each part. The tires' share is their energy divided by the total.
5. **Bass gap** = dBC minus dBA of the whole vehicle.

## Bass gap: a second model beside the federal one

| Average vehicle | 20 mph | 30 mph | 45 mph |
|---|---|---|---|
| Car | 6.5 | 3.4 | 1.4 |
| Medium truck or bus | 6.2 | 4.7 | 3.2 |
| Heavy truck | 6.3 | 5.1 | 3.6 |
| Motorcycle | 7.5 | 6.3 | 4.9 |

Every one is far below the 15 dB in our rumble rule, as in the federal model (`../federal-bass-gap`).

## Why a typical car can't explain our rumbles

These are all in dBC at 50 ft, taken when the dBA is loudest. The car figures are the federal averages at 30 mph, and the rumble is the
middle of the 235 in `../federal-bass-gap`.

| | dBC | Sound energy in dBC |
|---|---|---|
| Average car, steady | 70.2 | 1 |
| Average car, full throttle | 75.5 | 3 times |
| Typical rumble we count | 86.5 | 43 times |

- **Tires:** if the car's tires are 40% of its dBC, they would be about 1% of our typical rumble. This combines the federal level with
  the European split, so treat it as rough.
- **Engine:** even at full throttle, the average car has about one twelfth of the rumble's energy.
- **Heavy trucks:** the average one at full throttle does reach 87.5 dBC, but it is also loud in dBA (81), so its gap is only 6.5. Our
  typical rumble reads 74 dBA and a gap of about 15.

So something is putting out far more bass than a typical vehicle does. A modified exhaust is one likely cause, but the readings can't
show what made any one rumble.

## A check against the federal model

Equation 42 of the federal model has one part that grows with speed (tires) and one that stays flat (engine and exhaust). By that split,
tires are 95% of an average car's dBA at a steady 30 mph and 28% at full throttle. It gives pitch only for the whole vehicle, so it can't
split the dBC. Its split is also a fitted curve, not two measurements, and it isn't believable for motorcycles, whose engine noise grows
with speed too.

## What this does not show

- **Trucks and motorcycles are different.** Tires are 38% of a heavy truck's dBA at 30 mph. The model counts engine sound only for
  motorcycles.
- **Speeding up is different.** These are steady speeds. Pulling away from a light, the engine makes up much more of the sound, even in
  a stock car.
- **European averages.** Vehicles on Denver streets differ, and averages don't show how much single vehicles vary.
- **Bass below about 45 Hz** is not in the model.
- **Why any one vehicle was loud.**

Found a mistake? Please open an issue.
