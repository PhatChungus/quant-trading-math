# EvilNeuro_MultiSleeve: diversified gold breakout + D1 trend EA

An original MT5 Expert Advisor in the archetype the project's audit said holds up (several independent stop-entry breakout sleeves, a hard stop on every trade, one position per sleeve, no grid, no martingale, sized from a drawdown budget), plus a weekly volatility-targeted trend book. It is written from scratch from public descriptions and academic research. It contains no code, name, settings or branding of any commercial EA, and it is not a copy of one: nobody outside the vendor can replicate a closed-source EA, and decompiling one would breach its licence.

Educational code, not financial advice. **The validation below does not prove an edge.** Run it on a demo account first.

## What is in this folder

| Path | What it is |
|---|---|
| `EvilNeuro_MultiSleeve.mq5` | The EA. One chart (XAUUSD), needs a **hedging** account. |
| `research/costs.py` | The one cost model every test uses (Blueberry Raw figures where published, assumptions marked). |
| `research/breakout_sim.py` | Bar-by-bar M15 simulator for the three gold sleeves, with pessimistic fill rules. |
| `research/trend_sim.py` | D1 vol-targeted time-series momentum with broker swaps. |
| `research/run_grid.py` | Runs all 36 breakout variants. |
| `research/wf_validate.py` | Walk-forward, losing-day correlation, drawdown-budget sizing, PSR/DSR via `qtmath`. |
| `results/results.json`, `results/portfolio_oos_daily.csv` | Output of the last run. |

The data is the user's own MT5 broker export (M15 XAUUSD 2018-01 to 2026-12, D1 for 45 symbols from 2004-2009 onward, plus live symbol specs for swaps). It is not committed. Set `FQ_DATA` to the folder that holds `m15/` and `d1/`, then run `python research/wf_validate.py` with `qtmath` installed.

## The strategy

All times are broker server time on the usual EET "New York close" clock (gold trades 01:00 to 23:59).

| Sleeve | Setup | Orders | Exit |
|---|---|---|---|
| LON | Asian range, 01:00-10:00 | Stop orders beyond the range, 10:00-15:00 | SL, or flat at 22:45 (no swap) |
| NY | First New York hour, 15:30-16:30 | Stop orders, 16:30-20:00 | SL, TP at 2R, or flat at 22:45 |
| PDB | Previous server day's high and low | Stop orders, 01:15-22:00 | SL, or flat at 22:45 on day 3 (pays swap) |
| TREND | Sign of 21, 63 and 252-day returns, averaged | Rebalanced Monday 01:30 from Friday's close, 25% no-trade buffer | Weight goes to zero or flips; 5×ATR disaster stop on every position |

Breakout entries sit 0.05×ATR14(D1) beyond the level, the stop is 0.5×ATR14(D1), and orders are placed only on the side of the D1 trend (yesterday's close against its 100-day SMA). A drawdown governor tracks the equity peak: risk shrinks linearly from 100% at an 8% drawdown to 50% at 20%, and at 20% everything is flattened and the EA halts until you set `ResetHalt`.

## Validation results (real broker data, costs and swaps included)

**Trial count.** 43 variants were run in total: 36 breakout variants (3 sleeves × 2 stops × 3 targets × trend filter on/off), 6 trend variants (3 lookback sets on two universes), and 1 trend subset (metals only) that I chose *after* seeing the per-symbol results. All 43 go into the Deflated Sharpe.

**Walk-forward.** Anchored and yearly: train on 2018 up to year Y-1, pick each sleeve's best variant by train Sharpe, trade it out of sample in year Y, for Y = 2020 to 2026. The trend book is a fixed rule and is not fitted.

| Out of sample 2020-2026 | Sharpe | PSR(0) | DSR (43 trials) | qtmath verdict |
|---|---|---|---|---|
| LON sleeve | 0.50 | 0.92 | 0.18 | no evidence of edge |
| NY sleeve | 0.27 | 0.76 | 0.07 | no evidence of edge |
| PDB sleeve | 0.44 | 0.89 | 0.14 | no evidence of edge |
| TREND (XAU+XAG) | 0.29 | 0.78 | 0.08 | no evidence of edge |
| **Portfolio, risk-parity** | **0.69** | **0.97** | **0.35** | **no evidence of edge** |

Portfolio by year: 2020 +15.1%, 2021 −9.9%, 2022 −5.1%, 2023 −10.4%, 2024 +14.0%, 2025 +43.6%, 2026 +6.4% (to 3 Dec). Annual return 6.4% at 9.3% volatility, maximum drawdown −33%.

What those numbers say:

1. **Diversification works; the edge is not proven.** Daily correlations between sleeves run from −0.10 to 0.21. On days when at least one breakout sleeve lost, two or more lost on 33% of them, against 28.5% if the sleeves were fully independent. The commercial EA the audit looked at had two sleeves losing together on 72% of its losing days (134 of 186). That flaw is fixed here. What is not fixed is that the individual sleeves are weak.
2. **About 85% of the out-of-sample log return came from 2025**, gold's huge trending year. In 2021-2023, when gold went sideways, the portfolio lost three years running. That matches the warning in the track-record research: every gold breakout system looks good in a bull run.
3. **The drawdown governor would have halted the EA on 22 June 2023**, at −3.7% since 2020, before the 2025 payday. That is the governor doing its job. With a Sharpe this low, a 20% halt and a profitable 2025 cannot both be counted on.
4. **Plain breakouts have no edge on gold.** Without the trend filter, every sleeve averaged between −0.12R and +0.02R net per trade. The edge appears only when trades go with the D1 trend, so these sleeves are really trend-following with an intraday entry.
5. **Costs decide it.** Net average R per trade for LON / NY / PDB: zero cost +0.054 / +0.056 / +0.153; assumed Blueberry Raw +0.027 / +0.028 / +0.116; double that cost +0.003 / +0.005 / +0.077; a Standard-style $0.46 spread with no commission +0.006 / +0.008 / +0.095. **Use a Raw account.** On a Standard account the two intraday sleeves are break-even.
6. **FX trend-following failed on this data.** The 9-symbol book (XAU, XAG and the 7 majors) made Sharpe −0.14 net from 2009 to 2026 (0.04 gross), and the 44-symbol book did worse. Today's swaps, applied across a history that was mostly zero-rate, make the net figure look worse than it was, but even gross is about zero. That is why the EA's default trend universe is XAUUSD and XAGUSD only. **That choice was made after seeing the results.** It is disclosed, and it is counted as a trial.

## Sizing from the drawdown budget

Each sleeve is scaled to the same volatility using its 2018-2019 (pre-test) data. The portfolio is then scaled until the 95th percentile of the one-year maximum drawdown, from a 20-day block bootstrap, equals 15%. The result is the EA's defaults: LON 0.40%, NY 0.40% and PDB 0.25% of equity risked per trade, and a trend vol target of 2.7% per asset. The full-history maximum drawdown (−33%) is twice the one-year 95th percentile, because 2021-2023 was a three-year grind. Size for that, not for the bootstrap.

**Minimum lot check.** Gold's D1 ATR14 was about $111 at the end of November 2026, so the stop (0.5×ATR) is about $55 and one 0.01 lot (1 oz) risks about $55. At 0.25% risk, PDB needs at least $22,000 of equity, and at 0.40% risk LON and NY need at least $13,750. Below that the EA skips the trade and logs why, rather than over-risking. This is the small-account trap the audit flagged.

## Known gaps

- The EA has **not been compiled or run in the MT5 Strategy Tester yet**: this environment has no MetaEditor. The next step is to compile it and run the tester with `TestLogFile` set, then compare its R per trade with `breakout_sim.py` trade by trade.
- Blueberry does not publish its XAUUSD.i raw spread or its swaps. `costs.py` assumes a $0.15 spread and $0.05 slippage on stop fills, and uses the research broker's swaps. Replace them with the live symbol spec.
- The simulator's intrabar rules are pessimistic: when SL and TP fall in the same bar it books the loss, and it skips a day if both stops trigger in one M15 bar. In live trading the EA fills whichever stop is hit first.
- The drawdown-budget scale was fitted on the same 2020-2026 window that is reported. That changes the scale, not the Sharpe.
- 7 years out of sample at a Sharpe of 0.69 gives t ≈ 0.69 × √7 ≈ 1.8, which is not significant before any deflation.
