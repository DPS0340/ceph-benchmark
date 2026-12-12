"""Draw paper/fig-time.pdf: the rate of the client for each second of a whole backfill (stage U).
Input: results/stage-u/rate-per-second.csv. Usage: python3 fig-time.py <csv> <output file>"""
import csv, sys, collections
import matplotlib; matplotlib.use("Agg")
import matplotlib.pyplot as plt
rows = collections.defaultdict(list)
for r in csv.DictReader(open(sys.argv[1])):
    rows[r["run"]].append((int(r["second_from_backfill_start"]), float(r["reads_per_s"]) + float(r["writes_per_s"])))
panels = [("U-1-default", "1 backfill, no recovery class limit (run U-1, backfill 708 s)", 708),
          ("U-3-lim10", "1 backfill, recovery class limit 0.1 (run U-3, backfill 1868 s)", 1868)]
ink, mark, grid = "#222222", "#2a5d9f", "#d9d9d9"
plt.rcParams.update({"font.size": 8, "font.family": "serif", "axes.edgecolor": "#888888", "axes.linewidth": 0.6})
fig, axes = plt.subplots(2, 1, figsize=(6.6, 3.0), sharex=True, sharey=True, gridspec_kw={"hspace": 0.35})
for ax, (run, title, dur) in zip(axes, panels):
    x = [s for s, _ in rows[run]]; y = [v for _, v in rows[run]]
    ax.axvspan(0, dur, color="#f1f1f1", lw=0)
    ax.axhline(2000, color="#999999", lw=0.5, ls=(0, (2, 2)))
    ax.plot(x, y, lw=0.5, color=mark)
    ax.set_title(title, loc="left", fontsize=8, color=ink)
    ax.set_ylim(0, 4200); ax.set_yticks([0, 2000, 4000]); ax.set_xlim(-30, 1960)
    ax.grid(axis="y", color=grid, lw=0.4); ax.set_axisbelow(True)
    for s in ("top", "right"): ax.spines[s].set_visible(False)
    ax.tick_params(length=2, colors=ink)
axes[0].annotate("target rate", (1940, 2000), xytext=(0, 4), textcoords="offset points", ha="right", fontsize=7, color=ink)
axes[1].set_xlabel("Time from the start of the backfill (s)"); fig.supylabel("Requests per second", fontsize=8, x=0.03)
fig.savefig(sys.argv[2], bbox_inches="tight")
