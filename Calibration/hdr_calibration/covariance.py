"""A separable prior for changes in a trilinearly sampled RGB actuator.

Treat the value at each knot as a random variable. The covariance of two
off-grid readings is the separable kernel interpolated at both endpoints.
Predict joint R/G/B changes using the measured local inverse. Use continuous
coordinates in knot units, never rounding a patch to the nearest node.
"""

import numpy as np
from scipy.sparse import csr_matrix
from itertools import product


def basis1(x, n):
    x = np.clip(x, 0.0, n - 1.0)
    k = np.minimum(x.astype(np.int32), n - 2)
    f = x - k
    return csr_matrix(
        (np.c_[1.0 - f, f].ravel(), np.c_[k, k + 1].ravel(), np.arange(0, 2 * len(k) + 1, 2)),
        shape=(len(x), n),
    )


def basis3(x, n):
    x = np.clip(x, 0.0, n - 1.0)
    k = np.minimum(x.astype(np.int32), n - 2)
    f = x - k
    d = np.array(list(product((0, 1), repeat=3)))
    col = (k[:, None, :] + d) @ np.array([1, n, n * n])
    w = np.prod(np.where(d, f[:, None, :], 1.0 - f[:, None, :]), axis=2)
    return csr_matrix((w.ravel(), col.ravel(), np.arange(0, 8 * len(k) + 1, 8)), shape=(len(x), n**3))


def kernel(n, span):
    s = np.arange(n)
    d = np.abs(s[:, None] - s[None, :]) * np.sqrt(5.0) / float(span)
    return (1.0 + d + d * d / 3.0) * np.exp(-d)


def gram(n, g, span):
    K = kernel(n, span)
    cov = np.ones((len(g), len(g)))
    for v in g.T:
        w = basis1(v, n)
        cov *= w @ (w @ K).T
    return cov


def field(n, g, span, a):
    v = (basis3(g, n).T @ a).reshape(n, n, n, 3)
    k = kernel(n, span)
    for j in range(3):
        p = np.moveaxis(v, j, 0)
        u = (k @ p.reshape(n, -1)).reshape(p.shape)
        v = np.moveaxis(u, 0, j)
    return np.ascontiguousarray(v.reshape(-1, 3))
