"""Compare selected Maestro checkpoints with small, independent English UI fixtures."""
import argparse
import json
import re
from pathlib import Path
from typing import NamedTuple

import yaml


ROOT = Path(__file__).resolve().parents[3]
STRINGS = json.loads((ROOT / 'lib/l10n/app_en.arb').read_text(encoding='utf-8'))


def read_flow(name):
    text = (ROOT / '.maestro' / name).read_text(encoding='utf-8')
    _, commands = yaml.safe_load_all(text)
    return commands


def steps(commands, key):
    return [step[key] for step in commands if key in step]


def waits(commands):
    return [wait['visible'] for wait in steps(commands, 'extendedWaitUntil')]


class Probe(NamedTuple):
    checkpoint: str
    selector: str
    nodes: tuple[str, ...]

    def matches(self):
        return any(re.fullmatch(self.selector, node) for node in self.nodes)


def navigation(smoke, upgrade):
    # Deliberately unpack the current shape. Review changed steps instead of
    # silently pairing a new selector with an unrelated fixture.
    initial, home, catalogue, settings = waits(smoke)
    intro, = [flow for flow in steps(smoke, 'runFlow')
              if isinstance(flow, dict) and 'visible' in flow.get('when', {})]
    start, = steps(intro['commands'], 'tapOn')
    _, upgraded_home = waits(upgrade)  # after the optional system dialog
    s = STRINGS
    first_launch = (s['introLead'], s['introStart'])
    tabs = (s['home'], s['explore'], s['navSettings'])
    yield Probe('fresh / initial wait', initial, first_launch)
    yield Probe('fresh / intro condition', intro['when']['visible'], first_launch)
    yield Probe('fresh / intro action', start, first_launch)
    yield Probe('fresh / after Start', home, tabs)
    yield Probe('fresh / loaded Explore', catalogue,
                (s['exploreCategories'], s['exploreCourses'], s['exploreTeachers']))
    yield Probe('fresh / Settings including scrolled rows', settings,
                (s['settingsPracticeDefaults'], s['customiseHomeLayout']))
    yield Probe('post-upgrade / Home', upgraded_home, tabs)


def stats(commands):
    entry, back = waits(commands)
    scroll, = steps(commands, 'scrollUntilVisible')
    copy, = steps(commands, 'copyTextFrom')
    s = STRINGS
    # A populated StatFigure exposes label first. An empty history omits it.
    populated = (f"{s['totalTracksCompleted']}: 12",)
    home = (s['home'], s['youButton'])
    yield Probe('stats / entry from Home', entry, home)
    yield Probe('stats / no history', scroll['element'], (s['statsEmpty'],))
    yield Probe('stats / populated history', scroll['element'], populated)
    yield Probe('stats / copy count', copy, populated)
    yield Probe('stats / final Home wait', back, home)


def timer(commands):
    sheet, playing, elapsed, paused, resumed, closed, home = waits(commands)
    duration, start, pause, play, close, back = steps(commands, 'tapOn')
    s = STRINGS
    # A fresh dial starts at ten minutes. Probe playback separately with a
    # three-minute timer already selected, even if the dial step missed.
    # customize_sheet.dart uses a literal on the start button.
    dial = ('Duration', '10 minutes', 'Start')
    clock = s['playbackPositionValue'].format(position='00:02', duration='03:00')
    active = (s['pause'], s['close'], clock)
    underlying = (s['home'], s['youButton'])
    yield Probe('timer / deep link opens sheet', sheet, dial)
    yield Probe('timer / initial dial', duration, dial)
    yield Probe('timer / Start', start, dial)
    yield Probe('timer / playing', playing, active)
    yield Probe('timer / elapsed', elapsed, active)
    yield Probe('timer / pause', pause, active)
    yield Probe('timer / paused', paused, (s['play'],))
    yield Probe('timer / resume', play, (s['play'],))
    yield Probe('timer / resumed', resumed, active)
    yield Probe('timer / Close', close, active)
    yield Probe('timer / after Close', closed, underlying)
    yield Probe('timer / extra Back', back, underlying)
    yield Probe('timer / Home', home, underlying)


def report(probes):
    print('Independent fixture probes only. No app or Maestro run.')
    print('Previous-tag seed: UNCHECKED. Only current flow files are read.')
    misses = 0
    for probe in probes:
        matched = probe.matches()
        misses += not matched
        print(f'{"MATCH" if matched else "MISS ":5}  {probe.checkpoint} | {probe.selector!r}')
        if not matched:
            print(f'       fixture nodes: {probe.nodes}')
    print(f'{misses} misses across {len(probes)} probes. Upgrade data preservation is unverified.')
    return misses


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--strict', action='store_true', help='exit 1 on any fixture miss')
    args = parser.parse_args()
    probes = [
        *navigation(read_flow('smoke.yaml'), read_flow('upgrade.yaml')),
        *stats(read_flow('read_total_tracks.yaml')),
        *timer(read_flow('local_timer.yaml')),
    ]
    misses = report(probes)
    return int(args.strict and misses > 0)


if __name__ == '__main__':
    raise SystemExit(main())
