"""Numerical and file-format tests. No display, app or instrument access."""

import unittest
import plistlib
from pathlib import Path
import json
import tempfile
import numpy as np
from scipy.interpolate import CubicSpline
from hdr_calibration.radiometry import (
    D65,
    P3,
    SRGB_TO_P3,
    Aim,
    Primaries,
    decode,
    encode,
    grays,
    itp,
    pq,
    unpq,
)
from hdr_calibration.fit import Settings, initial, goal, usable
from hdr_calibration.gamut import mapped, nearest_box
from hdr_calibration.response import Net
from hdr_calibration.samples import grays_for
from hdr_calibration.volume import Volume, spread8, mean8
from hdr_calibration.neutral import levels


class MenuCompatibility(unittest.TestCase):
    def test_live_checks_require_menu_above_the_patch(self):
        from hdr_calibration.system import APP_ID, validate_app
        with tempfile.TemporaryDirectory() as scratch:
            app = Path(scratch)
            (app / "Contents").mkdir()
            path = app / "Contents/Info.plist"
            for build in ("11", "12"):
                path.write_bytes(plistlib.dumps(dict(CFBundleIdentifier=APP_ID, CFBundleVersion=build)))
                if build == "11":
                    with self.assertRaisesRegex(RuntimeError, "build 12"):
                        validate_app(app)
                else:
                    self.assertEqual(validate_app(app), build)


class SyntheticMonitor(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rng = np.random.default_rng(3247)
        cls.x = initial(Settings())[0]
        cls.out = cls.y(cls.x)
        cls.aim = goal(Settings(), cls.x, cls.out)

    @staticmethod
    def y(src):
        q = np.clip(src / 2.0, 0.0, 1.0)
        return 0.15 * D65 + (404.0 * q**1.20) @ P3.T

    def test_white_relative_coordinates(self):
        from hdr_calibration.gamut import ADAPT, lab, metric

        np.testing.assert_allclose(ADAPT @ D65, np.ones(3), atol=1.0e-8)
        x = np.array(
            [[0.05, 0.66, 0.78], [0.87, 0.03, 0.12], [0.74, 0.57, 0.25], [0.100, 0.100, 0.100]]
        )
        xyz = x @ P3.T
        for white in [31.0, 79.5, 100.0, 182.0, 243.5]:
            np.testing.assert_allclose(lab(xyz * white, white=white), lab(xyz, white=1.0), atol=1.0e-10)
            # The hue basis is arbitrary on gray. Compare the quadratic
            # distance, which is invariant under changes of that basis.
            a = metric(xyz * white, white=white)
            b = metric(xyz, white=1.0)
            np.testing.assert_allclose(a.transpose(0, 2, 1) @ a, b.transpose(0, 2, 1) @ b, atol=1.0e-10)

    def test_tone_and_neutral(self):
        aim = self.aim
        neutral = grays(np.linspace(0.0, 50.0, 45001))
        result = mapped(aim, neutral)
        self.assertGreaterEqual(np.min(np.diff(result[:, 1])), -1.0e-6)
        np.testing.assert_allclose(result[0], aim.panel.black, atol=2.0e-6)
        np.testing.assert_allclose(result[-1], aim.peak * D65, atol=2.0e-6)
        np.testing.assert_allclose(mapped(aim, grays([1.0]))[0], 105.0 * D65, atol=2.0e-6)
        np.testing.assert_allclose(
            result[150::1000] / result[150::1000, 1:2],
            D65[None, :].repeat(len(result[150::1000]), 0),
            atol=2.0e-6,
        )

    def test_auto_endpoint_retains_paper_white_and_peak(self):
        from hdr_calibration.fit import resolve_goal, checks, validate

        for light, limit in [
            (105.0, 365.0),
            (145.0, 365.0),
            (30.0, 365.0),
            (200.0, 350.0),
            (105.0, 135.0),
            (310.0, 350.0),
        ]:
            cfg, aim = resolve_goal(Settings(white=light, peak=limit), self.x, self.out, True)
            self.assertGreater(cfg.source_peak, 203.0)
            self.assertAlmostEqual(aim.peak, limit)
            if (light, limit) in [(105.0, 365.0), (145.0, 365.0)]:
                self.assertEqual(cfg.source_peak, 1600.0)
            u = grays(np.linspace(0.0, cfg.source_peak * 1.4, 1601) / 203.0)
            z = mapped(aim, u)
            self.assertGreaterEqual(np.diff(z[:, 1]).min(), -1.0e-6)
            np.testing.assert_allclose(z[-1], limit * D65, atol=1.0e-5)
            np.testing.assert_allclose(mapped(aim, grays([1.0]))[0], light * D65, atol=1.0e-5)
            v = checks(cfg.source_peak)
            self.assertTrue(validate(aim, v, mapped(aim, v))["consistent"])

    def test_explicit_endpoint_does_not_expand_light(self):
        from hdr_calibration.fit import resolve_goal, checks, validate

        cfg, aim = resolve_goal(Settings(white=30.0, source_peak=1600.0), self.x, self.out)
        self.assertEqual(cfg.source_peak, 1600.0)
        self.assertAlmostEqual(aim.peak, 30.0 * 1600.0 / 203.0)
        x = checks(cfg.source_peak)
        self.assertTrue(validate(aim, x, mapped(aim, x))["consistent"])
        with self.assertRaisesRegex(ValueError, "source peak"):
            resolve_goal(Settings(white=200.0, peak=350.0, source_peak=1600.0), self.x, self.out)

    def test_standard_space(self):
        # No change to in-gamut colorimetric targets in ordinary SDR.
        src = (self.rng.random((430, 3)) * 0.83 + 0.08) @ SRGB_TO_P3.T
        expected = src @ P3.T * 105.0
        np.testing.assert_allclose(mapped(self.aim, src), expected, atol=3.0e-6)
        code = np.linspace(0.0, 5.44, 10001)
        np.testing.assert_allclose(encode(decode(code)), code, atol=2.0e-6)
        nits = np.r_[0.0, np.geomspace(0.000001, 10000.0, 200)]
        np.testing.assert_allclose(unpq(pq(nits)), nits, rtol=2.0e-10, atol=2.0e-8)
        self.assertLess(float(np.max(itp(expected, expected))), 1.0e-8)

    def test_mathematical_floor(self):
        p = Primaries(self.x, self.out - 0.15 * D65)
        aim = Aim().measure(p)
        src = grays(np.r_[0.0, np.geomspace(0.000001, 40.0, 500)])
        xyz = mapped(aim, src)
        self.assertTrue(np.isfinite(xyz).all())
        self.assertGreaterEqual(np.diff(xyz[:, 1]).min(), -1.0e-6)
        np.testing.assert_array_equal(xyz[0], np.zeros(3))

    def test_cie_clipping(self):
        rnd = self.rng
        F = rnd.standard_normal((213, 3, 3))
        H = F.transpose(0, 2, 1) @ F + 0.08 * np.eye(3)
        x = rnd.standard_normal((len(F), 3)) * 0.85 + 0.5
        u = nearest_box(H, x)
        gradient = (H @ (u - x)[..., None])[..., 0]
        # Component-wise optimality with both upper and lower active bounds.
        np.testing.assert_allclose(u, np.clip(u - gradient, 0.0, 0.994), atol=1.0e-7)

    def test_neural_derivative(self):
        rnd = self.rng
        panel = self.aim.panel
        model = Net("mixed", width=10)
        model.fit(self.x, panel.inverse(self.out), np.ones(len(self.x)), steps=3)
        p = model.parameters
        v = rnd.standard_normal(len(p))
        v /= np.linalg.norm(v)
        eps = 1.0e-6
        finite = (model.loss(p + v * eps)[0] - model.loss(p - v * eps)[0]) / (2 * eps)
        self.assertAlmostEqual(float(finite), float(v @ model.loss(p)[1]), places=7)

    def test_centers_and_adjoint(self):
        a = self.rng.standard_normal((11,) * 3 + (3,))
        b = self.rng.standard_normal((10,) * 3 + (3,))
        self.assertAlmostEqual(float(np.sum(mean8(a) * b)), float(np.sum(a * spread8(b))), places=9)

    def test_geometry(self):
        for wide in (False, True):
            t = Volume(self.aim, wide=wide)
            x = self.rng.random((802, 3)) * min(49.0, decode(t.code[-1]))
            np.testing.assert_allclose(t.source(t.position(x)), x, atol=2.0e-6)
            gray = self.rng.random((t.n, 3)) * 0.005
            gray[:3] = 0.0
            gray[47:] = 0.0
            t.values = t.along_axis(gray)
            grid = np.linspace(1.0, 45.0, 1111)
            expected = CubicSpline(np.arange(t.n), gray, axis=0, bc_type="natural")(grid)
            np.testing.assert_allclose(t.at(t.source(grays(grid))), expected, atol=1.0e-8)

    def test_layout_and_compensation(self):
        for wide in (False, True):
            t = Volume(self.aim, wide=wide)
            t.values[:] = [0.20, 0.50, 0.80]
            t.values[0, 0, 0] = 0.0
            with tempfile.TemporaryDirectory() as temp:
                dst = t.write(Path(temp) / "Test.hdrlut")
                m = json.loads((dst / "Preset.json").read_text())
                self.assertEqual("layout" in m, wide)
                d = np.fromfile(dst / "Dither.r8", np.uint8)
                self.assertEqual(len(d), 4096)
                self.assertTrue(np.array_equal(np.bincount(d), np.full(256, 16)))
                raw = np.fromfile(dst / "LUT.rgba16f", "<f2").reshape(t.values.shape[:-1] + (4,))
                self.assertTrue(np.all(raw[..., 3] == 1.0))
                gain = 1.0 - m["dither"]["amplitude"] * d.mean() / 255.0
                np.testing.assert_allclose(raw[..., :3].astype(float) * gain, t.values, atol=0.0005)
                self.assertEqual((dst / "Shaper.rgba16f").stat().st_size, 8 * t.side**3)

    def test_short_design(self):
        cfg = Settings()
        a, b, c, d = cfg.counts()
        self.assertEqual(len(self.x), a)
        from hdr_calibration.fit import intended_colors

        self.assertEqual(b, len(intended_colors(cfg)) + cfg.grays + 3)
        self.assertEqual(len(levels(self.aim, cfg.extend, cfg.extra)), c - 30)
        self.assertEqual((a, b, c, d), (156, 188, 88, 24))
        self.assertEqual(Settings(version=1, extra=0).counts(), (156, 182, 48, 16))
        np.testing.assert_array_equal(initial(Settings())[0], self.x)
        self.assertAlmostEqual(grays_for(37, peak=1140.0).max(), 1140.0 / 203.0)

    def test_chart_coverage(self):
        from hdr_calibration.fit import intended_colors, checks

        cfg = Settings()
        points = intended_colors(cfg)
        np.testing.assert_array_equal(points, intended_colors(cfg))
        self.assertTrue(np.all(np.isfinite(points)))
        self.assertTrue(np.all(points >= 0.0))
        self.assertEqual(len(points), len(np.unique(points, axis=0)))
        q = points @ np.linalg.inv(SRGB_TO_P3).T
        # Pure primaries have independent tests at full intensity.
        for channel in range(3):
            rows = q[:, np.arange(3) != channel]
            matches = (abs(rows).max(1) < 1.0e-8) & (q[:, channel] > 0.0)
            self.assertGreaterEqual(np.sum(matches), 5)
        c = checks()
        self.assertGreater(np.min(np.linalg.norm(points[:, None] - c[None], axis=2)), 1.0e-6)

    def test_ciede2000(self):
        from hdr_calibration.spot_report import difference

        # Published validation example from Sharma, Wu and Dalal (2005).
        a = np.array([[50.0, 2.6772, -79.7751], [32.0, 0.0, 0.0]])
        b = np.array([[50.0, 0.0, -82.7485], [32.0, 0.0, 0.0]])
        np.testing.assert_allclose(difference(a, b), [2.0425, 0.0], atol=0.00005)
        np.testing.assert_allclose(difference(a, b), difference(b, a), atol=1.0e-12)

    def test_spot_check(self):
        from hdr_calibration.fit import checks, validate
        from hdr_calibration.spot_report import compare, report

        x = checks()
        self.assertEqual(len(x), 24)
        self.assertEqual(len(checks(version=1)), 16)
        np.testing.assert_allclose(x[15:18], np.eye(3) @ SRGB_TO_P3.T)
        y = mapped(self.aim, x)
        d = compare(self.aim, x, y)
        np.testing.assert_allclose(d["error"], 0.0, atol=1.0e-10)
        np.testing.assert_allclose(d["remaining"], 0.0, atol=1.0e-10)
        self.assertAlmostEqual(d["requested"][17, 2], self.aim.white * 0.07219, delta=0.002)
        info = validate(self.aim, x, y)
        self.assertTrue(info["consistent"])
        page = report(self.aim, x, y, info, "Panel <A> & B")
        self.assertIn("Panel &lt;A&gt; &amp; B", page)
        self.assertIn("Blue", page)
        for color in ("#0000ff", "#00ff00", "#ff0000"):
            self.assertIn(color, page)
        self.assertNotIn("<script", page)
        y[17] *= 0.75
        bad = compare(self.aim, x, y)
        self.assertGreater(bad["remaining"][17], 1.0)
        self.assertFalse(validate(self.aim, x, y * 1.14)["consistent"])

    def test_repeat_check(self):
        from hdr_calibration.fit import checks, validate
        from hdr_calibration.recheck import load_reference, write_reference, drift
        from hdr_calibration.spot_report import report
        from dataclasses import asdict

        with tempfile.TemporaryDirectory() as d:
            preset = Path(d) / "Test.hdrlut"
            Volume(self.aim, wide=False).write(preset)
            x = checks()
            z = mapped(self.aim, x)
            settings = asdict(Settings(wide=False))
            with self.assertRaises(ValueError):
                load_reference(preset)
            ref = write_reference(
                preset, dict(uuid="test"), "hash", settings, "start", self.aim, x, z, z
            )
            original, aim = load_reference(preset)
            np.testing.assert_array_equal(z, original["expectedXYZ"])
            q = validate(aim, x, z, z)
            self.assertTrue(q["consistent"])
            y = z.copy()
            y[17] *= 0.93
            delta = drift(x, z, y)
            self.assertEqual(delta["median"], 0.0)
            self.assertGreater(delta["largest"], 0.1)
            self.assertIn(
                "Change since calibration", report(aim, x, y, q, "Test", drift=delta, expected=z)
            )
            with self.assertRaises(FileExistsError):
                write_reference(preset, {}, "hash", settings, "start", self.aim, x, z, z)
            initial = ref.read_bytes()
            obj = json.loads(initial)
            obj["data"]["readingsXYZ"][1][0] += 1
            ref.write_text(json.dumps(obj))
            with self.assertRaises(ValueError):
                load_reference(preset)
            ref.write_bytes(initial)
            (preset / "LUT.rgba16f").write_bytes(b"changed")
            with self.assertRaises(ValueError):
                load_reference(preset)

    def test_active_recheck_is_read_only(self):
        self.check_verification(True)

    def test_repeat_after_a_bad_reading(self):
        self.check_verification(False)

    def check_verification(self, valid):
        import contextlib, io, os, sys
        from dataclasses import asdict
        from unittest.mock import patch
        from hdr_calibration import __main__ as cli, system
        from hdr_calibration.fit import checks
        from hdr_calibration.instrument import save_table
        from hdr_calibration.recheck import write_reference

        with tempfile.TemporaryDirectory() as base:
            root = Path(base)
            preset = Volume(self.aim).write(root / "Target.hdrlut")
            correction = root / "Meter.ccss"
            correction.write_bytes(b"CCSS\n")
            device = dict(uuid="D", display="Test", pixels=[1000, 800], mirrored=False, headroom=2.0)
            x = checks()
            z = mapped(self.aim, x)
            original = z.copy()
            if not valid:
                original[6] = [0.1, 0.3, 0.2]
            ref = write_reference(
                preset,
                device,
                system.digest(correction),
                asdict(Settings()),
                "start",
                self.aim,
                x,
                z,
                original,
            )
            expected = {p: system.digest(p) for p in [ref, *preset.iterdir()]}
            out = root / "Verify"

            def arguments():
                return cli.options(
                    [
                        "verify",
                        "--display",
                        "Test",
                        "--ccss",
                        str(correction),
                        "--output",
                        str(out),
                        "--spotread",
                        sys.executable,
                    ]
                )

            with contextlib.ExitStack() as stack:
                stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
                stack.enter_context(patch.dict(os.environ))
                for name, value in [
                    ("check_idle", None),
                    ("status", device),
                    ("build_renderer", Path("renderer")),
                ]:
                    stack.enter_context(patch.object(cli, name, return_value=value))
                stack.enter_context(patch.object(system, "active_preset", return_value=preset))
                m = stack.enter_context(patch.object(cli, "Monitor")).return_value
                m.build = "10"
                m.state = device
                meter = stack.enter_context(patch.object(cli, "Instrument")).return_value
                meter.count = len(x)

                def read(block, signals, labels, raw):
                    self.assertEqual(block, "Check")
                    self.assertFalse(raw)
                    np.testing.assert_allclose(x, signals)
                    save_table(out / "Check.csv", x, z, labels)
                    return z

                meter.read.side_effect = read
                # Changed meter correction must fail before the patch window or meter opens.
                correction.write_bytes(b"CCSS\nchanged")
                with self.assertRaises(RuntimeError):
                    cli.execute(arguments())
                meter.read.assert_not_called()
                self.assertFalse(out.exists())
                correction.write_bytes(b"CCSS\n")
                cli.execute(arguments())
                m.require.assert_called_once_with(preset)
                m.load.assert_not_called()
                meter.read.assert_called_once()
            self.assertEqual(expected, {p: system.digest(p) for p in expected})
            result = json.loads((out / "Session.json").read_text())
            self.assertTrue(result["verification"]["consistent"])
            self.assertEqual(result["baselinePassed"], valid)
            self.assertEqual(set(result["hashes"]), {"Check.csv", "Verification.html"})
            html = (out / "Verification.html").read_text()
            if valid:
                self.assertEqual(result["drift"]["median"], 0.0)
                self.assertIn("Change since calibration", html)
            else:
                self.assertNotIn("drift", result)
                self.assertIn("The original check failed", html)
                self.assertNotIn("Change since calibration", html)

    def test_recheck_arguments(self):
        import contextlib, io
        from hdr_calibration.__main__ import options

        args = ["verify", "--display", "Test", "--pfs"]
        self.assertFalse(options(args).prepare)
        self.assertIsNone(options(args).from_run)
        with contextlib.redirect_stderr(io.StringIO()):
            for changes in (["--white", "112"], ["--prepare"], ["--compact"]):
                with self.assertRaises(SystemExit):
                    options(args + changes)

    def test_low_light_sampling(self):
        for count in (32, 48, 56):
            a = levels(self.aim, count)
            b = levels(self.aim, count, 10)
            self.assertEqual(len(b), count + 10)
            self.assertTrue(np.all(np.isfinite(b)))
            self.assertGreater(b.min(), 0.0)
            np.testing.assert_allclose(b[[0, -1]], 1.0)
            self.assertTrue(np.all(np.min(abs(a[:, 0, None] - b[:, 0]), axis=1) < 1.0e-12))
            self.assertLess(b.min(), a.min())

    def test_signed_features_and_loss(self):
        from hdr_calibration.response import features

        m = Net("luminance", 10, 331)
        x = np.array(
            [[0.0, 0.0, 0.0], [3.0, 0.0, 0.0], [0.0, 3.0, 0.0], [0.0, 0.0, 3.0], [1.0, 1.0, 1.0]]
        )
        z = features(x, "luminance")
        self.assertLess(z[1, 5], -1.9)
        self.assertTrue(np.isfinite(z).all())
        m.fit(x, self.aim.panel.inverse(self.y(x)), np.ones(len(x)), steps=15)
        self.assertTrue(np.isfinite(m.channels(x)).all())

    def test_feedback_observations(self):
        from hdr_calibration.fit import feedback_chart

        old = Settings(version=1, extra=0)
        name, x, labels, fold = feedback_chart(old, self.aim)
        self.assertEqual((name, len(labels), fold), ("Neutral", 48, None))
        np.testing.assert_array_equal(x, levels(self.aim, 48))
        name, x, labels, fold = feedback_chart(Settings(), self.aim)
        self.assertEqual(name, "Feedback")
        np.testing.assert_array_equal(x[[0, -1]], np.ones((2, 3)))
        self.assertEqual(len(x), Settings().counts()[2])
        v = x[np.array(labels) == "color"] @ np.linalg.inv(SRGB_TO_P3).T
        self.assertEqual(len(v), len(fold))
        # Omit a distinct exposure on every color axis for each fold.
        for i in range(5):
            hue = v[fold == i] > 0.001
            self.assertEqual(len(np.unique(hue, axis=0)), 6)
        self.assertLess(v.max(), 1.0)

    def test_interpolated_covariance(self):
        from hdr_calibration.covariance import gram, field, basis3

        rng = np.random.default_rng(4735)
        n = 13
        g = rng.uniform(0.0, n - 1, (30, 3))
        g[:4] = [[0, 0, 0], [n - 1] * 3, [0.24, 0.0, 1.2], [8.0, 4.0, 3.9]]
        c = rng.standard_normal(g.shape)
        K = gram(n, g, 4.0)
        B = basis3(g, n)
        np.testing.assert_allclose(B @ field(n, g, 4.0, c), K @ c, atol=2.0e-12)
        np.testing.assert_allclose(B @ np.ones(n**3), 1.0, atol=1.0e-14)

    def test_grouped_residuals(self):
        from hdr_calibration.feedback import blockfit

        rng = np.random.default_rng(33454)
        n = 28
        A = rng.normal(size=(n, 3, 3))
        q = rng.normal(size=(n, n))
        K = q @ q.T
        b = rng.normal(size=(n, 3))
        groups = np.arange(n) % 5
        noise = rng.uniform(0.1, 1.0, n)
        estimate = blockfit(K, A, b, noise, groups)
        for i in range(5):
            omit = groups == i
            use = ~omit
            w = blockfit(K[np.ix_(use, use)], A[use], b[use], noise[use], None)
            direct = (A[omit] @ (K[omit][:, use] @ w)[..., None])[..., 0]
            np.testing.assert_allclose(estimate[omit], direct, atol=3.0e-11)

    def test_color_preserves_neutral_cells(self):
        from hdr_calibration.feedback import support

        for wide in (False, True):
            t = Volume(self.aim, wide=wide)
            mask = support(t)
            self.assertEqual(mask.min(), 0.0)
            self.assertEqual(mask.max(), 1.0)
            np.testing.assert_array_equal(mask[np.ptp(t.grid(), axis=1) <= 1.0], 0.0)

    def test_perfect_feedback_does_not_change_color(self):
        from hdr_calibration.feedback import adjust, probes

        class Screen:
            predict = staticmethod(self.y)

        t = Volume(self.aim, wide=False)
        q = t.source(t.grid())
        t.values = np.minimum(2.0, q).reshape(t.values.shape)
        x, fold = probes()
        backup = t.values.copy()
        result = adjust(t, Screen(), x, mapped(self.aim, x), fold)
        self.assertFalse(result["apply"])
        np.testing.assert_array_equal(backup, t.values)

    def test_shadow_response(self):
        from hdr_calibration.neutral import adjust

        class Panel:
            predict = staticmethod(self.y)

        a = self.aim
        t = Volume(a, wide=False)
        u = t.source(t.grid())
        luma = a.tone(u.ravel())[0].reshape(u.shape)
        corrected = 2.0 * (np.maximum(0.0, luma) / 404.0) ** (1.0 / 1.20)
        # Start with a smooth, deliberately biased toe and a slight color cast.
        off = np.array([0.13, 0.18, 0.23]) * np.exp(-luma / 4.0)
        t.values = (corrected * (1.0 + off)).reshape(t.values.shape)
        x = levels(a, 48, 10)
        y = self.y(t.at(x))
        test = grays(np.geomspace(0.18, 5.0, 97) / a.white)
        target = mapped(a, test)
        before = itp(self.y(t.at(test)), target).mean()
        state = adjust(t, Panel(), x, y)
        self.assertGreater(state["shadowPenalty"], 0.0)
        self.assertTrue(np.isfinite(t.values).all())
        np.testing.assert_array_equal(t.at(np.zeros((1, 3))), 0.0)
        measured = self.y(t.at(test))
        after = itp(measured, target).mean()
        self.assertLess(after, before * 0.60)
        self.assertGreater(np.min(np.diff(measured[:, 1])), -1.0e-4)

    def test_equal_channel_support(self):
        from itertools import permutations
        from hdr_calibration.response import local_weight
        from hdr_calibration.allocation import primaries

        # Independent of which channel dominates the scene or is clipped.
        x = np.random.default_rng(4136).uniform(0.0, 0.10, (512, 3))
        weight = local_weight(x)
        probes = encode(primaries() @ np.linalg.inv(SRGB_TO_P3).T)
        rays = set(map(tuple, np.round(probes, 6)))
        self.assertEqual(len(rays), 30)
        for perm in permutations(range(3)):
            np.testing.assert_allclose(weight, local_weight(x[:, perm]), atol=1.0e-14)
            self.assertEqual(rays, set(map(tuple, np.round(probes[:, perm], 6))))

    def test_shadow_selection(self):
        from hdr_calibration.selection import groups, compare

        f = groups(self.x)
        np.testing.assert_array_equal(f, groups(self.x))
        self.assertTrue(np.all(f[(self.x.min(1) == 0.0) | (np.ptp(self.x, axis=1) == 0.0)] == -1))
        self.assertLessEqual(np.ptp(np.bincount(f[f >= 0], minlength=3)), 1)
        g = np.arange(60) % 3
        self.assertTrue(compare(np.ones(60), np.full(60, 0.5), g)["useLocal"])
        self.assertFalse(compare(np.ones(60), np.full(60, 0.95), g)["useLocal"])
        self.assertFalse(compare(np.ones(60), np.where(g == 1, 1.1, 0.4), g)["useLocal"])

    def test_measurement_faults(self):
        z = self.out.copy()
        z[0, 1] *= 0.50
        with self.assertRaises(ValueError):
            usable(self.x, z)
        z = self.out.copy()
        z[1, 1] += 2.0
        with self.assertRaises(ValueError):
            usable(self.x, z)
        with self.assertRaises(ValueError):
            usable(self.x, self.y(np.minimum(1.0, self.x)))
        with self.assertRaises(ValueError):
            Aim(380.0, 350.0)
        with self.assertRaises(ValueError):
            Aim(120.0, 500.0, 10100.0)


class CompanionChecks(unittest.TestCase):
    def test_meter_catalog_rechecks_the_selected_sample(self):
        from hdr_calibration.desktop import meter_correction
        from hdr_calibration.system import digest
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "MeterCorrections.bundle"
            root.mkdir()
            bundled = root / "led.ccss"
            local = Path(tmp) / "PFS.ccss"
            bundled.write_bytes(b"CCSS bundled")
            local.write_bytes(b"CCSS local")
            entries = [dict(key="led", sha256=digest(bundled)),
                       dict(key="pfs", sha256=digest(local), installedFile=local.name)]
            (root / "Library.json").write_text(json.dumps(entries))
            self.assertEqual(meter_correction(root, "led", []), bundled)
            self.assertEqual(meter_correction(root, "pfs", [Path(tmp)]), local)
            with self.assertRaises(ValueError):
                meter_correction(root, "pfs", [])
            with self.assertRaises(ValueError):
                meter_correction(root, "../PFS", [Path(tmp)])
            local.write_bytes(b"CCSS changed")
            with self.assertRaises(ValueError):
                meter_correction(root, "pfs", [Path(tmp)])

    def test_balance_is_relative_to_current_white(self):
        from hdr_calibration.desktop import balance

        black = D65 * .15
        primaries = (P3 * 360).T + black
        for value in (80., 140., 300.):
            result = balance(black, primaries, D65 * value)
            np.testing.assert_allclose(result["rgb"], 0, atol=1.e-10)
            np.testing.assert_allclose(result["xy"], [.3127, .329], atol=1.e-6)
            self.assertAlmostEqual(result["ceiling"], value, places=6)
        shifted = balance(black, primaries, black + P3 @ np.array([333., 345., 360.]))
        self.assertLess(shifted["rgb"][0], 0)
        self.assertGreater(shifted["rgb"][2], 0)
        self.assertAlmostEqual(balance(black, primaries, D65 * 360)["ceiling"], .987 * 360 + .15, 6)

    def test_adjustment_rejects_missing_light_or_unusable_primaries(self):
        from hdr_calibration.desktop import balance

        for rgb, white in ((np.ones((3, 3)), 300), (P3.T, 2), (P3.T, float("nan"))):
            with self.assertRaises(ValueError):
                balance(D65 * .1, rgb, D65 * white)

    def test_companion_measurement_options_and_saved_metadata(self):
        from types import SimpleNamespace
        from hdr_calibration.desktop import Companion
        from hdr_calibration.system import digest

        args = SimpleNamespace(spotread="spotread", port=7, instrument="i1Display3",
                               correction="pfs", ccss="pfs.ccss", peak=None)
        c = Companion(args, None)
        self.assertEqual(c.meter_command(args), [
            "spotread", "-c", "7", "-e", "-yn", "-Q", "1931_2", "-X", "pfs.ccss"
        ])
        info = dict(device=dict(uuid="92EC20BA-0E4F-4984-B51F-1435FE79FC54", display="External"),
                    settings=dict(white=105., peak=2000.), peak=351., **c.metadata())
        self.assertEqual(info["meterLibraryVersion"], 1)
        with tempfile.TemporaryDirectory() as d:
            folder = Path(d)
            meta = folder / "Preset.json"
            meta.write_text('{"workingColorSpace":"displayP3"}')
            for name in ("Shaper.rgba16f", "LUT.rgba16f", "Dither.r8"):
                (folder / name).write_bytes(name.encode())
            c.describe(folder, info)
            preview = json.loads(meta.read_text())
            self.assertFalse(preview["verified"])
            self.assertEqual(preview["displayUUID"], info["device"]["uuid"])
            self.assertIsNone(preview["targets"]["peakLimit"])
            for passed, count in [(False, 24), (True, 23)]:
                info["verification"] = dict(consistent=passed, number=count)
                with self.assertRaises(ValueError):
                    c.describe(folder, info, True)
                self.assertEqual(json.loads(meta.read_text()), preview)
            info["verification"] = dict(consistent=True, number=24)
            c.describe(folder, info, True)
            saved = json.loads(meta.read_text())
            self.assertTrue(saved["verified"])
            self.assertEqual(saved["measured"]["number"], 24)
            self.assertEqual(saved["hashes"]["LUT.rgba16f"], digest(folder / "LUT.rgba16f"))
            self.assertEqual(saved["hashes"], preview["hashes"])
            self.assertFalse(meta.with_suffix(".new").exists())


class MeasurementSafety(unittest.TestCase):
    def test_interrupted_verification_exposure_is_replaced(self):
        from hdr_calibration.instrument import exposed_read
        from unittest.mock import Mock, patch

        # Deliberately make the rejected result closer to the target.
        covered, clear = D65 * 105, D65 * 85
        meter = Mock(side_effect=[covered, clear])
        visible = Mock(side_effect=[False, True, False, False, True, True])
        messages = []
        with patch("hdr_calibration.instrument.time.sleep"):
            result = exposed_read(meter, visible, messages.append, 0.2)
        self.assertIs(result, clear)
        self.assertEqual(meter.call_count, 2)
        self.assertEqual([arg.args[0] for arg in visible.call_args_list],
                         ["begin", "begin", "end", "begin", "begin", "end"])
        self.assertEqual(sum("Discarding" in text for text in messages), 1)

    def test_blocked_exposure_is_bounded(self):
        from hdr_calibration.instrument import exposed_read

        with self.assertRaisesRegex(RuntimeError, "obstructed"):
            exposed_read(self.fail, lambda _: False, lambda _: None, 0.2, timeout=0)

    def test_no_extra_measurements_for_clear_exposure(self):
        from hdr_calibration.instrument import exposed_read
        from unittest.mock import Mock, patch

        clear = np.zeros(3)
        meter = Mock(return_value=clear)
        with patch("hdr_calibration.instrument.time.sleep") as sleep:
            self.assertIs(exposed_read(meter, lambda _: True, self.fail, 0.2), clear)
            meter.assert_called_once_with()
            sleep.assert_not_called()

    def test_partial_obstruction(self):
        from hdr_calibration.instrument import confirmed, signal_limits
        from unittest.mock import patch

        raw = np.array([0.12, 0.373, 0.24])
        a = np.array([58.0, 82.0, 29.0])
        b = a * 1.001
        for stage in ["Refine", "Characterize", "Neutral", "Feedback"]:
            limits = signal_limits(stage, np.array([0.5, 1.0, 0.5]), 200.0 * D65, a)
            sequence = iter([raw, a, b])
            log = []
            with patch("hdr_calibration.instrument.time.sleep"):
                actual = confirmed(
                    lambda: next(sequence), limits, lambda msg, row: log.append(row), 0.2
                )
            np.testing.assert_array_equal(actual, b)
            np.testing.assert_array_equal(log, [raw, a, b])

    def test_obstruction_does_not_clear(self):
        from hdr_calibration.instrument import confirmed
        from unittest.mock import patch

        bad = np.zeros(3)
        white = 100.0 * D65
        for repeated in [[bad, bad], [bad, white], [white * 0.8, white]]:
            sequence = iter([bad, *repeated])
            with (
                patch("hdr_calibration.instrument.time.sleep"),
                self.assertRaisesRegex(RuntimeError, "confirmed"),
            ):
                confirmed(lambda: next(sequence), (20.0, 500.0), lambda *args: None, 0.2)

    def test_clean_or_validation_reads_unchanged(self):
        from hdr_calibration.instrument import confirmed, signal_limits

        for block in ["Check", "Characterize", "Neutral", "Feedback", "Refine"]:
            for scale in [0.0, 1.0, 100.0] if block == "Check" else [100.0]:
                raw = scale * D65
                limits = signal_limits(block, np.ones(3), 200.0 * D65, D65 * 100.0)
                sequence = iter([raw])
                self.assertIs(confirmed(lambda: next(sequence), limits, self.fail, 0.2), raw)

    def test_pure_blue_is_measurable(self):
        from hdr_calibration.instrument import signal_limits

        lo, hi = signal_limits("Characterize", np.array([0.0, 0.0, 1.0]), 200.0 * D65, None)
        self.assertLess(lo, 100.0 * P3[2, 2])
        self.assertGreater(lo, 0.37)


if __name__ == "__main__":
    unittest.main()
