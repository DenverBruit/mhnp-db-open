# How the bass-gap comparison was worked out

The site says the average vehicle of every type has a bass gap (dBC minus dBA) well under 15 dB, and that the typical rumble we
count is about 15. This page shows where both numbers come from. Run it yourself:

```bash
python federal_bass_gap.py      # Python 3, nothing to install
```

| Average vehicle, 30 mph, 50 ft | dBA | dBC | Gap |
|---|---|---|---|
| Car, pickup or SUV | 63.0 | 70.2 | 7.1 |
| Motorcycle | 70.8 | 78.2 | 7.4 |
| Bus | 74.0 | 79.9 | 5.9 |
| Medium truck | 72.6 | 81.0 | 8.4 |
| Heavy truck | 77.2 | 84.1 | 6.9 |
| Heavy truck, full throttle | 81.0 | 87.5 | 6.5 |

Gaps are worked out before rounding, so a row can look 0.1 off (the car is 70.169 - 63.033 = 7.136).

The dBA comes from the federal model. **The dBC and the gap are our arithmetic, not federal figures.** FHWA has not reviewed them.

## The federal side

Source: [FHWA Traffic Noise Model 3.2 Technical Manual](https://rosap.ntl.bts.gov/view/dot/73526/dot_73526_DS1.pdf)
(FHWA-HEP-24-015), equations 42 and 43 (page 64) and Table 15 (page 66). It rests on
[more than 6,000 passing vehicles](https://webarchive.library.unt.edu/web/20161102065340/http://www.fhwa.dot.gov/environment/noise/traffic_noise_model)
measured in nine states from 1993 to 1995.

For each vehicle type, throttle, pavement and speed:

1. **Loudness.** Equation 42 gives the average loudest dBA as the vehicle passes, 50 ft away:
   `dBA = 10 log10( s^(A/10) * 10^(B/10) + 10^(C/10) )`, with speed `s` in mph.
2. **Loudness by pitch.** Equation 43 splits that moment into 24 third-octave bands, 50 Hz to 10 kHz. The manual states that
   these levels are already A-weighted.
3. **Make the bands add up.** Added together, the bands miss the model's own dBA by up to 0.28 dB on average pavement and 0.51 dB
   on any pavement. We shift them all by that amount so they match exactly.
4. **Swap the weighting.** A- and C-weighting are fixed, published adjustments for each pitch (IEC 61672-1). We take the A
   adjustment off each band, put the C adjustment on, and add the bands up. That is the dBC.
5. **Gap** = dBC minus dBA.

The site's table uses 30 mph and average pavement (motorcycles have one set of constants for every pavement). Across every type,
throttle and pavement at 30, 35 and 40 mph, the largest average gap is 8.6 dB.

**If the model's bass is off.** The bass bands set most of the dBC, and the model's curves are smoothed. Raising every band from
50 to 160 Hz together, it takes 9.1 dB before any average reaches a gap of 15. An error
in a narrower range would have to be bigger: 10.1 dB across 63 to 125 Hz, or at least 13.5 dB in any single band.

## Our side

A pass is one loud vehicle, or several close together. For each pass the monitor keeps its loudest dBA with the dBC of that same
instant, and its loudest dBC with the dBA of that same instant (`noise_passes`, defined in `sql/passes.sql`).

**The same moment on both sides.** The federal spectrum is from the moment of loudest dBA. Our counting rule takes the gap at the
loudest dBC, which reads the same or higher. So for this comparison only, ours is also taken at the loudest dBA
(`dbc_at_max_dba - max_dba`).

These are the passes that meet our rumble rule (85 dBC or more, with a gap over 15 at the loudest dBC):

| Rumbles | Passes | Middle gap | Middle half | Read 7 or less |
|---|---|---|---|---|
| **Test monitor, Dec 21 to 23, 2026, likely wind left out (the site's row)** | 235 | **14.8** | 7.2 to 17.1 | 25% |
| Same, likely wind left in | 338 | 15.0 | 7.2 to 19.1 | 25% |
| Same dates, only passes counted as rumbles, windy and rainy hours left out | 202 | 14.4 | 5.2 to 18.3 | 27% |
| Main monitor, November 2026, only passes counted as rumbles, windy and rainy hours left out | 6,318 | 15.6 | 12.7 to 18.2 | 6% |

- **The site's row** reads 74 dBA, 87 dBC and a gap of 15. Each is the middle value of its own column (74.3, 86.5 and 14.8), so
  they don't subtract exactly. Two of the 235 also reached 85 dBA, which the site would count as roars.
- **Likely wind** means the unweighted level (dBZ) was at least 3.5 dB above dBC. That check is new and still being tested, which
  is why the table shows the result without it too.
- **Sensor accuracy.** In one side-by-side check with a reference meter (Dec 21, 2026), the test monitor's gap read about 1 dB too
  small and the main monitor's about 2 dB too large. No correction is applied here.
- **Low readings.** In mixed traffic the loudest dBA can come from a different vehicle than the bass does. That is a likely reason
  some rumbles read low here.

To repeat the last two rows for any monitor and period, using the views in `sql/passes.sql` and `sql/weather_flags.sql`:

```sql
select count(*) as passes,
       percentile_cont(array[0.25, 0.5, 0.75]) within group (order by p.dbc_at_max_dba - p.max_dba) as gap_quartiles
from public.research_passes p
left join public.weather_flags w
  on w.station_id = p.station_id and w.hour_start = date_trunc('hour', p.peak_at)
where p.station_id = '<monitor>' and p.peak_at >= '<from>' and p.peak_at < '<to>'
  and p.event_class = 'LF' and not coalesce(p.is_siren, false) and not coalesce(w.set_aside, false)
  and p.max_dba < 85 and p.max_dbc >= 85 and p.max_dbc - p.dba_at_max_dbc > 15;
```

## What this does not show

- **That rumbles are a separate group.** We only count passes with a gap over 15 dB, so a typical gap near 15 is partly built in.
  The comparison shows that our line sits far above the average vehicle. It doesn't show a natural split between "rumblers" and
  everyone else. Two checks are consistent with that:
  - **Below 50 Hz.** The federal bands start at 50 Hz and our monitors hear lower. With everything below 50 Hz removed from the 235
    rumbles, the middle gap is 14.4 instead of 14.8.
  - **Other vehicles at the same spot.** On the same dates, measured the same way, the middle gap was about 1 dB for 28 cars that
    sounded stock and about 4 dB for 56 trucks. One person labeled them by ear, and only passes loud enough to be saved are included.
- **How much single vehicles vary.** The federal figures are averages. Some trucks will have a larger gap than their average.
- **Why any one vehicle was loud,** or that it broke a law.
- **Whether the federal sample left out modified or faulty exhausts.** We don't know how the vehicles were chosen.
- **How today's vehicles compare.** The federal measurements are from the 1990s.

Found a mistake? Please open an issue.
