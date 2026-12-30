import tempfile
import unittest
import wave
from pathlib import Path

from output_probe import GAIN, LEVELS, RATE, trace, write_reference


class OutputProbeTest(unittest.TestCase):
    def test_cue_does_not_look_like_a_dip_in_a_linear_mix(self):
        for kind, levels in LEVELS.items():
            for level in levels:
                for _, _, gain, amplitude in trace(kind, level):
                    self.assertEqual(gain, 1)
                    self.assertAlmostEqual(amplitude, GAIN, places=10)

    def test_shared_processing_can_change_the_carrier_without_a_focus_event(self):
        for kind in ("heartbeat", "bell"):
            high, low = LEVELS[kind]
            rows = list(trace(kind, high, 0.35))
            self.assertEqual(len(rows), 50)
            for ms, level, gain, amplitude in rows:
                self.assertEqual(level, high if 200 <= ms < 300 else 0)
                self.assertEqual(gain < 1, level > 0)
                self.assertAlmostEqual(amplitude, GAIN * gain)
            self.assertGreater(min(r[3] for r in trace(kind, low, 0.35)),
                               min(r[3] for r in rows))
        self.assertTrue(all(r[2] == 1 for r in trace("steady", 0, 0.35)))

    def test_reference_is_constant_and_does_not_overwrite_a_file(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "reference.wav"
            write_reference(path)
            with wave.open(str(path), "rb") as recording:
                self.assertEqual(recording.getframerate(), RATE)
                self.assertEqual(recording.getnframes(), RATE * 30)
                self.assertEqual(recording.readframes(RATE), recording.readframes(RATE))
            with self.assertRaises(FileExistsError):
                write_reference(path)
