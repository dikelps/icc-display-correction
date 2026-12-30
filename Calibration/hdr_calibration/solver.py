"""Invert a measured panel on a progressively refined, regularized lattice."""

import numpy as np
from scipy.ndimage import map_coordinates
from .radiometry import P3, compress
from .gamut import mapped
from .volume import all_points, mean8, spread8, Volume, chunks


def forward(model, aim, t):
    z = mapped(aim, t)
    u = aim.panel.inverse(z)
    return compress(np.clip(u, 0.0, 0.995))


def displacement(v, change, jacobian):
    j = jacobian
    jt = j.transpose(0, 2, 1)
    H = jt @ j
    reg = np.trace(H, axis1=1, axis2=2) * 0.00035 + 1.0e-6
    p = np.linalg.solve(H + np.eye(3) * reg[:, None, None], jt @ change[..., None])[..., 0]
    limit = 0.23 * v.max(1, keepdims=True) + 0.004
    return np.clip(p, -limit, limit)


def direct(op, x, u):
    # A single local Jacobian plus two multi-channel secant updates.
    model = op.model
    err = u - model.channels(x)
    J = model.deriv(x)
    initial = J.copy()
    for _ in range(3):
        p = displacement(x, err, J)
        trial = np.clip(x + p, 0.0, 2.97)
        c = u - model.channels(trial)
        use = np.sum(c * c, axis=1) < np.sum(err * err, axis=1)
        change = (trial - x)[use]
        rem = err[use] - c[use] - (J[use] @ change[..., None])[..., 0]
        J[use] += (
            rem[:, :, None]
            * change[:, None, :]
            / np.maximum(1.0e-10, np.sum(change**2, axis=1)[:, None, None])
        )
        x[use] = trial[use]
        err[use] = c[use]
    bad = np.linalg.norm(err, axis=1) > 0.0035
    if bad.any():
        trial, loss = op.invert(None, n=7, latent=u[bad])
        ids = np.flatnonzero(bad)[np.linalg.norm(loss, axis=1) < np.linalg.norm(err[bad], axis=1)]
        select = np.isin(np.flatnonzero(bad), ids)
        x[ids] = trial[select]
        err[ids] = loss[select]
    return x, initial, err


def preliminary(t, op, run):
    n = (t.n + 1) // 2
    g = all_points(n) * 2.0
    q = t.source(g)
    high = q @ P3[1] >= t.aim.source_peak / 203.0
    peak = op.invert(mapped(t.aim, np.full((1, 3), t.aim.source_peak / 203.0)), n=13)[0][0]
    vals = np.tile(peak, (len(g), 1))

    def initialize(ids):
        u = forward(op.model, t.aim, q[ids])
        vals[ids] = op.invert(None, n=10, latent=u)[0]

    run(initialize, np.flatnonzero(~high))
    vals[0] = 0.0
    z = np.arcsinh(vals / 0.025).reshape((n,) * 3 + (3,))
    target = t.grid()[:, ::-1].T * 0.5
    full = np.column_stack(
        [map_coordinates(c, target, order=3, mode="nearest") for c in np.moveaxis(z, -1, 0)]
    )
    return np.clip(np.sinh(full) * 0.025, 0.0, 2.97), peak


def inverse_field(t, op, workers=1):
    # Each worker reads one immutable response and fills disjoint rows.
    # Finish a complete lattice before using it to initialize the next.
    def run(fill, ids):
        jobs = chunks(ids)
        if workers == 1:
            for batch in jobs:
                fill(batch)
        else:
            from concurrent.futures import ThreadPoolExecutor

            with ThreadPoolExecutor(max_workers=workers) as pool:
                list(pool.map(fill, jobs))

    start, peak = preliminary(t, op, run)
    src = t.source(t.grid())
    active = src @ P3[1] < t.aim.source_peak / 203.0
    out = np.tile(peak, (len(src), 1))
    jac = np.broadcast_to(op.model.deriv(peak[None]), (len(src), 3, 3)).copy()
    loss = np.zeros_like(out)

    def solve_vertices(ids):
        u = forward(op.model, t.aim, src[ids])
        out[ids], jac[ids], loss[ids] = direct(op, start[ids], u)

    run(solve_vertices, np.flatnonzero(active))
    out[0] = 0.0
    t.values = out.reshape(t.values.shape)
    # At cell centers the hardware interpolates in linear drive. The target
    # is curved. Balance measured node accuracy with interpolation accuracy.
    src = t.source(t.grid(center=True))
    active = src @ P3[1] < t.aim.source_peak / 203.0
    xx = t.center().reshape(-1, 3)
    J = mean8(jac.reshape((t.n,) * 3 + (3, 3))).reshape(-1, 3, 3)
    center = np.tile(peak, (len(xx), 1))

    def solve_centers(ids):
        u = forward(op.model, t.aim, src[ids])
        v = xx[ids]
        for _ in range(2):
            err = u - op.model.channels(v)
            v = np.clip(v + displacement(v, err, J[ids]), 0.0, 2.97)
        center[ids] = v

    run(solve_centers, np.flatnonzero(active))
    return jac, loss, center.reshape((t.n - 1,) * 3 + (3,))


def laplacian(v):
    a = np.zeros_like(v)
    for i in range(3):
        x = np.moveaxis(v, i, 0)
        y = np.moveaxis(a, i, 0)
        w = x[:-2] - 2.0 * x[1:-1] + x[2:]
        y[:-2] += w
        y[1:-1] -= 2.0 * w
        y[2:] += w
    w = (v[:-2, :-2, :-2] - 2.0 * v[1:-1, 1:-1, 1:-1] + v[2:, 2:, 2:]) * 0.18
    a[:-2, :-2, :-2] += w
    a[1:-1, 1:-1, 1:-1] -= 2.0 * w
    a[2:, 2:, 2:] += w
    return a


def optimize(t, jac, loss, center, strength=0.056, weight=1.8, iters=15):
    # Linearize drive in a noise-resistant coordinate with bounded curvature
    # at zero, then solve a symmetric positive definite normal equation.
    shape = t.values.shape
    x = t.values.reshape(-1, 3)
    div = np.hypot(x, 0.025)
    J = jac * div[:, None, :]
    H = J.transpose(0, 2, 1) @ J
    H /= np.maximum(0.030, 0.45 * np.maximum(x.mean(1), 0.0001) ** 0.42)[:, None, None] ** 2
    val, V = np.linalg.eigh(H)
    confidence = 0.055 + 0.945 / (1.0 + np.sum(loss * loss, axis=1) / 0.0001)
    value = (0.40 + 2.5 * np.tanh(val / 2.5)) * confidence[:, None]
    H = (V * value[:, None, :]) @ V.transpose(0, 2, 1)
    a = div.reshape(shape)
    avg = mean8(a)
    z = np.arcsinh(t.values / 0.025)

    def mul(k, v):
        return np.einsum("nij,nj->ni", k, v.reshape(-1, 3)).reshape(shape)

    def product(v):
        return mul(H, v) + strength * laplacian(v) + weight * a * spread8(mean8(a * v) / avg**2)

    b = -strength * laplacian(z) + weight * a * spread8((center - t.center()) / avg**2)
    b[0, 0, 0] = 0.0
    pre = np.linalg.inv(H + (18.0 * strength + 0.15 * weight) * np.eye(3))
    u = np.zeros_like(z)
    r = b.copy()
    direction = mul(pre, r)
    d0 = d = np.sum(r * direction)
    for _ in range(iters):
        q = product(direction)
        q[0, 0, 0] = 0.0
        h = d / max(1.0e-20, np.sum(direction * q))
        u += h * direction
        r -= h * q
        c = mul(pre, r)
        updated = np.sum(r * c)
        if updated < d0 * 5.0e-7 or updated < 1.0e-16:
            break
        direction = c + direction * (updated / d)
        d = updated
    t.values = np.clip(0.025 * np.sinh(z + u), 0.0, 2.97)
    t.values[0, 0, 0] = 0.0
    if not np.isfinite(t.values).all():
        raise ValueError("Inverse did not converge")


def build(aim, op, wide=True, progress=lambda msg: None, workers=1):
    t = Volume(aim, wide=wide)
    progress("Solving the inverse at grid points and cell centers")
    j, e, c = inverse_field(t, op, workers)
    progress("Fitting the trilinear volume")
    optimize(t, j, e, c)
    progress("Lookup volume ready")
    return t
