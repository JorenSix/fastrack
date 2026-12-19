import unittest
from tools.analyse_log import sessions


class Logs(unittest.TestCase):
    def test_intervals(self):
        def line(t, text):
            return f"`2026-12-17 17:15:{t:02d} fasttrackd: {text}"

        stats = ("stats: out underruns 1 (3 frames), min out margin -0.5 ms, "
                 "in underruns 0 (in lag max 1.0 ms), xruns 0, clock jitter max 2.0 ms")
        usb = "usb: EP3/EP4 completions {}/{}, out/in packet errors 0/1, submit errors 0"
        first, second = sessions([
            line(0, "streaming at 48000 Hz"), line(1, usb.format(125,124)), line(1, stats),
            line(11, usb.format(1375,1375)), line(11, stats), line(12, "stopped"),
            line(14, "streaming at 96000 Hz"), line(15, usb.format(125,0))])
        self.assertEqual(first["gaps_s"], [10])
        self.assertEqual(first["all"]["missing"], 6)
        self.assertEqual(first["after_first_report"]["out"], 1)
        self.assertEqual(len(first["errors"]), 1)
        self.assertEqual(first["completions_s"][0], 125)
        self.assertEqual(first["max_skew"], 1)
        self.assertEqual(second["reports"], 0)
        self.assertEqual(second["hz"], 96000)
