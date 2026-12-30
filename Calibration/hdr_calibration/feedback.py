"""Joint chromatic feedback with the effective trilinear grid as the actuator.

The unknown is a change in drive at each LUT vertex. Project the observed
color residuals into the observable subspace of the local display Jacobian.
In those coordinates the small system is independent of the number of knots.
"""

import numpy as np
from scipy.linalg import cho_factor, cho_solve
from .radiometry import smooth, P3
from .neutral import response, color_xyz
from .gamut import metric, mapped
from .allocation import primaries
from .samples import shuffle
from .covariance import gram, basis3, field


def probes():
    v = primaries()
    # Each fold hides a different intensity for each primary and secondary.
    i = np.arange(len(v))
    fold = (i // 6 + i % 6) % 5
    order = shuffle(i, 87434)
    return v[order], fold[order]


def support(t):
    g = t.grid()
    p = t.source(g)
    normalized = p @ P3[1] * (203.0 / t.aim.source_peak)
    # Every corner of every trilinear cell intersecting the gray axis
    # is frozen, including the faces, edges and extreme vertices.
    w = smooth(1.0, 6.0, np.ptp(g, axis=1)) * (1.0 - smooth(0.70, 1.0, normalized))
    return w


def scales(x):
    return 0.00038 + 0.038 * (x + 0.20 * x.max(1, keepdims=True))


def linearize(t, net, x, y):
    z = mapped(t.aim, x)
    d = t.at(x)
    white = t.aim.white
    J = response(net, d, white) * scales(d)[:, None, :]
    error = color_xyz(z, white) - color_xyz(y, white)
    p = 0.75 - 0.50 * smooth(0.84, 1.9, x.max(1))
    g = metric(z, white) * (np.sqrt(p) * 2.25)[:, None, None]
    q = np.sqrt(1.0 - p)[:, None]
    T = np.concatenate([g @ J[:, :3], q[:, :, None] * J[:, 3:]], axis=1)
    b = np.c_[(g @ error[:, :3, None])[..., 0], q * error[:, 3:]]
    U, S, V = np.linalg.svd(T, full_matrices=False)
    return T, b, U, S[:, :, None] * V


def blockfit(G, A, target, noise, fold):
    n = len(G)
    H = (
        ((A[:, None] @ A.transpose(0, 2, 1)[None]) * G[:, :, None, None])
        .transpose(0, 2, 1, 3)
        .reshape(3 * n, 3 * n)
    )
    H.flat[:: 3 * n + 1] += np.repeat(noise * noise, 3)
    f = cho_factor(H, lower=True, check_finite=False)
    alpha = cho_solve(f, target.ravel(), check_finite=False)
    if fold is None:
        return (A.swapaxes(1, 2) @ alpha.reshape(n, 3, 1))[..., 0]
    # Exact prediction with each observation group excluded.
    inv = cho_solve(f, np.eye(3 * n), check_finite=False)
    pred = target.copy().ravel()
    for k in np.unique(fold):
        hold = np.repeat(fold == k, 3)
        pred[hold] -= np.linalg.solve(inv[np.ix_(hold, hold)], alpha[hold])
    return pred.reshape(n, 3)


def adjust(t, net, x, y, fold):
    w = support(t)
    g = t.position(x)
    weights = basis3(g, t.n) @ w
    T, b, U, A = linearize(t, net, x, y)
    A *= weights[:, None, None]
    target = (U.swapaxes(1, 2) @ b[..., None])[..., 0]

    def norm(v):
        return np.linalg.norm(v, axis=1)

    def loss(v):
        a = norm(v)
        return float(np.mean(np.hypot(a, 0.65) - 0.65) + 0.10 * np.sqrt(np.mean(a * a)))

    def errors(p):
        return b - (U @ p[..., None])[..., 0]

    before = loss(b)
    options = []
    uncertainty = np.hypot(0.12 * norm(b), 0.13)
    for span in (1.8, 2.8, 4.1, 5.6, 7.7):
        k = gram(t.n, g, span)
        for penalty in (0.18, 0.48, 1.0, 2.0, 4.5):
            v = blockfit(k, A, target, np.hypot(uncertainty, penalty), fold)
            for gain in (0.4, 0.65, 0.85, 1.0):
                options.append((loss(errors(v * gain)), span, penalty, gain))
    best = min(o[0] for o in options)
    score, span, penalty, gain = min(
        (o for o in options if o[0] <= best * 1.012 + 1.0e-9), key=lambda o: (-o[2], -o[1], o[0])
    )
    apply = score < 0.96 * before and before > 0.08
    status = dict(
        lossBefore=before, lossFold=score, apply=bool(apply), width=span, ridge=penalty, gain=gain
    )
    if not apply:
        return status
    coeff = blockfit(gram(t.n, g, span), A, target, np.hypot(uncertainty, penalty), None)
    h = field(t.n, g, span, coeff) * gain
    d = t.values.reshape(-1, 3)
    h /= np.power(1.0 + np.sum((h / 2.3) ** 4, axis=1), 0.25)[:, None]
    prop = h * w[:, None] * scales(d)
    if not np.isfinite(prop).all():
        raise ValueError("Invalid color feedback")
    after = np.clip(d + prop, 0.0, 2.97)
    delta = (basis3(g, t.n) @ (after - d)) / scales(t.at(x))
    status["lossModel"] = loss(b - (T @ delta[..., None])[..., 0])
    status["largest"] = float(np.max(abs(prop)))
    # Clipping at the edge of the attainable volume can change the size of
    # a proposed correction. Recheck the bounded step before committing it.
    if status["lossModel"] >= before:
        status["apply"] = False
        return status
    t.values = after.reshape(t.values.shape)
    return status
