"""Walk-forward validation, losing-day correlation, drawdown-budget sizing and PSR/DSR via qtmath.

Run:  python wf_validate.py            (writes ../results/validation.md and results.json)

Trial accounting (every variant ever run in this folder, for the Deflated Sharpe):
  breakout grid   3 sleeves x 2 SL x 3 TP x 2 trend-filter = 36
  trend module    3 lookback sets on the 9-symbol core + 3 on a 44-symbol wide universe = 6
  trend subset    metals-only (XAUUSD+XAGUSD), chosen AFTER seeing per-symbol results  = 1
  total N_TRIALS = 43
"""
from __future__ import annotations
import json, os
import numpy as np
import pandas as pd
import qtmath as qm
from qtmath.check import check_strategy
import breakout_sim as bs
import trend_sim as ts

N_TRIALS = 43
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "results")
os.makedirs(OUT, exist_ok=True)
TEST_YEARS = list(range(2020, 2027))


def sharpe(x):
    x = np.asarray(x, float)
    return 0.0 if x.std() == 0 else x.mean() / x.std() * np.sqrt(252)


def maxdd(r):
    eq = np.cumprod(1 + np.asarray(r))
    return float((eq / np.maximum.accumulate(eq) - 1).min())


def block_boot_dd(r, horizon=252, n=4000, block=20, q=0.95, seed=7):
    """95th percentile of the max drawdown over `horizon` days, stationary-ish block bootstrap."""
    rng = np.random.default_rng(seed)
    r = np.asarray(r); L = len(r); dds = np.empty(n)
    for k in range(n):
        idx = np.concatenate([np.arange(s, s + block) % L for s in rng.integers(0, L, horizon // block + 1)])[:horizon]
        dds[k] = maxdd(r[idx])
    return float(np.quantile(dds, 1 - q))


def main():
    m15 = bs.load_m15(); d1 = bs.load_d1_atr()
    cal = pd.bdate_range("2018-01-02", m15.time.max().normalize())
    # ---------------- breakout sleeves: run full grid once
    runs = {}
    for s in bs.SLEEVES:
        for g in bs.GRID:
            tr = bs.simulate(m15, d1, s, **g)
            runs[(s, g["sl_atr"], g["tp_r"], g["trend"])] = (tr, bs.daily_R(tr, cal))
    # ---------------- anchored walk-forward per sleeve
    wf = {}; picks = {}
    for s in bs.SLEEVES:
        keys = [k for k in runs if k[0] == s]
        oos = []
        for y in TEST_YEARS:
            tr_mask = cal.year < y
            best = max(keys, key=lambda k: sharpe(runs[k][1][tr_mask]))
            picks.setdefault(s, []).append((y, best[1:]))
            oos.append(runs[best][1][cal.year == y])
        wf[s] = pd.concat(oos)
    # fixed "final" variant for the EA = the one walk-forward picked for the last test year
    final = {s: picks[s][-1][1] for s in bs.SLEEVES}
    # ---------------- trend module (metals only; core9 reported for honesty)
    px_m = ts.load_close(["XAUUSD", "XAGUSD"])
    tm, held_m, _ = ts.simulate(px_m, (21, 63, 252), start="2006-01-01")
    px_c = ts.load_close(ts.UNIVERSE)
    tc, _, _ = ts.simulate(px_c, (21, 63, 252), start="2009-01-01")
    trend = tm.net.reindex(cal).fillna(0.0)
    # ---------------- per-sleeve stats (WF OOS, 2020+)
    oos_idx = cal[cal.year >= TEST_YEARS[0]]
    sleeves = {f"BO_{s}": wf[s].reindex(oos_idx).fillna(0.0) for s in bs.SLEEVES}   # units: R per day
    sleeves["TREND"] = trend.reindex(oos_idx)                                      # units: return at 10%/asset
    # risk parity on the TRAIN window (2018-2019) vols where available, else full-period vol of the trend
    pre = cal[cal.year < TEST_YEARS[0]]
    vol_pre = {f"BO_{s}": runs[(s,) + final[s]][1].reindex(pre).std() for s in bs.SLEEVES}
    vol_pre["TREND"] = trend.reindex(pre).std()
    # scale each sleeve to the same daily vol, then the portfolio to a drawdown budget
    unit = pd.DataFrame({k: 0.01 * v / vol_pre[k] for k, v in sleeves.items()})   # each sleeve ~1% daily vol
    port_unit = unit.mean(axis=1)
    budget = 0.15
    # DD is not linear in leverage once compounding bites: solve for the scale by bisection
    lo, hi = 0.01, 5.0
    for _ in range(30):
        mid = (lo + hi) / 2
        if -block_boot_dd((port_unit * mid).values, n=1500) > budget:
            hi = mid
        else:
            lo = mid
    k = lo
    port = port_unit * k
    weights = {name: 0.01 * k / len(unit.columns) / vol_pre[name] for name in unit.columns}
    # weights for BO sleeves are 'fraction of equity per 1R' = risk per trade
    # ---------------- correlation of losses (the Gold Reaper flaw)
    bo = pd.DataFrame({s: wf[s].reindex(oos_idx).fillna(0.0) for s in bs.SLEEVES})
    loss_days = (bo < 0).sum(axis=1)
    any_loss = loss_days >= 1
    co_loss = float((loss_days[any_loss] >= 2).mean())
    corr = unit.corr().round(2)
    # same-day co-loss for independent sleeves with these loss frequencies (null expectation)
    p = (bo < 0).mean()
    from itertools import combinations
    p_any = 1 - np.prod(1 - p)
    p_two = p_any - sum(p[i] * np.prod([1 - p[j] for j in p.index if j != i]) for i in p.index)
    co_loss_null = float(p_two / p_any)
    # ---------------- qtmath checks
    chk_port = check_strategy(port.values, 252, n_trials=N_TRIALS)
    chk = {name: check_strategy((unit[name]).values, 252, n_trials=N_TRIALS) for name in unit.columns}
    chk_tc = check_strategy(tc.net[tc.index >= "2009-01-01"].values / 4, 252, n_trials=N_TRIALS)
    chk_tm_full = check_strategy(tm.net.values / 4, 252, n_trials=N_TRIALS)
    res = dict(
        n_trials=N_TRIALS, picks={s: [(y, list(map(str, v))) for y, v in picks[s]] for s in picks},
        final_variants={s: dict(sl_atr=v[0], tp_r=v[1], trend=v[2]) for s, v in final.items()},
        sleeve_oos_sharpe={k: round(sharpe(v), 2) for k, v in unit.items()},
        sleeve_trades_per_year={s: round(len(runs[(s,) + final[s]][0]) / 8.9, 1) for s in bs.SLEEVES},
        port=dict(sharpe=round(sharpe(port), 2), ann_ret=round(port.mean() * 252, 4), ann_vol=round(port.std() * np.sqrt(252), 4),
                  maxdd=round(maxdd(port), 4), dd95_1y=round(block_boot_dd(port.values), 4),
                  yearly={int(y): round(float((1 + g).prod() - 1), 4) for y, g in port.groupby(port.index.year)}),
        risk_per_trade_pct={k: round(v * 100, 3) for k, v in weights.items() if k.startswith("BO_")},
        trend_scale=round(weights["TREND"], 3),
        corr=corr.to_dict(), co_loss_share=round(co_loss, 3), co_loss_null=round(co_loss_null, 3),
        check_port={k: chk_port[k] for k in ("sharpe", "psr", "dsr", "min_track_record", "verdict")},
        check_sleeves={n: {k: c[k] for k in ("sharpe", "psr", "dsr", "verdict")} for n, c in chk.items()},
        check_trend_core9_2009_2026={k: chk_tc[k] for k in ("sharpe", "psr", "dsr", "verdict")},
        check_trend_metals_2006_2026={k: chk_tm_full[k] for k in ("sharpe", "psr", "dsr", "verdict")},
    )
    json.dump(res, open(os.path.join(OUT, "results.json"), "w"), indent=1, default=float)
    port.to_csv(os.path.join(OUT, "portfolio_oos_daily.csv"), header=["ret"])
    print(json.dumps(res, indent=1, default=float))


if __name__ == "__main__":
    main()
