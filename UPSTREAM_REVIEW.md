# Upstream review notes

Notes for Caleb: please review these before anything from this fork (enginair-zz/xcNavAcro) is merged into
eidolonFIRE/xcNav `main`. Each entry lists the upstream files the change touched and what to check.

The full list of upstream files the fork differs on: `git diff --stat upstream/main`.

---

## Wind table in the wind indicator and glide range (2.17.6+305)

**What it does.** The fork's wind table (wind by 500 ft MSL band, learned from turns, in `lib/models/wind_table.dart`)
used to record only in acro mode. It now records in every flight and feeds two upstream features:

1. **Wind indicator.** It shows the live wind as before. If the pilot climbs or descends more than 250 ft from their
   last clean turn, it shows the table's wind for the new altitude instead. The table must have a reading from the
   last 30 min, at most one band away. Table wind shows as a blue number with a "TABLE" label. The next clean turn
   switches back to live. The table also fills in when there's no live wind.
2. **Glide range.** The wind can now change with altitude along the glide. At each altitude the solver uses the
   table where it has a reading from the last 30 min, and the live wind everywhere else.

With no recent table data, both behave exactly as upstream does today.

### Upstream files touched

| File | Change |
|---|---|
| `lib/models/glide_range.dart` | `GlideRangeParams` has a new optional `windProfile` field. `groundGlideRatio(bearing, {alt})` takes an optional altitude. `maxGroundGlideRatio` uses the strongest wind in the profile. `solveGlideRange` builds move losses per profile level and looks them up by the cell's altitude. |
| `lib/services/glide_range_service.dart` | `update()` takes an optional `windTable`. A new top-level `glideParams()` builds the params, with the profile when there's a table. |
| `lib/views/map/glide_range_layer.dart` | Passes `windTableService.freshTable(...)` to `update()` (1 line plus the import). |
| `lib/widgets/windicator.dart` | Wraps the build in a `ListenableBuilder` on `windTableService`. Reads the wind from `windTableService.shownWind(...)` instead of `wind.result`. Adds the blue colour and "TABLE" label. |
| `lib/providers/my_telemetry.dart` | Outside acro mode, feeds each in-flight fix to `windTableService.handleGeo(...)` (1 line plus the import). |

`lib/providers/wind.dart` (the live wind solver) is **not** changed.

These upstream files were not run through `dart format`, to keep the diff small. The indentation inside the new
`ListenableBuilder` in `windicator.dart` is off by one level for that reason.

### Please check

- **Solver correctness with altitude-varying wind.** `solveGlideRange` is a best-first search: the cell with the most
  altitude left expands first, and is then marked done. That relies on "higher start → higher arrival" over any
  move. With wind that varies by altitude, this holds as long as the loss over one move changes by less than the
  altitude difference between levels. That's true for normal cells and wind shear. It could be slightly off for
  1 km cells (50 km radius) with strong shear. The wind for a move is looked up at about half a one-cell move below
  the cell (`alt - cellSize / (2 * glideRatio)`).
- **Cost.** The profile samples every 15 m from 1000 m below the pilot's ground up to the pilot. The search loop adds
  one array index per expanded cell. A full 101×101 grid still solves in milliseconds, and
  `test/wind_table_glide_test.dart` checks a full grid with a profile stays under 1 s.
- **Unchanged without a profile.** With no `windProfile`, `groundGlideRatio` and `solveGlideRange` give the same
  results as before. The existing `test/glide_range_test.dart` passes unchanged. A new test checks that a uniform
  profile matches the single-wind result cell for cell.
- **Windicator rebuilds.** `windTableService` notifies on every GPS fix in flight, so the indicator rebuilds about
  once per fix. `Consumer<Wind>` already rebuilds that often.
- **Whether upstream wants this at all.** The wind table and `WindTableService` are fork-only files. If upstream
  doesn't want them, the glide range hooks (`windProfile`, `windTable`) are optional and could stay unused.

### Tests (wind table)

`test/wind_table_glide_test.dart` (new) covers table freshness, `WindProfile`, the indicator's choice between live
and table wind, recording outside acro mode, and the glide range with a profile. Full suite: 537 passed.

---

## Acro runs in the log viewer (2.17.6+305)

**What it does.** Saved logs are replayed through the fork's acro run detector (`AcroRunDetector`, in
`lib/models/acro.dart`), the same one used in flight. The new fork file `lib/models/acro_log.dart` does this and caches
the result per log. Then, on a flight's screen:

1. **Time charts.** Each acro run shows as a green band on the Altitude, Speed and G-Force charts.
2. **Summary.** There's a new "Total Acro Elev" row under Total Elev Gain: the altitude lost over all runs, start to
   end. Its icon is the Total Elev Gain icon flipped upside down. There are new "Acro Runs" (count) and
   "Acro Duration" (combined time) rows under the g-force rows.

Logs have no gyro data. So a run that would only start from fast rotation in flight (a sharp turn with no stall or g)
isn't found in a log. Heights come from the logged ground, or from the first sample if there's no ground. Runs only
start above the acro hard deck setting, as in flight.

### Upstream files touched

| File | Change |
|---|---|
| `lib/widgets/elevation_replay.dart` | The altitude `LineChartData` gets `rangeAnnotations` with one green `VerticalRangeAnnotation` per run, plus 2 imports. |
| `lib/widgets/log_summary.dart` | 3 new acro rows. An "Alt Gain per Fuel" row (ft/gal, from the fuel stat's `altGained / amount`) when there's fuel data. A static `heightFor(log, textScaler)` gives the height that shows every row. Plus 4 imports. |
| `lib/widgets/speed_histogram.dart` | The speed timeline gets the same green acro bands (`acroRangeAnnotations`), plus 1 import. |
| `lib/widgets/g_force_pages.dart` | Green acro bands on the chart. The dot row under the chart is built from `gForceDots()` (in `acro_log.dart`): the g-force events plus one dot per acro run, in time order. Acro dots get a red outline (a `BoxShadow`). There's a new optional `onAcroRunSelected` callback. Dots shrink to 14 px when there are more than 16. |
| `lib/screens/log_replay.dart` | The map starts shorter, if needed, so the whole Summary fits without scrolling (never under 80 px, never taller than before). Passes `onAcroRunSelected`, which zooms to the run like a g-force event does. The G-Force tab only shows "empty" when there are no g-force events *and* no acro runs. Plus 2 imports. |

### Please check

- **The rows always show**, even on flights with no acro (as 0). If upstream wants them, they could be hidden unless
  acro mode is on or the log has runs.
- **The labels aren't translated.** They're plain strings, not `.tr()` keys, so no translation files changed. Upstream
  would want keys in `assets/translations/`.
- **Cost.** The first time a log's Summary or altitude chart opens, it replays the whole log: g on a 100 ms grid, so
  about 36,000 steps for a 1 h flight. That runs on the UI thread. After that the result is cached per log, and
  recomputed only if the log's samples or the hard deck setting change.

### Tests (acro runs)

`test/acro_log_test.dart` (new): runs found in a synthetic log with their timing and altitude, no runs without g
samples or below the hard deck, a run still going when the log ends, and the cache.

---

## Fix: "Report Fuel Level" dialog overflow (2.17.6+305)

`lib/dialogs/edit_fuel_report.dart`: the dialog overflowed at the bottom by 12 px on the owner's phone. The fuel amount
field autofocuses, so the keyboard opens right away and leaves too little height for the time wheel and the field.
The fix is one line: `scrollable: true` on the `AlertDialog`. This bug is in upstream too, independent of the fork's
features, so the fix could go upstream on its own.
