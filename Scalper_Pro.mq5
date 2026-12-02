//+------------------------------------------------------------------+
//|                                                TrioScalper.mq5   |
//|                              Trio Scalper V1 - XAUUSD Tick Scalper|
//|                              Momentum-based high-frequency scalper |
//+------------------------------------------------------------------+
#property copyright "Trio Scalper V1"
#property version   "1.00"
#property strict

#include <Trade\Trade.mqh>
#include <Trade\SymbolInfo.mqh>
#include <Trade\PositionInfo.mqh>
#include <Trade\AccountInfo.mqh>

//+------------------------------------------------------------------+
//| INPUT PARAMETERS                                                 |
//+------------------------------------------------------------------+
input group "=== GENERAL ==="
input string   InpSymbol              = "";          // Symbol (empty = chart symbol)
input long     InpMagic               = 20241201;    // Magic Number
input bool     InpEnableTrading       = true;        // Enable Trading
input bool     InpShowDashboard       = true;        // Show On-Chart Dashboard
input bool     InpVerboseLog          = true;        // Verbose Logging

input group "=== RISK MANAGEMENT ==="
input double   InpRiskPercent         = 0.5;         // Risk per trade (% equity)
input double   InpMaxAggregateRisk    = 2.0;         // Max aggregate open risk (% equity)
input double   InpMaxDailyLoss        = 3.0;         // Max daily loss (% equity)
input int      InpMaxPositions        = 4;           // Max simultaneous positions
input bool     InpEmergencyClose      = false;       // Emergency close on daily loss breach
input int      InpDailyResetHour      = 0;           // Daily reset hour (server time)

input group "=== TICK / MOMENTUM WINDOWS ==="
input int      InpFullWindowMs        = 1000;        // Full momentum window (ms)
input int      InpImpulseWindowMs     = 300;         // Recent impulse window (ms)
input int      InpPrevVelWindowMs     = 300;         // Previous velocity window (ms)
input int      InpMaxTickBuffer       = 4000;        // Max ticks in rolling buffer

input group "=== SIGNAL THRESHOLDS ==="
input double   InpMinVelocity         = 0.30;        // Min velocity (price units/sec)
input double   InpMinAcceleration     = 0.05;        // Min acceleration (price units/sec^2)
input double   InpMinConsistency      = 0.55;        // Min directional consistency (0-1)
input double   InpStrongConsistency   = 0.70;        // Strong consistency (accel override)
input double   InpMinMomentumScore    = 65.0;        // Min momentum score (0-100)
input double   InpVelNormalize        = 1.00;        // Velocity normalization threshold
input double   InpAccelNormalize      = 0.50;        // Acceleration normalization threshold

input group "=== ENTRY MANAGEMENT ==="
input int      InpEntryCooldownMs     = 500;         // Entry cooldown (ms)
input double   InpReentryScoreDelta   = 10.0;        // Min score increase for re-entry

input group "=== SPREAD / SLIPPAGE ==="
input double   InpMaxSpreadPoints     = 50;          // Max spread (points)
input int      InpMaxSlippagePoints   = 30;          // Max slippage (points)

input group "=== DYNAMIC SL/TP ==="
input int      InpAtrPeriod           = 14;          // ATR period
input ENUM_TIMEFRAMES InpAtrTF        = PERIOD_M1;   // ATR timeframe
input double   InpAtrMult             = 0.35;        // ATR multiplier
input double   InpShortVolMult        = 1.5;         // Short-term vol multiplier
input double   InpSpreadMult          = 2.0;         // Spread multiplier
input double   InpMaxSlAtrMult        = 0.8;         // Max SL = X * ATR
input double   InpRewardRisk          = 1.2;         // Reward:Risk ratio

input group "=== MOMENTUM EXIT ==="
input bool     InpUseOppExit          = true;        // Enable opposing-momentum exit
input int      InpOppExitConfirm      = 3;           // Confirm ticks for opposite exit
input double   InpOppExitScore        = 70.0;        // Opposite momentum score threshold

input group "=== BREAK-EVEN / TRAILING ==="
input bool     InpUseBreakEven        = false;       // Enable break-even
input double   InpBreakEvenTrigger    = 0.6;         // BE trigger (fraction of TP)
input bool     InpUseTrailing         = false;       // Enable trailing stop
input double   InpTrailStart          = 0.8;         // Trail start (fraction of TP)

input group "=== SESSION (EAT = UTC+3) ==="
input bool     InpUseSession          = true;        // Enable session filter
input int      InpSessionStartHour    = 18;          // Session start hour (EAT)
input int      InpSessionStartMin     = 30;          // Session start minute (EAT)
input int      InpSessionEndHour      = 20;          // Session end hour (EAT)
input int      InpSessionEndMin       = 0;           // Session end minute (EAT)
input int      InpServerUtcOffset     = 2;           // Broker server UTC offset (hours)

input group "=== DIAGNOSTICS ==="
input int      InpRejectLogThrottleMs = 1000;        // Throttle identical rejections (ms)
input bool     InpLogEveryReject      = false;       // Log every rejected tick (debug/spammy)

//+------------------------------------------------------------------+
//| TICK STRUCTURE                                                   |
//+------------------------------------------------------------------+
struct STick
{
   long     time_msc;
   double   bid;
   double   ask;
   double   mid;
   int      direction;   // +1 up, -1 down, 0 flat
   double   delta;
};

//+------------------------------------------------------------------+
//| GLOBAL MODULE OBJECTS                                            |
//+------------------------------------------------------------------+
CTrade         trade;
CSymbolInfo    sym;
CPositionInfo  pos;
CAccountInfo   acc;

string         g_symbol;
double         g_point;
double         g_tickSize;
int            g_digits;
double         g_volMin, g_volMax, g_volStep;
long           g_stopsLevel;
double         g_freezeLevel;

// Tick buffer (ring buffer)
STick          g_ticks[];
int            g_tickCount = 0;
int            g_tickHead  = 0;
int            g_tickCap   = 0;

// Momentum snapshot
struct SMomentum
{
   double   mid;
   double   impulse300;
   double   velocity;
   double   prevVelocity;
   double   acceleration;
   double   consistency;
   double   efficiency;
   double   score;
   int      signal;        // +1 buy, -1 sell, 0 wait
   bool     valid;
};

SMomentum      g_mom;

// State
long           g_lastEntryMs  = 0;
double         g_lastEntryScore = 0;
int            g_lastEntryDir = 0;
double         g_dayStartEquity = 0;
int            g_dayStamp      = -1;
double         g_atr           = 0;
double         g_shortVol      = 0;

// Diagnostics (rejection logging)
string         g_rejectReason         = "";
string         g_lastRejectLogged     = "";
long           g_lastRejectLogMs      = 0;
int            g_rejectLogThrottleMs  = 1000;
bool           g_logEveryReject       = false;

// Opp-exit counters
int            g_oppCountBuy = 0;   // ticks opposing BUY position
int            g_oppCountSell = 0;

// Dashboard
string         g_dashPrefix = "TS_V1_";
int            g_lastDashMs = 0;

//+------------------------------------------------------------------+
//| Utility: time in ms                                              |
//+------------------------------------------------------------------+
long NowMs()
{
   return (long)GetTickCount64();
}

//+------------------------------------------------------------------+
//| OnInit                                                           |
//+------------------------------------------------------------------+
int OnInit()
{
   g_symbol = (InpSymbol == "" ? _Symbol : InpSymbol);

   if(!sym.Name(g_symbol))
   {
      Print("Symbol init failed: ", g_symbol);
      return INIT_FAILED;
   }
   sym.RefreshRates();

   g_point    = sym.Point();
   g_digits   = sym.Digits();
   g_tickSize = sym.TickSize();
   g_volMin   = sym.LotsMin();
   g_volMax   = sym.LotsMax();
   g_volStep  = sym.LotsStep();
   g_stopsLevel = sym.StopsLevel();
   g_freezeLevel= sym.FreezeLevel();

   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpMaxSlippagePoints);
   trade.SetTypeFillingBySymbol(g_symbol);

   g_tickCap = MathMax(InpMaxTickBuffer, 500);
   ArrayResize(g_ticks, g_tickCap);
   g_tickHead = 0;
   g_tickCount = 0;

   // Diagnostics
   g_rejectLogThrottleMs = InpRejectLogThrottleMs;
   g_logEveryReject      = InpLogEveryReject;

   // ATR handle check via CopyBuffer
   if(InpAtrPeriod < 1)
   {
      Print("Invalid ATR period");
      return INIT_PARAMETERS_INCORRECT;
   }

   // Init daily equity tracking
   g_dayStartEquity = acc.Equity();
   g_dayStamp = DayStamp(TimeCurrent());

   if(!EventSetMillisecondTimer(50))
   {
      Print("Warning: millisecond timer failed");
   }

   Print("Trio Scalper V1 initialized on ", g_symbol,
         " | min lot=", g_volMin, " step=", g_volStep,
         " tickSize=", g_tickSize, " digits=", g_digits);
   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//| OnDeinit                                                         |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   EventKillTimer();
   ObjectsDeleteAll(0, g_dashPrefix);
   Comment("");
}

//+------------------------------------------------------------------+
//| Day stamp helper                                                 |
//+------------------------------------------------------------------+
int DayStamp(datetime t)
{
   MqlDateTime dt;
   TimeToStruct(t, dt);
   dt.hour = InpDailyResetHour;
   dt.min  = 0;
   dt.sec  = 0;
   datetime reset = StructToTime(dt);
   // If we've passed reset hour today, use today's reset; otherwise yesterday's
   if(t < reset) reset -= 86400;
   return (int)(reset / 86400);
}

//+------------------------------------------------------------------+
//| Tick collector                                                   |
//+------------------------------------------------------------------+
void CollectTick()
{
   MqlTick t;
   if(!SymbolInfoTick(g_symbol, t)) return;

   STick tk;
   tk.time_msc = (long)t.time_msc;
   tk.bid = t.bid;
   tk.ask = t.ask;
   tk.mid = (t.bid + t.ask) * 0.5;

   // Determine direction vs previous
   int prevIdx = (g_tickCount > 0) ? PrevIndex(g_tickHead) : -1;
   if(prevIdx >= 0)
   {
      double d = tk.mid - g_ticks[prevIdx].mid;
      tk.delta = d;
      if(d > 0) tk.direction = 1;
      else if(d < 0) tk.direction = -1;
      else tk.direction = 0;
   }
   else
   {
      tk.delta = 0;
      tk.direction = 0;
   }

   g_ticks[g_tickHead] = tk;
   g_tickHead = (g_tickHead + 1) % g_tickCap;
   if(g_tickCount < g_tickCap) g_tickCount++;
}

int PrevIndex(int head)
{
   int idx = head - 1;
   if(idx < 0) idx = g_tickCap - 1;
   return idx;
}

// Iterate oldest->newest
int OldestIndex()
{
   if(g_tickCount < g_tickCap) return 0;
   return g_tickHead; // full: head is oldest
}

//+------------------------------------------------------------------+
//| Get mid price at time T (approximate: last tick at/before T)     |
//+------------------------------------------------------------------+
bool MidAtOrBefore(long cutoffMs, double &out)
{
   if(g_tickCount == 0) return false;
   int n = g_tickCount;
   int start = OldestIndex();
   for(int i = n - 1; i >= 0; i--)
   {
      int idx = (start + i) % g_tickCap;
      if(g_ticks[idx].time_msc <= cutoffMs)
      {
         out = g_ticks[idx].mid;
         return true;
      }
   }
   // No tick older than cutoff in buffer: use oldest available
   out = g_ticks[start].mid;
   return true;
}

//+------------------------------------------------------------------+
//| Compute Momentum Engine                                          |
//+------------------------------------------------------------------+
void ComputeMomentum()
{
   g_mom.valid = false;
   g_mom.signal = 0;
   if(g_tickCount < 5) return;

   int newestIdx = PrevIndex(g_tickHead);
   long nowMs = g_ticks[newestIdx].time_msc;
   double currentMid = g_ticks[newestIdx].mid;
   g_mom.mid = currentMid;

   // Ensure buffer covers at least full window
   int oldestIdx = OldestIndex();
   if(nowMs - g_ticks[oldestIdx].time_msc < InpFullWindowMs)
      return; // insufficient history

   // --- Impulse over recent window ---
   double midImpulseAgo = 0;
   if(!MidAtOrBefore(nowMs - InpImpulseWindowMs, midImpulseAgo)) return;
   g_mom.impulse300 = currentMid - midImpulseAgo;
   g_mom.velocity   = g_mom.impulse300 / (InpImpulseWindowMs / 1000.0);

   // --- Previous velocity over prev window ---
   double midPrevStart = 0, midPrevEnd = 0;
   if(!MidAtOrBefore(nowMs - InpImpulseWindowMs - InpPrevVelWindowMs, midPrevStart)) return;
   if(!MidAtOrBefore(nowMs - InpImpulseWindowMs, midPrevEnd)) return;
   double prevImpulse = midPrevEnd - midPrevStart;
   g_mom.prevVelocity = prevImpulse / (InpPrevVelWindowMs / 1000.0);

   g_mom.acceleration = g_mom.velocity - g_mom.prevVelocity;

   // --- Directional consistency over full window ---
   int dirCount = 0, movingCount = 0;
   double sumAbs = 0.0;
   double netMove = 0.0;
   double firstMid = 0;
   bool firstSet = false;
   long fullCutoff = nowMs - InpFullWindowMs;
   for(int i = 0; i < g_tickCount; i++)
   {
      int idx = (oldestIdx + i) % g_tickCap;
      if(g_ticks[idx].time_msc < fullCutoff) continue;
      if(!firstSet) { firstMid = g_ticks[idx].mid; firstSet = true; }
      if(g_ticks[idx].direction != 0)
      {
         movingCount++;
         sumAbs += MathAbs(g_ticks[idx].delta);
         if(g_ticks[idx].direction > 0) dirCount++;
         netMove += g_ticks[idx].delta;
      }
   }
   if(movingCount < 3)
   {
      // insufficient movement sample
      g_mom.consistency = 0;
      g_mom.efficiency  = 0;
   }
   else
   {
      // For consistency we need direction-agnostic ratio: use max(up,down)/total
      int up = dirCount;
      int down = movingCount - up;
      g_mom.consistency = (double)MathMax(up, down) / (double)movingCount;
      g_mom.efficiency  = (sumAbs > 0 ? MathAbs(netMove) / sumAbs : 0);
   }

   // --- Velocity strength / accel strength normalized ---
   double vMag = MathAbs(g_mom.velocity);
   double aMag = MathAbs(g_mom.acceleration);
   double vNorm = Clamp01(vMag / MathMax(InpVelNormalize, 0.0001));
   double aNorm = Clamp01(aMag / MathMax(InpAccelNormalize, 0.0001));

   // Consistency must point in same direction as impulse
   double directionalConsistency = 0.0;
   if(g_mom.impulse300 > 0) directionalConsistency = g_mom.consistency;
   else if(g_mom.impulse300 < 0) directionalConsistency = g_mom.consistency;
   else directionalConsistency = g_mom.consistency;

   // Weighted score (0..100)
   g_mom.score = 100.0 * (0.45 * vNorm
                        + 0.30 * directionalConsistency
                        + 0.25 * aNorm);

   // Signal evaluation
   bool spreadOK     = (CurrentSpreadPoints() <= InpMaxSpreadPoints);
   bool buyImpulse   = (g_mom.impulse300 > 0);
   bool sellImpulse  = (g_mom.impulse300 < 0);
   bool buyVelocity  = (g_mom.velocity > InpMinVelocity);
   bool sellVelocity = (g_mom.velocity < -InpMinVelocity);
   bool consOK       = (g_mom.consistency >= InpMinConsistency);
   bool scoreOK      = (g_mom.score >= InpMinMomentumScore);
   bool buyAccel     = (g_mom.acceleration > 0 || g_mom.consistency >= InpStrongConsistency);
   bool sellAccel    = (g_mom.acceleration < 0 || g_mom.consistency >= InpStrongConsistency);
   bool buy  = buyImpulse  && buyVelocity  && consOK && scoreOK && buyAccel  && spreadOK;
   bool sell = sellImpulse && sellVelocity && consOK && scoreOK && sellAccel && spreadOK;

   // Diagnostics: record the FIRST blocking reason for the impulse side only
   if(buyImpulse && !buy)
   {
      if(!spreadOK)         Reject("BUY blocked: spread too wide");
      else if(!buyVelocity) Reject("BUY blocked: velocity too low");
      else if(!consOK)      Reject("BUY blocked: consistency too low");
      else if(!scoreOK)     Reject("BUY blocked: momentum score too low");
      else if(!buyAccel)    Reject("BUY blocked: acceleration weak & consistency not strong");
   }
   else if(sellImpulse && !sell)
   {
      if(!spreadOK)          Reject("SELL blocked: spread too wide");
      else if(!sellVelocity) Reject("SELL blocked: velocity too low");
      else if(!consOK)       Reject("SELL blocked: consistency too low");
      else if(!scoreOK)      Reject("SELL blocked: momentum score too low");
      else if(!sellAccel)    Reject("SELL blocked: acceleration weak & consistency not strong");
   }
   else if(!buyImpulse && !sellImpulse)
   {
      Reject("No directional impulse (price flat)");
   }

   g_mom.signal = buy ? 1 : (sell ? -1 : 0);
   g_mom.valid = true;
}

double Clamp01(double v){ return (v < 0 ? 0 : (v > 1 ? 1 : v)); }

double CurrentSpreadPoints()
{
   MqlTick t;
   if(!SymbolInfoTick(g_symbol, t)) return 9999;
   return (t.ask - t.bid) / g_point;
}

//+------------------------------------------------------------------+
//| Update ATR (M1) and short-term vol                               |
//+------------------------------------------------------------------+
void UpdateVolatility()
{
   double buf[];
   int copied = CopyBuffer(_iATR(g_symbol, InpAtrTF, InpAtrPeriod), 0, 0, 1, buf);
   if(copied > 0) g_atr = buf[0];
   else g_atr = 0;

   // Short-term vol: stdev of tick deltas over last 300ms
   if(g_tickCount < 10) { g_shortVol = 0; return; }
   long nowMs = g_ticks[PrevIndex(g_tickHead)].time_msc;
   long cutoff = nowMs - InpImpulseWindowMs;
   double sum = 0, sumsq = 0; int n = 0;
   for(int i = 0; i < g_tickCount; i++)
   {
      int idx = (OldestIndex() + i) % g_tickCap;
      if(g_ticks[idx].time_msc < cutoff) continue;
      if(g_ticks[idx].direction == 0) continue;
      double d = g_ticks[idx].delta;
      sum += d; sumsq += d*d; n++;
   }
   if(n < 5) { g_shortVol = 0; return; }
   double mean = sum / n;
   double var  = (sumsq / n) - (mean * mean);
   if(var < 0) var = 0;
   g_shortVol = MathSqrt(var) * 3.0; // 3-sigma approximation of typical move
}

//+------------------------------------------------------------------+
//| Get ATR handle (cached)                                          |
//+------------------------------------------------------------------+
int g_atrHandle = INVALID_HANDLE;
int _iATR(string s, ENUM_TIMEFRAMES tf, int period)
{
   if(g_atrHandle == INVALID_HANDLE)
      g_atrHandle = iATR(s, tf, period);
   return g_atrHandle;
}

//+------------------------------------------------------------------+
//| Session Manager: convert EAT (UTC+3) -> server time             |
//+------------------------------------------------------------------+
bool InSession()
{
   if(!InpUseSession) return true;

   datetime serverNow = TimeCurrent();
   MqlDateTime dt;
   TimeToStruct(serverNow, dt);

   // Convert server to EAT by (EAT offset - server offset)
   // Server time -> UTC: subtract InpServerUtcOffset
   // UTC -> EAT: add 3
   int eatHourDiff = 3 - InpServerUtcOffset;
   datetime eatNow = serverNow + eatHourDiff * 3600;
   MqlDateTime eat;
   TimeToStruct(eatNow, eat);

   int nowMins = eat.hour * 60 + eat.min;
   int startMins = InpSessionStartHour * 60 + InpSessionStartMin;
   int endMins   = InpSessionEndHour * 60 + InpSessionEndMin;

   if(startMins <= endMins)
      return (nowMins >= startMins && nowMins < endMins);
   else
      return (nowMins >= startMins || nowMins < endMins);
}

string SessionStatusStr()
{
   if(!InpUseSession) return "SESSION OFF";
   return (InSession() ? "SESSION OPEN" : "SESSION CLOSED");
}

//+------------------------------------------------------------------+
//| Daily loss tracking                                              |
//+------------------------------------------------------------------+
void UpdateDailyEquity()
{
   int ds = DayStamp(TimeCurrent());
   if(ds != g_dayStamp)
   {
      g_dayStamp = ds;
      g_dayStartEquity = acc.Equity();
      PrintFormat("New trading day. Start equity=%.2f", g_dayStartEquity);
   }
}

double DailyDrawdownPct()
{
   double eq = acc.Equity();
   if(g_dayStartEquity <= 0) return 0;
   double dd = (g_dayStartEquity - eq) / g_dayStartEquity * 100.0;
   if(dd < 0) dd = 0;
   return dd;
}

bool DailyLossBreached()
{
   return DailyDrawdownPct() >= InpMaxDailyLoss;
}

//+------------------------------------------------------------------+
//| Positions helpers                                                |
//+------------------------------------------------------------------+
int CountOwnPositions(int &dir)
{
   int total = 0; dir = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(!pos.SelectByIndex(i)) continue;
      if(pos.Magic() != InpMagic) continue;
      if(pos.Symbol() != g_symbol) continue;
      total++;
      dir += (pos.PositionType() == POSITION_TYPE_BUY ? 1 : -1);
   }
   return total;
}

double FloatingPnL()
{
   double pnl = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(!pos.SelectByIndex(i)) continue;
      if(pos.Magic() != InpMagic) continue;
      if(pos.Symbol() != g_symbol) continue;
      pnl += pos.Profit() + pos.Swap() + pos.Commission();
   }
   return pnl;
}

double OpenRiskDollars()
{
   double risk = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(!pos.SelectByIndex(i)) continue;
      if(pos.Magic() != InpMagic) continue;
      if(pos.Symbol() != g_symbol) continue;
      double sl = pos.StopLoss();
      if(sl <= 0) continue;
      double priceOpen = pos.PriceOpen();
      double vol = pos.Volume();
      bool isBuy = (pos.PositionType() == POSITION_TYPE_BUY);
      double money = 0;
      ENUM_ORDER_TYPE otype = isBuy ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
      if(OrderCalcProfit(otype, g_symbol, vol, priceOpen, sl, money))
         risk += MathAbs(money);
   }
   return risk;
}

//+------------------------------------------------------------------+
//| Volume calculation                                               |
//+------------------------------------------------------------------+
double CalcVolume(double entryPrice, double slPrice, bool isBuy)
{
   double riskPct = InpRiskPercent / 100.0;
   double riskMoney = acc.Equity() * riskPct;
   if(riskMoney <= 0) return 0;

   // Estimate loss per lot using OrderCalcProfit
   double moneyAtSL = 0;
   ENUM_ORDER_TYPE otype = isBuy ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
   if(!OrderCalcProfit(otype, g_symbol, 1.0, entryPrice, slPrice, moneyAtSL))
   {
      Print("OrderCalcProfit failed");
      return 0;
   }
   double lossPerLot = MathAbs(moneyAtSL);
   if(lossPerLot <= 0) return 0;

   double lots = riskMoney / lossPerLot;

   // Normalize to step
   lots = MathFloor(lots / g_volStep) * g_volStep;
   lots = MathMax(g_volMin, MathMin(g_volMax, lots));

   // Round to step precision
   lots = NormalizeDouble(lots, LotDigits());

   // Validate: min lot would exceed risk?
   double minLotLoss = lossPerLot * g_volMin;
   if(minLotLoss > riskMoney * 1.01)
   {
      if(InpVerboseLog)
         PrintFormat("Skip: min lot %.2f risk %.2f > budget %.2f",
                     g_volMin, minLotLoss, riskMoney);
      return 0;
   }

   // Margin check
   double marginRequired = 0;
   if(!OrderCalcMargin(otype, g_symbol, lots, entryPrice, marginRequired))
   {
      Print("OrderCalcMargin failed");
      return 0;
   }
   if(marginRequired > acc.FreeMargin() * 0.9)
   {
      PrintFormat("Skip: margin %.2f > free %.2f", marginRequired, acc.FreeMargin());
      return 0;
   }

   return lots;
}

int LotDigits()
{
   double step = g_volStep;
   int d = 0;
   while(step < 1.0 && d < 8){ step *= 10; d++; }
   return d;
}

//+------------------------------------------------------------------+
//| SL distance calculation                                          |
//+------------------------------------------------------------------+
double CalcSlDistance(double entryPrice)
{
   double atrPart   = InpAtrMult * g_atr;
   double volPart   = InpShortVolMult * g_shortVol;
   double spreadPart= InpSpreadMult * (CurrentSpreadPoints() * g_point);
   double brokerMin = g_stopsLevel * g_point;

   double dist = MathMax(MathMax(atrPart, volPart),
                         MathMax(spreadPart, brokerMin));

   double maxDist = InpMaxSlAtrMult * g_atr;
   if(g_atr > 0 && dist > maxDist)
   {
      if(InpVerboseLog)
         PrintFormat("SL too wide: dist=%.5f max=%.5f (ATR=%.5f)", dist, maxDist, g_atr);
      return 0;
   }
   if(dist <= 0) return 0;
   // Round to tick size
   dist = MathCeil(dist / g_tickSize) * g_tickSize;
   return dist;
}

//+------------------------------------------------------------------+
//| Normalize price to tick                                         |
//+------------------------------------------------------------------+
double NormalizePrice(double p)
{
   double t = g_tickSize;
   if(t <= 0) t = g_point;
   double r = MathRound(p / t) * t;
   return NormalizeDouble(r, g_digits);
}

//+------------------------------------------------------------------+
//| Diagnostics: rejected-entry logging                              |
//+------------------------------------------------------------------+
void Reject(string reason)
{
   if(g_rejectReason == "")
      g_rejectReason = reason;
}

void LogRejectIfAny()
{
   if(g_rejectReason == "") return;
   if(!InpVerboseLog && !g_logEveryReject) { g_rejectReason = ""; return; }

   long now = NowMs();
   if(!g_logEveryReject
      && g_rejectReason == g_lastRejectLogged
      && (now - g_lastRejectLogMs) < g_rejectLogThrottleMs)
   {
      g_rejectReason = "";
      return;
   }

   PrintFormat("[NO-TRADE] %s | score=%.1f vel=%.5f acc=%.5f cons=%.2f spread=%.0f",
               g_rejectReason,
               g_mom.score, g_mom.velocity, g_mom.acceleration,
               g_mom.consistency, CurrentSpreadPoints());

   g_lastRejectLogged = g_rejectReason;
   g_lastRejectLogMs  = now;
   g_rejectReason     = "";
}

//+------------------------------------------------------------------+
//| Entry cooldown                                                   |
//+------------------------------------------------------------------+
bool CooldownPassed()
{
   long now = NowMs();
   if(g_lastEntryMs == 0) return true;
   return (now - g_lastEntryMs) >= InpEntryCooldownMs;
}

//+------------------------------------------------------------------+
//| Execution: Open position                                        |
//+------------------------------------------------------------------+
bool ExecuteEntry(int dir)
{
   if(!InpEnableTrading) { Reject("Trading disabled (InpEnableTrading=false)"); return false; }
   if(!sym.RefreshRates()) { Reject("RefreshRates failed"); return false; }

   MqlTick t;
   if(!SymbolInfoTick(g_symbol, t)) { Reject("SymbolInfoTick failed"); return false; }

   double price = (dir > 0) ? t.ask : t.bid;
   double slDist = CalcSlDistance(price);
   if(slDist <= 0)
   {
      if(InpVerboseLog) Print("SL calc failed");
      Reject("SL distance calc failed (too wide vs ATR cap)");
      return false;
   }

   double sl, tp;
   if(dir > 0)
   {
      sl = NormalizePrice(price - slDist);
      tp = NormalizePrice(price + slDist * InpRewardRisk);
   }
   else
   {
      sl = NormalizePrice(price + slDist);
      tp = NormalizePrice(price - slDist * InpRewardRisk);
   }

   // Validate stops distance
   double minDist = g_stopsLevel * g_point;
   if(MathAbs(price - sl) < minDist || MathAbs(price - tp) < minDist)
   {
      if(InpVerboseLog) Print("SL/TP too close to broker min");
      Reject("SL/TP closer than broker StopsLevel");
      return false;
   }

   double vol = CalcVolume(price, sl, dir > 0);
   if(vol <= 0)
   {
      Reject("Volume calc failed (risk/margin/min-lot)");
      return false;
   }

   // Risk limits
   int curDir;
   int openCount = CountOwnPositions(curDir);
   if(openCount >= InpMaxPositions)
   {
      Reject("Max positions reached");
      return false;
   }

   double aggRisk = OpenRiskDollars();
   double newTradeRisk = MathAbs(OrderProfitAtVol(price, sl, vol, dir > 0));
   double maxAggDollar = acc.Equity() * InpMaxAggregateRisk / 100.0;
   if(aggRisk + newTradeRisk > maxAggDollar * 1.001)
   {
      if(InpVerboseLog) PrintFormat("Agg risk limit: %.2f+%.2f > %.2f",
                                    aggRisk, newTradeRisk, maxAggDollar);
      Reject("Aggregate risk limit would be exceeded");
      return false;
   }

   // Send
   bool ok = false;
   if(dir > 0) ok = trade.Buy(vol, g_symbol, price, sl, tp, "TrioScalper");
   else        ok = trade.Sell(vol, g_symbol, price, sl, tp, "TrioScalper");

   if(!ok)
   {
      PrintFormat("Order failed: retcode=%d %s",
                  trade.ResultRetcode(),
                  trade.ResultRetcodeDescription());
      return false;
   }

   PrintFormat("ENTRY %s vol=%.2f px=%.5f sl=%.5f tp=%.5f retcode=%d",
               (dir > 0 ? "BUY" : "SELL"), vol, price, sl, tp, trade.ResultRetcode());

   g_lastEntryMs    = NowMs();
   g_lastEntryScore = g_mom.score;
   g_lastEntryDir   = dir;
   return true;
}

double OrderProfitAtVol(double entry, double sl, double vol, bool isBuy)
{
   double money = 0;
   ENUM_ORDER_TYPE otype = isBuy ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
   if(!OrderCalcProfit(otype, g_symbol, vol, entry, sl, money)) return 0;
   return money;
}

//+------------------------------------------------------------------+
//| Position Manager: reverse exit, BE, trailing                    |
//+------------------------------------------------------------------+
void ManagePositions()
{
   if(g_tickCount < 10) return;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(!pos.SelectByIndex(i)) continue;
      if(pos.Magic() != InpMagic) continue;
      if(pos.Symbol() != g_symbol) continue;

      ManageSingle(i);
   }
}

void ManageSingle(int idx)
{
   if(!pos.SelectByIndex(idx)) return;
   ulong ticket = pos.Ticket();
   bool isBuy   = (pos.PositionType() == POSITION_TYPE_BUY);
   double open  = pos.PriceOpen();
   double sl    = pos.StopLoss();
   double tp    = pos.TakeProfit();
   double vol   = pos.Volume();

   // Break-even
   if(InpUseBreakEven && tp > 0)
   {
      double distanceToTP = MathAbs(tp - open);
      double curPrice = isBuy ? sym.Bid() : sym.Ask();
      double move = isBuy ? (curPrice - open) : (open - curPrice);
      if(move >= distanceToTP * InpBreakEvenTrigger)
      {
         double bePrice = NormalizePrice(open);
         bool needMove = isBuy ? (sl < bePrice) : (sl > bePrice || sl == 0);
         if(needMove)
         {
            if(trade.PositionModify(ticket, bePrice, tp))
               PrintFormat("BE set on %I64u", ticket);
         }
      }
   }

   // Trailing stop
   if(InpUseTrailing && tp > 0)
   {
      double distanceToTP = MathAbs(tp - open);
      double curPrice = isBuy ? sym.Bid() : sym.Ask();
      double move = isBuy ? (curPrice - open) : (open - curPrice);
      if(move >= distanceToTP * InpTrailStart)
      {
         double trailDist = g_atr * InpAtrMult;
         if(trailDist <= 0) trailDist = (CurrentSpreadPoints() * g_point) * 2;
         double newSl = isBuy ? NormalizePrice(curPrice - trailDist)
                              : NormalizePrice(curPrice + trailDist);
         bool needMove = isBuy ? (newSl > sl) : (newSl < sl || sl == 0);
         if(needMove && MathAbs(curPrice - newSl) > g_stopsLevel * g_point)
         {
            if(trade.PositionModify(ticket, newSl, tp))
               PrintFormat("TRAIL on %I64u -> %.5f", ticket, newSl);
         }
      }
   }

   // Opposing momentum exit
   if(InpUseOppExit)
   {
      bool oppStrongBuy  = (g_mom.signal == 1  && g_mom.score >= InpOppExitScore);
      bool oppStrongSell = (g_mom.signal == -1 && g_mom.score >= InpOppExitScore);

      if(isBuy && oppStrongSell)
      {
         g_oppCountBuy++;
         if(g_oppCountBuy >= InpOppExitConfirm)
         {
            if(trade.PositionClose(ticket))
            {
               PrintFormat("Opp momentum exit BUY %I64u", ticket);
               g_oppCountBuy = 0;
            }
         }
      }
      else if(isBuy) g_oppCountBuy = 0;

      if(!isBuy && oppStrongBuy)
      {
         g_oppCountSell++;
         if(g_oppCountSell >= InpOppExitConfirm)
         {
            if(trade.PositionClose(ticket))
            {
               PrintFormat("Opp momentum exit SELL %I64u", ticket);
               g_oppCountSell = 0;
            }
         }
      }
      else if(!isBuy) g_oppCountSell = 0;
   }
}

//+------------------------------------------------------------------+
//| Main tick handler                                                |
//+------------------------------------------------------------------+
void OnTick()
{
   g_rejectReason = "";
   UpdateDailyEquity();
   CollectTick();
   UpdateVolatility();
   ComputeMomentum();

   // Emergency close
   if(InpEmergencyClose && DailyLossBreached() && CountOwnPositions(g_oppCountSell) > 0)
   {
      Print("EMERGENCY CLOSE: daily loss breached");
      CloseAll();
      return;
   }

   // Manage existing positions always (even outside session)
   ManagePositions();

   // New entries only in session + not daily breach + trading enabled
   if(!InpEnableTrading)
   {
      Reject("Trading disabled");
      LogRejectIfAny();
      return;
   }
   if(DailyLossBreached())
   {
      static int logOnce = 0;
      if(logOnce++ % 1000 == 0) Print("Daily loss limit - no new entries");
      Reject("Daily loss limit breached");
      LogRejectIfAny();
      return;
   }
   if(!InSession())
   {
      Reject("Outside session window");
      LogRejectIfAny();
      return;
   }
   if(!g_mom.valid)
   {
      Reject("Momentum not valid (insufficient data)");
      LogRejectIfAny();
      return;
   }
   if(g_mom.signal == 0)
   {
      LogRejectIfAny();
      return;
   }

   // Cooldown
   if(!CooldownPassed())
   {
      Reject("Entry cooldown active");
      LogRejectIfAny();
      return;
   }

   // Position limit
   int dirSum;
   int openCount = CountOwnPositions(dirSum);
   if(openCount >= InpMaxPositions)
   {
      Reject("Max positions reached");
      LogRejectIfAny();
      return;
   }

   // Re-entry gate: require either fresh impulse (direction change)
   // or meaningful score increase
   if(g_lastEntryDir == g_mom.signal && g_lastEntryMs > 0)
   {
      if(g_mom.score - g_lastEntryScore < InpReentryScoreDelta)
      {
         Reject("Re-entry blocked: score increase too small");
         LogRejectIfAny();
         return;
      }
   }

   // Trading permissions
   if(!acc.TradeAllowed())
   {
      Reject("Account trading not allowed");
      LogRejectIfAny();
      return;
   }
   if(sym.TradeMode() != SYMBOL_TRADE_MODE_FULL)
   {
      Reject("Symbol trade mode not FULL");
      LogRejectIfAny();
      return;
   }

   if(!ExecuteEntry(g_mom.signal))
      LogRejectIfAny();
   else
      g_rejectReason = "";
}

void CloseAll()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(!pos.SelectByIndex(i)) continue;
      if(pos.Magic() != InpMagic) continue;
      if(pos.Symbol() != g_symbol) continue;
      trade.PositionClose(pos.Ticket());
   }
}

//+------------------------------------------------------------------+
//| OnTimer — dashboard + safety timer                              |
//+------------------------------------------------------------------+
void OnTimer()
{
   UpdateDailyEquity();
   if(InpShowDashboard) UpdateDashboard();
}

//+------------------------------------------------------------------+
//| Dashboard                                                        |
//+------------------------------------------------------------------+
void UpdateDashboard()
{
   int ms = (int)(NowMs() & 0x7FFFFFFF);
   // throttle dashboard to ~200ms
   static long lastMs = 0;
   long now = NowMs();
   if(now - lastMs < 200) return;
   lastMs = now;

   int x = 10, y = 20, lh = 18;
   string sym_name = g_symbol;
   double spread = CurrentSpreadPoints();
   string sig = (g_mom.signal > 0 ? "BUY" : (g_mom.signal < 0 ? "SELL" : "WAIT"));
   color sigColor = (g_mom.signal > 0 ? clrLime : (g_mom.signal < 0 ? clrTomato : clrSilver));
   int cnt; int dirSum; cnt = CountOwnPositions(dirSum);
   double pnl = FloatingPnL();
   double dd  = DailyDrawdownPct();

   DrawLabel("STATUS",  x, y, "Trio Scalper V1 | " + sym_name, clrWhite);
   DrawLabel("STATE",   x, y+lh*1, "EA: " + (InpEnableTrading?"ACTIVE":"DISABLED") +
              "  " + SessionStatusStr(), InSession()?clrLime:clrOrange);
   DrawLabel("SPREAD",  x, y+lh*2, StringFormat("Spread: %.0f pts (max %.0f)", spread, InpMaxSpreadPoints),
             spread<=InpMaxSpreadPoints?clrLime:clrRed);
   DrawLabel("SCORE",   x, y+lh*3, StringFormat("Momentum Score: %.1f", g_mom.score),
             g_mom.score >= InpMinMomentumScore ? clrLime : clrSilver);
   DrawLabel("SIGNAL",  x, y+lh*4, "Signal: " + sig, sigColor);
   DrawLabel("VEL",     x, y+lh*5, StringFormat("Velocity: %.5f  Accel: %.5f",
              g_mom.velocity, g_mom.acceleration), clrSilver);
   DrawLabel("CONS",    x, y+lh*6, StringFormat("Consistency: %.0f%%  Efficiency: %.2f",
              g_mom.consistency*100, g_mom.efficiency), clrSilver);
   DrawLabel("POS",     x, y+lh*7, StringFormat("Open positions: %d / %d", cnt, InpMaxPositions),
             cnt >= InpMaxPositions ? clrRed : clrWhite);
   DrawLabel("PNL",     x, y+lh*8, StringFormat("Floating P/L: %.2f", pnl),
             pnl>=0?clrLime:clrRed);
   DrawLabel("DD",      x, y+lh*9, StringFormat("Daily DD: %.2f%% / %.2f%%", dd, InpMaxDailyLoss),
             dd >= InpMaxDailyLoss ? clrRed : clrWhite);
   DrawLabel("ATR",     x, y+lh*10, StringFormat("ATR M1: %.5f  ShortVol: %.5f", g_atr, g_shortVol), clrSilver);
   DrawLabel("REASON",  x, y+lh*11, "Last reject: " +
             (g_rejectReason == "" ? g_lastRejectLogged : g_rejectReason),
             clrOrange);
}

void DrawLabel(string name, int x, int y, string text, color clr)
{
   string objName = g_dashPrefix + name;
   if(ObjectFind(0, objName) < 0)
   {
      ObjectCreate(0, objName, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, objName, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, objName, OBJPROP_XDISTANCE, x);
      ObjectSetInteger(0, objName, OBJPROP_YDISTANCE, y);
      ObjectSetInteger(0, objName, OBJPROP_FONTSIZE, 9);
      ObjectSetString(0, objName, OBJPROP_FONT, "Consolas");
      ObjectSetInteger(0, objName, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, objName, OBJPROP_HIDDEN, true);
   }
   ObjectSetString(0, objName, OBJPROP_TEXT, text);
   ObjectSetInteger(0, objName, OBJPROP_COLOR, clr);
}
//+------------------------------------------------------------------+