//+------------------------------------------------------------------+
//|                                  XAU_Breakout_EA_Confirm.mq5    |
//|                        Copyright 2024, Your Name                 |
//|                                             https://www.mql5.com |
//+------------------------------------------------------------------+
#property copyright "Copyright 2024, Your Name"
#property link      "https://www.mql5.com"
#property version   "1.00"

//--- Input parameters
input group "=== TRADING SETTINGS ==="
input double RiskPercent       = 2.0;
input double RewardPercent     = 4.0;
input int    SL_Pips           = 80;
input int    TP_Pips           = 160;
input int    Leverage          = 400;
input double MaxLotCap         = 25.0;

input group "=== SESSION SETTINGS ==="
input int SessionStartHour     = 12;     // Broker time (13 EAT)
input int SessionEndHour       = 13;     // Broker time (14 EAT)
input int CancelAfterMinutes   = 20;
input int BrokerTimeUTCOffset  = 2;

input group "=== BREAKOUT SETTINGS ==="
input int  BreakBufferPips     = 5;
input bool UsePendingOrders    = true;   // kept for compatibility, not used in this EA

input group "=== SAFETY SETTINGS ==="
input int  MaxSlippage         = 30;
input int  MaxSpread           = 50;
input bool CancelOppositeOnFill = true;

//--- Global variables
double   sessionHigh        = 0.0;
double   sessionLow         = 0.0;
bool     sessionActive      = false;
bool     ordersPlaced       = false;      // here: "confirmation setup armed"
bool     tradeExecutedToday = false;
datetime sessionStartTime   = 0;
datetime sessionEndTime     = 0;
datetime cancelTime         = 0;
ulong    buyOrderTicket     = 0;
ulong    sellOrderTicket    = 0;
double   pipSize            = 0.01;
double   pipValue           = 1.0;
double   contractSize       = 100.0;
double   minLot             = 0.01;
double   maxLot             = 100.0;
double   lotStep            = 0.01;
datetime lastTradeDate      = 0;
double   sessionHighOpen    = 0.0;
double   sessionLowOpen     = 0.0;
double   sessionBodyHigh    = 0.0;
double   sessionBodyLow     = 0.0;
ulong    primaryPositionTicket = 0;
ENUM_POSITION_TYPE primaryPositionType = POSITION_TYPE_BUY;

// Lot size locked in at session end for confirmation trades
double   breakoutLotSize    = 0.0;

//+------------------------------------------------------------------+
//| Expert initialization                                            |
//+------------------------------------------------------------------+
int OnInit()
{
   // For XAUUSD (Gold), 1 pip is always 0.01, regardless of decimal places
   // Check if this is a gold symbol - XAUUSD typically contains "XAU"
   string symbolName = _Symbol;
   bool isGold = (StringFind(symbolName, "XAU") >= 0 || StringFind(symbolName, "xau") >= 0 ||
                  StringFind(symbolName, "GOLD") >= 0 || StringFind(symbolName, "gold") >= 0);
   
   if(isGold)
   {
      // For gold, 1 pip = 0.01 always (not affected by decimal places)
      pipSize = 0.01;
      Print("Gold symbol detected (", symbolName, "). Pip size set to 0.01 (fixed for gold)");
   }
   else
   {
      // For forex pairs, use standard calculation
      pipSize = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
      if(SymbolInfoInteger(_Symbol, SYMBOL_DIGITS) == 5 || SymbolInfoInteger(_Symbol, SYMBOL_DIGITS) == 3)
         pipSize *= 10;
      Print("Forex symbol detected (", symbolName, "). Pip size calculated: ", pipSize);
   }

   pipValue     = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   contractSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_CONTRACT_SIZE);
   minLot       = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   maxLot       = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   lotStep      = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   if(RiskPercent <= 0 || RiskPercent > 100)
   {
      Print("Error: RiskPercent must be between 0 and 100");
      return INIT_PARAMETERS_INCORRECT;
   }

   if(SL_Pips <= 0 || TP_Pips <= 0)
   {
      Print("Error: SL_Pips and TP_Pips must be greater than 0");
      return INIT_PARAMETERS_INCORRECT;
   }

   Print("XAU Breakout EA CONFIRM initialized successfully. PipSize=", pipSize,
         " SL_Pips=", SL_Pips, " TP_Pips=", TP_Pips);
   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   CancelAllPendingOrders();
   Print("EA deinitialized. Reason: ", reason);
}

//+------------------------------------------------------------------+
void CheckBreakoutConfirmation(); // forward declaration

//+------------------------------------------------------------------+
void OnTick()
{
   // Reset primary position reference if it no longer exists
   if(primaryPositionTicket > 0 && !PositionSelectByTicket(primaryPositionTicket))
   {
      primaryPositionTicket = 0;
   }

   // CRITICAL: Always monitor for unwanted positions when trade executed
   if(tradeExecutedToday)
   {
      // Check for hedged positions and close broker-created ones
      MonitorAndCloseHedgedPositions();
      
      // Cancel any pending orders (none are used in this EA, but kept for safety)
      CancelAllOrdersOnSymbol();
      return;
   }

   static datetime lastDayCheck = 0;
   datetime currentTime = TimeCurrent();

   if(lastDayCheck == 0 || (currentTime - lastDayCheck) >= 86400)
   {
      MqlDateTime now, lastTrade;
      TimeToStruct(currentTime, now);
      TimeToStruct(lastTradeDate, lastTrade);

      if(lastTradeDate == 0 ||
         now.year != lastTrade.year ||
         now.mon  != lastTrade.mon  ||
         now.day  != lastTrade.day)
      {
         tradeExecutedToday = false;
         Print("New day detected - resetting trade flag");
      }
      lastDayCheck = currentTime;
   }

   if(IsInSessionWindow())
   {
      if(!sessionActive)
      {
         sessionActive      = true;
         sessionStartTime   = TimeCurrent();
         sessionHigh        = 0.0;
         sessionLow         = 0.0;
         sessionBodyHigh    = 0.0;
         sessionBodyLow     = 0.0;
         ordersPlaced       = false;
         breakoutLotSize    = 0.0;
         buyOrderTicket     = 0;
         sellOrderTicket    = 0;
         Print("Session started: ", TimeToString(sessionStartTime));
      }
      // During session: Just wait - no breakout detection until session ends
   }
   else
   {
      // Session window is over
      if(sessionActive)
      {
         sessionActive    = false;
         sessionEndTime   = TimeCurrent();
         cancelTime       = sessionEndTime + CancelAfterMinutes * 60;
         Print("Session ended: ", TimeToString(sessionEndTime));
         
         // Calculate the session body extremes from all closed candles
         UpdateSessionRange();
         
         Print("Confirmation window ends at ", TimeToString(cancelTime));

         // Arm confirmation logic (no pending orders placed here)
         if(!ordersPlaced && !tradeExecutedToday)
            PlaceBreakoutOrders();    // in this EA: lock levels & lot size, do NOT send orders
      }

      // While confirmation is armed and before timeout, check each new M5 close
      if(ordersPlaced && !tradeExecutedToday && TimeCurrent() < cancelTime)
      {
         CheckBreakoutConfirmation();
      }

      // If time window expired and still no trade, cancel setup
      if(ordersPlaced && TimeCurrent() >= cancelTime)
      {
         CancelAllPendingOrders();    // nothing to cancel, but kept for compatibility
         ordersPlaced    = false;
         breakoutLotSize = 0.0;
         Print("Confirmation window expired after ", CancelAfterMinutes,
               " minutes - no breakout candle, setup cancelled");
      }
   }
}

//+------------------------------------------------------------------+
bool IsInSessionWindow()
{
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   int brokerHour = dt.hour;
   return (brokerHour >= SessionStartHour && brokerHour < SessionEndHour);
}

//+------------------------------------------------------------------+
void UpdateSessionRange()
{
   // Reset values first
   sessionBodyHigh = 0.0;
   sessionBodyLow  = 0.0;
   
   // Calculate highest and lowest CLOSE prices from closed M5 bars that CLOSED during session
   Print("Calculating session extremes from CLOSE prices of M5 candles that CLOSED during session...");
   
   // Get today's date to only process today's session
   MqlDateTime currentDt;
   TimeToStruct(TimeCurrent(), currentDt);
   
   // Build session start and end times for today
   MqlDateTime sessionStartDt = currentDt;
   sessionStartDt.hour = SessionStartHour;
   sessionStartDt.min  = 0;
   sessionStartDt.sec  = 0;
   datetime sessionStart = StructToTime(sessionStartDt);
   
   MqlDateTime sessionEndDt = currentDt;
   sessionEndDt.hour = SessionEndHour;
   sessionEndDt.min  = 0;
   sessionEndDt.sec  = 0;
   datetime sessionEnd = StructToTime(sessionEndDt);
   
   Print("Looking for M5 candles that CLOSED between ",
         TimeToString(sessionStart), " and ", TimeToString(sessionEnd));
   
   int  bars       = iBars(_Symbol, PERIOD_M5);
   bool firstBar   = true;
   const int periodMinutes = 5; // M5 period
   
   // Loop through closed bars (start from i=1, bar 0 is current/unfinished)
   for(int i = 1; i <= bars; ++i)
   {
      datetime barStartTime = iTime(_Symbol, PERIOD_M5, i);
      
      // Calculate when this candle CLOSED (start time + period)
      datetime barCloseTime = barStartTime + periodMinutes * 60;
      
      // Only process candles that CLOSED during today's session window
      // Session is inclusive of start, exclusive of end: [sessionStart, sessionEnd)
      if(barCloseTime >= sessionStart && barCloseTime < sessionEnd)
      {
         // Get the CLOSE price of this candle
         double close = iClose(_Symbol, PERIOD_M5, i);
         
         // Initialize with first bar's close
         if(firstBar)
         {
            sessionBodyHigh = close;
            sessionBodyLow  = close;
            firstBar        = false;
            Print("First session candle: Start=", TimeToString(barStartTime), 
                  " CloseTime=", TimeToString(barCloseTime),
                  " ClosePrice=", close);
         }
         else
         {
            // For Buy: track the highest CLOSE price
            if(close > sessionBodyHigh)
               sessionBodyHigh = close;
               
            // For Sell: track the lowest CLOSE price
            if(close < sessionBodyLow)
               sessionBodyLow = close;
         }
         
         Print("Session candle: Start=", TimeToString(barStartTime), 
               " CloseTime=", TimeToString(barCloseTime),
               " ClosePrice=", close);
      }
      
      // Stop searching if we've gone past today's session start
      // (bars are ordered newest to oldest, so if we pass session start, we're done)
      if(barCloseTime < sessionStart)
         break;
   }
   
   if(sessionBodyHigh == 0.0 || sessionBodyLow == 0.0)
   {
      Print("WARNING: No candles found that closed during session window!");
   }
   else
   {
      Print("Session close extremes calculated: Highest Close=",
            sessionBodyHigh, " Lowest Close=", sessionBodyLow);
   }
}

//+------------------------------------------------------------------+
//| In this CONFIRM version, this only locks levels and lot size,    |
//| it does NOT send any pending orders.                             |
//+------------------------------------------------------------------+
void PlaceBreakoutOrders()
{
   if(tradeExecutedToday)
   {
      Print("Trade already executed today - skipping setup");
      return;
   }

   if(sessionBodyHigh == 0.0 || sessionBodyLow == 0.0)
   {
      Print("Error: Session body range not established");
      return;
   }

   double buyLevel  = sessionBodyHigh;
   double sellLevel = sessionBodyLow;
   double lotSize   = CalculateLotSize();

   if(lotSize <= 0)
   {
      Print("Error: Invalid lot size");
      return;
   }

   double spread = SymbolInfoInteger(_Symbol, SYMBOL_SPREAD) * pipSize;
   if(spread > MaxSpread * pipSize)
   {
      Print("Error: Spread too high");
      return;
   }

   breakoutLotSize = lotSize;

   Print("Breakout levels locked for confirmation mode.");
   Print("Buy Level=", buyLevel, " Sell Level=", sellLevel,
         " LotSize=", breakoutLotSize);
   Print("No pending orders will be placed. Waiting for full M5 candle "
         "confirmation beyond breakout levels.");

   ordersPlaced   = true;    // now means: confirmation setup is armed
   buyOrderTicket = 0;
   sellOrderTicket = 0;
}

//+------------------------------------------------------------------+
//| Check closed M5 candles and execute confirmed market order       |
//+------------------------------------------------------------------+
void CheckBreakoutConfirmation()
{
   if(!ordersPlaced || tradeExecutedToday)
      return;

   if(breakoutLotSize <= 0.0)
   {
      Print("ERROR: breakoutLotSize invalid, cancelling setup");
      ordersPlaced   = false;
      breakoutLotSize = 0.0;
      return;
   }

   // Use the just-closed M5 candle (index 1)
   datetime barTime = iTime(_Symbol, PERIOD_M5, 1);
   if(barTime == 0)
      return;

   static datetime lastProcessedBar = 0;
   if(barTime == lastProcessedBar)
      return; // already processed this bar

   lastProcessedBar = barTime;
   datetime barCloseTime = barTime + 5 * 60;

   // Only consider candles that close after the session end
   if(barCloseTime <= sessionEndTime)
      return;

   // If candle closes after cancelTime, give up
   if(barCloseTime > cancelTime)
   {
      Print("Confirmation candle arrived after cancel time. "
            "Cancelling setup.");
      ordersPlaced    = false;
      breakoutLotSize = 0.0;
      return;
   }

   double barOpen   = iOpen(_Symbol, PERIOD_M5, 1);
   double barHigh   = iHigh(_Symbol, PERIOD_M5, 1);
   double barLow    = iLow (_Symbol, PERIOD_M5, 1);
   double barClose  = iClose(_Symbol, PERIOD_M5, 1);

   double buyLevel  = sessionBodyHigh;
   double sellLevel = sessionBodyLow;

   // For BUY breakout: BODY must close above buy level (confirmed breakout)
   // The high (wick or body) must have reached above the level to confirm breakout attempt
   // Using body close (barClose) ensures sustained breakout, not just wick rejection
   bool buyConfirm  = (barClose > buyLevel && barHigh > buyLevel);
   
   // For SELL breakout: BODY must close below sell level (confirmed breakout)
   // The low (wick or body) must have reached below the level to confirm breakout attempt
   // Using body close (barClose) ensures sustained breakout, not just wick rejection
   bool sellConfirm = (barClose < sellLevel && barLow < sellLevel);

   if(!buyConfirm && !sellConfirm)
   {
      Print("No confirmation on M5 candle closed at ",
            TimeToString(barCloseTime),
            " Close=", barClose, " High=", barHigh, " Low=", barLow);
      return;
   }

   ENUM_ORDER_TYPE orderType;
   string direction;

   if(buyConfirm && !sellConfirm)
   {
      orderType = ORDER_TYPE_BUY;
      direction = "BUY";
   }
   else if(sellConfirm && !buyConfirm)
   {
      orderType = ORDER_TYPE_SELL;
      direction = "SELL";
   }
   else
   {
      // Extremely unlikely unless levels are inverted
      Print("Both BUY and SELL confirmation conditions true on the same candle. "
            "Skipping trade for safety.");
      ordersPlaced    = false;
      breakoutLotSize = 0.0;
      return;
   }

   Print("CONFIRMATION CANDLE DETECTED: ", direction,
         " Close=", barClose,
         " High=", barHigh,
         " Low=", barLow,
         " (BuyLevel=", buyLevel, " SellLevel=", sellLevel, ")");
   Print("Executing ", direction, " MARKET order based on confirmation candle...");

   ulong ticket = ExecuteMarketOrder(orderType, breakoutLotSize);
   if(ticket > 0)
   {
      tradeExecutedToday = true;
      lastTradeDate      = TimeCurrent();
      ordersPlaced       = false;
      breakoutLotSize    = 0.0;
      Print(direction, " market order executed after confirmation candle. Ticket=", ticket);
   }
   else
   {
      Print("✗ FAILED to execute ", direction, " market order after confirmation candle.");
   }
}

//+------------------------------------------------------------------+
double CalculateLotSize()
{
   double balance    = AccountInfoDouble(ACCOUNT_BALANCE);
   double riskAmount = balance * RiskPercent / 100.0;
   
   // Get pip value per lot using tick value/size
   double tickValue       = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize        = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double pipValuePerLot  = tickValue * (pipSize / tickSize);

   // Original behavior: size strictly by SL_Pips (no spread buffer)
   double effectiveRiskPips = (double)SL_Pips;
   
   // Calculate lot size to target the specified risk amount
   double lotSize = riskAmount / (effectiveRiskPips * pipValuePerLot);
   
   // Apply lot step
   lotSize = MathFloor(lotSize / lotStep) * lotStep;
   
   // Apply limits
   lotSize = MathMax(lotSize, minLot);
   lotSize = MathMin(lotSize, maxLot);
   lotSize = MathMin(lotSize, MaxLotCap);
   
   Print("Lot calculation: Balance=", balance,
         " RiskAmount=", riskAmount,
         " PipValuePerLot=", pipValuePerLot,
         " EffectiveRiskPips=", effectiveRiskPips,
         " LotSize=", lotSize);
   
   return lotSize;
}

//+------------------------------------------------------------------+
ulong ExecuteMarketOrder(ENUM_ORDER_TYPE orderType, double lotSize)
{
   MqlTradeRequest request = {};
   MqlTradeResult  result  = {};

   request.action   = TRADE_ACTION_DEAL;
   request.symbol   = _Symbol;
   request.volume   = lotSize;
   request.type     = orderType;
   request.deviation= MaxSlippage;
   request.magic    = 12345;
   request.comment  = "XAU Breakout EA - Confirmation Entry";
   
   // Get current price for market orders
   // For TRADE_ACTION_DEAL, price is used for slippage calculation but execution is at market
   if(orderType == ORDER_TYPE_BUY)
   {
      request.price = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   }
   else // ORDER_TYPE_SELL
   {
      request.price = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   }
   
   // Calculate SL and TP
   request.sl = CalculateStopLoss(request.price, orderType);
   request.tp = CalculateTakeProfit(request.price, orderType, lotSize);

   string orderTypeStr = (orderType == ORDER_TYPE_BUY) ? "BUY" : "SELL";
   Print("Executing ", orderTypeStr, " market order: Price=", request.price,
         " LotSize=", lotSize, " SL=", request.sl, " TP=", request.tp);

   if(OrderSend(request, result))
   {
      Print("✓ ", orderTypeStr, " market order executed: Deal=", result.deal,
            " Price=", request.price);
      return result.deal;
   }
   else
   {
      Print("✗ ERROR executing ", orderTypeStr, " market order: Retcode=", result.retcode);
      return 0;
   }
}

//+------------------------------------------------------------------+
ulong PlacePendingOrder(ENUM_ORDER_TYPE orderType, double price, double lotSize)
{
   // Kept for compatibility with original EA; not used in this CONFIRM version
   MqlTradeRequest request = {};
   MqlTradeResult  result  = {};

   request.action  = TRADE_ACTION_PENDING;
   request.symbol  = _Symbol;
   request.volume  = lotSize;
   request.type    = orderType;
   request.price   = price;
   request.sl      = CalculateStopLoss(price, orderType);
   request.tp      = CalculateTakeProfit(price, orderType, lotSize);
   request.deviation = MaxSlippage;
   request.magic     = 12345;
   request.comment   = "XAU Breakout EA";

   string orderTypeStr = "";
   if(orderType == ORDER_TYPE_BUY_STOP)  orderTypeStr = "BUY STOP";
   else if(orderType == ORDER_TYPE_SELL_STOP) orderTypeStr = "SELL STOP";
   else if(orderType == ORDER_TYPE_BUY_LIMIT)  orderTypeStr = "BUY LIMIT";
   else if(orderType == ORDER_TYPE_SELL_LIMIT) orderTypeStr = "SELL LIMIT";
   else orderTypeStr = "UNKNOWN";
   
   Print("Attempting to place ", orderTypeStr, " order: Price=", price,
         " LotSize=", lotSize, " SL=", request.sl, " TP=", request.tp);

   if(OrderSend(request, result))
   {
      Print("✓ ", orderTypeStr, " order placed successfully: Ticket=", result.order,
            " Price=", price);
      return result.order;
   }
   else
   {
      Print("✗ ERROR placing ", orderTypeStr, " order at price ", price,
            ": Retcode=", result.retcode);
      
      // Provide helpful error messages for common retcodes
      if(result.retcode == 10004) // TRADE_RETCODE_REQUOTE
      {
         Print("   Reason: Broker returned requote. Last ask=", result.ask,
               " Last bid=", result.bid);
      }
      else if(result.retcode == 10016) // TRADE_RETCODE_INVALID_STOPS
      {
         Print("   Reason: Invalid stops. SL=", request.sl,
               " TP=", request.tp, " Entry=", price);
         Print("   For BUY: SL must be below entry, TP above entry");
         Print("   For SELL: SL must be above entry, TP below entry");
      }
      else if(result.retcode == 10014) // TRADE_RETCODE_INVALID_VOLUME
      {
         Print("   Reason: Invalid volume. Volume=", lotSize,
               " MinLot=", minLot, " MaxLot=", maxLot);
      }
      else if(result.retcode == 10019) // TRADE_RETCODE_NO_MONEY
      {
         Print("   Reason: Not enough money. Balance=",
               AccountInfoDouble(ACCOUNT_BALANCE));
      }
      else if(result.retcode == 10018) // TRADE_RETCODE_PRICE_OFF
      {
         Print("   Reason: Invalid price. Price=", price,
               " Ask=", result.ask, " Bid=", result.bid);
         Print("   For BUY STOP: Price must be > Ask");
         Print("   For SELL STOP: Price must be < Bid");
      }
      else
      {
         Print("   See MQL5 documentation for retcode ", result.retcode, " meaning");
      }
      return 0;
   }
}

//+------------------------------------------------------------------+
double CalculateStopLoss(double entryPrice, ENUM_ORDER_TYPE orderType)
{
   return (orderType == ORDER_TYPE_BUY || orderType == ORDER_TYPE_BUY_STOP)
          ? entryPrice - SL_Pips * pipSize
          : entryPrice + SL_Pips * pipSize;
}

//+------------------------------------------------------------------+
double CalculateTakeProfit(double entryPrice, ENUM_ORDER_TYPE orderType, double lotSize)
{
   if(lotSize <= 0)
   {
      // Fallback to TP_Pips if lot size is invalid
      Print("WARNING: Invalid lot size in TP calculation, using TP_Pips fallback");
      return (orderType == ORDER_TYPE_BUY || orderType == ORDER_TYPE_BUY_STOP)
             ? entryPrice + TP_Pips * pipSize
             : entryPrice - TP_Pips * pipSize;
   }
   
   double balance      = AccountInfoDouble(ACCOUNT_BALANCE);
   double rewardAmount = balance * RewardPercent / 100.0;
   
   // Get the tick value for 1 lot
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   
   // Calculate pip value for the actual lot size being used
   double pipValueForLotSize = tickValue * (pipSize / tickSize) * lotSize;
   
   // Calculate TP distance in pips based on reward percentage and actual lot size
   double tpDistancePips = 0.0;
   if(pipValueForLotSize > 0)
   {
      tpDistancePips = rewardAmount / pipValueForLotSize;
   }
   else
   {
      Print("ERROR: Invalid pipValueForLotSize in TP calculation");
      tpDistancePips = TP_Pips; // Fallback
   }
   
   // Apply minimum TP distance (use TP_Pips as minimum fallback)
   tpDistancePips = MathMax(tpDistancePips, TP_Pips);
   
   // Apply maximum TP distance cap to prevent extreme ratios (max 10:1 reward:risk)
   // This prevents TP from being extremely far relative to SL
   double maxTPDistancePips = SL_Pips * 10.0;
   tpDistancePips = MathMin(tpDistancePips, maxTPDistancePips);
   
   Print("TP calculation: Balance=", balance, 
         " RewardAmount=", rewardAmount, 
         " LotSize=", lotSize,
         " PipValueForLotSize=", pipValueForLotSize, 
         " TPDistancePips=", tpDistancePips,
         " RiskRewardRatio=", (tpDistancePips / SL_Pips));
   
   return (orderType == ORDER_TYPE_BUY || orderType == ORDER_TYPE_BUY_STOP)
          ? entryPrice + tpDistancePips * pipSize
          : entryPrice - tpDistancePips * pipSize;
}

//+------------------------------------------------------------------+
void CancelAllPendingOrders()
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket > 0 && OrderGetString(ORDER_SYMBOL) == _Symbol)
      {
         MqlTradeRequest req = {};
         MqlTradeResult  res = {};
         req.action = TRADE_ACTION_REMOVE;
         req.order  = ticket;
         if(OrderSend(req, res))
            Print("Order cancelled: ", ticket);
      }
   }
   buyOrderTicket  = 0;
   sellOrderTicket = 0;
   // ordersPlaced is NOT reset here in this EA; it's the confirmation flag
}

//+------------------------------------------------------------------+
void CancelAllOrdersOnSymbol()
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket > 0 && OrderGetString(ORDER_SYMBOL) == _Symbol)
      {
         MqlTradeRequest req = {};
         MqlTradeResult  res = {};
         req.action = TRADE_ACTION_REMOVE;
         req.order  = ticket;
         if(OrderSend(req, res))
            Print("CRITICAL: Cancelled ALL order #", ticket);
      }
   }
}

//+------------------------------------------------------------------+
void CloseAllUnwantedPositions()
{
   // Close ALL positions on the symbol - we only want ONE position (the one from our breakout)
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket > 0)
      {
         if(PositionSelectByTicket(ticket))
         {
            if(PositionGetString(POSITION_SYMBOL) == _Symbol)
            {
               MqlTradeRequest req = {};
               MqlTradeResult  res = {};
               req.action   = TRADE_ACTION_DEAL;
               req.position = ticket;
               req.symbol   = _Symbol;
               req.volume   = PositionGetDouble(POSITION_VOLUME);
               req.deviation= MaxSlippage;
               req.type     = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) 
                              ? ORDER_TYPE_SELL 
                              : ORDER_TYPE_BUY;
               req.magic    = 12345;
               req.comment  = "Close unwanted broker position";
               
               if(OrderSend(req, res))
               {
                  Print("✓✓✓ CRITICAL: Closed unwanted broker position #", ticket, 
                        " Type=", (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? "BUY" : "SELL"),
                        " Volume=", req.volume);
               }
               else
               {
                  Print("✗✗✗ FAILED to close unwanted position #", ticket,
                        " Retcode=", res.retcode);
               }
            }
         }
      }
   }
}

//+------------------------------------------------------------------+
void MonitorAndCloseHedgedPositions()
{
   // If we have multiple positions, we're hedged - close all except our original one
   int  buyPositions  = 0;
   int  sellPositions = 0;
   ulong buyTicket    = 0;
   ulong sellTicket   = 0;
   ulong ourPositionTicket = primaryPositionTicket;
   
   // First pass: count positions and identify our original
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket > 0)
      {
         if(PositionSelectByTicket(ticket))
         {
            if(PositionGetString(POSITION_SYMBOL) == _Symbol)
            {
               // Check if this is our position (has our magic number)
               long magic          = PositionGetInteger(POSITION_MAGIC);
               bool isOurPosition  = (magic == 12345);
               
               if(PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY)
               {
                  buyPositions++;
                  if(buyTicket == 0) buyTicket = ticket;
                  if(isOurPosition && ourPositionTicket == 0) ourPositionTicket = ticket;
               }
               else if(PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_SELL)
               {
                  sellPositions++;
                  if(sellTicket == 0) sellTicket = ticket;
                  if(isOurPosition && ourPositionTicket == 0) ourPositionTicket = ticket;
               }
            }
         }
      }
   }
   
   // If hedged (both BUY and SELL exist), close the broker-created one(s)
   if(buyPositions > 0 && sellPositions > 0)
   {
      Print("⚠⚠⚠ HEDGED POSITION DETECTED! BUY positions=",
            buyPositions, " SELL positions=", sellPositions);
      Print("⚠⚠⚠ Our original position ticket: ", ourPositionTicket);
      
      // Close ALL positions that are NOT our original
      for(int i = PositionsTotal() - 1; i >= 0; i--)
      {
         ulong ticket = PositionGetTicket(i);
         if(ticket > 0 && ticket != ourPositionTicket)
         {
            if(PositionSelectByTicket(ticket))
            {
               if(PositionGetString(POSITION_SYMBOL) == _Symbol)
               {
                  Print("⚠⚠⚠ Closing hedged/broker position #", ticket, 
                        " Type=", (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? "BUY" : "SELL"));
                  ClosePositionByTicket(ticket);
               }
            }
         }
      }
      return; // Exit after closing hedged positions
   }
   
   // If we have more than 1 position of same type, keep original, close extras
   if(buyPositions > 1)
   {
      Print("⚠ Multiple BUY positions detected (", buyPositions, "). Closing extras...");
      CloseAllPositionsByType(POSITION_TYPE_BUY, ourPositionTicket);
   }
   
   if(sellPositions > 1)
   {
      Print("⚠ Multiple SELL positions detected (", sellPositions, "). Closing extras...");
      CloseAllPositionsByType(POSITION_TYPE_SELL, ourPositionTicket);
   }
   primaryPositionTicket = ourPositionTicket;
}

//+------------------------------------------------------------------+
void ClosePositionByTicket(ulong ticket)
{
   if(PositionSelectByTicket(ticket))
   {
      MqlTradeRequest req = {};
      MqlTradeResult  res = {};
      req.action   = TRADE_ACTION_DEAL;
      req.position = ticket;
      req.symbol   = _Symbol;
      req.volume   = PositionGetDouble(POSITION_VOLUME);
      req.deviation= MaxSlippage;
      req.type     = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) 
                     ? ORDER_TYPE_SELL 
                     : ORDER_TYPE_BUY;
      req.magic    = 12345;
      req.comment  = "Close broker-created position";
      
      if(OrderSend(req, res))
      {
         Print("✓✓✓ Closed position #", ticket);
         if(ticket == primaryPositionTicket)
         {
            primaryPositionTicket = 0;
         }
      }
      else
      {
         Print("✗✗✗ Failed to close position #", ticket,
               " Retcode=", res.retcode);
      }
   }
}

//+------------------------------------------------------------------+
void CloseAllPositionsByType(ENUM_POSITION_TYPE posType, ulong keepTicket = 0)
{
   // If no keepTicket specified, find our original position
   if(keepTicket == 0)
   {
      if(primaryPositionTicket > 0)
      {
         if(PositionSelectByTicket(primaryPositionTicket) &&
            PositionGetString(POSITION_SYMBOL) == _Symbol &&
            PositionGetInteger(POSITION_TYPE) == posType)
         {
            keepTicket = primaryPositionTicket;
            Print("Keeping primary ",
                  (posType == POSITION_TYPE_BUY ? "BUY" : "SELL"),
                  " position #", keepTicket);
         }
      }

      for(int i = PositionsTotal() - 1; i >= 0; i--)
      {
         ulong ticket = PositionGetTicket(i);
         if(ticket > 0)
         {
            if(PositionSelectByTicket(ticket))
            {
               if(PositionGetString(POSITION_SYMBOL) == _Symbol &&
                  PositionGetInteger(POSITION_TYPE) == posType &&
                  PositionGetInteger(POSITION_MAGIC) == 12345)
               {
                  keepTicket = ticket;
                  Print("Keeping original ",
                        (posType == POSITION_TYPE_BUY ? "BUY" : "SELL"),
                        " position #", ticket);
                  break;
               }
            }
         }
      }
   }
   
   // Close all others of this type
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
     ulong ticket = PositionGetTicket(i);
     if(ticket > 0 && ticket != keepTicket)
     {
        if(PositionSelectByTicket(ticket))
        {
           if(PositionGetString(POSITION_SYMBOL) == _Symbol &&
              PositionGetInteger(POSITION_TYPE) == posType)
           {
              Print("Closing extra ",
                    (posType == POSITION_TYPE_BUY ? "BUY" : "SELL"),
                    " position #", ticket);
              ClosePositionByTicket(ticket);
           }
        }
     }
   }
}

//+------------------------------------------------------------------+
//| Enhanced Trade Transaction Protection                            |
//+------------------------------------------------------------------+
void OnTradeTransaction(const MqlTradeTransaction& trans,
                        const MqlTradeRequest& request,
                        const MqlTradeResult&  result)
{
   // Handle actual fills (deals) - when our order executes
   if(trans.type == TRADE_TRANSACTION_DEAL_ADD &&
      (trans.deal_type == DEAL_TYPE_BUY || trans.deal_type == DEAL_TYPE_SELL))
   {
      // Check if this is from our EA (by checking if we have matching order)
      bool isOurTrade = false;
      if(trans.position > 0 || trans.order > 0)
      {
         // With this CONFIRM EA we don't use pending orders, but keep the logic
         if(buyOrderTicket > 0 || sellOrderTicket > 0)
            isOurTrade = true;
      }
      
      if(isOurTrade || !tradeExecutedToday)
      {
         ulong filledPositionTicket = trans.position;
         if(primaryPositionTicket == 0 && filledPositionTicket > 0)
         {
            primaryPositionTicket = filledPositionTicket;
            primaryPositionType   = (trans.deal_type == DEAL_TYPE_BUY
                                     ? POSITION_TYPE_BUY
                                     : POSITION_TYPE_SELL);
            Print("Primary position recorded: #", primaryPositionTicket);
         }
         else if(filledPositionTicket > 0 &&
                 filledPositionTicket != primaryPositionTicket)
         {
            Print("⚠ Extra position detected (#", filledPositionTicket,
                  "). Closing immediately to keep single trade.");
            ClosePositionByTicket(filledPositionTicket);
         }

         if(CancelOppositeOnFill)
         {
            CancelAllPendingOrders();
            Print("✓ One order filled, opposite cancelled");
         }

         tradeExecutedToday = true;
         lastTradeDate      = TimeCurrent();
         Print("✓✓✓ Trade executed today, locking EA until next day");

         // Cancel ALL orders on the symbol (safe-guard)
         CancelAllOrdersOnSymbol();
         
         // IMMEDIATELY close any existing unwanted positions
         Sleep(100); // Small delay to ensure position is registered
         MonitorAndCloseHedgedPositions();
      }
   }
   
   // Handle when broker creates POSITIONS after our trade
   if(trans.type == TRADE_TRANSACTION_POSITION)
   {
      if(tradeExecutedToday)
      {
         Print("⚠⚠⚠ Broker created/modified position after our trade!");
         // Immediately check and close hedged positions
         Sleep(50);
         MonitorAndCloseHedgedPositions();
      }
   }

   // If the broker creates any orders after a deal (e.g., internal reversal/hedge),
   // handle them aggressively
   if(trans.type == TRADE_TRANSACTION_ORDER_ADD)
   {
      // Only act if we've already recorded a trade for today
      if(tradeExecutedToday)
      {
         // Cast to ENUM_ORDER_TYPE for clarity
         ENUM_ORDER_TYPE ot = (ENUM_ORDER_TYPE)trans.order_type;

         // Check if order is from our EA (magic number)
         bool isOurOrder = false;
         // Try to get order info
         for(int i = OrdersTotal() - 1; i >= 0; i--)
         {
            ulong ticket = OrderGetTicket(i);
            if(ticket == trans.order)
            {
               if(OrderGetInteger(ORDER_MAGIC) == 12345)
                  isOurOrder = true;
               break;
            }
         }
         
         // If NOT our order, it's broker-created - CANCEL IT IMMEDIATELY
         if(!isOurOrder)
         {
            Print("⚠⚠⚠ BROKER-CREATED ORDER DETECTED! Order #",
                  trans.order, " Type=", (int)ot);
            
            // For market orders (BUY/SELL), we can't cancel - but we can close the position it creates
            if(ot == ORDER_TYPE_BUY || ot == ORDER_TYPE_SELL)
            {
               Print("⚠⚠⚠ Market order detected - will close position immediately after fill");
               // Position will be closed in next OnTick or position transaction
            }
            else
            {
               // For pending orders, try to cancel
               MqlTradeRequest cancelReq = {};
               MqlTradeResult  cancelRes = {};
               cancelReq.action = TRADE_ACTION_REMOVE;
               cancelReq.order  = trans.order;

               if(OrderSend(cancelReq, cancelRes))
                  Print("✓✓✓ Cancelled broker-created pending order #",
                        trans.order, " (type=", (int)ot, ")");
               else
                  Print("✗✗✗ FAILED to cancel broker order #",
                        trans.order, " Retcode=", cancelRes.retcode);
            }
         }
      }
   }
   
   // CRITICAL: Handle position opens from broker-created orders
   if(trans.type == TRADE_TRANSACTION_DEAL_ADD && tradeExecutedToday)
   {
      // Check if we now have multiple positions (hedged)
      Sleep(100); // Small delay for position to register
      MonitorAndCloseHedgedPositions();
   }
}
//+------------------------------------------------------------------+