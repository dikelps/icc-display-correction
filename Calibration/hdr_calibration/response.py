"""Small smooth response models with right- and left-censored observations.

This module uses only NumPy and SciPy. It learns every weight from the
current measurement session. No reference-monitor weights are embedded.
"""

import numpy as np
from scipy.optimize import minimize
from scipy.special import expit
from .radiometry import compress, expand, P3_TO_2020, pq, encode


def features(x, kind):
    m = np.maximum(0.0, x @ P3_TO_2020.T)
    log = np.arcsinh(x / 0.014) - 2.9
    ratio = x * 3 / (x.sum(1, keepdims=True) + 0.075) - 1.0
    p = (pq((x + 0.0006) * 203.0) - 0.345) * 6.0
    s = np.arcsinh(m / 0.06) - 1.9
    if kind == "luminance":
        # Both log luminance and encoded luminance matter when the display
        # responds differently to a primary alone and to colors mixed with it.
        from .radiometry import P3

        y = x @ P3[1, :, None]
        # Preserve slightly negative out-of-gamut components in this feature.
        # The signed asinh response is defined on either side of zero.
        signed = np.arcsinh((x @ P3_TO_2020.T) / 0.06) - 1.9
        balance = x / (x.mean(1, keepdims=True) + 0.025) - 1.0
        return np.c_[p, signed, np.arcsinh(y / 0.033) - 1.85, balance, 0.70 * log, encode(y) - 0.48]
    if kind == "raw":
        return np.c_[log, p, x * 1.4]
    if kind == "mixed":
        return np.c_[s, ratio, p, 0.70 * log, x / 1.6]
    if kind == "curve":
        return np.c_[s, p, log, x / 1.6]
    raise ValueError(kind)


class Net:
    def __init__(self, kind="mixed", width=24, seed=422):
        self.kind = kind
        self.width = width
        self.seed = seed
        F = features(np.zeros((1, 3)), kind).shape[1]
        self.shapes = [(F, width), (width,), (width, width), (width,), (width, 3), (3,)]
        self.sizes = np.cumsum([0] + [np.prod(dim) for dim in self.shapes])

    def unpack(self, p):
        return [p[l:r].reshape(shape) for l, r, shape in zip(self.sizes, self.sizes[1:], self.shapes)]

    def random(self):
        rng = np.random.default_rng(self.seed)
        return np.concatenate(
            [
                (
                    rng.normal(0.0, 0.83 / np.sqrt(dim[0]), dim) if len(dim) == 2 else np.zeros(dim)
                ).ravel()
                for dim in self.shapes
            ]
        )

    def loss(self, p):
        a, u, b, w, c, t = self.unpack(p)
        l = self.feat @ a + u
        m = expit(l)
        q = l * m
        f = q @ b + w
        g = expit(f)
        r = f * g
        err = r @ c + t - self.target
        err = np.where(self.lo, np.maximum(0.0, err), np.where(self.hi, np.minimum(0.0, err), err))
        de = self.weights * err
        val = np.sum(de * err) + self.penalty * (p @ p)
        de *= 2.0
        v = (de @ c.T) * g * (1.0 + f * (1.0 - g))
        h = (v @ b.T) * m * (1.0 + l * (1.0 - m))
        d = np.concatenate(
            [
                (self.feat.T @ h).ravel(),
                h.sum(0),
                (q.T @ v).ravel(),
                v.sum(0),
                (r.T @ de).ravel(),
                de.sum(0),
            ]
        )
        return val, d + 2.0 * self.penalty * p

    def fit(self, x, primary, weight, steps=1100, regularization=2.5e-8, initial=None, prior=None):
        self.feat = features(x, self.kind)
        # Characterize in a square-root light scale. Use the usual
        # compressed drive scale again before evaluating the inverse.
        self.target = compress(primary, 0.5 if self.kind == "luminance" else 0.4)
        self.prior = prior
        if prior is not None:
            self.target -= prior(x)
        self.lo = primary < 0.00003 + 0.0032 * np.maximum(0.0, primary).sum(1, keepdims=True)
        self.hi = primary > 0.988
        self.weights = (
            weight[:, None]
            * (0.01 + np.maximum(0.0, primary).max(1, keepdims=True))
            ** (-0.26 if self.kind == "luminance" else -0.12)
            * (1.0 - 0.35 * self.lo)
        )
        black = x.max(1) == 0.0
        self.lo[black] = False
        self.target[black] = 0.0
        self.weights[black] = 4.0
        self.weights /= len(x) * 3
        self.penalty = regularization
        solution = minimize(
            self.loss,
            self.random() if initial is None else initial,
            method="L-BFGS-B",
            jac=True,
            options={"maxiter": steps, "ftol": 1.0e-13, "gtol": 1.0e-10, "maxcor": 21, "maxls": 40},
        )
        if not np.all(np.isfinite(solution.x)):
            raise ValueError("Response fitting failed")
        self.parameters = solution.x
        self.layers = self.unpack(solution.x)
        self.rmse = np.sqrt(solution.fun)
        return self

    def channels(self, x):
        a, u, b, w, c, t = self.layers
        l = features(x, self.kind) @ a + u
        f = (l * expit(l)) @ b + w
        v = (f * expit(f)) @ c + t
        if self.prior is not None:
            v += self.prior(x)
        if self.kind != "luminance":
            return v
        # Preserve an extrapolating gradient for the inverse in regions
        # where a native primary is clipped. Match the first derivative
        # of the same change of coordinates at zero.
        offset = 0.0006
        light = np.maximum(0.0, v + offset**0.5) ** 2.0 - offset
        derivative = (0.4 * offset ** (-0.6)) / (0.5 * offset ** (-0.5))
        return np.where(v < 0.0, derivative * v, compress(light))


class NeutralResponse:
    """Use the three measured channels of the neutral ramp as a reference.

    At low drive the LCD response has several distinct changes in slope.
    Keep the measured shape in the model and learn the cross-channel error.
    """

    def __init__(self, x, y):
        from scipy.interpolate import PchipInterpolator

        valid = np.ptp(x, axis=1) == 0.0
        axis, idx = np.unique(x[valid, 0], return_index=True)
        v = compress(np.clip(y[valid][idx], 0.0, 1.0), 0.5)
        from scipy.ndimage import gaussian_filter1d

        # Regularize the noisy slopes of a 29-step neutral ramp. This is
        # only the baseline for the residual fit, before building the LUT.
        v = gaussian_filter1d(v, 0.72, axis=0, mode="nearest")
        v[0] = 0.0
        q = np.arcsinh(axis / 0.012)
        self.curves = [PchipInterpolator(q, np.maximum.accumulate(ch)) for ch in v.T]

    def __call__(self, x):
        return np.column_stack([c(v) for c, v in zip(self.curves, np.arcsinh(x / 0.012).T)])


def train_one(work):
    kind, width, index, x, channel, weights, steps, reg, prior = work
    return Net(kind, width, 5538 + index).fit(x, channel, weights, steps, reg, prior=prior)


def local_weight(x):
    """Share the same near-black transition in cross-validation and use.

    The fourth norm is a smooth approximation to the strongest channel,
    independent of the order of RGB. Fade out well inside the low fit's
    0.25 drive limit. These bounds are fractions of EDR drive level 1.
    """
    from .radiometry import smooth

    exposure = np.sum(x**4, axis=1) ** 0.25
    return 1.0 - smooth(0.034716, 0.132, exposure)


class Ensemble:
    def __init__(
        self,
        panel,
        x,
        y,
        reps=(("mixed", 30), ("curve", 31), ("raw", 28)),
        weights=None,
        reg=1.15e-8,
        steps=1360,
        workers=1,
        low_light=False,
        white=105.0,
    ):
        self.panel = panel
        channel = panel.inverse(y)
        if weights is None:
            weights = np.ones(len(x))
        jobs = [
            (kind, width, i, x, channel, weights, steps, reg, None)
            for i, (kind, width) in enumerate(reps)
        ]
        self.shadow_check = None

        def run(execute):
            if low_light:
                from .selection import evaluate

                prior = NeutralResponse(x, channel)
                self.shadow_check = evaluate(execute, panel, x, y, channel, prior, white)
                if self.shadow_check["useLocal"]:
                    use = x.max(1) < 0.25
                    jobs.extend(
                        ("luminance", width, i, x[use], channel[use], weights[use], 4650, reg, prior)
                        for i, width in enumerate((23, 25, 22))
                    )
            return list(execute(train_one, jobs))

        if workers == 1:
            self.models = run(map)
        else:
            from concurrent.futures import ProcessPoolExecutor
            from multiprocessing import get_context

            with ProcessPoolExecutor(max_workers=workers, mp_context=get_context("spawn")) as exe:
                self.models = run(exe.map)
        self.low = self.models[len(reps) :]
        self.models = self.models[: len(reps)]

    def channels(self, x):
        v = sum(n.channels(x) for n in self.models) / len(self.models)
        if self.low:
            alpha = local_weight(x)
            valid = alpha > 0.0
            if valid.any():
                query = x[valid]
                u = sum(n.channels(query) for n in self.low) / len(self.low)
                v[valid] += alpha[valid, None] * (u - v[valid])
        return v

    def predict(self, x):
        p = expand(self.channels(x))
        return self.panel.xyz(np.clip(p, 0.0, 1.003))

    def deriv(self, x):
        d = np.maximum(0.00005, 0.012 * (0.035 * x.max(1, keepdims=True) + x))
        m = np.minimum(3.0, x[:, None, :] + d[:, None, :] * np.eye(3))
        u = np.maximum(0.0, x[:, None, :] - d[:, None, :] * np.eye(3))
        y = self.channels(np.r_[u.reshape(-1, 3), m.reshape(-1, 3)]).reshape(2, len(x), 3, 3)
        return np.swapaxes((y[1] - y[0]) / (m - u).sum(2)[:, :, None], 1, 2)


def trained(panel, x, y, version, workers=1, white=105.0):
    if version == 1:
        return Ensemble(panel, x, y, reg=2.3e-9, steps=2850)
    if version != 2:
        raise ValueError("Unknown calibration version")
    return Ensemble(
        panel,
        x,
        y,
        reps=[("luminance", n) for n in (33, 35, 32)],
        reg=2.3e-9,
        steps=9500,
        workers=workers,
        low_light=True,
        white=white,
    )


class Inverse:
    def __init__(self, estimate, x, y):
        from scipy.interpolate import PchipInterpolator

        self.model = estimate
        self.panel = estimate.panel
        m = estimate.panel.inverse(y)
        gray = (np.ptp(x, axis=1) == 0.0) & (x[:, 0] > 0.0)
        self.curves = []
        self.pure = []

        def build(k, keep):
            idx = np.flatnonzero(keep)
            idx = idx[np.argsort(x[idx, k])]
            v = m[idx, k]
            t = np.maximum.accumulate(np.r_[0.0, v])
            stay = (np.diff(t) > 0.00006) & (v < 0.999)
            ids = idx[stay]
            if len(ids) < 3:
                raise ValueError("Could not characterize the display primary responses")
            return PchipInterpolator(
                np.r_[0.0, m[ids, k], 1.005], np.r_[0.0, x[ids, k], np.max(x[idx, k])]
            )

        for k in range(3):
            self.curves.append(build(k, gray))
            self.pure.append(build(k, (np.count_nonzero(x, axis=1) == 1) & (x[:, k] > 0.0)))

    def seed(self, q):
        r = q.clip(0.0, 1.0)
        mean = r.mean(1, keepdims=True)
        m = r * 0.88 + mean * 0.12
        gray = np.column_stack([f(v) for f, v in zip(self.curves, m.T)])
        color = np.column_stack([f(v) for f, v in zip(self.pure, np.minimum(r, 0.94).T)])
        scale = np.clip((r - mean) / (r + mean + 0.02) * 2.55, 0.0, 1.0)
        return np.clip(gray + (color - gray) * scale, 0.0, 2.965)

    def invert(self, z, guess=None, n=9, latent=None, refresh=3):
        if latent is None:
            q = self.panel.inverse(z)
            values = compress(np.minimum(q, 0.995))
        else:
            values = latent
            q = expand(latent)
        x = self.seed(q) if guess is None else guess.copy()
        e = values - self.model.channels(x)
        for i in range(n):
            if not i % refresh:
                J = self.model.deriv(x)
            jt = np.swapaxes(J, 1, 2)
            gram = jt @ J
            damping = np.trace(gram, axis1=1, axis2=2) * (0.001 if i < 3 else 0.0003) + 2.0e-6
            rhs = jt @ e[..., None]
            step = np.linalg.solve(gram + damping[:, None, None] * np.eye(3), rhs)[..., 0]
            lim = 0.28 * x.max(1, keepdims=True) + 0.006
            step = np.clip(step, -lim, lim)
            trial = np.clip(x + step, 0.0, 2.97)
            candidate = values - self.model.channels(trial)
            worse = np.sum(candidate * candidate, axis=1) > np.sum(e * e, axis=1)
            if np.any(worse):
                trial[worse] = np.clip(x[worse] + step[worse] * 0.4, 0.0, 2.97)
                candidate[worse] = values[worse] - self.model.channels(trial[worse])
            better = np.sum(candidate**2, axis=1) < np.sum(e**2, axis=1)
            diff = trial - x
            rem = (e - candidate) - (J @ diff[..., None])[..., 0]
            J += (
                rem[:, :, None]
                * diff[:, None, :]
                / np.maximum(1.0e-10, np.sum(diff * diff, axis=1)[:, None, None])
            )
            x[better] = trial[better]
            e[better] = candidate[better]
        return x, e
