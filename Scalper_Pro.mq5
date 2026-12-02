//+------------------------------------------------------------------+
//|                                                Scalper_Pro.mq5   |
//|                              Scalper Pro - signal-less fixed-lot |
//|                              execution shell. No SL/TP.          |
//+------------------------------------------------------------------+
#property copyright "Scalper Pro"
#property version   "2.00"
#property strict
// Signal-less fixed-lot execution shell. No SL/TP.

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

   // Init daily equity tracking
   g_dayStartEquity = acc.Equity();
   g_dayStamp = DayStamp(TimeCurrent());

   if(!EventSetMillisecondTimer(50))
   {
      Print("Warning: millisecond timer failed");
   }

   Print("Scalper_Pro initialized on ", g_symbol,
         " | fixed lot=", InpLotSize,
         " min lot=", g_volMin, " step=", g_volStep,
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
//| Execution: Open position                                        |
//+------------------------------------------------------------------+
bool ExecuteEntry(int dir)
{
   if(!sym.RefreshRates()) return false;

   MqlTick t;
   if(!SymbolInfoTick(g_symbol, t)) return false;

   double price = (dir > 0) ? t.ask : t.bid;
   double vol = CalcVolume();

   // Margin feasibility check
   double marginRequired = 0;
   ENUM_ORDER_TYPE otype = (dir > 0 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL);
   if(!OrderCalcMargin(otype, g_symbol, vol, price, marginRequired)) return false;
   if(marginRequired > acc.FreeMargin() * 0.9)
   {
      if(InpVerboseLog)
         PrintFormat("Skip: margin %.2f > free %.2f", marginRequired, acc.FreeMargin());
      return false;
   }

   // Send (no SL/TP)
   bool ok = false;
   if(dir > 0) ok = trade.Buy(vol, g_symbol, price, 0, 0, "Scalper_Pro");
   else        ok = trade.Sell(vol, g_symbol, price, 0, 0, "Scalper_Pro");

   if(!ok)
   {
      PrintFormat("Order failed: retcode=%d %s",
                  trade.ResultRetcode(),
                  trade.ResultRetcodeDescription());
      return false;
   }

   PrintFormat("ENTRY %s vol=%.2f px=%.5f retcode=%d",
               (dir > 0 ? "BUY" : "SELL"), vol, price, trade.ResultRetcode());

   g_lastEntryMs  = NowMs();
   g_lastEntryDir = dir;
   return true;
}

//+------------------------------------------------------------------+
//| PLACEHOLDER: replace with your real entry trigger.              |
//| Return true and set dir (+1 buy, -1 sell) to allow entry.       |
//| Default returns false -> Scalper_Pro will NOT trade until       |
//| this function is implemented by the user.                       |
//+------------------------------------------------------------------+
bool ShouldEnter(int &dir)
{
   dir = 0;
   return false;
}

//+------------------------------------------------------------------+
//| Main tick handler                                                |
//+------------------------------------------------------------------+
void OnTick()
{
   UpdateDailyEquity();

   // Emergency close
   if(InpEmergencyClose && DailyLossBreached() && OwnPositionCount() > 0)
   {
      Print("EMERGENCY CLOSE: daily loss breached");
      CloseAll();
      return;
   }

   if(!InpEnableTrading) return;
   if(DailyLossBreached()) return;
   if(!InSession()) return;

   int dir = 0;
   if(!ShouldEnter(dir) || dir == 0) return;

   if(!CooldownPassed()) return;

   int dirSum;
   int openCount = CountOwnPositions(dirSum);
   if(openCount >= InpMaxPositions) return;

   if(g_lastEntryDir == dir && g_lastEntryMs > 0) return;

   if(!acc.TradeAllowed()) return;
   if(sym.TradeMode() != SYMBOL_TRADE_MODE_FULL) return;

   ExecuteEntry(dir);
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
   DrawLabel("STOPS",   x, y+lh*4, "SL/TP: NONE", clrOrange);
   DrawLabel("TRIGGER", x, y+lh*5, "Trigger: ShouldEnter()", clrSilver);
   DrawLabel("POS",     x, y+lh*6, StringFormat("Open positions: %d / %d", cnt, InpMaxPositions),
             cnt >= InpMaxPositions ? clrRed : clrWhite);
   DrawLabel("PNL",     x, y+lh*7, StringFormat("Floating P/L: %.2f", pnl),
             pnl>=0?clrLime:clrRed);
   DrawLabel("DD",      x, y+lh*8, StringFormat("Daily DD: %.2f%% / %.2f%%", dd, InpMaxDailyLoss),
             dd >= InpMaxDailyLoss ? clrRed : clrWhite);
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
