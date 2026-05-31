//+------------------------------------------------------------------+
//|  KenSRI_EA.mq5                                                   |
//|  Session Range Indicator EA — Range / False Breakout / Mark&Reset|
//|  Built for Ken | Pocket Option companion | MT5                   |
//|  Strategy: Asia range → London false breakout → Mark & Reset     |
//+------------------------------------------------------------------+
#property copyright "Ken Trading EA"
#property version   "2.00"
#property strict

#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>

CTrade         trade;
CPositionInfo  posInfo;

//+------------------------------------------------------------------+
//  INPUT PARAMETERS
//+------------------------------------------------------------------+

// --- Session times (UTC hour) ---
input group "=== SESSION TIMES (UTC) ==="
input int    AsiaStart    = 0;   // Asia open hour (UTC)
input int    AsiaEnd      = 8;   // Asia close hour (UTC)
input int    LondonStart  = 8;   // London open hour (UTC)
input int    LondonEnd    = 16;  // London close hour (UTC)
input int    NYStart      = 13;  // NY open hour (UTC)
input int    NYEnd        = 21;  // NY close hour (UTC)

// --- Step 1: Range settings ---
input group "=== STEP 1: RANGE ==="
input double TightThresholdPips = 25.0;  // Asia tight range threshold (pips)
input bool   TradeOnlyTightAsia = false; // Only trade when Asia was tight

// --- Step 2: False Breakout settings ---
input group "=== STEP 2: FALSE BREAKOUT ==="
input double SweepPips        = 3.0;   // Min pips beyond Asia H/L to qualify as sweep
input int    FBConfirmCandles = 2;     // Candles to close back inside range to confirm FB
input double FBMinBodyPct     = 40.0;  // Min candle body % (filters weak candles)

// --- Step 3: Mark & Reset settings ---
input group "=== STEP 3: MARK & RESET ==="
input bool   UseRetestEntry   = true;  // Wait for price to retest broken level (Mark)
input double RetestPips       = 2.0;   // How close price must return to level (pips)
input int    RetestExpiry     = 10;    // Bars to wait for retest before cancelling

// --- Risk management ---
input group "=== RISK MANAGEMENT ==="
input double RiskPercent      = 2.0;   // Risk per trade (% of balance)
input double RRRatio          = 2.0;   // Reward:Risk ratio (TP = SL × this)
input double SLBufferPips     = 3.0;   // SL buffer beyond swing high/low (pips)
input int    MaxTradesSession = 2;     // Max trades per session
input int    MaxTradesDay     = 4;     // Max trades per day (all sessions)
input bool   UseBreakEven     = true;  // Move SL to break-even at 1:1
input double TrailingStartPips= 10.0;  // Start trailing SL after X pips profit

// --- Filters ---
input group "=== FILTERS ==="
input bool   FilterLowVolume  = true;  // Skip trades in dead zone (21-00 UTC)
input bool   FilterFriday     = true;  // No new trades on Friday after 14:00 UTC
input int    MagicNumber      = 202400; // EA magic number

//+------------------------------------------------------------------+
//  GLOBAL VARIABLES
//+------------------------------------------------------------------+

// Session range tracking
double AsiaHigh   = 0, AsiaLow   = 0;
double LondonHigh = 0, LondonLow = 0;
double NYHigh     = 0, NYLow     = 0;

double AsiaHighFrozen = 0, AsiaLowFrozen = 0;
bool   AsiaRangeSet   = false;
bool   AsiaWasTight   = false;

// Step 2: False Breakout state
bool   SweepHighDetected = false;
bool   SweepLowDetected  = false;
bool   FBHighConfirmed   = false;
bool   FBLowConfirmed    = false;
int    SweepHighBar      = 0;
int    SweepLowBar       = 0;

// Step 3: Mark & Reset state
bool   WaitingRetestHigh = false;
bool   WaitingRetestLow  = false;
int    RetestBarCounter  = 0;
double MarkLevelHigh     = 0;
double MarkLevelLow      = 0;

// Trade tracking
int    TradesToday       = 0;
int    TradesThisSession = 0;
int    LastTradeDay      = -1;
int    LastSessionTraded = -1; // 0=Asia,1=London,2=NY

double PipSize           = 0;
double PipValue          = 0;
datetime LastBarTime     = 0;

//+------------------------------------------------------------------+
//  INIT
//+------------------------------------------------------------------+
int OnInit()
{
   trade.SetExpertMagicNumber(MagicNumber);
   trade.SetDeviationInPoints(10);

   // Pip size detection
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   PipSize = (digits == 3 || digits == 5) ? _Point * 10 : _Point;

   Print("=== KenSRI EA Initialised ===");
   Print("Symbol: ", _Symbol, " | PipSize: ", PipSize);
   Print("Strategy: Range → False Breakout → Mark & Reset");
   Print("Sessions UTC — Asia: ", AsiaStart, "-", AsiaEnd,
         " | London: ", LondonStart, "-", LondonEnd,
         " | NY: ", NYStart, "-", NYEnd);
   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//  DEINIT
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   Comment("");
   Print("KenSRI EA stopped. Reason: ", reason);
}

//+------------------------------------------------------------------+
//  MAIN TICK
//+------------------------------------------------------------------+
void OnTick()
{
   // Only run on new bar
   datetime currentBar = iTime(_Symbol, PERIOD_CURRENT, 0);
   if(currentBar == LastBarTime) {
      ManageOpenTrades(); // Still manage trades every tick
      UpdateHUD();
      return;
   }
   LastBarTime = currentBar;

   MqlDateTime dt;
   TimeToStruct(TimeGMT(), dt);
   int utcHour = dt.hour;
   int utcDay  = dt.day_of_week; // 0=Sun,1=Mon,...,5=Fri,6=Sat

   // Reset daily counters
   if(dt.day != LastTradeDay) {
      TradesToday       = 0;
      LastTradeDay      = dt.day;
      SweepHighDetected = false;
      SweepLowDetected  = false;
      FBHighConfirmed   = false;
      FBLowConfirmed    = false;
      WaitingRetestHigh = false;
      WaitingRetestLow  = false;
      AsiaRangeSet      = false;
      AsiaHigh = AsiaLow = AsiaHighFrozen = AsiaLowFrozen = 0;
      Print("--- New day: counters reset ---");
   }

   // Reset session trade counter
   int curSession = GetCurrentSession(utcHour);
   if(curSession != LastSessionTraded) {
      TradesThisSession = 0;
      if(curSession >= 0) LastSessionTraded = curSession;
   }

   //--- FILTERS ---
   if(FilterFriday && utcDay == 5 && utcHour >= 14) {
      UpdateHUD(); return;
   }
   if(FilterLowVolume && (utcHour >= 21 || utcHour < AsiaStart)) {
      UpdateHUD(); return;
   }
   if(TradesToday >= MaxTradesDay || TradesThisSession >= MaxTradesSession) {
      UpdateHUD(); return;
   }

   //-------------------------------------------------------------
   // STEP 1: BUILD THE RANGE (track Asia session H/L)
   //-------------------------------------------------------------
   bool inAsia   = IsInSession(utcHour, AsiaStart, AsiaEnd);
   bool inLondon = IsInSession(utcHour, LondonStart, LondonEnd);
   bool inNY     = IsInSession(utcHour, NYStart, NYEnd);

   double highPrev = iHigh(_Symbol, PERIOD_CURRENT, 1);
   double lowPrev  = iLow (_Symbol, PERIOD_CURRENT, 1);

   if(inAsia) {
      if(AsiaHigh == 0) { AsiaHigh = highPrev; AsiaLow = lowPrev; }
      AsiaHigh = MathMax(AsiaHigh, highPrev);
      AsiaLow  = MathMin(AsiaLow,  lowPrev);
   }

   // Freeze Asia range when session closes
   if(!inAsia && AsiaHigh > 0 && !AsiaRangeSet) {
      AsiaHighFrozen = AsiaHigh;
      AsiaLowFrozen  = AsiaLow;
      AsiaRangeSet   = true;
      double rangePips = (AsiaHighFrozen - AsiaLowFrozen) / PipSize;
      AsiaWasTight     = (rangePips <= TightThresholdPips);
      Print("STEP 1 ✓ Asia range FROZEN | High: ", AsiaHighFrozen,
            " | Low: ", AsiaLowFrozen,
            " | Range: ", DoubleToString(rangePips, 1), " pips",
            " | ", (AsiaWasTight ? "TIGHT ●" : "Normal ○"));
   }

   // Skip if no Asia range yet
   if(!AsiaRangeSet) { UpdateHUD(); return; }
   if(TradeOnlyTightAsia && !AsiaWasTight) { UpdateHUD(); return; }

   //-------------------------------------------------------------
   // STEP 2: DETECT FALSE BREAKOUT (sweep then close back inside)
   //-------------------------------------------------------------
   if(inLondon || inNY) {
      double closePrev  = iClose(_Symbol, PERIOD_CURRENT, 1);
      double openPrev   = iOpen (_Symbol, PERIOD_CURRENT, 1);
      double candleBody = MathAbs(closePrev - openPrev);
      double candleRange= highPrev - lowPrev;
      double bodyPct    = (candleRange > 0) ? (candleBody / candleRange * 100) : 0;

      // --- Sweep HIGH detection ---
      if(!SweepHighDetected && highPrev > AsiaHighFrozen + SweepPips * PipSize) {
         SweepHighDetected = true;
         SweepHighBar      = Bars(_Symbol, PERIOD_CURRENT);
         Print("STEP 2 ▲ Sweep HIGH detected at ", highPrev,
               " | Asia High was: ", AsiaHighFrozen);
      }

      // --- False Breakout HIGH confirmation ---
      // Price swept above Asia High but candle closed BACK below it
      if(SweepHighDetected && !FBHighConfirmed) {
         if(closePrev < AsiaHighFrozen && bodyPct >= FBMinBodyPct) {
            FBHighConfirmed   = true;
            WaitingRetestHigh = UseRetestEntry;
            MarkLevelHigh     = AsiaHighFrozen;
            RetestBarCounter  = 0;
            Print("STEP 2 ✓ FALSE BREAKOUT HIGH confirmed | Close: ", closePrev,
                  " back below Asia High: ", AsiaHighFrozen);
            if(!UseRetestEntry) EnterTrade(ORDER_TYPE_SELL, "FB_HIGH");
         }
      }

      // --- Sweep LOW detection ---
      if(!SweepLowDetected && lowPrev < AsiaLowFrozen - SweepPips * PipSize) {
         SweepLowDetected = true;
         SweepLowBar      = Bars(_Symbol, PERIOD_CURRENT);
         Print("STEP 2 ▼ Sweep LOW detected at ", lowPrev,
               " | Asia Low was: ", AsiaLowFrozen);
      }

      // --- False Breakout LOW confirmation ---
      if(SweepLowDetected && !FBLowConfirmed) {
         if(closePrev > AsiaLowFrozen && bodyPct >= FBMinBodyPct) {
            FBLowConfirmed   = true;
            WaitingRetestLow = UseRetestEntry;
            MarkLevelLow     = AsiaLowFrozen;
            RetestBarCounter = 0;
            Print("STEP 2 ✓ FALSE BREAKOUT LOW confirmed | Close: ", closePrev,
                  " back above Asia Low: ", AsiaLowFrozen);
            if(!UseRetestEntry) EnterTrade(ORDER_TYPE_BUY, "FB_LOW");
         }
      }
   }

   //-------------------------------------------------------------
   // STEP 3: MARK & RESET (wait for price to retest the level)
   //-------------------------------------------------------------
   if(UseRetestEntry) {
      double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

      // Retest of MARKED HIGH level (sell setup)
      if(WaitingRetestHigh && FBHighConfirmed) {
         RetestBarCounter++;
         // Price returns to within RetestPips of Asia High → SELL
         if(ask >= MarkLevelHigh - RetestPips * PipSize &&
            ask <= MarkLevelHigh + RetestPips * PipSize) {
            Print("STEP 3 ✓ MARK & RESET — Price retested Asia High: ", MarkLevelHigh);
            EnterTrade(ORDER_TYPE_SELL, "FB_RESET_HIGH");
            WaitingRetestHigh = false;
         }
         // Retest expired
         if(RetestBarCounter >= RetestExpiry) {
            WaitingRetestHigh = false;
            Print("STEP 3 ✗ Retest HIGH expired after ", RetestExpiry, " bars");
         }
      }

      // Retest of MARKED LOW level (buy setup)
      if(WaitingRetestLow && FBLowConfirmed) {
         RetestBarCounter++;
         // Price returns to within RetestPips of Asia Low → BUY
         if(bid <= MarkLevelLow + RetestPips * PipSize &&
            bid >= MarkLevelLow - RetestPips * PipSize) {
            Print("STEP 3 ✓ MARK & RESET — Price retested Asia Low: ", MarkLevelLow);
            EnterTrade(ORDER_TYPE_BUY, "FB_RESET_LOW");
            WaitingRetestLow = false;
         }
         if(RetestBarCounter >= RetestExpiry) {
            WaitingRetestLow = false;
            Print("STEP 3 ✗ Retest LOW expired after ", RetestExpiry, " bars");
         }
      }
   }

   ManageOpenTrades();
   UpdateHUD();
}

//+------------------------------------------------------------------+
//  ENTER TRADE
//+------------------------------------------------------------------+
void EnterTrade(ENUM_ORDER_TYPE type, string setupLabel)
{
   if(TradesToday >= MaxTradesDay || TradesThisSession >= MaxTradesSession) return;
   if(CountOpenTrades() > 0) return; // One trade at a time

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double price, sl, tp;

   // SL placed beyond the sweep extreme + buffer
   double slBuf = SLBufferPips * PipSize;

   if(type == ORDER_TYPE_SELL) {
      price = bid;
      sl    = AsiaHighFrozen + slBuf;           // Above the sweep
      double slPips = (sl - price) / PipSize;
      tp    = price - slPips * RRRatio * PipSize;
   } else {
      price = ask;
      sl    = AsiaLowFrozen - slBuf;            // Below the sweep
      double slPips = (price - sl) / PipSize;
      tp    = price + slPips * RRRatio * PipSize;
   }

   double lotSize = CalcLotSize(MathAbs(price - sl));
   if(lotSize <= 0) { Print("Lot size calc error — trade skipped"); return; }

   string comment = "KenSRI|" + setupLabel;
   bool result = false;

   if(type == ORDER_TYPE_SELL)
      result = trade.Sell(lotSize, _Symbol, price, sl, tp, comment);
   else
      result = trade.Buy(lotSize, _Symbol, price, sl, tp, comment);

   if(result) {
      TradesToday++;
      TradesThisSession++;
      Print("✅ TRADE ENTERED | ", (type==ORDER_TYPE_SELL?"SELL":"BUY"),
            " | Setup: ", setupLabel,
            " | Price: ", price,
            " | SL: ", sl, " | TP: ", tp,
            " | Lots: ", lotSize,
            " | Trade #", TradesToday, " today");
   } else {
      Print("❌ Trade failed: ", trade.ResultRetcodeDescription());
   }
}

//+------------------------------------------------------------------+
//  MANAGE OPEN TRADES (break-even + trailing SL)
//+------------------------------------------------------------------+
void ManageOpenTrades()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--) {
      if(!posInfo.SelectByIndex(i)) continue;
      if(posInfo.Magic() != MagicNumber) continue;
      if(posInfo.Symbol() != _Symbol) continue;

      double openPrice = posInfo.PriceOpen();
      double curSL     = posInfo.StopLoss();
      double curPrice  = (posInfo.PositionType() == POSITION_TYPE_BUY)
                         ? SymbolInfoDouble(_Symbol, SYMBOL_BID)
                         : SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      double profit_pips = 0;

      if(posInfo.PositionType() == POSITION_TYPE_BUY)
         profit_pips = (curPrice - openPrice) / PipSize;
      else
         profit_pips = (openPrice - curPrice) / PipSize;

      // Break-even: move SL to open price when 1:1 reached
      if(UseBreakEven && profit_pips >= (MathAbs(openPrice - curSL) / PipSize)) {
         double newSL = openPrice + (posInfo.PositionType()==POSITION_TYPE_BUY ? _Point : -_Point);
         if(posInfo.PositionType() == POSITION_TYPE_BUY && newSL > curSL)
            trade.PositionModify(posInfo.Ticket(), newSL, posInfo.TakeProfit());
         else if(posInfo.PositionType() == POSITION_TYPE_SELL && newSL < curSL)
            trade.PositionModify(posInfo.Ticket(), newSL, posInfo.TakeProfit());
      }

      // Trailing SL
      if(profit_pips >= TrailingStartPips) {
         double trailSL;
         if(posInfo.PositionType() == POSITION_TYPE_BUY) {
            trailSL = curPrice - TrailingStartPips * PipSize;
            if(trailSL > curSL)
               trade.PositionModify(posInfo.Ticket(), trailSL, posInfo.TakeProfit());
         } else {
            trailSL = curPrice + TrailingStartPips * PipSize;
            if(trailSL < curSL || curSL == 0)
               trade.PositionModify(posInfo.Ticket(), trailSL, posInfo.TakeProfit());
         }
      }
   }
}

//+------------------------------------------------------------------+
//  LOT SIZE CALCULATOR (2% risk)
//+------------------------------------------------------------------+
double CalcLotSize(double slDistance)
{
   double balance    = AccountInfoDouble(ACCOUNT_BALANCE);
   double riskAmount = balance * RiskPercent / 100.0;
   double tickValue  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize   = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double minLot     = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot     = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double stepLot    = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   if(tickValue <= 0 || tickSize <= 0 || slDistance <= 0) return minLot;

   double lotSize = riskAmount / (slDistance / tickSize * tickValue);
   lotSize = MathFloor(lotSize / stepLot) * stepLot;
   lotSize = MathMax(minLot, MathMin(maxLot, lotSize));
   return lotSize;
}

//+------------------------------------------------------------------+
//  HELPERS
//+------------------------------------------------------------------+
bool IsInSession(int utcHour, int start, int end)
{
   if(start < end) return (utcHour >= start && utcHour < end);
   return (utcHour >= start || utcHour < end);
}

int GetCurrentSession(int utcHour)
{
   if(IsInSession(utcHour, AsiaStart,   AsiaEnd))   return 0;
   if(IsInSession(utcHour, LondonStart, LondonEnd)) return 1;
   if(IsInSession(utcHour, NYStart,     NYEnd))      return 2;
   return -1;
}

int CountOpenTrades()
{
   int count = 0;
   for(int i = 0; i < PositionsTotal(); i++) {
      if(posInfo.SelectByIndex(i) &&
         posInfo.Magic()  == MagicNumber &&
         posInfo.Symbol() == _Symbol) count++;
   }
   return count;
}

//+------------------------------------------------------------------+
//  HUD (on-chart display)
//+------------------------------------------------------------------+
void UpdateHUD()
{
   MqlDateTime dt;
   TimeToStruct(TimeGMT(), dt);
   int utcHour = dt.hour;

   string sessionName = "Dead zone";
   color  sessionColor = clrGray;
   if(IsInSession(utcHour, AsiaStart,   AsiaEnd))   { sessionName = "ASIA";    sessionColor = clrMediumPurple; }
   if(IsInSession(utcHour, LondonStart, LondonEnd)) { sessionName = "LONDON";  sessionColor = clrMediumAquamarine; }
   if(IsInSession(utcHour, NYStart,     NYEnd))      { sessionName = "NEW YORK"; sessionColor = clrCoral; }

   double rangePips = AsiaRangeSet ? (AsiaHighFrozen - AsiaLowFrozen) / PipSize : 0;

   string step1 = AsiaRangeSet
      ? ("✓ STEP 1 RANGE: " + DoubleToString(rangePips, 1) + " pips  " + (AsiaWasTight ? "● TIGHT" : "○ Normal"))
      : "○ STEP 1 RANGE: Waiting for Asia close...";

   string step2 = "";
   if(!SweepHighDetected && !SweepLowDetected)
      step2 = "○ STEP 2 FALSE BREAKOUT: Watching for sweep...";
   else if(SweepHighDetected && !FBHighConfirmed)
      step2 = "⚡ STEP 2 FALSE BREAKOUT: HIGH swept — waiting for close back inside";
   else if(SweepLowDetected && !FBLowConfirmed)
      step2 = "⚡ STEP 2 FALSE BREAKOUT: LOW swept — waiting for close back inside";
   else if(FBHighConfirmed)
      step2 = "✓ STEP 2 FALSE BREAKOUT: HIGH confirmed ▼ SELL setup ready";
   else if(FBLowConfirmed)
      step2 = "✓ STEP 2 FALSE BREAKOUT: LOW confirmed ▲ BUY setup ready";

   string step3 = "";
   if(WaitingRetestHigh)
      step3 = "⏳ STEP 3 MARK & RESET: Waiting retest of " + DoubleToString(MarkLevelHigh, _Digits) + " (" + IntegerToString(RetestExpiry - RetestBarCounter) + " bars left)";
   else if(WaitingRetestLow)
      step3 = "⏳ STEP 3 MARK & RESET: Waiting retest of " + DoubleToString(MarkLevelLow, _Digits) + " (" + IntegerToString(RetestExpiry - RetestBarCounter) + " bars left)";
   else if(FBHighConfirmed || FBLowConfirmed)
      step3 = "✓ STEP 3 MARK & RESET: Trade executed or in progress";
   else
      step3 = "○ STEP 3 MARK & RESET: Pending false breakout...";

   Comment(
      "╔══════════════════════════════════════════╗\n",
      "║  KenSRI EA  |  v2.0  |  Smart Money      ║\n",
      "╚══════════════════════════════════════════╝\n",
      "  Session:  ", sessionName, "  |  UTC: ", IntegerToString(dt.hour), ":", StringFormat("%02d", dt.min), "\n",
      "  Asia H: ", (AsiaRangeSet ? DoubleToString(AsiaHighFrozen, _Digits) : "—"),
      "  Asia L: ", (AsiaRangeSet ? DoubleToString(AsiaLowFrozen,  _Digits) : "—"), "\n",
      "─────────────────────────────────────────────\n",
      "  ", step1, "\n",
      "  ", step2, "\n",
      "  ", step3, "\n",
      "─────────────────────────────────────────────\n",
      "  Trades today: ", TradesToday, "/", MaxTradesDay,
      "  |  This session: ", TradesThisSession, "/", MaxTradesSession, "\n",
      "  Open trades: ", CountOpenTrades(), "\n",
      "  Balance: $", DoubleToString(AccountInfoDouble(ACCOUNT_BALANCE), 2),
      "  |  Equity: $", DoubleToString(AccountInfoDouble(ACCOUNT_EQUITY), 2), "\n",
      "═════════════════════════════════════════════\n"
   );
}
//+------------------------------------------------------------------+
