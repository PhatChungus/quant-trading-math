"""Run every pre-registered variant (3 sleeves x 6) and save trades. Count = 36 trials."""
import pickle, time
import numpy as np, pandas as pd
from breakout_sim import *
m15 = load_m15(); d1 = load_d1_atr()
res = {}
for s in SLEEVES:
    for g in GRID:
        t0=time.time(); tr = simulate(m15, d1, s, **g); res[(s, g["sl_atr"], g["tp_r"], g["trend"])] = tr
        R = tr.R; yrs = (tr.t1.max()-tr.t0.min()).days/365.25
        print(f"{s:4s} T{int(g['trend'])} sl{g['sl_atr']} tp{g['tp_r']}: n {len(tr):4d} ({len(tr)/yrs:5.1f}/yr) win {(R>0).mean():.2f} "
              f"avgR net {R.mean():+.3f} gross {tr.R_gross.mean():+.3f} PF {R[R>0].sum()/-R[R<0].sum():.2f} totR {R.sum():+6.1f}  {time.time()-t0:.0f}s", flush=True)
pickle.dump(res, open("/tmp/claude-0/grid.pkl","wb"))
