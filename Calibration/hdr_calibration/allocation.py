"""Choose the second set of colors before measuring the response.

Spend a fixed part of the chart on pure primaries and combinations with a
channel at zero. Random samples alone almost never land in these regions.
"""

from itertools import permutations
import numpy as np
from .radiometry import SRGB_TO_P3, P3, encode, decode, unpq, pq
from .samples import spectrum, mix, shuffle


def spread(x, count):
    if count == len(x):
        return x
    q = encode(x)
    j = np.argmin(np.linalg.norm(q - q.mean(0), axis=1))
    distance = np.full(len(q), np.inf)
    selected = []
    for _ in range(count):
        selected.append(j)
        distance = np.minimum(distance, np.sum((q - q[j]) ** 2, axis=1))
        j = int(distance.argmax())
    return x[selected]


def hues(rgb):
    return np.unique(list(permutations(rgb)), axis=0)


def primaries():
    # Full rotations of the hue hexagon in the sRGB desktop.
    rays = np.r_[hues((1.0, 0.0, 0.0)), hues((1.0, 1.0, 0.0))]
    points = np.vstack([rays * s for s in np.linspace(0.295, 0.984, 5)])
    return decode(points) @ SRGB_TO_P3.T


def bright_colors(source_peak):
    # Sample in PQ along lines of constant hue above paper white.
    # Cap the brightest channel separately from luminance so there are
    # several useful exposures of low-luminance colors such as blue.
    samples = []
    for middle, fractions in [(0.0, (0.125, 0.625)), (1.0, (0.125, 0.625)), (0.43, (0.75,))]:
        for ray in hues((1.0, middle, 0.0)):
            hi = min(6100.0, (0.90625 * source_peak) / (P3[1] @ ray))
            p = pq(218.0) + np.asarray(fractions) * (pq(hi) - pq(218.0))
            samples.extend(ray[None, :] * (unpq(p) / 203.0)[:, None])
    return np.array(samples)


def measured_colors(peak):
    desktop = spread(spectrum(90, 940333), 60)
    high = spread(mix(40, 443, 1.0, 7.5), 28)
    low = mix(15, 2029, 0.012, 0.20) @ SRGB_TO_P3.T
    return shuffle(np.vstack([desktop, high, low, primaries(), bright_colors(peak)]), 63354)
