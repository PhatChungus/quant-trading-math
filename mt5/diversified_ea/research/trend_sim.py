"""D1 volatility-targeted time-series momentum across XAUUSD, XAGUSD and the 7 FX majors.

Data: the user's broker D1 exports (research/data/d1/*.csv) and symbol specs (_specs.csv) for swaps.
Rule (Moskowitz-Ooi-Pedersen / Hurst-Ooi-Pedersen style, nothing fitted):
  signal_i = mean(sign(r_21d), sign(r_63d), sign(r_252d))           in {-1, -1/3, 1/3, 1}
  vol_i    = EWMA std of daily close-to-close returns (span 60), annualised
  weight_i = signal_i * (asset_vol_target / vol_i), capped at 3x notional per asset
  Rebalanced once a week on Friday's close; executed on the next bar (return from the next close),
  and only when the weight moved by more than 25% of its own size (cuts turnover, like the EA).
Costs: round trip bp from costs.py on every unit of turnover, plus the broker's swap every night
(points per lot from _specs.csv, x3 on the spec's triple-swap weekday).
"""
from __future__ import annotations
import os
import numpy as np
import pandas as pd
from costs import TREND_RT_BP

DATA = os.environ.get("FQ_DATA", "/mnt/user-data/uploads/Forex Quant/research/data")
UNIVERSE = ["XAUUSD", "XAGUSD", "EURUSD", "GBPUSD", "USDJPY", "AUDUSD", "USDCAD", "USDCHF", "NZDUSD"]
# Wider universe: everything the broker export has (S-tier upgrade test, counted as its own trial).
WIDE = UNIVERSE + ["XPTUSD", "XPDUSD", "EURGBP", "EURJPY", "EURCHF", "EURAUD", "EURCAD", "EURNZD", "GBPJPY",
                   "GBPCHF", "GBPAUD", "GBPCAD", "GBPNZD", "AUDJPY", "AUDCHF", "AUDCAD", "AUDNZD", "NZDJPY",
                   "NZDCHF", "NZDCAD", "CADJPY", "CADCHF", "CHFJPY", "US500", "USTEC", "US30", "US2000", "DE40",
                   "UK100", "JPN225", "AUS200", "HK50", "FRA40", "EUSTX50"]
INDICES = {"US500", "USTEC", "US30", "US2000", "DE40", "UK100", "JPN225", "AUS200", "HK50", "FRA40", "EUSTX50"}
# Financing where the spec is not in points (indices) or shows 0 (XPT/XPD): ASSUMED, per year of notional.
FALLBACK_SWAP_PA = {"index": (-0.06, -0.01), "metal": (-0.04, -0.01)}
VARIANTS = {"blend": (21, 63, 252), "12m": (252,), "3m": (63,)}   # 3 trials, blend pre-registered


def load_close(universe=UNIVERSE):
    px = {}
    for s in universe:
        d = pd.read_csv(os.path.join(DATA, "d1", s + ".csv"), parse_dates=["time"]).set_index("time")
        px[s] = d.close
    return pd.DataFrame(px).sort_index()


def swaps(px: pd.DataFrame):
    sp = pd.read_csv(os.path.join(DATA, "d1", "_specs.csv")).set_index("symbol")
    out = {}
    for s in px:
        r = sp.loc[s]
        pt = float(r.point)
        if int(r.swap_mode) == 1 and (float(r.swap_long) != 0 or float(r.swap_short) != 0):
            # swap_mode 1 = points per lot per night -> price units per night
            out[s] = (float(r.swap_long) * pt, float(r.swap_short) * pt, int(float(r.swap3)))
        else:
            kind = "index" if s in INDICES else "metal"
            out[s] = ("pa",) + FALLBACK_SWAP_PA[kind] + (int(float(r.swap3)),)
    return out


def simulate(px: pd.DataFrame, lookbacks=(21, 63, 252), asset_vol=0.10, cap=3.0, buffer=0.25,
             start="2006-01-01"):
    px = px.ffill()
    ret = px.pct_change()
    sig = sum(np.sign(px / px.shift(L) - 1) for L in lookbacks) / len(lookbacks)
    sig = sig.where(px.notna())
    vol = ret.ewm(span=60, min_periods=60).std() * np.sqrt(252)
    tgt = (sig * asset_vol / vol).clip(-cap, cap)
    fri = tgt.index.weekday == 4
    w = pd.DataFrame(np.nan, index=tgt.index, columns=tgt.columns)
    cur = pd.Series(0.0, index=tgt.columns)
    rows = []
    for i, dt in enumerate(tgt.index):
        if fri[i]:
            t = tgt.loc[dt].fillna(0.0)
            move = (t - cur).abs() > buffer * cur.abs().clip(lower=1e-9)
            flip = np.sign(t) != np.sign(cur)
            cur = cur.where(~(move | flip), t)
        rows.append(cur.values.copy())
    w = pd.DataFrame(rows, index=tgt.index, columns=tgt.columns)
    held = w.shift(1).fillna(0.0)                      # decided at close t, earns return of t+1
    gross = (held * ret.fillna(0.0))
    turn = w.diff().abs().fillna(w.abs())
    bp = pd.Series({s: TREND_RT_BP.get(s, 3.0 if s in INDICES else 8.0 if s.startswith("XP") else TREND_RT_BP["FX"])
                    for s in px})
    tcost = turn.shift(1).fillna(0.0) * bp / 1e4   # full round-trip bp charged per unit traded (conservative)
    sw = swaps(px)
    swap = pd.DataFrame(0.0, index=px.index, columns=px.columns)
    wd = px.index.weekday
    for s, v in sw.items():
        if v[0] == "pa":
            _, sl, ss, s3 = v
            rate = np.where(held[s] > 0, sl, ss) / 360.0
        else:
            sl, ss, s3 = v
            rate = np.where(held[s] > 0, sl, ss) / px[s].values
        mult = np.where(wd == (s3 - 1) % 7, 3.0, 1.0)  # spec weekday 3 = Wednesday (Sun=0) -> pandas 2
        swap[s] = held[s].abs() * rate * mult
    net = gross - tcost + swap
    out = pd.DataFrame({"gross": gross.sum(axis=1), "net": net.sum(axis=1),
                        "cost": tcost.sum(axis=1), "swap": swap.sum(axis=1)})
    out = out[out.index >= start]
    return out, held[held.index >= start], net[net.index >= start]
