"""Draw paper/fig-limits.pdf: client service and backfill time for each recovery limit.
The values are in results/osd1-aborts.txt (64 backfills, runs with no abort), results/stages-n-to-p.txt
(stages N2 and O), and results/stage-r.txt. Usage: python3 fig-limits.py <output file>"""
import sys
import matplotlib; matplotlib.use("Agg")
import matplotlib.pyplot as plt

rows = [  # label, done (%), backfill time (s) of each run, or a (low, high) range
    ("64 backfills", [9.8, 9.5, 8.3, 9.7, 7.4, 8.8, 9.1, 9.6, 8.7, 8.1, 7.3], (171, 196)),
    ("64, limit 0.1", [80, 75], [523, 545]),
    ("1 backfill (stage O)", [71, 66, 23], [376, 368, 407]),
    ("1 backfill (stage R)", [99, 84, 76, 68, 91], [500, 469, 531, 458, 457]),
    ("1, limit 0.1", [100, 100, 100], [1735, 1723, 1619]),
    ("1, limit removed", [100, 100], [1588, 1776]),
    ("1, after a restart", [82], [572]),
]
ink, mark, grid = "#222222", "#2a5d9f", "#d9d9d9"
plt.rcParams.update({"font.size": 8, "font.family": "serif", "axes.edgecolor": "#888888", "axes.linewidth": 0.6})
fig, (a, b) = plt.subplots(1, 2, figsize=(6.6, 2.5), sharey=True, gridspec_kw={"wspace": 0.08})
n = len(rows)
for i, (label, done, time) in enumerate(rows):
    y = n - 1 - i
    a.plot(done, [y] * len(done), "o", ms=5, mfc=mark, mec="white", mew=0.8, alpha=0.9, clip_on=False)
    if isinstance(time, tuple):
        b.plot(time, [y, y], "-", lw=3, color=mark, solid_capstyle="round")
        b.annotate("range of 11 runs", (time[1], y), xytext=(6, 0), textcoords="offset points", va="center", color=ink, fontsize=7)
    else:
        b.plot(time, [y] * len(time), "o", ms=5, mfc=mark, mec="white", mew=0.8, alpha=0.9, clip_on=False)
a.set_yticks(range(n)); a.set_yticklabels([r[0] for r in rows][::-1], color=ink)
a.set_ylim(-0.6, n - 0.4)
a.set_xlim(0, 100); a.set_xlabel("Offered load that the client completed (%)")
b.set_xlim(0, 1900); b.set_xlabel("Time until all PGs are clean (s)")
for ax in (a, b):
    ax.grid(axis="x", color=grid, lw=0.5); ax.set_axisbelow(True)
    for s in ("top", "right", "left"): ax.spines[s].set_visible(False)
    ax.tick_params(length=0, colors=ink)
    ax.axhline(n - 3.5, color="#aaaaaa", lw=0.5, ls=(0, (2, 2)))
fig.savefig(sys.argv[1], bbox_inches="tight")
