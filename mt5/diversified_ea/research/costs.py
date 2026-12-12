"""Cost model used by every simulation in this folder. Edit here, nowhere else.

Broker is not chosen yet; the user is leaning to Blueberry Markets. Figures below are from
Blueberry's own pages read on 2026-12-12:
  * Raw/Direct account: commission $7 per standard lot round turn ($3.50 per side), raw spreads
    apply to XAUUSD.i and the .i FX pairs (blueberrymarkets.com/trading/account-types,
    help-centre article "What account types does Blueberry offer", dated 2026-08-19).
  * XAUUSD contract 100 oz, triple swap on Wednesday, server hours 01:00-23:59
    (help-centre "Top-Traded Products: Standard Account", dated 2026-08-17).
Not published by Blueberry, so ASSUMED until the user reads them off a live MT5 symbol spec:
  * XAUUSD.i typical raw spread: $0.15/oz (the research broker's 2018-2026 M15 median minimum
    spread was $0.08; we pay roughly double for safety).
  * Slippage on stop-order fills (entries and stop-loss exits): $0.05/oz.
  * Swaps: taken from the research broker's spec (_specs.csv): XAUUSD long -12.6 / short -4.6
    points per night, Wednesday x3. Replace with Blueberry's values when known.
"""

GOLD = dict(
    spread=0.15,          # $/oz, paid once per round trip
    commission=0.07,      # $/oz round trip ($7 per 100 oz lot)
    slip_stop=0.05,       # $/oz on every stop-type fill (stop entry, stop-loss exit)
    swap_long=-0.126,     # $/oz per night (12.6 points x 0.01)
    swap_short=-0.046,    # $/oz per night
    swap3_weekday=2,      # Wednesday (Mon=0)
)

# D1 trend module: round-trip cost in basis points of notional, plus swaps from _specs.csv.
# Raw FX majors: ~0.1-0.3 pip spread + $7/lot commission ~ 0.7 pip => ~1 bp on EURUSD. Use 1.5 bp.
TREND_RT_BP = {"FX": 1.5, "XAUUSD": 1.5, "XAGUSD": 6.0}
