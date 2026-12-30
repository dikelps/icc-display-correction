"""Two measurement passes, a device solve and a check through the preview."""

from dataclasses import dataclass, replace
import numpy as np
from .radiometry import source_limits, Aim, Primaries, itp, xyy, grays, decode, SRGB_TO_P3
from .gamut import mapped
from . import samples
from .response import Ensemble, Inverse, trained
from .solver import build


@dataclass(frozen=True)
class Settings:
    white: float = 105.0
    peak: float = 365.0
    source_peak: float = 1600.0
    wide: bool = True
    n_mix: int = 60
    mixed: tuple = (90, 40, 15)
    grays: int = 34
    extend: int = 48
    version: int = 2
    extra: int = 10
    chart: str = "central"

    def aim(self):
        return Aim(self.white, self.peak, self.source_peak)

    def counts(self):
        return (
            len(samples.ramp()) + self.n_mix,
            len(intended_colors(self)) + self.grays + 3,
            self.extend + self.extra + (30 if self.version == 2 else 0),
            len(checks(self.source_peak, self.version)),
        )


def intended_colors(cfg):
    if cfg.version == 1:
        return samples.secondary(*cfg.mixed)
    if cfg.version != 2 or cfg.chart != "central":
        raise ValueError("Unsupported profile chart")
    from .allocation import measured_colors

    return measured_colors(cfg.source_peak)


def initial(cfg):
    a = samples.ramp()
    b = samples.starter(cfg.n_mix)
    x = np.vstack([a, b])
    return x, ["axis"] * len(a) + ["mixed"] * len(b)


def usable(x, z):
    if z.shape != x.shape or not np.isfinite(z).all():
        raise ValueError("Invalid readings")
    references = z[np.all(x == 1.0, axis=1), 1]
    if not len(references) or np.ptp(references) > 0.04 * np.mean(references):
        raise ValueError(
            "The level of the fixed patch changed by more than 4%. Check for thermal drift or dimming."
        )
    dark = z[np.all(x == 0.0, axis=1), 1]
    if (
        len(dark) < 2
        or dark.mean() > 0.03 * references.mean()
        or np.ptp(dark) > max(0.06, 0.22 * dark.mean())
    ):
        raise ValueError("Black readings look inconsistent. Check the diffuser and meter placement.")
    if np.max(z[:, 1]) < 70.0:
        raise ValueError("Low measured peak. Check HDR and the colorimeter.")
    neutral = z[(np.ptp(x, axis=1) == 0.0) & (x[:, 0] > 1.10), 1]
    if not len(neutral) or neutral.max() <= 1.04 * references.mean():
        raise ValueError(
            "No meaningful highlight headroom above EDR 1. Check HDR mode and tone mapping."
        )
    gray = np.ptp(x, axis=1) == 0.0
    rise = z[gray, 1][np.argsort(x[gray, 0])]
    if np.min(np.diff(rise)) < -0.05 * rise.max():
        raise ValueError("Grayscale is not monotonic. Check the display and repeat.")


def resolve_goal(cfg, x, z, automatic=False):
    usable(x, z)
    cap = cfg.aim()
    panel = Primaries(x, z)
    top = np.max(z[np.ptp(x, axis=1) == 0.0, 1])
    cap.peak = min(float(top), cap.peak)
    if automatic:
        peak = min(cap.peak, panel.ceiling())
        low, high = source_limits(cap.white, peak, float(panel.black[1]))
        # Keep the usual 1600-nit endpoint whenever possible. Round inward
        # only when the allowed interval includes a whole number of nits.
        if np.ceil(low) <= np.floor(high):
            low, high = np.ceil(low), np.floor(high)
        cap.source_peak = float(np.clip(1600.0, low, high))
        cfg = replace(cfg, source_peak=cap.source_peak)
    return cfg, cap.measure(panel)


def goal(cfg, x, z):
    return resolve_goal(cfg, x, z)[1]


def refine(cfg, x, z, aim):
    fit = Ensemble(aim.panel, x, z, steps=920)
    op = Inverse(fit, x, z)
    extras = intended_colors(cfg)
    intended = np.r_[extras, samples.grays_for(cfg.grays, peak=cfg.source_peak)]
    drive, error = op.invert(mapped(aim, intended), n=10)
    if not np.isfinite(drive).all() or np.median(np.linalg.norm(error, axis=1)) > 0.012:
        raise ValueError(
            "Cannot find a stable inverse. Check instrument settings and disable dynamic contrast."
        )
    labels = ["color"] * len(extras) + ["neutral"] * cfg.grays
    half = len(drive) // 2
    layout = np.r_[np.ones((1, 3)), drive[:half], np.ones((1, 3)), drive[half:], np.ones((1, 3))]
    return layout, ["anchor"] + labels[:half] + ["anchor"] + labels[half:] + ["anchor"], intended


def solve(cfg, aim, data, progress, workers=1):
    (x1, y1), (x2, y2) = data
    x = np.r_[x1, x2]
    y = np.r_[y1, y2]
    usable(x, y)
    progress("Learning the measured RGB response")
    model = trained(aim.panel, x, y, cfg.version, workers, aim.white)
    op = Inverse(model, x, y)
    return build(aim, op, cfg.wide, progress, workers), model


def feedback_chart(cfg, aim):
    from .neutral import levels

    axis = levels(aim, cfg.extend, cfg.extra)
    if cfg.version == 1:
        return "Neutral", axis, ["feedback"] * len(axis), None
    from .feedback import probes

    patches, fold = probes()
    # Bracket the entire optical correction with two identical whites.
    chart = np.vstack([axis[:-1], patches, axis[-1]])
    labels = ["gray"] * (len(axis) - 1) + ["color"] * len(patches) + ["gray"]
    return "Feedback", chart, labels, fold


def close_loop(cfg, t, model, chart, y, fold):
    from . import neutral, feedback

    if chart.shape != y.shape or not np.isfinite(y).all():
        raise ValueError("Incomplete or invalid optical feedback")
    is_gray = np.ptp(chart, axis=1) < 1.0e-10
    xg, yg = chart[is_gray], y[is_gray]
    report = dict(neutralBefore=check_gray(t, xg, yg))
    if fold is not None:
        xc, yc = chart[~is_gray], y[~is_gray]
        color_error = itp(mapped(t.aim, xc), yc)
        if not np.isfinite(color_error).all() or np.median(color_error) > 12.0:
            raise ValueError("Check active preview, meter, patch colors and display settings.")
        report["colorAdjustment"] = feedback.adjust(t, model, xc, yc, fold)
    report["adjustment"] = neutral.adjust(t, model, xg, yg, version=cfg.version)
    return report


def check_gray(t, x, y):
    z = mapped(t.aim, x)
    white = x[:, 0] == 1.0
    if (
        np.max(np.abs(y[white, 1] - t.aim.white)) > 0.08 * t.aim.white
        or np.ptp(y[white, 1]) > 0.04 * t.aim.white
    ):
        raise ValueError(
            "The measured paper white did not match the preview. Check the active screen, patches and meter."
        )
    if np.median(itp(z, y)) > 8.0:
        raise ValueError("The preview response is inconsistent with the measured panel.")
    return dict(medianITP=float(np.median(itp(z, y))), white=xyy(y[white]).mean(0).tolist())


def checks(peak=1600.0, version=2):
    # Independent end checks include floor, paper white, roll-off and colors.
    gray = grays(
        np.array([203.0, 0.0, 4.3, 17.0, 54.0, 111.0, 287.0, 502.0, 890.0, min(10000.0, 1.12 * peak)])
        / 203.0
    )
    color = (
        decode(
            np.array(
                [
                    [0.73, 0.42, 0.19],
                    [0.17, 0.56, 0.83],
                    [0.3, 0.72, 0.53],
                    [0.89, 0.85, 0.26],
                    [0.54, 0.32, 0.67],
                ]
            )
        )
        @ SRGB_TO_P3.T
    )
    if version == 1:
        return np.r_[gray, color, grays([1.0])]
    # Exercise all sRGB primaries, three highlight mixtures and the toe.
    # The chart is not passed to any fit, including gray feedback.
    primary = np.eye(3) @ SRGB_TO_P3.T
    highlights = (
        np.array([[1.0, 0.29, 0.07], [0.07, 1.0, 0.29], [0.29, 0.07, 1.0]])
        * min(732.0, 0.85 * peak)
        / 203.0
    )
    return np.r_[gray, color, primary, highlights, grays([0.54 / 203.0, 1.58 / 203.0, 1.0])]


def validate(aim, x, y, expected=None):
    goal = mapped(aim, x) if expected is None else expected
    error = itp(y, goal)
    white = xyy(y[np.all(x == 1.0, axis=1)]).mean(0)
    floor = y[np.all(x == 0.0, axis=1), 1].mean()
    data = dict(
        white=white.tolist(),
        black=float(floor),
        peak=float(np.max(y[:, 1])),
        medianITP=float(np.median(error)),
        maxITP=float(np.max(error)),
        number=len(x),
    )
    good = (
        np.linalg.norm(white[:2] - [0.3127, 0.329]) <= 0.004
        and abs(white[2] / aim.white - 1.0) < 0.03
        and floor < aim.floor + 0.05
        and data["medianITP"] < 4.0
        and data["maxITP"] < 15.0
        and abs(data["peak"] / aim.peak - 1.0) < 0.06
    )
    data["consistent"] = bool(good)
    return data
