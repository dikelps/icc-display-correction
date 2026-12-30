"""Closed-loop white balance and luminance feedback on the active LUT."""

import numpy as np
from scipy.interpolate import CubicSpline
from scipy.linalg import solve
from .radiometry import ict, smooth, grays, pq, unpq
from .gamut import mapped, lab, metric
from .samples import shuffle


def levels(aim, count, extra=0):
    if count < 24:
        raise ValueError("Need at least 24 neutral controls")
    n = min(count - 16, max(7, int(0.27 * count)))
    lo = max(aim.floor * 1.63, aim.white * 0.00255)
    bottom = unpq(np.linspace(pq(lo), pq(0.986 * aim.white), count - n - 3)) / aim.white
    last = max(0.95 * aim.source_peak, 0.5 * (203.0 + aim.source_peak))
    top = unpq(np.linspace(pq(203.0), pq(last), n + 1)[1:]) / 203.0
    points = shuffle(np.r_[bottom, top], 1138)
    if extra:
        # Interleave new points in the largest gaps in PQ near black.
        lo = pq(max(0.018, 1.033 * aim.floor))
        hi = pq(min(0.079 * aim.white, 6.9))
        v = pq(points * aim.white)
        v = np.sort(v[(v > lo) & (v < hi)])
        if len(v) == 0 or extra < 2:
            raise ValueError("Invalid low-light sampling range")
        u = [lo, (lo + v[0]) * 0.5]
        while len(u) < extra:
            a = np.sort(np.r_[lo, u, v, hi])
            j = np.argmax(np.diff(a))
            u.append(0.5 * (a[j] + a[j + 1]))
        points = shuffle(np.r_[points, unpq(np.array(u)) / aim.white], 41722)
    return grays(np.r_[1.0, points, aim.source_peak / 203.0, 1.0])


def sensitivity(y):
    # PQ change for one unit of relative light at this luminance.
    z = np.maximum(0.001, y)
    return (pq(z * 1.01) - pq(z * 0.99)) / 0.02


def color_xyz(y, white):
    return np.c_[lab(y, white=white), ict(y)]


def response(net, x, white):
    step = np.maximum(0.000035, (x + 0.05 * x.max(1, keepdims=True)) * 0.007)
    hi = x[:, None, :] + np.eye(3) * step[:, None, :]
    lo = np.maximum(0.0, x[:, None, :] - np.eye(3) * step[:, None, :])
    y = net.predict(np.r_[lo.reshape(-1, 3), hi.reshape(-1, 3)])
    v = color_xyz(y, white).reshape(2, len(x), 3, 6)
    return ((v[1] - v[0]) / (hi - lo).sum(2)[:, :, None]).transpose(0, 2, 1)


def design(t, net, x, y, version=2):
    a = t.aim
    goal = mapped(a, x)
    pos = t.position(x)[:, 0]
    raw = t.at(x)
    J = response(net, raw, a.white)
    u = np.arange(t.n)
    neutral = t.values[u, u, u]
    if version == 1:
        scale = 0.01 * np.maximum(0.006, neutral.mean(1))
    else:
        # Equal relative changes in drive are less visible near black.
        # Express the smoothness penalty in approximately perceptual units.
        brightness = a.tone(t.source(u))[0] + a.floor
        scale = 0.01 * np.maximum(0.002, neutral.mean(1))
        scale *= np.clip(sensitivity(a.white) / sensitivity(brightness), 1.0, 5.0)
    top = int(np.ceil(t.position(np.array([a.source_peak / 203.0]))[0]))
    ids = np.arange(2 if version == 1 else 1, top)
    basis = np.eye(t.n)[:, ids]
    B = CubicSpline(u, basis, axis=0, bc_type="natural")(pos)
    weight = smooth(0.60, 1.3, goal[:, 1] / a.white)
    p = 0.80 - 0.72 * weight
    if version >= 2:
        # Give ICtCp more influence in the low end of the image.
        low = smooth(0.0, 0.32, np.maximum(0.0, goal[:, 1] / a.white) ** 0.58)
        p *= 0.17 + 0.83 * low
    C = metric(goal, a.white) * (2.25 * np.sqrt(p))[:, None, None]
    C[:, 0, :] *= (1.68 + 0.45 * smooth(0.2, 0.94, goal[:, 1] / a.white))[:, None]
    e = color_xyz(goal, a.white) - color_xyz(y, a.white)
    W = np.sqrt(1.0 - p)[:, None]
    if version >= 2:
        W = W * np.array([1.55, 1.0, 1.0])
    D = np.concatenate([C @ J[:, :3], J[:, 3:] * W[:, :, None]], axis=1)
    delta = np.c_[(C @ e[:, :3, None])[..., 0], W * e[:, 3:]]
    M = (D[:, :, :, None] * (B * scale[ids])[:, None, None, :]).reshape(len(x), 6, -1)
    if version == 1:
        strength = smooth(1.05 * a.floor, max(0.63, 3.2 * a.floor), goal[:, 1]) ** 0.46
        strength *= 0.72 + 0.28 * smooth(3.0, 12.0, goal[:, 1])
    else:
        strength = 0.68 + 0.32 * smooth(a.floor, 2.0 * a.floor + 1.0, goal[:, 1])
    strength[x[:, 0] == 1.0] = 2.6
    strength *= 1.0 - smooth(0.90 * a.source_peak, a.source_peak, x[:, 0] * 203.0)
    P = np.vstack([np.diff(basis, n=2, axis=0), 0.35 * np.diff(basis, axis=0), 0.13 * basis])
    T = np.kron(np.eye(3), P)
    return M * strength[:, None, None], delta * strength[:, None], scale, ids, T.T @ T


def fit(M, b, R, k):
    h = R * k * k + np.eye(R.shape[0]) * 0.006
    w = np.ones(len(b))
    for _ in range(3):
        A = (M * w[:, None, None]).reshape(-1, len(h))
        e = (b * w[:, None]).ravel()
        coeff = solve(A.T @ A + h, A.T @ e, assume_a="pos")
        err = np.linalg.norm(M @ coeff - b, axis=1)
        w = np.sqrt(np.minimum(1.0, 1.7 / np.maximum(err, 1.0e-8)))
    return coeff


def adjust(t, net, x, y, width=2.55, version=2):
    order = x[:, 0].argsort()
    x = x[order]
    y = y[order]
    M, b, scale, ids, R = design(t, net, x, y, version)

    def score(err):
        return float(np.mean(np.hypot(np.linalg.norm(err[x[:, 0] != 1.0], axis=1), 0.8) - 0.8))

    best = []
    sweep = np.geomspace(0.17, 8.0, 11) if version == 1 else np.geomspace(0.125, 8.0, 13)
    for k in sweep:
        pred = np.zeros_like(b)
        for fold in range(5):
            hold = (np.arange(len(x)) % 5 == fold) & (x[:, 0] != 1.0)
            pred[hold] = M[hold] @ fit(M[~hold], b[~hold], R, k)
        for alpha in [0.0, 0.55, 0.72, 0.87, 0.96, 1.0]:
            best.append((score(b - alpha * pred), -k, alpha))
    minimum = min(best)[0]
    scored, neg, a = min([v for v in best if v[0] <= minimum * 1.012], key=lambda v: v[1:])
    q = fit(M, b, R, -neg).reshape(3, -1).T
    controls = np.zeros((t.n, 3))
    if version == 1:
        controls[ids] = np.clip(q * a, -9.0, 9.0) * scale[ids, None]
    else:
        # Bound corrections to avoid extrapolating the local derivative.
        base = t.values[ids, ids, ids]
        limit = 0.013 + 0.078 * np.minimum(scale[ids, None] * 100 / np.maximum(0.002, base), 4.0)
        limit *= base
        controls[ids] = np.clip(q * a * scale[ids, None], -limit, limit)
    info = dict(lossBefore=score(b), crossValidatedLoss=scored, weight=a, regularizer=float(-neg))
    if version >= 2:
        controls, info["shadowPenalty"] = shadow_controls(t, net, x, y, scale, ids, controls)
    delta = t.along_axis(controls, width)
    if not np.isfinite(delta).all():
        raise ValueError("Invalid feedback")
    t.apply(delta)
    return info


def shadow_controls(t, net, x, y, scale, ids, regular):
    """Estimate the low end without inverting a nearly flat derivative.

    Use measured light to find the required drive directly. Estimate the
    remaining hue error from a damped local Jacobian around this new drive.
    """
    from scipy.interpolate import PchipInterpolator

    a = t.aim
    drive = t.at(x)
    target = mapped(a, x)
    observed = np.vstack([a.panel.black, y])
    levels = np.r_[np.zeros((1, 3)), drive]
    # Repeated meter codes at black carry no information about slope.
    keep = np.r_[True, np.diff(np.maximum.accumulate(observed[:, 1])) > 1.0e-6]
    if keep.sum() < 7:
        raise ValueError("Too few distinct gray readings")

    def light(v):
        return np.sqrt(np.maximum(v - a.floor, 0.0))

    measured = light(observed[keep, 1])
    interp = PchipInterpolator(measured, np.c_[levels, observed][keep], axis=0)
    match, pred = np.split(interp(np.minimum(measured[-1], light(target[:, 1]))), 2, axis=1)
    size = 0.015 * np.maximum(0.002, match.mean(1))
    J = response(net, match, a.white) * size[:, None, None]
    H = J.transpose(0, 2, 1) @ J
    e = color_xyz(target, a.white) - color_xyz(pred, a.white)
    rhs = J.transpose(0, 2, 1) @ e[..., None]
    ridge = 0.006 * np.trace(H, axis1=1, axis2=2) + 0.008
    off = np.linalg.solve(H + np.eye(3) * ridge[:, None, None], rhs)[..., 0] * size[:, None]

    # The diagonal of a trilinear cell is cubic. Fit changes at the knots
    # in the same basis the app evaluates, pinned to zero at the floor.
    u = np.arange(t.n)
    luma = a.tone(t.source(u))[0] + a.floor
    end = min(0.40 * a.white, max(40.0 * a.floor, 0.065 * a.white))
    mask = x[:, 0] * a.white < 2.0 * end
    if mask.sum() < 6:
        raise ValueError("Too few readings near black")
    knots = np.eye(t.n)[:, ids]
    B = CubicSpline(u, knots, axis=0, bc_type="natural")(t.position(x[mask])[:, 0])
    span = scale[ids] * (1.0 + 3.0 * max(0.03, a.floor) / np.maximum(0.03, luma[ids]))
    w = 0.018 * np.maximum(0.0015, drive[mask].mean(1, keepdims=True))
    A = B * span / w
    b = (match - drive + off)[mask] / w
    D = np.vstack([np.diff(knots, 2, axis=0), 0.2 * np.diff(knots, axis=0), 0.055 * knots])
    # Select the curvature penalty by leave-one-out prediction.
    runs = []
    for k in np.geomspace(0.08, 4.0, 11):
        H = A.T @ A + k * k * (D.T @ D) + np.eye(len(ids)) * 0.001
        inv = solve(H, A.T, assume_a="pos")
        residual = (A @ inv @ b - b) / np.maximum(0.02, 1.0 - np.diag(A @ inv))[:, None]
        runs.append((np.mean(np.hypot(residual, 1.0) - 1.0), k, inv @ b))
    _, k, values = min(runs, key=lambda r: r[0])
    low = np.zeros_like(regular)
    low[ids] = values * span[:, None]
    limit = (0.075 + 0.87 * np.sqrt(a.floor / np.maximum(a.floor + 1.0e-6, luma)))[:, None]
    bound = limit * np.maximum(0.002, t.values[u, u, u])
    low = np.clip(low, -bound, bound)
    weight = 1.0 - smooth(end * 0.33, end, luma)
    return regular + weight[:, None] * (low - regular), float(k)
