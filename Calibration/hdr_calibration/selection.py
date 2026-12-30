"""Choose the near-black model using only the two existing raw passes.

This is a model selection step. The 24 optical checks on the final
correction are never observations in these comparisons.
"""

import numpy as np
from .response import Net, local_weight
from .radiometry import expand, itp
from .gamut import lab
from .spot_report import difference


def groups(x):
    # Only hold out mixed colors. The pure channels and neutral ramp must
    # stay in the fitting set because the two priors are derived from them.
    expose = np.linalg.norm(x, 4, axis=1)
    ids = np.flatnonzero((x.min(1) > 0.0) & (np.ptp(x, axis=1) > 0.001) & (expose < 0.119))
    result = np.full(len(x), -1, int)
    rng = np.random.default_rng(34132)
    ids = ids[np.argsort(expose[ids])]
    for j in range(0, len(ids), 3):
        s = ids[j : j + 3]
        result[s] = rng.permutation(3)[: len(s)]
    return result


def withheld(work):
    # Fit abbreviated models for comparison only. The final fit below uses
    # all readings, three independent models and a larger iteration budget.
    x, p, fold, k, prior = work
    hold = fold == k
    fit = ~hold
    near = fit & (x.max(1) < 0.25)

    def estimate(mask, width, steps, baseline=None):
        net = Net("luminance", width, 5538)
        net.fit(x[mask], p[mask], np.ones(mask.sum()), steps, 2.3e-9, prior=baseline)
        return net.channels(x[hold])

    base = estimate(fit, 33, 2900)
    low = estimate(near, 23, 1900, prior)
    alpha = local_weight(x[hold])
    return base, base + alpha[:, None] * (low - base)


def compare(original, local, parts):
    # Require agreement across brightness-stratified folds and protect
    # against a negligible advantage on an already smooth display.
    gains = [float(np.mean((original - local)[parts == k])) for k in range(3)]
    before = float(original.mean())
    after = float(local.mean())
    apply = min(gains) > 0.0 and before - after > max(0.10, 0.10 * before)
    return dict(useLocal=apply, count=len(parts), baseLoss=before, localLoss=after, foldGains=gains)


def evaluate(execute, panel, x, y, channel, prior, white):
    g = groups(x)
    used = g >= 0
    if used.sum() < 30:
        return dict(useLocal=False, count=int(used.sum()))
    preds = execute(withheld, [(x, channel, g, k, prior) for k in range(3)])
    loss = np.zeros((len(x), 2))
    for k, pair in enumerate(preds):
        test = g == k
        actual = y[test]
        reference = lab(actual, white=white)
        for j, latent in enumerate(pair):
            pred = panel.xyz(np.clip(expand(latent), 0.0, 1.003))
            web = difference(lab(pred, white=white), reference)
            absolute = itp(pred, actual)
            # A robust score for choosing a fit. The report keeps both metrics separate.
            loss[test, j] = np.hypot(np.hypot(2.0 * web, absolute), 0.6) - 0.6
    return compare(*loss[used].T, g[used])
