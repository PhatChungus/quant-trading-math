"""Bar-by-bar simulator for the three XAUUSD breakout sleeves, on real broker M15 bars.

Data: the user's own MT5 broker export (research/data/m15/XAUUSD.csv, 2018-01 to 2026-12,
server time = EET, the usual UTC+2/+3 "New York close" clock). D1 ATR comes from the broker's
D1 file and is always the value known at the previous day's close (no look-ahead).

Sleeves (all one position at a time, OCO pending stop orders, hard SL on every trade):
  LON  box = Asian session 01:00-10:00 server; stops above/below from 10:00 (London open)
       until 15:00; flat 22:45 (before rollover, so no swap).
  NY   box = 15:30-16:30 server (first NY hour incl. 08:30 ET data); stops from 16:30 until
       20:00; flat 22:45.
  PDB  previous server-day high/low breakout; stops from 01:15 until 22:00; held up to 3
       server days (flat 22:45 on day 3); pays swap.
Per trade: entry level = box edge +/- buffer (0.05 x ATR), SL = sl_atr x ATR from entry,
TP = tp_r x SL (None = no TP, exit on time). trend=True only places the order on the side of
the D1 trend (previous close above/below its 100-day SMA). Pessimistic intrabar rules: a bar that touches both
SL and TP is a loss; on the entry bar only the SL can hit; gaps through a level fill at the open.
Costs from costs.py: spread + commission per round trip, slippage on every stop fill, swap.
Output per trade is R = net $/oz divided by the planned SL distance in $/oz.
"""
from __future__ import annotations
import os
import numpy as np
import pandas as pd
from costs import GOLD

DATA = os.environ.get("FQ_DATA", "/mnt/user-data/uploads/Forex Quant/research/data")

SLEEVES = {
    "LON": dict(kind="box", box=(1.0, 10.0), until=15.0, flat=22.75, hold_days=1),
    "NY":  dict(kind="box", box=(15.5, 16.5), until=20.0, flat=22.75, hold_days=1),
    "PDB": dict(kind="prev", box=None, start=1.25, until=22.0, flat=22.75, hold_days=3),
}
GRID = [dict(sl_atr=s, tp_r=t, trend=f) for f in (False, True) for s in (0.25, 0.5) for t in (1.0, 2.0, None)]  # 12 per sleeve


def load_m15():
    d = pd.read_csv(os.path.join(DATA, "m15", "XAUUSD.csv"), parse_dates=["time"])
    d["day"] = d.time.dt.normalize()
    d["h"] = d.time.dt.hour + d.time.dt.minute / 60.0
    return d


def load_d1_atr(n=14):
    d = pd.read_csv(os.path.join(DATA, "d1", "XAUUSD.csv"), parse_dates=["time"]).set_index("time")
    pc = d.close.shift(1)
    tr = pd.concat([d.high - d.low, (d.high - pc).abs(), (d.low - pc).abs()], axis=1).max(axis=1)
    atr = tr.ewm(alpha=1 / n, adjust=False).mean()
    sma = d.close.rolling(100).mean()
    trend = np.sign(d.close - sma)   # +1 above the 100-day SMA, -1 below (known at that day's close)
    out = pd.DataFrame({"atr_prev": atr.shift(1), "hi_prev": d.high.shift(1), "lo_prev": d.low.shift(1),
                        "trend_prev": trend.shift(1)})
    return out


def simulate(m15: pd.DataFrame, d1: pd.DataFrame, sleeve: str, sl_atr: float, tp_r, trend=False,
             buffer_atr=0.05, cost=GOLD) -> pd.DataFrame:
    sp = SLEEVES[sleeve]
    T = m15.time.values; O = m15.open.values; H = m15.high.values; L = m15.low.values
    hr = m15.h.values; day = m15.day.values
    rt_cost = cost["spread"] + cost["commission"]
    slip = cost["slip_stop"]
    # day boundaries
    starts = np.flatnonzero(np.r_[True, day[1:] != day[:-1]])
    ends = np.r_[starts[1:], len(day)]
    trades = []
    pos = None  # dict(side, entry, sl, tp, risk, t0, exit_day_idx, nights)
    for di, (a, b) in enumerate(zip(starts, ends)):
        dts = pd.Timestamp(day[a])
        if dts not in d1.index:
            continue
        row = d1.loc[dts]
        atr = row.atr_prev
        if not np.isfinite(atr) or atr <= 0:
            continue
        orders = None  # (buy_level, sell_level, active_from, until)
        if pos is None:
            if sp["kind"] == "box":
                m = (hr[a:b] >= sp["box"][0]) & (hr[a:b] < sp["box"][1])
                if m.sum() >= max(2, int((sp["box"][1] - sp["box"][0]) * 4 * 0.8)):
                    bh = H[a:b][m].max(); bl = L[a:b][m].min()
                    orders = (bh + buffer_atr * atr, bl - buffer_atr * atr, sp["box"][1], sp["until"])
            else:
                orders = (row.hi_prev + buffer_atr * atr, row.lo_prev - buffer_atr * atr, sp["start"], sp["until"])
        if orders is not None and trend:
            tdir = row.trend_prev
            if not np.isfinite(tdir) or tdir == 0:
                orders = None
            elif tdir > 0:
                orders = (orders[0], -np.inf, orders[2], orders[3])
            else:
                orders = (np.inf, orders[1], orders[2], orders[3])
        for i in range(a, b):
            h = hr[i]
            # --- manage open position
            if pos is not None:
                side = pos["side"]
                exitp = None
                if side > 0:
                    if O[i] <= pos["sl"]:
                        exitp = O[i] - slip
                    elif L[i] <= pos["sl"]:
                        exitp = pos["sl"] - slip
                    elif pos["tp"] is not None and H[i] >= pos["tp"]:
                        exitp = max(pos["tp"], O[i])
                else:
                    if O[i] >= pos["sl"]:
                        exitp = O[i] + slip
                    elif H[i] >= pos["sl"]:
                        exitp = pos["sl"] + slip
                    elif pos["tp"] is not None and L[i] <= pos["tp"]:
                        exitp = min(pos["tp"], O[i])
                if exitp is None and di >= pos["exit_di"] and h >= sp["flat"]:
                    exitp = O[i]
                if exitp is not None:
                    _close(trades, pos, exitp, T[i], rt_cost, cost)
                    pos = None
                    orders = None  # one trade per day per sleeve
                continue
            # --- pending orders
            if orders is None or h < orders[2] or h >= orders[3]:
                continue
            bl_, sl_ = orders[0], orders[1]
            side = 0
            if H[i] >= bl_ and L[i] <= sl_:
                side = 0  # both sides touched inside one bar: ambiguous, skip the day (no fill assumed)
                orders = None
                continue
            if H[i] >= bl_:
                side, fill = 1, max(bl_, O[i]) + slip
            elif L[i] <= sl_:
                side, fill = -1, min(sl_, O[i]) - slip
            if side:
                risk = sl_atr * atr
                stop = fill - side * risk
                tp = fill + side * tp_r * risk if tp_r else None
                pos = dict(side=side, entry=fill, sl=stop, tp=tp, risk=risk, t0=T[i],
                           exit_di=di + sp["hold_days"] - 1, nights=0)
                orders = None
                # entry bar: stop only (pessimistic)
                if (side > 0 and L[i] <= stop) or (side < 0 and H[i] >= stop):
                    _close(trades, pos, stop - side * slip, T[i], rt_cost, cost)
                    pos = None
        # end of server day: position held overnight pays swap
        if pos is not None:
            mult = 3 if dts.weekday() == cost["swap3_weekday"] else 1
            pos["swap"] = pos.get("swap", 0.0) + mult * (cost["swap_long"] if pos["side"] > 0 else cost["swap_short"])
            pos["nights"] += 1
    return pd.DataFrame(trades)


def _close(trades, pos, exitp, t, rt_cost, cost):
    gross = pos["side"] * (exitp - pos["entry"])
    net = gross - rt_cost + pos.get("swap", 0.0)
    trades.append(dict(t0=pd.Timestamp(pos["t0"]), t1=pd.Timestamp(t), side=pos["side"], entry=pos["entry"],
                       exit=exitp, risk=pos["risk"], R_gross=gross / pos["risk"], R=net / pos["risk"],
                       nights=pos["nights"]))


def daily_R(tr: pd.DataFrame, cal: pd.DatetimeIndex) -> pd.Series:
    """Daily R P&L booked on the exit day, on a fixed business-day calendar."""
    if tr.empty:
        return pd.Series(0.0, index=cal)
    s = tr.groupby(tr.t1.dt.normalize()).R.sum()
    return s.reindex(cal, fill_value=0.0)
