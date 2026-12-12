//+------------------------------------------------------------------+
//|                                     EvilNeuro_MultiSleeve.mq5    |
//|   Original multi-sleeve gold breakout + D1 trend EA.             |
//|                                                                  |
//|   Written from scratch from public research only (no code, name  |
//|   or settings of any commercial EA). Archetype: several          |
//|   independent stop-entry breakout sleeves with a hard SL on every |
//|   trade, one position per sleeve, no grid, no martingale, no      |
//|   averaging, sized from a drawdown budget, plus a weekly          |
//|   volatility-targeted time-series-momentum book.                 |
//|                                                                  |
//|   Sleeves on the chart symbol (XAUUSD), server clock = EET/NY-close|
//|     LON : Asian box 01:00-10:00, OCO stops 10:00-15:00, flat 22:45 |
//|     NY  : box 15:30-16:30, OCO stops 16:30-20:00, TP 2R, flat 22:45|
//|     PDB : previous-day high/low stops 01:15-22:00, held <= 3 days |
//|     entry = level +/- 0.05 x ATR14(D1), SL = 0.5 x ATR14(D1),      |
//|     only the side of the D1 trend (close vs SMA100), per research.|
//|   TREND: sign of 21/63/252-day returns (averaged), sized to a     |
//|     per-asset vol target with EWMA(60) vol, rebalanced Monday     |
//|     01:30 from Friday's close, 25% no-trade buffer, 5 x ATR       |
//|     disaster SL on every position.                                |
//|   Risk : equity-peak drawdown governor. Risk scales down linearly |
//|     from DDScaleStartPct, everything flattens and halts at        |
//|     DDHaltPct until ResetHalt is set.                             |
//|                                                                  |
//|   Validation: mt5/diversified_ea/research (walk-forward, PSR/DSR  |
//|   via qtmath). Verdict there: NOT proven. Demo/paper first.       |
//|   Educational code, not financial advice.                        |
//+------------------------------------------------------------------+
#property copyright "Evil Neuro Lazy Quant Empire"
#property version   "1.00"

#include <Trade\Trade.mqh>
CTrade trade;

input group "=== RISK BUDGET ==="
input double RiskLON_Pct      = 0.40;   // LON sleeve: % of equity lost if SL hits
input double RiskNY_Pct       = 0.40;   // NY sleeve: % of equity lost if SL hits
input double RiskPDB_Pct      = 0.25;   // PDB sleeve: % of equity lost if SL hits
input double TrendVolPct      = 2.7;    // TREND: annualised vol target per asset, % of equity (0 = off)
input double TrendMaxLev      = 0.8;    // TREND: max notional per asset, x equity
input double DDScaleStartPct  = 8.0;    // Drawdown from equity peak where risk starts shrinking
input double DDHaltPct        = 20.0;   // Drawdown that flattens everything and halts
input bool   ResetHalt        = false;  // Set true once to clear a halt and reset the equity peak
input double MaxSpreadPts     = 60;     // Don't place breakout orders above this spread (points)
input ulong  MagicBase        = 666900; // LON=+1, NY=+2, PDB=+3, TREND=+10

input group "=== SLEEVES (XAUUSD = chart symbol) ==="
input bool   UseLON           = true;
input bool   UseNY            = true;
input bool   UsePDB           = true;
input double SL_ATR           = 0.5;    // Stop distance, x ATR14(D1)
input double BufferATR        = 0.05;   // Entry beyond the level, x ATR14(D1)
input double NY_TP_R          = 2.0;    // NY take-profit in R (0 = none)
input double LON_TP_R         = 0.0;    // LON take-profit in R (0 = none, exit on time)
input double PDB_TP_R         = 0.0;    // PDB take-profit in R (0 = none)
input int    PDB_HoldDays     = 3;      // PDB: close at FlatTime on this server day (1 = same day)
input bool   TrendFilter      = true;   // Only trade the side of close vs SMA(TrendSMA) on D1
input int    TrendSMA         = 100;
input int    ServerShiftHours = 0;      // Add to all session times if your broker clock is not EET/NY-close

input group "=== TREND BOOK ==="
input string TrendSymbols     = "XAUUSD,XAGUSD"; // FX majors tested poorly 2009-2026; add at your own risk
input int    TrendRebalHour   = 1;      // Monday server hour (minute 30) to rebalance
input double TrendBuffer      = 0.25;   // Only trade when target differs by more than this fraction
input double TrendStopATR     = 5.0;    // Disaster SL, x ATR20(D1)

input group "=== TEST ==="
input string TestLogFile      = "";     // Tester only: trade log CSV in Common\Files ("" = off)

//--- session times (decimal server hours, before ServerShiftHours)
const double LON_BOX_A = 1.0, LON_BOX_B = 10.0, LON_UNTIL = 15.0;
const double NY_BOX_A  = 15.5, NY_BOX_B = 16.5, NY_UNTIL = 20.0;
const double PDB_FROM  = 1.25, PDB_UNTIL = 22.0;
const double FLAT_TIME = 22.75;

enum SLEEVE { S_LON = 1, S_NY = 2, S_PDB = 3 };
string   tsyms[];
datetime lastTrendWeek = 0;
datetime lastSetup[4];          // day the sleeve's orders were placed
string   GV_PEAK, GV_HALT;

//+------------------------------------------------------------------+
int OnInit()
{
   if(AccountInfoInteger(ACCOUNT_MARGIN_MODE) != ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
   {
      Print("MultiSleeve: needs a HEDGING account (sleeves hold independent positions on one symbol)");
      return INIT_FAILED;
   }
   if(SL_ATR <= 0 || DDHaltPct <= DDScaleStartPct) return INIT_PARAMETERS_INCORRECT;
   trade.SetDeviationInPoints(30);
   GV_PEAK = "MS_" + IntegerToString(MagicBase) + "_peak";
   GV_HALT = "MS_" + IntegerToString(MagicBase) + "_halt";
   if(ResetHalt || !GlobalVariableCheck(GV_PEAK))
   {
      GlobalVariableSet(GV_PEAK, AccountInfoDouble(ACCOUNT_EQUITY));
      GlobalVariableSet(GV_HALT, 0);
   }
   string parts[];
   int n = StringSplit(TrendSymbols, ',', parts);
   ArrayResize(tsyms, 0);
   for(int i = 0; i < n; i++)
   {
      string s = parts[i]; StringTrimLeft(s); StringTrimRight(s);
      if(s == "" || !SymbolSelect(s, true)) continue;
      int k = ArraySize(tsyms); ArrayResize(tsyms, k + 1); tsyms[k] = s;
   }
   ArrayInitialize(lastSetup, 0);
   EventSetTimer(30);
   PrintFormat("MultiSleeve: risk LON %.2f NY %.2f PDB %.2f %%, trend %.1f%% vol on %d symbols, halt at %.1f%% DD",
               RiskLON_Pct, RiskNY_Pct, RiskPDB_Pct, TrendVolPct, ArraySize(tsyms), DDHaltPct);
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   EventKillTimer();
   if(TestLogFile != "" && MQLInfoInteger(MQL_TESTER) && !MQLInfoInteger(MQL_OPTIMIZATION)) WriteTestLog();
}

void OnTick()  { Process(); }
void OnTimer() { Process(); }

//+------------------------------------------------------------------+
//| helpers                                                          |
//+------------------------------------------------------------------+
double ServerHour()
{
   MqlDateTime t; TimeToStruct(TimeTradeServer(), t);
   return t.hour + t.min / 60.0 - ServerShiftHours;
}

datetime Today() { return iTime(_Symbol, PERIOD_D1, 0); }

ulong Magic(int sleeve) { return MagicBase + (ulong)sleeve; }

double TrueRange(const string s, int k)
{
   double h = iHigh(s, PERIOD_D1, k), l = iLow(s, PERIOD_D1, k), pc = iClose(s, PERIOD_D1, k + 1);
   return MathMax(h - l, MathMax(MathAbs(h - pc), MathAbs(l - pc)));
}

// Wilder ATR (EWMA alpha 1/n) of completed bars ending at `shift`, like research/breakout_sim.py
double WilderATR(const string s, int n, int shift)
{
   int warm = n * 10, first = shift + warm;
   if(Bars(s, PERIOD_D1) < first + n + 3) return 0;
   double atr = 0;
   for(int k = first + n; k > first; k--) atr += TrueRange(s, k);
   atr /= n;
   for(int k = first; k >= shift; k--) atr = (atr * (n - 1) + TrueRange(s, k)) / n;
   return atr;
}

int TrendDir(const string s)
{
   if(!TrendFilter) return 0;                    // 0 = both sides allowed
   double sum = 0;
   for(int k = 1; k <= TrendSMA; k++) { double c = iClose(s, PERIOD_D1, k); if(c <= 0) return 99; sum += c; }
   double c1 = iClose(s, PERIOD_D1, 1), sma = sum / TrendSMA;
   return c1 > sma ? 1 : (c1 < sma ? -1 : 99);  // 99 = no trade
}

double LossPerLot(const string s, double dist)
{
   double px = SymbolInfoDouble(s, SYMBOL_BID), profit = 0;
   if(px > 0 && OrderCalcProfit(ORDER_TYPE_BUY, s, 1.0, px, px - dist, profit) && profit < 0) return -profit;
   return 0;
}

double NormLots(const string s, double lots)
{
   double step = SymbolInfoDouble(s, SYMBOL_VOLUME_STEP), mx = SymbolInfoDouble(s, SYMBOL_VOLUME_MAX);
   lots = MathFloor(lots / step + 1e-9) * step;
   return MathMin(lots, mx);
}

// drawdown governor: returns the risk multiplier (0 = halted)
double RiskMultiplier()
{
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   double peak = MathMax(GlobalVariableGet(GV_PEAK), eq);
   GlobalVariableSet(GV_PEAK, peak);
   if(GlobalVariableGet(GV_HALT) > 0) return 0;
   double dd = peak > 0 ? (peak - eq) / peak * 100.0 : 0;
   if(dd >= DDHaltPct)
   {
      GlobalVariableSet(GV_HALT, 1);
      PrintFormat("MultiSleeve: HALT, drawdown %.2f%% >= %.2f%%. Flattening. Set ResetHalt=true to resume.", dd, DDHaltPct);
      FlattenAll();
      return 0;
   }
   if(dd <= DDScaleStartPct) return 1.0;
   return 1.0 - 0.5 * (dd - DDScaleStartPct) / (DDHaltPct - DDScaleStartPct);   // 1.0 -> 0.5
}

void FlattenAll()
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong t = OrderGetTicket(i);
      if(OrderSelect(t) && OrderGetInteger(ORDER_MAGIC) >= (long)MagicBase && OrderGetInteger(ORDER_MAGIC) <= (long)MagicBase + 10)
         trade.OrderDelete(t);
   }
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);
      if(PositionSelectByTicket(t) && PositionGetInteger(POSITION_MAGIC) >= (long)MagicBase && PositionGetInteger(POSITION_MAGIC) <= (long)MagicBase + 10)
         trade.PositionClose(t);
   }
}

ulong SleevePosition(int sleeve)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);
      if(PositionSelectByTicket(t) && PositionGetInteger(POSITION_MAGIC) == (long)Magic(sleeve) &&
         PositionGetString(POSITION_SYMBOL) == _Symbol) return t;
   }
   return 0;
}

void DeleteSleeveOrders(int sleeve)
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong t = OrderGetTicket(i);
      if(OrderSelect(t) && OrderGetInteger(ORDER_MAGIC) == (long)Magic(sleeve)) trade.OrderDelete(t);
   }
}

int SleeveOrders(int sleeve)
{
   int n = 0;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong t = OrderGetTicket(i);
      if(OrderSelect(t) && OrderGetInteger(ORDER_MAGIC) == (long)Magic(sleeve)) n++;
   }
   return n;
}

//+------------------------------------------------------------------+
//| main loop                                                        |
//+------------------------------------------------------------------+
void Process()
{
   double mult = RiskMultiplier();
   double h = ServerHour();
   // --- breakout sleeves
   if(UseLON) RunSleeve(S_LON, h, mult);
   if(UseNY)  RunSleeve(S_NY,  h, mult);
   if(UsePDB) RunSleeve(S_PDB, h, mult);
   // --- trend book
   if(TrendVolPct > 0 && ArraySize(tsyms) > 0) RunTrend(mult);
}

void RunSleeve(int sleeve, double h, double mult)
{
   ulong pos = SleevePosition(sleeve);
   // OCO: once filled, the other stop goes
   if(pos != 0 && SleeveOrders(sleeve) > 0) DeleteSleeveOrders(sleeve);
   // time exit
   if(pos != 0 && PositionSelectByTicket(pos) && h >= FLAT_TIME)
   {
      int hold = sleeve == S_PDB ? PDB_HoldDays : 1;
      datetime opened = (datetime)PositionGetInteger(POSITION_TIME);
      int daysHeld = iBarShift(_Symbol, PERIOD_D1, opened) + 1;   // 1 = opened today
      if(daysHeld >= hold) trade.PositionClose(pos);
      return;
   }
   if(pos != 0) { lastSetup[sleeve] = Today(); return; }   // a held position blocks today's setup (as in research)

   double from, until;
   if(sleeve == S_LON)      { from = LON_BOX_B; until = LON_UNTIL; }
   else if(sleeve == S_NY)  { from = NY_BOX_B;  until = NY_UNTIL; }
   else                     { from = PDB_FROM;  until = PDB_UNTIL; }
   // cancel unfilled orders after the window (expiry is also set on the order)
   if(h >= until) { if(SleeveOrders(sleeve) > 0) DeleteSleeveOrders(sleeve); return; }
   if(h < from || mult <= 0) return;
   datetime today = Today();
   if(lastSetup[sleeve] == today) return;        // one setup per server day per sleeve

   double atr = WilderATR(_Symbol, 14, 1);
   if(atr <= 0) return;
   int dir = TrendDir(_Symbol);
   if(dir == 99) { lastSetup[sleeve] = today; return; }

   double hi, lo;
   if(sleeve == S_PDB) { hi = iHigh(_Symbol, PERIOD_D1, 1); lo = iLow(_Symbol, PERIOD_D1, 1); }
   else
   {
      double a = sleeve == S_LON ? LON_BOX_A : NY_BOX_A, b = sleeve == S_LON ? LON_BOX_B : NY_BOX_B;
      if(!BoxRange(today, a, b, hi, lo)) { lastSetup[sleeve] = today; return; }
   }
   double spreadPts = (double)SymbolInfoInteger(_Symbol, SYMBOL_SPREAD);
   if(spreadPts > MaxSpreadPts) return;          // try again next tick

   double risk = (sleeve == S_LON ? RiskLON_Pct : sleeve == S_NY ? RiskNY_Pct : RiskPDB_Pct) * mult;
   double tpR  =  sleeve == S_LON ? LON_TP_R    : sleeve == S_NY ? NY_TP_R    : PDB_TP_R;
   double slDist = SL_ATR * atr;
   double lpl = LossPerLot(_Symbol, slDist);
   if(lpl <= 0) return;
   double lots = NormLots(_Symbol, AccountInfoDouble(ACCOUNT_EQUITY) * risk / 100.0 / lpl);
   lastSetup[sleeve] = today;
   if(lots < SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN))
   {
      PrintFormat("MultiSleeve: sleeve %d skipped, %.2f%% risk is below the minimum lot on this balance", sleeve, risk);
      return;
   }
   int dg = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double buyLvl = NormalizeDouble(hi + BufferATR * atr, dg), sellLvl = NormalizeDouble(lo - BufferATR * atr, dg);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK), bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double stopsLvl = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   datetime expiry = today + (datetime)((until + ServerShiftHours) * 3600);
   trade.SetExpertMagicNumber(Magic(sleeve));
   string tag = sleeve == S_LON ? "MS_LON" : sleeve == S_NY ? "MS_NY" : "MS_PDB";
   int expMode = (int)SymbolInfoInteger(_Symbol, SYMBOL_EXPIRATION_MODE);
   ENUM_ORDER_TYPE_TIME tt = (expMode & SYMBOL_EXPIRATION_SPECIFIED) != 0 ? ORDER_TIME_SPECIFIED : ORDER_TIME_GTC;
   if(tt == ORDER_TIME_GTC) expiry = 0;            // removed by the window check above instead
   // price already beyond a level when the window opens: enter at market, like the research simulator
   if(dir >= 0 && ask >= buyLvl)
   {
      double sl = NormalizeDouble(ask - slDist, dg), tp = tpR > 0 ? NormalizeDouble(ask + tpR * slDist, dg) : 0;
      trade.Buy(lots, _Symbol, ask, sl, tp, tag);
      return;
   }
   if(dir <= 0 && bid <= sellLvl)
   {
      double sl = NormalizeDouble(bid + slDist, dg), tp = tpR > 0 ? NormalizeDouble(bid - tpR * slDist, dg) : 0;
      trade.Sell(lots, _Symbol, bid, sl, tp, tag);
      return;
   }
   if(dir >= 0)
   {
      double lvl = MathMax(buyLvl, NormalizeDouble(ask + stopsLvl, dg));
      double sl = NormalizeDouble(lvl - slDist, dg), tp = tpR > 0 ? NormalizeDouble(lvl + tpR * slDist, dg) : 0;
      trade.BuyStop(lots, lvl, _Symbol, sl, tp, tt, expiry, tag);
   }
   if(dir <= 0)
   {
      double lvl = MathMin(sellLvl, NormalizeDouble(bid - stopsLvl, dg));
      double sl = NormalizeDouble(lvl + slDist, dg), tp = tpR > 0 ? NormalizeDouble(lvl - tpR * slDist, dg) : 0;
      trade.SellStop(lots, lvl, _Symbol, sl, tp, tt, expiry, tag);
   }
}

// high/low of M15 bars of `day` whose open time is in [a, b) server hours
bool BoxRange(datetime day, double a, double b, double &hi, double &lo)
{
   MqlRates r[];
   datetime t0 = day + (datetime)((a + ServerShiftHours) * 3600), t1 = day + (datetime)((b + ServerShiftHours) * 3600) - 1;
   int n = CopyRates(_Symbol, PERIOD_M15, t0, t1, r);
   if(n < MathMax(2, (int)((b - a) * 4 * 0.8))) return false;   // too many missing bars
   hi = -DBL_MAX; lo = DBL_MAX;
   for(int i = 0; i < n; i++) { hi = MathMax(hi, r[i].high); lo = MathMin(lo, r[i].low); }
   return true;
}

//+------------------------------------------------------------------+
//| trend book                                                       |
//+------------------------------------------------------------------+
void RunTrend(double mult)
{
   MqlDateTime t; TimeToStruct(TimeTradeServer(), t);
   datetime week = iTime(_Symbol, PERIOD_W1, 0);
   if(week == lastTrendWeek) return;
   if(t.day_of_week != 1 || ServerHour() < TrendRebalHour + 0.5) return;   // Monday after the open spread
   bool allDone = true;
   for(int i = 0; i < ArraySize(tsyms); i++) if(!RebalanceSymbol(tsyms[i], mult)) allDone = false;
   if(allDone) lastTrendWeek = week;
}

// signal from completed D1 closes (shift 1 = last Friday)
bool TrendTarget(const string s, double &signedLots)
{
   signedLots = 0;
   int need = 260 + 70;
   if(Bars(s, PERIOD_D1) < need) return false;
   double c[]; ArraySetAsSeries(c, true);
   if(CopyClose(s, PERIOD_D1, 1, need, c) < need) return false;
   int L[3] = {21, 63, 252};
   double sig = 0;
   for(int k = 0; k < 3; k++) sig += (c[0] > c[L[k]] ? 1.0 : (c[0] < c[L[k]] ? -1.0 : 0.0));
   sig /= 3.0;
   // EWMA variance of daily returns, span 60 (alpha = 2/61), oldest to newest
   double alpha = 2.0 / 61.0, var = 0; bool init = false;
   for(int k = need - 2; k >= 0; k--)
   {
      double r = c[k] / c[k + 1] - 1.0;
      if(!init) { var = r * r; init = true; } else var = (1 - alpha) * var + alpha * r * r;
   }
   double vol = MathSqrt(var * 252.0);
   if(vol <= 0) return false;
   double w = MathMax(-TrendMaxLev, MathMin(TrendMaxLev, sig * (TrendVolPct / 100.0) / vol));
   // notional of one lot in account currency
   double px = SymbolInfoDouble(s, SYMBOL_BID), p1 = 0;
   if(px <= 0 || !OrderCalcProfit(ORDER_TYPE_BUY, s, 1.0, px, px * 1.01, p1) || p1 <= 0) return false;
   double notionalPerLot = p1 * 100.0;
   signedLots = w * AccountInfoDouble(ACCOUNT_EQUITY) / notionalPerLot;
   return true;
}

double NetTrendLots(const string s)
{
   double n = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);
      if(!PositionSelectByTicket(t) || PositionGetInteger(POSITION_MAGIC) != (long)(MagicBase + 10) || PositionGetString(POSITION_SYMBOL) != s) continue;
      n += (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? 1 : -1) * PositionGetDouble(POSITION_VOLUME);
   }
   return n;
}

bool RebalanceSymbol(const string s, double mult)
{
   if(TimeTradeServer() - (datetime)SymbolInfoInteger(s, SYMBOL_TIME) > 300) return false;   // no fresh quote yet
   double tgt;
   if(!TrendTarget(s, tgt)) return true;                    // not enough history: nothing to do
   tgt *= mult;
   double cur = NetTrendLots(s);
   double step = SymbolInfoDouble(s, SYMBOL_VOLUME_STEP), mn = SymbolInfoDouble(s, SYMBOL_VOLUME_MIN);
   tgt = (tgt >= 0 ? 1 : -1) * NormLots(s, MathAbs(tgt));
   if(MathAbs(tgt) < mn) tgt = 0;
   bool flip = (cur > 0 && tgt < 0) || (cur < 0 && tgt > 0) || (tgt == 0 && cur != 0);
   bool move = MathAbs(tgt - cur) > TrendBuffer * MathAbs(cur) + step * 0.5;
   trade.SetExpertMagicNumber(MagicBase + 10);
   double atr = WilderATR(s, 20, 1);
   int dg = (int)SymbolInfoInteger(s, SYMBOL_DIGITS);
   if(flip || (move && MathAbs(tgt) < MathAbs(cur)))
   {
      // reduce or close: close positions (newest first) until the excess is gone
      double excess = flip ? MathAbs(cur) : MathAbs(cur) - MathAbs(tgt);
      for(int i = PositionsTotal() - 1; i >= 0 && excess > step * 0.5; i--)
      {
         ulong t = PositionGetTicket(i);
         if(!PositionSelectByTicket(t) || PositionGetInteger(POSITION_MAGIC) != (long)(MagicBase + 10) || PositionGetString(POSITION_SYMBOL) != s) continue;
         double v = PositionGetDouble(POSITION_VOLUME);
         if(v <= excess + step * 0.5) { trade.PositionClose(t); excess -= v; }
         else { trade.PositionClosePartial(t, NormLots(s, excess)); excess = 0; }
      }
      cur = flip ? 0 : tgt;
   }
   if(MathAbs(tgt) > MathAbs(cur) + step * 0.5 && (flip || move || cur == 0))
   {
      double add = NormLots(s, MathAbs(tgt) - MathAbs(cur));
      if(add >= mn && atr > 0)
      {
         if(tgt > 0)
         {
            double ask = SymbolInfoDouble(s, SYMBOL_ASK);
            trade.Buy(add, s, ask, NormalizeDouble(ask - TrendStopATR * atr, dg), 0, "MS_TREND");
         }
         else
         {
            double bid = SymbolInfoDouble(s, SYMBOL_BID);
            trade.Sell(add, s, bid, NormalizeDouble(bid + TrendStopATR * atr, dg), 0, "MS_TREND");
         }
      }
   }
   // ratchet the disaster stop of every trend position to the current 5 x ATR, never loosen it
   for(int i = PositionsTotal() - 1; i >= 0 && atr > 0; i--)
   {
      ulong t = PositionGetTicket(i);
      if(!PositionSelectByTicket(t) || PositionGetInteger(POSITION_MAGIC) != (long)(MagicBase + 10) || PositionGetString(POSITION_SYMBOL) != s) continue;
      bool buy = PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY;
      double sl = PositionGetDouble(POSITION_SL);
      double px = buy ? SymbolInfoDouble(s, SYMBOL_BID) : SymbolInfoDouble(s, SYMBOL_ASK);
      double nsl = NormalizeDouble(buy ? px - TrendStopATR * atr : px + TrendStopATR * atr, dg);
      if((buy && nsl > sl) || (!buy && (sl == 0 || nsl < sl))) trade.PositionModify(t, nsl, 0);
   }
   return true;
}

//+------------------------------------------------------------------+
//| tester log: one row per closed position, R for breakout sleeves  |
//+------------------------------------------------------------------+
void WriteTestLog()
{
   if(!HistorySelect(0, TimeCurrent() + 86400)) return;
   int h = FileOpen(TestLogFile, FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ',');
   if(h == INVALID_HANDLE) return;
   FileWrite(h, "open_time", "close_time", "symbol", "sleeve", "dir", "volume", "entry", "sl", "risk_usd", "net_profit", "swap", "r_multiple");
   int n = HistoryDealsTotal();
   for(int i = 0; i < n; i++)
   {
      ulong d = HistoryDealGetTicket(i);
      long mg = HistoryDealGetInteger(d, DEAL_MAGIC);
      if(HistoryDealGetInteger(d, DEAL_ENTRY) != DEAL_ENTRY_IN || mg < (long)MagicBase || mg > (long)MagicBase + 10) continue;
      long pos = HistoryDealGetInteger(d, DEAL_POSITION_ID);
      string s = HistoryDealGetString(d, DEAL_SYMBOL);
      int dg = (int)SymbolInfoInteger(s, SYMBOL_DIGITS);
      double entry = HistoryDealGetDouble(d, DEAL_PRICE), vol = HistoryDealGetDouble(d, DEAL_VOLUME);
      double sl = 0, net = HistoryDealGetDouble(d, DEAL_COMMISSION), swap = 0;
      if(HistoryOrderSelect(HistoryDealGetInteger(d, DEAL_ORDER))) sl = HistoryOrderGetDouble(HistoryDealGetInteger(d, DEAL_ORDER), ORDER_SL);
      datetime closeT = 0;
      for(int j = i + 1; j < n; j++)
      {
         ulong e = HistoryDealGetTicket(j);
         if(HistoryDealGetInteger(e, DEAL_POSITION_ID) != pos) continue;
         net  += HistoryDealGetDouble(e, DEAL_PROFIT) + HistoryDealGetDouble(e, DEAL_COMMISSION) + HistoryDealGetDouble(e, DEAL_SWAP);
         swap += HistoryDealGetDouble(e, DEAL_SWAP);
         closeT = (datetime)HistoryDealGetInteger(e, DEAL_TIME);
      }
      if(closeT == 0) continue;
      double risk = sl > 0 ? LossPerLot(s, MathAbs(entry - sl)) * vol : 0;
      string sleeve = mg == (long)MagicBase + 1 ? "LON" : mg == (long)MagicBase + 2 ? "NY" : mg == (long)MagicBase + 3 ? "PDB" : "TREND";
      FileWrite(h, TimeToString((datetime)HistoryDealGetInteger(d, DEAL_TIME), TIME_DATE | TIME_SECONDS),
                TimeToString(closeT, TIME_DATE | TIME_SECONDS), s, sleeve,
                HistoryDealGetInteger(d, DEAL_TYPE) == DEAL_TYPE_BUY ? "buy" : "sell", DoubleToString(vol, 2),
                DoubleToString(entry, dg), DoubleToString(sl, dg), DoubleToString(risk, 2),
                DoubleToString(net, 2), DoubleToString(swap, 2), DoubleToString(risk > 0 ? net / risk : 0, 3));
   }
   FileClose(h);
}
//+------------------------------------------------------------------+
