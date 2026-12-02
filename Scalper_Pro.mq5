//+------------------------------------------------------------------+
//|                                                Scalper_Pro.mq5   |
//|                              Scalper Pro - fixed-lot straddle    |
//|                              execution shell (pending stops).    |
//+------------------------------------------------------------------+
#property copyright "Scalper Pro"
#property version   "2.20"
#property strict
// Fixed-lot straddle execution shell using pending stop orders.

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

// NOTE: position risk is fixed via InpLotSize in the EXECUTION group.
input group "=== RISK MANAGEMENT ==="
input double   InpMaxDailyLoss        = 3.0;         // Max daily loss (% equity)
input int      InpMaxPositions        = 4;           // Max simultaneous positions
input bool     InpEmergencyClose      = false;       // Emergency close on daily loss breach
input int      InpDailyResetHour      = 0;           // Daily reset hour (server time)

input group "=== EXECUTION ==="
input double   InpLotSize             = 0.01;        // Fixed lot size per trade

input group "=== ENTRY MANAGEMENT ==="
input int      InpEntryCooldownMs     = 500;         // Entry cooldown (ms)

input group "=== ENGINE SELECTOR ==="
enum ENUM_ENGINE_MODE
{
   ENGINE_1 = 0,   // Engine 1 - cross-linked stops (BUY SL == SELL TP)
   ENGINE_2 = 1    // Engine 2 - 1:1 R:R per side, OCO forced
};
input ENUM_ENGINE_MODE InpEngineMode = ENGINE_1;     // Active engine

input group "=== RISK:REWARD (ENGINE 2 ONLY) ==="
enum ENUM_RRR
{
   RRR_1_1   = 0,   // 1 : 1
   RRR_1_1_5 = 1,   // 1 : 1.5
   RRR_1_2   = 2,   // 1 : 2
   RRR_1_3   = 3,   // 1 : 3
   RRR_2_1   = 4,   // 2 : 1
   RRR_3_1   = 5    // 3 : 1
};
input ENUM_RRR InpRrr = RRR_1_1;                     // Engine 2 R:R ratio

input group "=== STRADDLE ENTRY ==="
input double   InpStraddleDistance    = 5.0;         // Distance from ref price to stop order (price units)
input double   InpTpDistance          = 10.0;        // TP distance from stop entry (price units)
input bool     InpCancelOppositeOnFill = true;       // Cancel opposite pending when one fills
input int      InpPendingExpiryMinutes = 0;          // Pending order expiry (0 = no expiry)

input group "=== CYCLE LOOP ==="
input bool     InpLoopEnabled           = true;      // Enable auto-repeating cycle
input bool     InpCloseAllOnCycleEnd    = true;      // Force-close other open positions on TP/SL hit
input int      InpHistoryLookbackSeconds= 60;        // Lookback for TP/SL detection (sec)

input group "=== SPREAD / SLIPPAGE ==="
input double   InpMaxSpreadPoints     = 50;          // Max spread (points)
input int      InpMaxSlippagePoints   = 30;          // Max slippage (points)

input group "=== SESSION (EAT = UTC+3) ==="
input bool     InpUseSession          = true;        // Enable session filter
input int      InpSessionStartHour    = 18;          // Session start hour (EAT)
input int      InpSessionStartMin     = 30;          // Session start minute (EAT)
input int      InpSessionEndHour      = 20;          // Session end hour (EAT)
input int      InpSessionEndMin       = 0;           // Session end minute (EAT)
input int      InpServerUtcOffset     = 2;           // Broker server UTC offset (hours)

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

// State
long           g_lastEntryMs  = 0;
int            g_lastEntryDir = 0;
double         g_dayStartEquity = 0;
int            g_dayStamp      = -1;

// Straddle state
ulong          g_buyStopTicket  = 0;
ulong          g_sellStopTicket = 0;
double         g_straddleRefPrice = 0;      // price both orders were anchored to
datetime       g_straddlePlacedTime = 0;
bool           g_straddleActive = false;    // true while at least one pending straddle order is outstanding

//--- Cycle state machine
enum ECyclePhase
{
   PHASE_IDLE       = 0,   // ready to place, cooldown/gates permitting
   PHASE_PLACING    = 1,   // transient: straddle being placed this tick
   PHASE_WAITING    = 2,   // straddle placed, both sides pending
   PHASE_IN_TRADE   = 3,   // at least one side filled, position(s) open
   PHASE_RESOLVING  = 4    // cleanup in progress, then -> IDLE
};

ECyclePhase g_phase           = PHASE_IDLE;
long        g_cycleCompleteMs = 0;     // NowMs() when last cycle ended
int         g_cycleCount      = 0;     // completed cycles since EA start
string      g_lastResolveKind = "";    // "TP" or "SL"
datetime    g_lastResolveTime = 0;

//--- Position tickets we are tracking for the current cycle
ulong       g_trackedPositions[];      // array of position tickets
int         g_baseOwnPos      = 0;     // own position count sampled at cycle placement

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

   if(InpStraddleDistance <= 0 || InpTpDistance <= 0)
   {
      Print("InpStraddleDistance and InpTpDistance must be > 0");
      return INIT_PARAMETERS_INCORRECT;
   }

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

   // Init daily equity tracking
   g_dayStartEquity = acc.Equity();
   g_dayStamp = DayStamp(TimeCurrent());

   // Init straddle state
   g_buyStopTicket  = 0;
   g_sellStopTicket = 0;
   g_straddleActive = false;

   // Init cycle state
   g_phase           = PHASE_IDLE;
   g_cycleCompleteMs = 0;
   g_cycleCount      = 0;
   g_lastResolveKind = "";
   g_lastResolveTime = 0;
   ArrayResize(g_trackedPositions, 0);

   // Best-effort cleanup of orphan straddle pendings from a previous run
   CancelStraddleByComment();
   DeleteAllOwnPendings();   // sweep orphans from a prior run

   if(!EventSetMillisecondTimer(50))
   {
      Print("Warning: millisecond timer failed");
   }

   Print("Scalper_Pro initialized on ", g_symbol,
         " | fixed lot=", InpLotSize,
         " min lot=", g_volMin, " step=", g_volStep,
         " tickSize=", g_tickSize, " digits=", g_digits);
   PrintFormat("Engine mode: %s%s",
               (InpEngineMode == ENGINE_1 ? "ENGINE_1" : "ENGINE_2"),
               (InpEngineMode == ENGINE_1 ? "" : StringFormat(" R:R 1:%.2f", RrrValue())));
   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//| OnDeinit                                                         |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   EventKillTimer();
   ObjectsDeleteAll(0, g_dashPrefix);
   CancelStraddle();
   DeleteAllOwnPendings();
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

double CurrentSpreadPoints()
{
   MqlTick t;
   if(!SymbolInfoTick(g_symbol, t)) return 9999;
   return (t.ask - t.bid) / g_point;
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

int OwnPositionCount()
{
   int dirSum;
   return CountOwnPositions(dirSum);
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

//+------------------------------------------------------------------+
//| Volume calculation                                               |
//+------------------------------------------------------------------+
double CalcVolume()
{
   double lots = InpLotSize;
   lots = MathMax(g_volMin, MathMin(g_volMax, lots));
   double step = (g_volStep > 0 ? g_volStep : 0.01);
   lots = MathFloor(lots / step) * step;
   lots = NormalizeDouble(lots, LotDigits());
   if(lots < g_volMin) lots = g_volMin;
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
//| Entry cooldown                                                   |
//+------------------------------------------------------------------+
bool CooldownPassed()
{
   long now = NowMs();
   if(g_lastEntryMs == 0) return true;
   return (now - g_lastEntryMs) >= InpEntryCooldownMs;
}

//+------------------------------------------------------------------+
//| Round a price to the symbol's tick size                          |
//+------------------------------------------------------------------+
double NormalizeToTick(double price)
{
   double ts = (g_tickSize > 0 ? g_tickSize : g_point);
   double r  = MathRound(price / ts) * ts;
   return NormalizeDouble(r, g_digits);
}

//+------------------------------------------------------------------+
//| Check whether a pending order with a given ticket is still open  |
//+------------------------------------------------------------------+
bool PendingExists(ulong ticket)
{
   if(ticket == 0) return false;
   return OrderSelect(ticket);   // returns false if not found
}

//+------------------------------------------------------------------+
//| Cancel a pending order by ticket                                 |
//+------------------------------------------------------------------+
bool CancelPending(ulong ticket)
{
   if(ticket == 0) return false;
   if(!OrderSelect(ticket)) return false;
   if(!trade.OrderDelete(ticket))
   {
      PrintFormat("Cancel failed ticket=%I64u retcode=%d %s",
                  ticket, trade.ResultRetcode(),
                  trade.ResultRetcodeDescription());
      return false;
   }
   return true;
}

//+------------------------------------------------------------------+
//| Cancel any outstanding straddle pendings                         |
//+------------------------------------------------------------------+
void CancelStraddle()
{
   if(g_buyStopTicket  > 0) CancelPending(g_buyStopTicket);
   if(g_sellStopTicket > 0) CancelPending(g_sellStopTicket);
   g_buyStopTicket  = 0;
   g_sellStopTicket = 0;
   g_straddleActive = false;
}

//+------------------------------------------------------------------+
//| Find a pending order ticket by type and entry price (our magic)  |
//+------------------------------------------------------------------+
ulong FindPendingTicket(ENUM_ORDER_TYPE type, double entryPrice)
{
   double tol = g_point * 2;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket == 0) continue;
      if(!OrderSelect(ticket)) continue;
      if(OrderGetString(ORDER_SYMBOL) != g_symbol) continue;
      if(OrderGetInteger(ORDER_MAGIC) != InpMagic) continue;
      if((ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE) != type) continue;
      double op = OrderGetDouble(ORDER_PRICE_OPEN);
      if(MathAbs(op - entryPrice) <= tol) return ticket;
   }
   return 0;
}

//+------------------------------------------------------------------+
//| Cancel any pending orders with our magic+symbol+straddle comment |
//+------------------------------------------------------------------+
void CancelStraddleByComment()
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket == 0) continue;
      if(!OrderSelect(ticket)) continue;
      if(OrderGetString(ORDER_SYMBOL) != g_symbol) continue;
      if(OrderGetInteger(ORDER_MAGIC) != InpMagic) continue;
      string cmt = OrderGetString(ORDER_COMMENT);
      if(StringFind(cmt, "Straddle") >= 0)
         trade.OrderDelete(ticket);
   }
}

//+------------------------------------------------------------------+
//| Place the straddle (both stop orders)                            |
//| Returns true only if BOTH orders are accepted by the broker      |
//+------------------------------------------------------------------+
bool PlaceStraddle()
{
   if(!InpEnableTrading) return false;
   if(!sym.RefreshRates()) return false;

   MqlTick t;
   if(!SymbolInfoTick(g_symbol, t)) return false;

   // Spread gate
   if(CurrentSpreadPoints() > InpMaxSpreadPoints)
   {
      if(InpVerboseLog)
         PrintFormat("Skip straddle: spread %.0f > max %.0f",
                     CurrentSpreadPoints(), InpMaxSpreadPoints);
      return false;
   }

   // 1) Reference price (midpoint)
   double ref = (t.ask + t.bid) * 0.5;

   // 2) Price levels
   double d   = InpStraddleDistance;
   double tpD = InpTpDistance;

   double buyEntry  = NormalizeToTick(ref + d);
   double buyTp     = NormalizeToTick(ref + d + tpD);

   double sellEntry = NormalizeToTick(ref - d);
   double sellTp    = NormalizeToTick(ref - d - tpD);

   double buySl  = 0;
   double sellSl = 0;

   if(InpEngineMode == ENGINE_1)
   {
      // Engine 1: cross-linked stops (BUY SL == SELL TP, SELL SL == BUY TP)
      buySl  = sellTp;                       // ref - D - T
      sellSl = buyTp;                        // ref + D + T
   }
   else // ENGINE_2
   {
      // Engine 2: SL distance is fixed at T (InpTpDistance).
      // TP distance = T * RrrValue().
      double slDist = tpD;                 // SL distance from entry
      double tpDist = tpD * RrrValue();    // TP distance from entry

      buyEntry  = NormalizeToTick(ref + d);
      buySl     = NormalizeToTick(buyEntry - slDist);
      buyTp     = NormalizeToTick(buyEntry + tpDist);

      sellEntry = NormalizeToTick(ref - d);
      sellSl    = NormalizeToTick(sellEntry + slDist);
      sellTp    = NormalizeToTick(sellEntry - tpDist);
   }

   // 3) Sanity: stop orders must be on the correct side of market
   if(buyEntry <= t.ask)  { if(InpVerboseLog) Print("BUY STOP entry <= Ask; skipping"); return false; }
   if(sellEntry >= t.bid) { if(InpVerboseLog) Print("SELL STOP entry >= Bid; skipping"); return false; }

   // 4) Sanity: SL/TP must be beyond broker StopsLevel from entry
   double minDist = g_stopsLevel * g_point;
   if(MathAbs(buyEntry - buyTp) < minDist || MathAbs(buyEntry - buySl) < minDist)  { Print("BUY SL/TP too close to entry");  return false; }
   if(MathAbs(sellEntry - sellTp) < minDist || MathAbs(sellEntry - sellSl) < minDist){ Print("SELL SL/TP too close to entry"); return false; }

   // 5) Volume
   double vol = CalcVolume();
   if(vol <= 0) return false;

   // 6) Margin check for BOTH orders (approximate)
   double marginReq = 0;
   if(!OrderCalcMargin(ORDER_TYPE_BUY, g_symbol, vol, buyEntry, marginReq)) { Print("OrderCalcMargin BUY failed"); return false; }
   if(marginReq * 2.0 > acc.FreeMargin() * 0.9)
   {
      PrintFormat("Skip straddle: margin %.2f x2 > free %.2f", marginReq, acc.FreeMargin());
      return false;
   }

   // 7) Expiry
   datetime expiry = 0;
   ENUM_ORDER_TYPE_TIME timeType = ORDER_TIME_GTC;
   if(InpPendingExpiryMinutes > 0)
   {
      expiry = TimeCurrent() + InpPendingExpiryMinutes * 60;
      timeType = ORDER_TIME_SPECIFIED;
   }

   // 8) Send orders
   g_buyStopTicket  = 0;
   g_sellStopTicket = 0;

   bool okBuy = trade.BuyStop(vol, buyEntry, g_symbol, buySl, buyTp, timeType, expiry, "Scalper_Pro Straddle BUY");
   uint buyRc = trade.ResultRetcode();

   bool okSell = trade.SellStop(vol, sellEntry, g_symbol, sellSl, sellTp, timeType, expiry, "Scalper_Pro Straddle SELL");
   uint sellRc = trade.ResultRetcode();

   // 9) Resolve tickets robustly (do not rely on ResultOrder())
   g_buyStopTicket  = FindPendingTicket(ORDER_TYPE_BUY_STOP, buyEntry);
   g_sellStopTicket = FindPendingTicket(ORDER_TYPE_SELL_STOP, sellEntry);

   if(!okBuy || !okSell || g_buyStopTicket == 0 || g_sellStopTicket == 0)
   {
      PrintFormat("Straddle placement failed. buy_ok=%d buy_rc=%u sell_ok=%d sell_rc=%u",
                  okBuy, buyRc, okSell, sellRc);
      // Rollback: cancel whichever side was placed
      if(g_buyStopTicket > 0)  CancelPending(g_buyStopTicket);
      if(g_sellStopTicket > 0) CancelPending(g_sellStopTicket);
      g_buyStopTicket  = 0;
      g_sellStopTicket = 0;
      CancelStraddleByComment();
      g_straddleActive = false;
      return false;
   }

   g_straddleRefPrice   = ref;
   g_straddlePlacedTime = TimeCurrent();
   g_straddleActive     = true;

   PrintFormat("STRADDLE placed [%s%s]: ref=%.5f buy=%.5f tp=%.5f sl=%.5f sell=%.5f tp=%.5f sl=%.5f",
               (InpEngineMode == ENGINE_1 ? "Engine 1" : "Engine 2"),
               (InpEngineMode == ENGINE_1 ? "" : StringFormat(" R:R 1:%.2f", RrrValue())),
               ref, buyEntry, buyTp, buySl, sellEntry, sellTp, sellSl);
   return g_straddleActive;
}

//+------------------------------------------------------------------+
//| Any own pending order outstanding?                               |
//+------------------------------------------------------------------+
bool AnyPendingExists()
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket == 0) continue;
      if(!OrderSelect(ticket)) continue;
      if(OrderGetInteger(ORDER_MAGIC) != InpMagic) continue;
      if(OrderGetString(ORDER_SYMBOL) != g_symbol) continue;
      return true;
   }
   return false;
}

//+------------------------------------------------------------------+
//| Count own open positions (magic + symbol)                        |
//+------------------------------------------------------------------+
int OwnPositionCountEx()
{
   int count = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(!pos.SelectByIndex(i)) continue;
      if(pos.Magic() != InpMagic) continue;
      if(pos.Symbol() != g_symbol) continue;
      count++;
   }
   return count;
}

//+------------------------------------------------------------------+
//| Snapshot all own open position tickets into the tracked array    |
//+------------------------------------------------------------------+
void RefreshTrackedPositions()
{
   ArrayResize(g_trackedPositions, 0);
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(!pos.SelectByIndex(i)) continue;
      if(pos.Magic() != InpMagic) continue;
      if(pos.Symbol() != g_symbol) continue;
      int n = ArraySize(g_trackedPositions);
      ArrayResize(g_trackedPositions, n + 1);
      g_trackedPositions[n] = pos.Ticket();
   }
}

//+------------------------------------------------------------------+
//| Append newly opened own positions without dropping closed ones   |
//+------------------------------------------------------------------+
void TrackOpenPositions()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(!pos.SelectByIndex(i)) continue;
      if(pos.Magic() != InpMagic) continue;
      if(pos.Symbol() != g_symbol) continue;

      ulong ticket = pos.Ticket();
      bool found = false;
      for(int k = 0; k < ArraySize(g_trackedPositions); k++)
      {
         if(g_trackedPositions[k] == ticket) { found = true; break; }
      }
      if(!found)
      {
         int n = ArraySize(g_trackedPositions);
         ArrayResize(g_trackedPositions, n + 1);
         g_trackedPositions[n] = ticket;
      }
   }
}

//+------------------------------------------------------------------+
//| Determine how the last own position closed: TP / SL / OTHER / "" |
//+------------------------------------------------------------------+
string GetCloseReason()
{
   if(!HistorySelect(TimeCurrent() - InpHistoryLookbackSeconds, TimeCurrent() + 5))
      return "";

   string result = "";
   int deals = HistoryDealsTotal();
   for(int i = deals - 1; i >= 0; i--)
   {
      ulong dealTicket = HistoryDealGetTicket(i);
      if(dealTicket == 0) continue;
      if(HistoryDealGetInteger(dealTicket, DEAL_MAGIC) != InpMagic) continue;
      if(HistoryDealGetString(dealTicket, DEAL_SYMBOL) != g_symbol) continue;
      if(HistoryDealGetInteger(dealTicket, DEAL_ENTRY) != DEAL_ENTRY_OUT) continue;

      long reason = HistoryDealGetInteger(dealTicket, DEAL_REASON);
      if(reason == DEAL_REASON_TP) return "TP";
      if(reason == DEAL_REASON_SL) return "SL";
      result = "OTHER";
   }
   return result;
}

//+------------------------------------------------------------------+
//| Detect that the tracked cycle positions are all closed           |
//+------------------------------------------------------------------+
bool DetectTpSlResolution()
{
   bool hasTracked = (ArraySize(g_trackedPositions) > 0);
   bool anyOpen    = false;

   if(hasTracked)
   {
      for(int i = 0; i < ArraySize(g_trackedPositions); i++)
      {
         if(PositionSelectByTicket(g_trackedPositions[i]))
         {
            anyOpen = true;
            break;
         }
      }
   }
   else
   {
      anyOpen = (OwnPositionCountEx() > g_baseOwnPos);
   }

   if(!anyOpen)
   {
      g_phase = PHASE_RESOLVING;
      return true;
   }
   return false;
}

//+------------------------------------------------------------------+
//| Force-close all own open positions                              |
//+------------------------------------------------------------------+
void ForceCloseAllOwnPositions()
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
//| Delete all own pending orders                                   |
//+------------------------------------------------------------------+
void DeleteAllOwnPendings()
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket == 0) continue;
      if(!OrderSelect(ticket)) continue;
      if(OrderGetInteger(ORDER_MAGIC) != InpMagic) continue;
      if(OrderGetString(ORDER_SYMBOL) != g_symbol) continue;
      CancelPending(ticket);
   }
   g_buyStopTicket  = 0;
   g_sellStopTicket = 0;
   g_straddleActive = false;
}

//+------------------------------------------------------------------+
//| Close out the current cycle and arm the cooldown                 |
//+------------------------------------------------------------------+
void CompleteCycle()
{
   g_cycleCount++;
   g_cycleCompleteMs = NowMs();
   g_phase           = PHASE_IDLE;
   ArrayResize(g_trackedPositions, 0);
   PrintFormat("CYCLE #%d complete: %s", g_cycleCount,
               g_lastResolveKind == "" ? "UNKNOWN" : g_lastResolveKind);
}

//+------------------------------------------------------------------+
//| If one side of the straddle filled, react per config             |
//+------------------------------------------------------------------+
void ManageStraddle()
{
   if(!g_straddleActive) return;

   bool buyPending  = PendingExists(g_buyStopTicket);
   bool sellPending = PendingExists(g_sellStopTicket);

   // If neither is pending, the straddle is done (both filled/cancelled/
   // expired). Clear state.
   if(!buyPending && !sellPending)
   {
      g_buyStopTicket  = 0;
      g_sellStopTicket = 0;
      g_straddleActive = false;
      return;
   }

   // One side filled -> optionally cancel the other
   if(buyPending && !sellPending && OcoEnabled())
   {
      Print("SELL side filled; cancelling BUY STOP");
      CancelPending(g_buyStopTicket);
      g_buyStopTicket = 0;
      g_straddleActive = false;
   }
   else if(sellPending && !buyPending && OcoEnabled())
   {
      Print("BUY side filled; cancelling SELL STOP");
      CancelPending(g_sellStopTicket);
      g_sellStopTicket = 0;
      g_straddleActive = false;
   }
}

//+------------------------------------------------------------------+
//| OCO is forced ON for Engine 2; for Engine 1 respect the input.   |
//+------------------------------------------------------------------+
bool OcoEnabled()
{
   return (InpEngineMode == ENGINE_2) ? true : InpCancelOppositeOnFill;
}

//+------------------------------------------------------------------+
//| Numeric R:R multiplier for Engine 2 (TP distance / SL distance)  |
//+------------------------------------------------------------------+
double RrrValue()
{
   switch(InpRrr)
   {
      case RRR_1_1:   return 1.0;
      case RRR_1_1_5: return 1.5;
      case RRR_1_2:   return 2.0;
      case RRR_1_3:   return 3.0;
      case RRR_2_1:   return 0.5;   // risk 2 to make 1  => TP/SL = 0.5
      case RRR_3_1:   return 1.0/3.0;
   }
   return 1.0;
}

//+------------------------------------------------------------------+
//| Drive the cycle state machine                                    |
//+------------------------------------------------------------------+
void ManageCycle()
{
   switch(g_phase)
   {
      case PHASE_WAITING:
      {
         if(OwnPositionCountEx() > g_baseOwnPos)
         {
            RefreshTrackedPositions();
            ManageStraddle();
            g_phase = PHASE_IN_TRADE;
            if(InpVerboseLog)
               PrintFormat("CYCLE: fill detected (%d position(s) open)", OwnPositionCountEx());
         }
         else if(!AnyPendingExists())
         {
            // Both sides vanished without a fill (manual cancel / expiry)
            g_buyStopTicket   = 0;
            g_sellStopTicket  = 0;
            g_straddleActive  = false;
            g_cycleCompleteMs = NowMs();
            g_phase           = PHASE_IDLE;
            Print("CYCLE: straddle cancelled/expired without fill -> IDLE");
         }
         break;
      }

      case PHASE_IN_TRADE:
         TrackOpenPositions();
         ManageStraddle();
         DetectTpSlResolution();
         break;

      case PHASE_RESOLVING:
      {
         string reason = GetCloseReason();
         if(reason != "")
         {
            g_lastResolveKind = reason;
            g_lastResolveTime = TimeCurrent();
            if(InpVerboseLog)
               PrintFormat("CYCLE: resolved via %s", reason);
         }

         if(InpCloseAllOnCycleEnd)
            ForceCloseAllOwnPositions();
         DeleteAllOwnPendings();
         CompleteCycle();
         break;
      }

      default:
         break;
   }
}

//+------------------------------------------------------------------+
//| Main tick handler                                                |
//+------------------------------------------------------------------+
void OnTick()
{
   UpdateDailyEquity();

   // Cycle state machine first (WAITING/IN_TRADE/RESOLVING handling)
   ManageCycle();

   // Emergency close check
   if(InpEmergencyClose && DailyLossBreached() && OwnPositionCountEx() > 0)
   {
      Print("EMERGENCY CLOSE: daily loss breached");
      CloseAll();
      DeleteAllOwnPendings();
      if(g_phase != PHASE_IDLE)
      {
         g_cycleCompleteMs = NowMs();
         g_phase           = PHASE_IDLE;
      }
      return;
   }

   if(!InpEnableTrading) return;

   // Single-shot mode: allow one placement, then stop
   if(!InpLoopEnabled && g_straddlePlacedTime != 0) return;

   // Only IDLE may place a new straddle
   if(g_phase != PHASE_IDLE) return;

   // One cycle at a time unless concurrent positions are allowed
   if(InpCloseAllOnCycleEnd && OwnPositionCountEx() > 0) return;

   // No stray pendings before placing
   if(AnyPendingExists()) return;

   if(DailyLossBreached()) return;
   if(!InSession())        return;
   if(!CooldownPassed())   return;

   // Cycle-end cooldown
   if(g_cycleCompleteMs > 0 && NowMs() - g_cycleCompleteMs < InpEntryCooldownMs) return;

   // Broker / account permissions
   if(!acc.TradeAllowed()) return;
   if(sym.TradeMode() != SYMBOL_TRADE_MODE_FULL) return;

   // Place the straddle
   g_phase      = PHASE_PLACING;
   g_baseOwnPos = OwnPositionCountEx();

   if(PlaceStraddle())
   {
      g_lastEntryMs = NowMs();   // cooldown starts when placed
      g_phase       = PHASE_WAITING;
   }
   else
   {
      g_phase = PHASE_IDLE;
   }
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
string PhaseName()
{
   switch(g_phase)
   {
      case PHASE_IDLE:      return "IDLE";
      case PHASE_PLACING:   return "PLACING";
      case PHASE_WAITING:   return "WAITING";
      case PHASE_IN_TRADE:  return "IN TRADE";
      case PHASE_RESOLVING: return "RESOLVING";
   }
   return "?";
}

color PhaseColor()
{
   switch(g_phase)
   {
      case PHASE_IDLE:      return clrSilver;
      case PHASE_PLACING:   return clrYellow;
      case PHASE_WAITING:   return clrAqua;
      case PHASE_IN_TRADE:  return clrLime;
      case PHASE_RESOLVING: return clrOrange;
   }
   return clrWhite;
}

void UpdateDashboard()
{
   // throttle dashboard to ~200ms
   static long lastMs = 0;
   long now = NowMs();
   if(now - lastMs < 200) return;
   lastMs = now;

   int x = 10, y = 20, lh = 18;
   string sym_name = g_symbol;
   double spread = CurrentSpreadPoints();
   int cnt; int dirSum; cnt = CountOwnPositions(dirSum);
   double pnl = FloatingPnL();
   double dd  = DailyDrawdownPct();

   DrawLabel("STATUS",  x, y, "Scalper_Pro | " + sym_name, clrWhite);
   DrawLabel("STATE",   x, y+lh*1, "EA: " + (InpEnableTrading?"ACTIVE":"DISABLED") +
              "  " + SessionStatusStr(), InSession()?clrLime:clrOrange);
   DrawLabel("SPREAD",  x, y+lh*2, StringFormat("Spread: %.0f pts (max %.0f)", spread, InpMaxSpreadPoints),
             spread<=InpMaxSpreadPoints?clrLime:clrRed);
   DrawLabel("LOT",     x, y+lh*3, StringFormat("Fixed lot: %.2f", InpLotSize), clrWhite);
   DrawLabel("STOPS",   x, y+lh*4, "SL/TP: on stop orders", clrOrange);
   DrawLabel("TRIGGER", x, y+lh*5, "Trigger: Straddle (pending stops)", clrSilver);
   DrawLabel("POS",     x, y+lh*6, StringFormat("Open positions: %d / %d", cnt, InpMaxPositions),
             cnt >= InpMaxPositions ? clrRed : clrWhite);
   DrawLabel("PNL",     x, y+lh*7, StringFormat("Floating P/L: %.2f", pnl),
             pnl>=0?clrLime:clrRed);
   DrawLabel("DD",      x, y+lh*8, StringFormat("Daily DD: %.2f%% / %.2f%%", dd, InpMaxDailyLoss),
             dd >= InpMaxDailyLoss ? clrRed : clrWhite);
   DrawLabel("STRADDLE", x, y+lh*9, StringFormat("Straddle: ref=%.5f  buy#%I64u  sell#%I64u  active=%s",
             g_straddleRefPrice, g_buyStopTicket, g_sellStopTicket,
             g_straddleActive ? "YES" : "NO"), clrSilver);
   string engineTxt = (InpEngineMode == ENGINE_1)
      ? "Engine: 1 (cross-linked stops, derived R:R)"
      : StringFormat("Engine: 2 (R:R 1:%.2f, OCO forced)", RrrValue());
   DrawLabel("ENGINE", x, y+lh*10, engineTxt,
             (InpEngineMode == ENGINE_1 ? clrSilver : clrAqua));
   DrawLabel("PHASE",   x, y+lh*11, StringFormat("Phase: %s  Loop: %s", PhaseName(), InpLoopEnabled ? "ON" : "OFF"),
             PhaseColor());
   DrawLabel("CYCLE",   x, y+lh*12, StringFormat("Cycle: #%d  Last: %s  (%s)",
             g_cycleCount, g_lastResolveKind == "" ? "-" : g_lastResolveKind,
             g_lastResolveTime > 0 ? TimeToString(g_lastResolveTime, TIME_DATE|TIME_SECONDS) : "-"), clrSilver);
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
