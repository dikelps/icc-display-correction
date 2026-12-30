"""Vectorized CIEDE2000 with the display-white and D50 adaptation used here."""

from .gamut import lab
import numpy as np
from numpy import pi, cos, sin, sqrt, hypot, arctan2


def difference(a, b):
    l1, a1, b1 = a.T
    l2, a2, b2 = b.T
    L = (l1 + l2) / 2
    k = (hypot(a1, b1) + hypot(a2, b2)) * 0.5
    adj = 1.5 - 0.5 * sqrt(k**7 / (k**7 + 25**7))
    a1 = a1 * adj
    a2 = a2 * adj
    c1 = hypot(a1, b1)
    c2 = hypot(a2, b2)
    C = (c1 + c2) / 2
    h1 = arctan2(b1, a1) % (2 * pi)
    h2 = arctan2(b2, a2) % (2 * pi)
    h = h2 - h1
    H = (h1 + h2) / 2
    wrap = np.abs(h) > pi
    h = np.where(wrap, h - np.copysign(2 * pi, h), h)
    H = np.where(wrap, H + np.where(H < pi, pi, -pi), H)
    H = np.where(c1 * c2 == 0, h1 + h2, H)
    Hdeg = np.degrees(H)
    T = (
        1
        - 0.17 * cos(H - pi / 6)
        + 0.24 * cos(2 * H)
        + 0.32 * cos(3 * H + pi / 30)
        - 0.20 * cos(4 * H - np.radians(63))
    )
    dl = (l2 - l1) / (1.0 + 0.015 * (L - 50) ** 2 / sqrt(20.0 + (L - 50) ** 2))
    dc = (c2 - c1) / (1.0 + 0.045 * C)
    dh = 2 * sqrt(c1 * c2) * sin(h / 2) / (1.0 + 0.015 * C * T)
    rotation = -2 * sqrt(C**7 / (C**7 + 25**7)) * sin(pi / 3 * np.exp(-(((Hdeg - 275) / 25) ** 2)))
    return sqrt(dl**2 + dc**2 + dh**2 + rotation * dc * dh)


from html import escape
from .radiometry import itp, xyy, P3
from .gamut import mapped


def compare(aim, signal, reading, expected=None):
    """Always use the target D65 white, including for the measured Lab values."""
    z = mapped(aim, signal) if expected is None else expected
    ideal = signal @ P3.T * aim.white
    error = itp(z, reading)

    def distance(x, y):
        return difference(lab(x, white=aim.white), lab(y, white=aim.white))

    return dict(
        requested=xyy(ideal),
        mapped=xyy(z),
        measured=xyy(reading),
        error=error,
        web=distance(ideal, reading),
        change=distance(ideal, z),
        remaining=distance(z, reading),
    )


def report(
    aim, signal, reading, result, screen, version=2, drift=None, expected=None, baseline_passed=None
):
    """An independent spot check. These readings never change the preset."""
    values = compare(aim, signal, reading, expected)
    labels = [
        "Paper white",
        "Black",
        "Dark gray",
        "Gray",
        "Gray",
        "Gray",
        "Light gray",
        "Highlight",
        "Highlight",
        "Neutral peak",
        "Orange",
        "Sky",
        "Sea green",
        "Yellow",
        "Violet",
    ]
    if version == 2:
        labels += [
            "Red",
            "Green",
            "Blue",
            "Warm highlight",
            "Green highlight",
            "Cool highlight",
            "Near black",
            "Near black",
        ]
    labels += ["Paper white"]
    if len(labels) != len(signal):
        raise ValueError("Unrecognized verification chart")
    ids = np.arange(10, 18 if version == 2 else 15)
    name = escape(screen)
    from .radiometry import SRGB_TO_P3, encode

    codes = encode(np.linalg.solve(SRGB_TO_P3, signal[ids].T).T)
    swatches = [
        "#%02x%02x%02x" % tuple(v)
        for v in np.floor(255.0 * np.clip(codes, 0.0, 1.0) + 0.500000001).astype(int)
    ]
    target = values["requested"]
    goal = values["mapped"]
    seen = values["measured"]

    def metric(label, val, unit="cd/m²"):
        return f"<div><dt>{label}</dt><dd>{val}<small>{unit}</small></dd></div>"

    def row(label, fields):
        return (
            '<tr><th scope="row">'
            + label
            + "</th>"
            + "".join("<td>" + s + "</td>" for s in fields)
            + "</tr>"
        )

    def table(columns, rows):
        return (
            '<div class="scroller"><table><thead><tr><th scope="col">'
            + '</th><th scope="col">'.join(columns)
            + "</th></tr></thead><tbody>"
            + "".join(rows)
            + "</tbody></table></div>"
        )

    info = (
        "<dl>"
        + metric("White", f"{result['white'][2]:.1f}")
        + metric("Black", f"{result['black']:.3f}")
        + metric("Peak", f"{result['peak']:.1f}")
        + metric("Median error", f"{result['medianITP']:.2f}", "ΔEᵢₜₚ")
        + "</dl>"
    )
    colors = []
    for j, i in enumerate(ids):
        mark = f'<i style="background:{swatches[j]}"></i>'
        colors.append(
            row(
                mark + labels[i],
                [f"{v[i, 2]:.2f}" for v in (target, goal, seen)]
                + [f"{values[k][i]:.2f}" for k in ("change", "remaining", "web")],
            )
        )
    rgb = table(
        [
            "sRGB color",
            "Requested Y",
            "Mapped Y",
            "Measured Y",
            "Mapping ΔE₀₀",
            "Residual ΔE₀₀",
            "Total ΔE₀₀",
        ],
        colors,
    )
    primaries = ""
    if version == 2:

        def xy(v, i):
            return f"{v[i, 0]:.4f}, {v[i, 1]:.4f}"

        positions = [
            row(labels[i], [xy(v, i) for v in (target, goal, seen)]) for i in [0, 9, 15, 16, 17]
        ]
        primaries = table(["CIE xy", "Requested", "Mapped", "Measured"], positions)
    repeat = ""
    if baseline_passed is False:
        repeat = "<section><h2>Fresh check</h2><p>The original check failed. This report compares all new readings with the saved targets. The original readings remain in the session folder and are excluded from the drift comparison.</p></section>"
    elif drift is not None:
        fields = ["White x", "White y", "White Y", "Black Y", "Peak Y"]
        items = []
        for i, (title, a, b) in enumerate(
            zip(fields, drift["original"], drift["current"], strict=True)
        ):
            p = [5, 5, 2, 3, 2][i]
            items.append(row(title, [f"{a:.{p}f}", f"{b:.{p}f}", f"{b - a:+.{p}f}"]))
        repeat = "<section><h2>Change since calibration</h2>"
        repeat += table(["Value", "Original check", "Recheck", "Change"], items)
        repeat += f"""<p>The median difference between the two readings of each patch was {drift["median"]:.2f} ΔEᵢₜₚ. The largest was {drift["largest"]:.2f}. This includes meter variation and any change in the display or viewing conditions. Y is in cd/m². The checks below compare this run with the target.</p></section>"""
    all_data = []
    for i, tag in enumerate(labels):
        all_data.append(
            row(
                tag,
                [
                    f"{float(signal[i] @ P3[1]) * 203.0:.2f}",
                    f"{goal[i, 2]:.3f}",
                    f"{seen[i, 2]:.3f}",
                    f"{seen[i, 2] - goal[i, 2]:+.3f}",
                    f"{values['error'][i]:.2f}",
                ],
            )
        )
    details = table(["Patch", "Input Y", "Mapped Y", "Measured Y", "Y error", "ΔEᵢₜₚ"], all_data)
    outcome = (
        "The spot checks passed."
        if result["consistent"]
        else "Check the display and measurement setup before using this profile."
    )
    style = """
    :root{color-scheme:light;background:#f2f4f6;color:#1b2e39;font:16px/1.56 -apple-system,BlinkMacSystemFont,sans-serif}
    body{margin:0 auto;padding:32px 18px 55px;max-width:950px}
    h1,h2,dd{letter-spacing:-.025em;line-height:1.2;margin:0}
    h1{font-size:clamp(28px,4vw,43px)}h2{font-size:22px}p{margin:10px 0 17px;max-width:80ch}
    b{color:#006653}section{background:white;margin:14px 0;border:1px solid #d6dfe4;padding:22px;border-radius:14px}
    dl{display:grid;gap:10px;grid-template-columns:repeat(4,1fr)}
    dl div{padding:14px;background:#163a45;border-radius:12px;color:white}dt{font-size:14px;color:#d7eeec}
    dd{font-size:29px;font-weight:580;margin-top:5px}small{font-size:14px;font-weight:450;margin-left:6px}
    .scroller{overflow-x:auto;margin:14px 0}table,dl{font-variant-numeric:tabular-nums}
    table{width:100%;border-collapse:collapse;white-space:nowrap;font-size:14px}th,td{padding:8px;text-align:right;border-bottom:1px solid #e3e9eb}
    thead{background:#eaf1f3}tr th:first-child{text-align:left}tbody tr:hover{background:#f5fafb}
    i{display:inline-block;width:10px;height:10px;border-radius:50%;margin-right:7px}
    @media(max-width:760px){dl{grid-template-columns:repeat(2,1fr)}section{padding:14px}dd{font-size:24px}}
    @media print{body{padding:0;font-size:12px}section,dl div{break-inside:avoid;background:#fff;color:black}dt{color:inherit}td,th{font-size:10px;padding:4px}}
    """
    endpoint = (
        f"The neutral curve reaches this peak at {aim.source_peak:g} cd/m² of source light. "
        if hasattr(aim, "source_peak")
        else ""
    )
    return f"""<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>{name} · HDR spot check</title><style>{style}</style><main>
    <b>3D LUT Display Correction · HDR calibration</b><h1>{name}</h1>
    <p><strong>{outcome}</strong> The {len(labels)} measurements below were taken after loading the corrected preset. They give a quick check at the center of the screen. Use a larger independent chart to evaluate overall accuracy.</p>
    {info}
    {repeat}
    <section><h2>Desktop colors</h2>
    <p>Y is luminance in cd/m². The requested color is the original sRGB target. The mapped color is the goal after allowing for black level and the estimated display gamut. The meter reports the result.</p>
    {rgb}
    <p>Mapping error compares the request with the mapped goal. Residual error compares the goal with the reading. Total error compares the request with the reading. These distances do not add. All three use CIEDE2000 relative to the target D65 white, with Bradford adaptation to D50.</p>
    {primaries}
    <p>For a primary with a large error, compare its luminance and xy separately. A small residual with a large mapping error suggests a gamut limit in the measured profile. A large residual deserves another check of the measurement and fit.</p></section>
    <section><h2>All readings</h2>
    <p>The input scale assigns 203 cd/m² to paper white. The output targets {aim.white:g} cd/m² for that white and {aim.peak:.1f} cd/m² at the neutral peak. {endpoint}All Y values are in cd/m². ΔEᵢₜₚ measures the difference from the mapped goal in HDR and uses a different scale from ΔE₀₀.</p>
    {details}
    <p>The renderer uses linear Display P3 on the selected desktop. These readings do not test a browser’s color handling. The raw XYZ data are in Check.csv alongside this file.</p></section></main></html>"""
