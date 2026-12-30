"""Offline diagnostic for #211. No audio playback or device capture.

Probe a known carrier, not the RMS of the sum. The synthetic cue is in a
different bin of a 20 ms block. A level change in the carrier is measurable
even when the sum gets louder. No sound assets or external packages needed.
"""

import argparse
import math
import struct
import wave
from pathlib import Path

RATE = 16000
FRAMES = RATE // 50
LEVELS = {"steady": (0.0,), "heartbeat": (0.25, 0.125), "bell": (0.5, 0.25)}
GAIN = 0.2


def tone(hz):
    return tuple(math.sin(math.tau * hz * i / RATE) for i in range(FRAMES))


CARRIER = tone(700)
CUES = {"steady": tone(0), "heartbeat": tone(100), "bell": tone(1200)}


def projection(block):
    """Amplitude at exactly 700 Hz. These tests have a fixed phase."""
    return 2 * sum(x * y for x, y in zip(block, CARRIER)) / FRAMES


def trace(kind, volume, ceiling=None):
    """One second. Apply an optional *hypothetical* shared peak limiter."""
    if not 0 <= volume <= 1 or (ceiling is not None and ceiling <= 0):
        raise ValueError("Invalid gain or ceiling")
    for frame in range(50):
        # One short test burst. Its edges coincide with zero crossings.
        level = volume if 10 <= frame < 15 else 0
        mix = [GAIN * x + level * y for x, y in zip(CARRIER, CUES[kind])]
        peak = max(map(abs, mix))
        gain = min(1.0, ceiling / peak) if ceiling is not None else 1.0
        yield frame * 20, level, gain, projection([x * gain for x in mix])


def write_reference(path):
    """30 s of steady carrier only. Never overwrite a previous recording."""
    block = struct.pack(f"<{FRAMES}h", *(round(x * GAIN * 32767) for x in CARRIER))
    with path.open("xb") as stream, wave.open(stream, "wb") as out:
        out.setparams((1, 2, RATE, 0, "NONE", "uncompressed"))
        out.writeframes(block * (50 * 30))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, help="write a new steady WAV")
    args = parser.parse_args()
    if args.reference:
        write_reference(args.reference)
    print("model,cue,level,min_output_gain,carrier_change_dB")
    for ceiling in (None, 0.35):
        for kind, volumes in LEVELS.items():
            for volume in volumes:
                rows = list(trace(kind, volume, ceiling))
                change = 20 * math.log10(min(r[3] for r in rows) / rows[0][3])
                model = "linear" if ceiling is None else "simulated_limiter"
                print(f"{model},{kind},{volume},{min(r[2] for r in rows):.4f},{change:.3f}")


if __name__ == "__main__":
    main()
