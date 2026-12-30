"""Deterministic sample geometry shared by live measurement and simulation."""

import numpy as np
from scipy.stats import qmc
from .radiometry import pq, unpq, grays, SRGB_TO_P3, decode
from itertools import permutations


def stratified(n, seed):
    # Latin strata for the highest signal, the weaker components and orientation.
    src = qmc.LatinHypercube(4, seed=seed).random(n)
    return src


def shuffle(x, seed):
    q = x.copy()
    np.random.default_rng(seed).shuffle(q)
    return q


def mix(samples, seed, lo=0.016, hi=1.64):
    v = stratified(samples, seed)
    # Work in a single ordered wedge, permuting all channels.
    peak = np.exp(np.log(lo) + v[:, 0] * np.log(hi / lo))
    rate = 0.055 + 0.945 * v[:, 1]
    colors = np.c_[np.ones(len(v)), rate, rate * v[:, 2] ** 1.7]
    orientations = np.array(list(permutations(range(3))))
    mask = orientations[(np.arange(len(v)) % 6)]
    return peak[:, None] * np.take_along_axis(colors, mask, axis=1)


def ramp():
    # A roughly uniform increase in log light with extra control around SDR white.
    u = np.r_[np.geomspace(0.004, 2.97, 28), 1.0]
    p = np.r_[np.geomspace(0.008, 1.7, 13), 2.96]
    second = np.geomspace(0.024, 1.42, 7)
    x = np.vstack(
        [
            grays(u),
            *[p[:, None] * v for v in np.eye(3)],
            *[second[:, None] * v for v in 1.0 - np.eye(3)],
        ]
    )
    return np.vstack([np.ones(3), np.zeros(3), shuffle(x, 4178), np.zeros(3), np.ones(3)])


def starter(count=60):
    # Reserve most of the first mixed colors for the intended SDR image.
    low = count * 2 // 3
    x = np.vstack([mix(low, 4034, 0.014, 0.66), mix(count - low, 1881, 0.51, 2.22)])
    return shuffle(x, 3022)


def spectrum(n, k):
    # Work in continuously valued, unrounded sRGB. Avoid targeting any browser chart.
    v = stratified(n, k)
    a = v[:, :3]
    near = np.arange(n) % 7 == 0
    a[near] = np.clip(v[near, 3:4] * 0.86 + 0.1 + (a[near] - 0.5) * 0.25, 0.0, 1.0)
    return decode(a) @ SRGB_TO_P3.T


def secondary(sdr=90, high=40, low=15):
    y = spectrum(sdr, 940333)
    extra = mix(high, 443, 1.0, 7.5)
    shadows = mix(low, 2029, 0.012, 0.20) @ SRGB_TO_P3.T
    return shuffle(np.vstack([y, extra, shadows]), 4555)


def grays_for(n, axis=0, peak=1600.0):
    # Vary input in a perceptual code. Always measure the reference white.
    # End below the plateau except for the peak control.
    if n < 14:
        raise ValueError("Need at least 14 gray measurements")
    high = max(5, int(n * 0.27))
    low = n - high
    t = (np.arange(low - 1) + 0.35 + 0.42 * (axis % 2)) / (low - 1)
    upper = (np.arange(high - 1) + 0.36 + 0.34 * (axis % 2)) / (high - 1)
    vals = np.r_[
        unpq(pq(0.62) + (pq(199.0) - pq(0.62)) * t),
        203.0,
        unpq(pq(203.0) + (pq(peak) - pq(203.0)) * upper),
        peak,
    ]
    return grays(vals / 203.0)
