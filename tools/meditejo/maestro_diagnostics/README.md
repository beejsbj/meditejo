# Maestro selector diagnostics for #139

Run from the checkout root with Python 3.10+ and PyYAML 6 installed.

```sh
python3 -I -B -m unittest discover -s tools/meditejo/maestro_diagnostics -v
python3 -I -B tools/meditejo/maestro_diagnostics/selector_report.py
```

The report reads the current flow YAML and English strings locally. Each checkpoint
gets its own small set of possible nodes, so a failure at Explore cannot hide
a later failure at Settings or Stats. `MATCH` means a Python full regex match
against one fixture node. `MISS` means none matched. Add `--strict` for exit
code 1 on any miss. The tests exercise the probes and flow boundaries. Passing
them says nothing about an actual Maestro run.

The probes cover selected commands in the current flow structure. They omit
system dialogs, screenshots, scrolling, timing and platform accessibility
merging. Revisit the fixtures when the structure changes. No commands from
the YAML are executed.

## Current launch and shared checks

At `3d966507`, 11 of 25 probes miss. These are observations on synthetic
English nodes. Capture the real Android and iOS accessibility trees before
changing selectors. Keep the original failure output and retries visible.

| Checkpoint | Evidence in this checkout | What to verify on the target |
| --- | --- | --- |
| Intro | [Intro test](../../../test/views/intro/intro_test.dart#L77) and [main tabs test](../../../test/views/bottom_navigation/main_tabs_test.dart#L64). The fresh smoke flow already conditionally taps Start. | On fresh launch, confirm the intro actually disappears and Home accepts taps. On relaunch, confirm it stays dismissed. |
| Explore | [Loaded catalogue test](../../../test/views/dharma_seed/explore_and_search_test.dart#L20) and [practice groups](../../../lib/views/categories/category_chips.dart#L25). “No packs available” misses a populated catalogue. | Confirm an offline catalogue item actually loads. The practice heading depends on available groups. |
| Settings | [Reachability test](../../../test/views/settings/settings_reachability_test.dart#L41) uses “Organize Home layout” and a tall viewport. The YAML capitalizes “Layout”. | Inspect the Appearance section after scrolling as needed. Case and visibility are separate questions. |
| Stats | [You button and summary](../../../test/views/you/you_page_test.dart#L107), [empty history](../../../test/views/stats/stats_screen_test.dart#L162), [populated figure](../../../lib/views/stats/stats_screen.dart#L270) and [its semantics](../../../lib/views/stats/widgets/stats_card.dart#L82). | Enter You, then Stats. Fresh empty history has no numeric row. With history, the source exposes “Total tracks completed: 12” for a sample count of 12. Both the number-first pattern and the leading `parseInt` assumption fail. Check the actual copied text and back stack through You to Home. |
| Timer | [Route](../../../lib/routes/routes.dart#L179), [sheet](../../../lib/views/timer/timer_sheet.dart#L8), [wheel semantics](../../../lib/widgets/inputs/wheel_picker.dart#L353), [timer test](../../../test/views/local_home_timer_test.dart#L240) and [finite session](../../../test/views/local_home_timer_test.dart#L364). | The sheet opens with an adjustable dial. A fresh ten-minute value does not expose a three-minute preset in the fixture. Set three minutes explicitly. The synthetic clock matches at two seconds. Confirm real elapsed time advances, freezes on pause and advances again after resume. Close should reveal the underlying screen. Neither side of playback requires a Stopwatch page. |

## Upgrade evidence stays separate

The [Android](../../../.github/workflows/release.yml#L307) and
[iOS](../../../.github/workflows/release.yml#L734) upgrade jobs extract the
previous tag’s entire `.maestro` directory. The old binary is seeded by that
copy of `smoke.yaml` and its relative subflows. Missing baseline means skipped.
A failed seed is a seed failure. Neither case establishes whether an upgrade
preserves data. The diagnostic always leaves that stage unchecked.

Only after a successful seed does the current `upgrade.yaml` check the
in-place update with app data retained. It uses the same current Stats and
Timer subflows as fresh smoke. A change here cannot repair the old seed.
Keep separate stage logs. Compare a known nonempty completed count and a
saved item before and after the update. The two Maestro invocations log their
own values without comparing them across processes. An empty state, an
unreadable value or a single matching Home node cannot verify preservation.
