"""Interpolation geometry for the app's two FP16 color cubes."""

from pathlib import Path
import json, shutil
import numpy as np
from scipy.ndimage import map_coordinates
from scipy.interpolate import CubicSpline
from .radiometry import encode, decode, pq, smooth, P3


def all_points(side, offset=0.0):
    return np.indices((side,) * 3, dtype=np.int16).reshape(3, -1).T[:, ::-1].astype(float) + offset


def chunks(a, step=8000):
    for i in range(0, len(a), step):
        yield a[i : i + step]


def rgb_file(cube):
    rgba = np.ones((*cube.shape[:-1], 4), "<f2")
    rgba[..., :3] = cube
    return rgba


def axis(aim, side=117, cube=81):
    # Sample a convex mix of perceptual input and output lightness plus
    # uniform code steps. Cover the full linear P3 range through 10,000 nits.
    if (side, cube) not in ((65, 65), (117, 81)):
        raise ValueError("Unrecognized lookup geometry")
    code = np.arange(side) * 3.0 / 64.0
    x = decode(code[:65])
    out = aim.tone(x)[0] + aim.floor
    a = pq(out) - pq(out[0])
    b = pq(aim.white * x + aim.floor) - pq(aim.floor)
    # Keep nearly 40 of 64 intervals below diffuse white and reserve pitch
    # beyond the neutral ceiling for isolated primaries.
    interior = 0.34 * a / a[-1] + 0.41 * b / b[-1] + 0.25 * code[:65] / 3.0
    if side == 65:
        return code, 64.0 * interior
    ext = pq(203.0 * decode(code[64:]))
    return code, np.r_[64.0 * interior, 64.0 + (cube - 65.0) * (ext[1:] - ext[0]) / (ext[-1] - ext[0])]


class Volume:
    def __init__(self, aim, wide=True):
        self.aim = aim
        self.side, self.n, self.factor = (117, 81, 1.6) if wide else (65, 65, 1.0)
        code, coord = axis(aim, self.side, self.n)
        self.code = code
        norm = self.factor * (self.n - 1)
        self.file = (coord / norm).astype("<f2")
        self.coord = self.file.astype(float) * norm
        self.values = np.zeros((self.n,) * 3 + (3,))
        if np.min(np.diff(self.coord)) <= 0:
            raise ValueError("Nonmonotonic lookup coordinate")

    def grid(self, center=False):
        return all_points(self.n - int(center), 0.5 if center else 0.0)

    def source(self, grid):
        return decode(np.interp(grid, self.coord, self.code))

    def position(self, linear):
        return np.interp(encode(linear), self.code, self.coord)

    def at(self, linear):
        g = self.position(linear)[:, ::-1].T
        return np.column_stack(
            [map_coordinates(v, g, order=1, mode="nearest") for v in np.moveaxis(self.values, -1, 0)]
        )

    def write(self, dest, amplitude=0.0075):
        dest = Path(dest)
        if dest.suffix != ".hdrlut":
            raise ValueError("Choose an .hdrlut package")
        if not np.isfinite(self.values).all() or self.values.min() < 0.0 or self.values.max() > 2.98:
            raise ValueError("Invalid display drive")
        if np.any(self.values[0, 0, 0]):
            raise ValueError("Physical black must have zero drive")
        if not 0 <= amplitude <= 0.01:
            raise ValueError("Invalid dither amplitude")
        cfg = dict(workingColorSpace="displayP3")
        if self.n != 65:
            cfg["layout"] = dict(
                shaperSide=self.side,
                lutSide=self.n,
                domain=float(self.code[-1]),
                lutInputScale=self.factor,
            )
        raw = self.values / (1.0 - 0.5 * amplitude)
        dest.mkdir()
        if amplitude:
            cfg["dither"] = dict(amplitude=amplitude, scale=0.5)
            shutil.copyfile(Path(__file__).parent / "Dither.r8", dest / "Dither.r8")
        rgb_file(raw).tofile(dest / "LUT.rgba16f")
        array = np.ones((self.side,) * 3 + (4,), "<f2")
        array[..., 0] = self.file[None, None, :]
        array[..., 1] = self.file[None, :, None]
        array[..., 2] = self.file[:, None, None]
        array.tofile(dest / "Shaper.rgba16f")
        (dest / "Preset.json").write_text(json.dumps(cfg, indent=2) + "\n")
        return dest

    def center(self):
        return mean8(self.values)

    def along_axis(self, delta, width=2.55):
        # Reproduce a natural cubic on gray exactly in the trilinear hardware
        # basis. At an edge or face of each diagonal cell, a third of the
        # derivative defines the corresponding Bernstein coefficient.
        g = self.grid()
        m = g.mean(1)
        spread = np.ptp(g, axis=1)
        curve = CubicSpline(np.arange(self.n), delta, axis=0, bc_type="natural")
        effect = curve(m)
        for k in (1, 2):
            keep = (spread == 1.0) & (g.sum(1) % 3 == k)
            j = m[keep].round().astype(int)
            effect[keep] = delta[j] + (1.0 if k == 1 else -1.0) * curve(j, 1) / 3.0
        d2 = np.maximum(0.0, ((g - m[:, None]) ** 2).sum(1) - 2.0 / 3.0)
        falloff = np.exp(-0.5 * d2 / width**2)
        coefficient = np.where(spread <= 1.0, 1.0, falloff * smooth(0.0, 3.0, g.min(1)))
        coefficient *= 1.0 - smooth(
            0.90 * self.aim.source_peak, self.aim.source_peak, (self.source(g) @ P3[1]) * 203.0
        )
        return (effect * coefficient[:, None]).reshape(self.values.shape)

    def apply(self, delta):
        self.values = np.clip(self.values + delta, 0.0, 2.97)
        self.values[0, 0, 0] = 0.0


def mean8(x):
    q = (x[:-1] + x[1:]) * 0.5
    q = (q[:, :-1] + q[:, 1:]) * 0.5
    return (q[:, :, :-1] + q[:, :, 1:]) * 0.5


def spread8(x):
    def split(z, axis):
        a = np.moveaxis(z, axis, 0)
        y = np.zeros((len(a) + 1,) + a.shape[1:])
        y[1:] += a
        y[:-1] += a
        return np.moveaxis(y * 0.5, 0, axis)

    return split(split(split(x, 0), 1), 2)
