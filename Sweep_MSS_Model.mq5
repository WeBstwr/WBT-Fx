//+------------------------------------------------------------------+
//|                                                9_AM_CR_Model.mq5 |
//|                           9 AM CR Model – XAUUSD (HFM | MT5)     |
//|                         Session-based NY Liquidity Breakout EA   |
//+------------------------------------------------------------------+
#property copyright "User"
#property link      "https://"
#property version   "1.00"
#property strict

//--- input parameters
input ulong   InpMagicNumber          = 900915;     // Magic number
input double  InpRiskPercent          = 2.0;        // Risk per trade (% of balance)
input bool    InpDisableTradingAfterSL    = true;   // Disable all trades after SL hit (default: true)
input bool    InpVerboseLogging       = true;       // Verbose logging to Experts log
// Note: Time handling is now UTC-based and deterministic. These inputs are kept for backward compatibility
// but are NOT used in time logic. All time conversions use ServerTimeToUTC() -> UTCToNYTime() flow.
input bool    InpAutoServerToNYOffset     = true;   // [DEPRECATED - UTC-based time handling used instead]
input int     InpServerToNYOffsetHours    = 7;      // [DEPRECATED - UTC-based time handling used instead]

//--- constants
enum TradeDirection
  {
   DIR_NONE = 0,
   DIR_BUY  = 1,
   DIR_SELL = -1
  };

//--- structure to hold range levels
struct SessionRange
  {
   bool      initialized;
   datetime  nyDate;
   double    asianHigh;
   double    asianLow;
   bool      sweepDetected;
   int       sweepDirection;       // DIR_BUY = swept low (expect bullish), DIR_SELL = swept high (expect bearish)
   double    sweepExtreme;         // the wick price that did the sweep
   datetime  sweepBarTime;
  };

SessionRange gSessionRange;
#define hasMicroRange initialized

//--- session control
bool     gSessionActive              = false; // NY session trading flag for the day
bool     gReversalsAllowed           = true;  // disabled after SL
bool     gAllTradingDisabled         = false; // optional full disable after SL
datetime gLastProcessedBarTime       = 0;
datetime gLastSLLogNYDate            = 0;     // prevents repeated SL logs per NY date
bool     gSLDetectedThisSession      = false; // indicates SL found this NY session

//--- trade / SL tracking
double   gLastTradeStopLossPrice     = 0.0;
bool     gLastTradeWasSL             = false;
bool     gTradeExecutedToday         = false; // one trade per NY day/session
datetime gTradeNYDate                = 0;     // NY date of day when trade executed

//--- symbol / digits helpers
string   gSymbol;
int      gDigits;
double   gPoint;
// Note: Offset variables below are for logging/debugging only.
// All time logic uses UTC as single source of truth via ServerTimeToUTC() -> UTCToNYTime()
double   gServerUtcOffsetHours = 0.0;   // Server - UTC (logging only)
double   gNyUtcOffsetHours     = -4.0;  // NY - UTC (logging only, DST-aware)
int      gServerToNyOffsetHrs  = 7;     // Server - NY (logging only, UTC-based calc)

//--- MSS-based execution state
bool     gMSSSetupActive             = false;
int      gMSSDirection               = DIR_NONE;
double   gMSSEntryLow                = 0.0;
double   gMSSEntryHigh               = 0.0;
datetime gMSSBarTime                 = 0;

bool     gSetupLocked                = false;  // lock after first valid M15 setup for the NY day
int      gLockedDirection            = DIR_NONE;
datetime gSetupLockedBarTime         = 0;
#define gLockedIsReversal gSetupLocked


//+------------------------------------------------------------------+
//| DST helper: compute US DST (NY) start/end for given year          |
//+------------------------------------------------------------------+
datetime US_DST_Start(int year)
  {
   // Second Sunday of March at 2:00 AM local
   MqlDateTime s;
   s.year=year; s.mon=3; s.day=1; s.hour=2; s.min=0; s.sec=0;
   datetime t = StructToTime(s);
   MqlDateTime tmp;
   TimeToStruct(t,tmp);
   int w = tmp.day_of_week; // Sunday=0
   int offsetToSunday = (7 - w)%7;
   t += offsetToSunday*86400; // first Sunday
   t += 7*86400;              // second Sunday
   return(t);
  }

datetime US_DST_End(int year)
  {
   // First Sunday of November at 2:00 AM local
   MqlDateTime s;
   s.year=year; s.mon=11; s.day=1; s.hour=2; s.min=0; s.sec=0;
   datetime t = StructToTime(s);
   MqlDateTime tmp;
   TimeToStruct(t,tmp);
   int w = tmp.day_of_week; // Sunday=0
   int offsetToSunday = (7 - w)%7;
   t += offsetToSunday*86400; // first Sunday
   return(t);
  }

//+------------------------------------------------------------------+
//| UTC-BASED TIME HANDLING (Single Source of Truth)                  |
//| All time logic follows this flow:                                  |
//| 1. ServerTimeToUTC() - Convert broker server time to UTC          |
//| 2. UTCToNYTime() - Convert UTC to NY time (DST-aware per date)      |
//| 3. ConvertServerTimeToNY() - Combined flow for all conversions    |
//| This ensures deterministic behavior across brokers and testers.    |
//+------------------------------------------------------------------+

//+------------------------------------------------------------------+
//| Convert server time to UTC (single source of truth)              |
//+------------------------------------------------------------------+
bool ServerTimeToUTC(datetime server_time,datetime &utc_time)
  {
   // Derive server->UTC offset from current server clock
   datetime serverNow = TimeTradeServer();
   datetime utcNow    = TimeGMT();
   
   // Calculate offset (server - UTC in hours)
   double serverUtcOffsetHours = (double)(serverNow - utcNow) / 3600.0;
   
   if(!MathIsValidNumber(serverUtcOffsetHours))
     {
      Print("9AM_CR | UTC ERROR | Cannot compute server-UTC offset");
      return(false);
     }
   
   // Convert server timestamp to UTC
   double serverUtcSeconds = serverUtcOffsetHours * 3600.0;
   utc_time = server_time - (int)MathRound(serverUtcSeconds);
   return(true);
  }

//+------------------------------------------------------------------+
//| Compute NY UTC offset (-5 EST, -4 EDT) for a given UTC timestamp |
//| DST-aware: uses the UTC timestamp's date to determine EST/EDT     |
//| DST starts: 2:00 AM EST (7:00 UTC) on second Sunday of March     |
//| DST ends:   2:00 AM EDT (6:00 UTC) on first Sunday of November   |
//+------------------------------------------------------------------+
double ComputeNyUtcOffset(datetime utc_time)
  {
   MqlDateTime s;
   TimeToStruct(utc_time,s);
   
   // Calculate DST start in UTC: Second Sunday of March at 7:00 UTC (2:00 AM EST)
   MqlDateTime dstStartStruct;
   dstStartStruct.year = s.year;
   dstStartStruct.mon = 3;
   dstStartStruct.day = 1;
   dstStartStruct.hour = 7;  // 2 AM EST = 7 AM UTC
   dstStartStruct.min = 0;
   dstStartStruct.sec = 0;
   datetime dstStartBase = StructToTime(dstStartStruct);
   MqlDateTime tmp;
   TimeToStruct(dstStartBase,tmp);
   int w = tmp.day_of_week;
   int offsetToSunday = (7 - w) % 7;
   datetime dstStartUTC = dstStartBase + offsetToSunday*86400 + 7*86400; // Second Sunday
   
   // Calculate DST end in UTC: First Sunday of November at 6:00 UTC (2:00 AM EDT)
   MqlDateTime dstEndStruct;
   dstEndStruct.year = s.year;
   dstEndStruct.mon = 11;
   dstEndStruct.day = 1;
   dstEndStruct.hour = 6;  // 2 AM EDT = 6 AM UTC
   dstEndStruct.min = 0;
   dstEndStruct.sec = 0;
   datetime dstEndBase = StructToTime(dstEndStruct);
   TimeToStruct(dstEndBase,tmp);
   w = tmp.day_of_week;
   offsetToSunday = (7 - w) % 7;
   datetime dstEndUTC = dstEndBase + offsetToSunday*86400; // First Sunday
   
   // Check if UTC time is in DST period (EDT)
   if(utc_time >= dstStartUTC && utc_time < dstEndUTC)
      return(-4.0); // EDT (UTC-4)
   return(-5.0);    // EST (UTC-5)
  }

//+------------------------------------------------------------------+
//| Convert UTC time to NY time (DST-aware per UTC timestamp)        |
//+------------------------------------------------------------------+
bool UTCToNYTime(datetime utc_time,datetime &ny_time)
  {
   // Compute NY offset based on the UTC timestamp's own calendar date (DST-aware)
   double nyUtcOffsetHours = ComputeNyUtcOffset(utc_time);
   double nyUtcSeconds     = nyUtcOffsetHours * 3600.0;
   
   ny_time = utc_time + (int)MathRound(nyUtcSeconds);
   return(true);
  }

//+------------------------------------------------------------------+
//| Canonical: convert any server timestamp to NY time via UTC         |
//| This is the single entry point for all server->NY conversions    |
//+------------------------------------------------------------------+
bool ConvertServerTimeToNY(datetime server_time,datetime &ny_time)
  {
   // Step 1: Convert server time to UTC (single source of truth)
   datetime utc_time;
   if(!ServerTimeToUTC(server_time,utc_time))
      return(false);
   
   // Step 2: Convert UTC to NY time (DST-aware based on UTC timestamp date)
   if(!UTCToNYTime(utc_time,ny_time))
      return(false);
   
   return(true);
  }

//+------------------------------------------------------------------+
//| Offset refresh for logging/debugging (UTC-based, no static deps) |
//+------------------------------------------------------------------+
void RefreshOffsets()
  {
   datetime utcNow    = TimeGMT();
   datetime serverNow = TimeTradeServer();

   // Calculate offsets for logging purposes only (not used in logic)
   gServerUtcOffsetHours = (double)(serverNow - utcNow) / 3600.0;
   gNyUtcOffsetHours     = ComputeNyUtcOffset(utcNow);
   
   // Calculate server-to-NY offset for logging (UTC-based calculation)
   double serverToNyOffset = gServerUtcOffsetHours - gNyUtcOffsetHours;
   gServerToNyOffsetHrs = (int)MathRound(serverToNyOffset);

   VerboseLog("Offsets (UTC-based). ServerUTC="+DoubleToString(gServerUtcOffsetHours,2)+
       " NYUTC="+DoubleToString(gNyUtcOffsetHours,2)+
       " ServerToNY="+IntegerToString(gServerToNyOffsetHrs));
  }

//+------------------------------------------------------------------+
//| Helper: Format NY time as "NY HH:MM" for logging                  |
//+------------------------------------------------------------------+
string FormatNYTime()
  {
   datetime ny_time;
   datetime server_time = TimeTradeServer();
   if(!ConvertServerTimeToNY(server_time,ny_time))
      return("NY TIME UNAVAILABLE");
   MqlDateTime s;
   TimeToStruct(ny_time,s);
   return("NY "+StringFormat("%02d:%02d",s.hour,s.min));
  }

//+------------------------------------------------------------------+
//| Essential logging (always visible)                                |
//+------------------------------------------------------------------+
void Log(string msg)
  {
   Print("9AM_CR | "+FormatNYTime()+" | ",msg);
  }

//+------------------------------------------------------------------+
//| Verbose/debug logging (only when InpVerboseLogging = true)        |
//+------------------------------------------------------------------+
void VerboseLog(string msg)
  {
   if(!InpVerboseLogging)
      return;
   Print("9AM_CR | [DEBUG] "+FormatNYTime()+" | ",msg);
  }

//+------------------------------------------------------------------+
//| Utility: Extract NY hour/min and NY "date" (00:00 of that day)   |
//+------------------------------------------------------------------+
bool GetNYComponents(datetime server_time,int &nyHour,int &nyMinute,datetime &nyDate)
  {
   datetime ny;
   if(!ConvertServerTimeToNY(server_time,ny))
     {
      nyHour   = 0;
      nyMinute = 0;
      nyDate   = 0;
      return(false);
     }

   MqlDateTime s;
   TimeToStruct(ny,s);
   nyHour   = s.hour;
   nyMinute = s.min;
   // Normalize to 00:00 of NY day
   s.hour   = 0;
   s.min    = 0;
   s.sec    = 0;
   nyDate   = StructToTime(s);
   return(true);
  }

//+------------------------------------------------------------------+
//| Utility: check if we are in NY time window [fromHour:toHour)     |
//+------------------------------------------------------------------+
bool IsInNYHourRange(datetime server_time,int fromHour,int toHour)
  {
   int h,m;
   datetime d;
   if(!GetNYComponents(server_time,h,m,d))
      return(false);
   return(h>=fromHour && h<toHour);
  }

//+------------------------------------------------------------------+
//| Get candle price data helper                                     |
//+------------------------------------------------------------------+
bool GetCandle(string symbol,ENUM_TIMEFRAMES tf,int shift,datetime &time,
               double &open,double &high,double &low,double &close)
  {
   datetime t_arr[1];
   double   o_arr[1],h_arr[1],l_arr[1],c_arr[1];

   if(CopyTime(symbol,tf,shift,1,t_arr)  != 1) return(false);
   if(CopyOpen(symbol,tf,shift,1,o_arr)  != 1) return(false);
   if(CopyHigh(symbol,tf,shift,1,h_arr)  != 1) return(false);
   if(CopyLow(symbol,tf,shift,1,l_arr)   != 1) return(false);
   if(CopyClose(symbol,tf,shift,1,c_arr) != 1) return(false);

   time  = t_arr[0];
   open  = o_arr[0];
   high  = h_arr[0];
   low   = l_arr[0];
   close = c_arr[0];
   return(true);
  }

//+------------------------------------------------------------------+
//| Daily high/low helper (server D1)                                |
//+------------------------------------------------------------------+
bool GetDailyHighLow(string symbol,int shift,double &low,double &high)
  {
   double h_arr[1], l_arr[1];
   if(CopyHigh(symbol,PERIOD_D1,shift,1,h_arr)!=1) return(false);
   if(CopyLow(symbol,PERIOD_D1,shift,1,l_arr)!=1)  return(false);
   high = h_arr[0];
   low  = l_arr[0];
   return(true);
  }

//+------------------------------------------------------------------+
//| Helper: get NY time (date+time) for a given server timestamp     |
//+------------------------------------------------------------------+
bool GetNYTime(datetime server_time,datetime &ny_time)
  {
   if(!ConvertServerTimeToNY(server_time,ny_time))
      return(false);
   return(true);
  }

//+------------------------------------------------------------------+
//| Initialize / reset session range for new NY day                  |
//+------------------------------------------------------------------+
void ResetSessionRange(datetime nyDate)
  {
   gSessionRange.initialized    = false;
   gSessionRange.nyDate         = nyDate;
   gSessionRange.asianHigh      = 0.0;
   gSessionRange.asianLow       = 0.0;
   gSessionRange.sweepDetected  = false;
   gSessionRange.sweepDirection = DIR_NONE;
   gSessionRange.sweepExtreme   = 0.0;
   gSessionRange.sweepBarTime   = 0;

   gSessionActive          = true;
   gReversalsAllowed       = true;
   gAllTradingDisabled     = false;
   gLastTradeWasSL         = false;
   gLastTradeStopLossPrice = 0.0;
   gLastSLLogNYDate        = 0;
   gSLDetectedThisSession  = false;
   gTradeExecutedToday     = false;
   gTradeNYDate            = nyDate;
   gLastProcessedBarTime   = 0;

   gMSSSetupActive      = false;
   gMSSDirection        = DIR_NONE;
   gMSSEntryLow         = 0.0;
   gMSSEntryHigh        = 0.0;
   gMSSBarTime          = 0;

   gSetupLocked         = false;
   gLockedDirection     = DIR_NONE;
   gSetupLockedBarTime  = 0;

   static datetime lastLoggedNYDate = 0;
   if(lastLoggedNYDate!=nyDate)
     {
      VerboseLog("New NY day started. NY date = "+(string)nyDate);
      lastLoggedNYDate = nyDate;
     }
  }

//+------------------------------------------------------------------+
//| Update 08:00–09:00 NY H1 range (parent reference only)            |
//| M15 breakout is evaluated relative to this H1 high/low only.     |
//+------------------------------------------------------------------+
void UpdateSessionRanges()
  {
   datetime current_server = TimeTradeServer();
   int nyHour,nyMin;
   datetime nyDate;
   if(!GetNYComponents(current_server,nyHour,nyMin,nyDate))
     {
      Log("NY TIME ERROR | Unable to compute NY time for session range update. Skipping tick.");
      return;
     }

   if(!gSessionRange.initialized || gSessionRange.nyDate!=nyDate)
     {
      ResetSessionRange(nyDate);
     }

   if(!gSessionRange.initialized)
     {
      double rangeHigh = -1.0;
      double rangeLow  = -1.0;
      int foundCount = 0;

      for(int i=0;i<30;i++)
        {
         datetime t;
         double o,h,l,c;
         if(!GetCandle(gSymbol,PERIOD_H1,i,t,o,h,l,c))
            break;
         int hNY,mNY;
         datetime dNY;
         if(!GetNYComponents(t,hNY,mNY,dNY))
            continue;

         // Asian session: H1 candles opening at NY hours 20,21,22,23 belong to the PREVIOUS NY date,
         // but represent the Asian range feeding INTO today's session (today = dNY+1 day at 00:00 NY).
         datetime asianBelongsToDate = dNY + 86400;
         if((hNY==20 || hNY==21 || hNY==22 || hNY==23) && asianBelongsToDate==nyDate)
           {
            if(rangeHigh<0 || h>rangeHigh) rangeHigh = h;
            if(rangeLow<0  || l<rangeLow)  rangeLow  = l;
            foundCount++;
           }
        }

      if(foundCount>=1)
        {
         gSessionRange.asianHigh   = rangeHigh;
         gSessionRange.asianLow    = rangeLow;
         gSessionRange.initialized = true;
         VerboseLog("Recorded Asian range (20:00-00:00 NY). High="+DoubleToString(rangeHigh,_Digits)+
             " Low="+DoubleToString(rangeLow,_Digits)+
             " | Bars used="+IntegerToString(foundCount));
        }
     }
  }

//+------------------------------------------------------------------+
//| Detect a liquidity sweep of the Asian range (wick beyond, body inside) |
//+------------------------------------------------------------------+
void DetectSweep()
  {
   if(!gSessionRange.initialized || gSessionRange.sweepDetected)
      return;

   datetime t;
   double o,h,l,c;
   if(!GetCandle(gSymbol,PERIOD_M15,1,t,o,h,l,c))
      return;

   int barNYH, barNYM;
   datetime barNYD;
   if(!GetNYComponents(t,barNYH,barNYM,barNYD))
      return;
   if(barNYD!=gSessionRange.nyDate)
      return;

   if(t==gLastProcessedBarTime)
      return;
   gLastProcessedBarTime = t;

   double bodyHigh = MathMax(o,c);
   double bodyLow  = MathMin(o,c);

   bool sweptHigh = (h>gSessionRange.asianHigh && bodyHigh<=gSessionRange.asianHigh);
   bool sweptLow  = (l<gSessionRange.asianLow  && bodyLow>=gSessionRange.asianLow);

   if(sweptHigh)
     {
      gSessionRange.sweepDetected  = true;
      gSessionRange.sweepDirection = DIR_SELL;
      gSessionRange.sweepExtreme   = h;
      gSessionRange.sweepBarTime   = t;
      Log("Liquidity sweep of Asian HIGH detected. Wick="+DoubleToString(h,_Digits)+
          " AsianHigh="+DoubleToString(gSessionRange.asianHigh,_Digits));
     }
   else if(sweptLow)
     {
      gSessionRange.sweepDetected  = true;
      gSessionRange.sweepDirection = DIR_BUY;
      gSessionRange.sweepExtreme   = l;
      gSessionRange.sweepBarTime   = t;
      Log("Liquidity sweep of Asian LOW detected. Wick="+DoubleToString(l,_Digits)+
          " AsianLow="+DoubleToString(gSessionRange.asianLow,_Digits));
     }
  }

//+------------------------------------------------------------------+
//| Detect market structure shift (MSS) after a sweep, then arm setup |
//+------------------------------------------------------------------+
void DetectMSS()
  {
   if(!gSessionRange.sweepDetected || gSetupLocked)
      return;

   int sweepShift = -1;
   datetime t;
   double o,h,l,c;
   for(int i=1;i<=15;i++)
     {
      if(!GetCandle(gSymbol,PERIOD_M15,i,t,o,h,l,c))
         break;
      if(t==gSessionRange.sweepBarTime)
        {
         sweepShift = i;
         break;
        }
     }
   if(sweepShift<0)
      return;

   // Find the most recent swing point BEFORE the sweep bar to break for MSS confirmation.
   double swingLevel = 0.0;
   if(gSessionRange.sweepDirection==DIR_BUY)
     {
      double highs[];
      if(CopyHigh(gSymbol,PERIOD_M15,sweepShift+1,5,highs)==5)
         swingLevel = highs[ArrayMaximum(highs,0,5)];
     }
   else if(gSessionRange.sweepDirection==DIR_SELL)
     {
      double lows[];
      if(CopyLow(gSymbol,PERIOD_M15,sweepShift+1,5,lows)==5)
         swingLevel = lows[ArrayMinimum(lows,0,5)];
     }
   if(swingLevel<=0.0)
      return;

   datetime tNow;
   double oNow,hNow,lNow,cNow;
   if(!GetCandle(gSymbol,PERIOD_M15,1,tNow,oNow,hNow,lNow,cNow))
      return;
   if(tNow==gLastProcessedBarTime && tNow!=gSessionRange.sweepBarTime)
     {
      // allow reprocessing only if this is a new bar past the sweep bar
     }

   bool mssConfirmed = false;
   if(gSessionRange.sweepDirection==DIR_BUY && cNow>swingLevel)
      mssConfirmed = true;
   else if(gSessionRange.sweepDirection==DIR_SELL && cNow<swingLevel)
      mssConfirmed = true;

   if(!mssConfirmed)
      return;

   gMSSDirection   = gSessionRange.sweepDirection;
   gMSSEntryLow    = MathMin(oNow,cNow);
   gMSSEntryHigh   = MathMax(oNow,cNow);
   gMSSBarTime     = tNow;
   gMSSSetupActive = true;

   gSetupLocked        = true;
   gLockedDirection     = gMSSDirection;
   gSetupLockedBarTime  = tNow;

   Log("MSS confirmed. Dir="+string(gMSSDirection==DIR_BUY ? "BUY" : "SELL")+
       " EntryZone=["+DoubleToString(gMSSEntryLow,_Digits)+","+DoubleToString(gMSSEntryHigh,_Digits)+"]"+
       " SwingLevel="+DoubleToString(swingLevel,_Digits));
  }

//+------------------------------------------------------------------+
//| Choose structural Stop Loss from sweep extreme                   |
//+------------------------------------------------------------------+
double CalculateStructuralSL(int direction,double entryPrice)
  {
   double sl = 0.0;

   if(direction==DIR_BUY)
      sl = NormalizeDouble(gSessionRange.sweepExtreme - 2*gPoint, gDigits);
   else if(direction==DIR_SELL)
      sl = NormalizeDouble(gSessionRange.sweepExtreme + 2*gPoint, gDigits);

   double minSLDistance = 300.0 * gPoint;
   if(sl>0.0 && direction==DIR_BUY && (entryPrice-sl)<minSLDistance)
      sl = NormalizeDouble(entryPrice-minSLDistance,gDigits);
   else if(sl>0.0 && direction==DIR_SELL && (sl-entryPrice)<minSLDistance)
      sl = NormalizeDouble(entryPrice+minSLDistance,gDigits);

   return(sl);
  }

//+------------------------------------------------------------------+
//| Position sizing: risk % of balance                               |
//+------------------------------------------------------------------+
double CalculateLotSize(double entryPrice,double stopLossPrice)
  {
   if(stopLossPrice<=0 || entryPrice<=0)
      return(0.0);

   double accBalance = AccountInfoDouble(ACCOUNT_BALANCE);
   // Fixed risk: exactly 2% of current account balance per trade
   double riskMoney  = accBalance * 0.02;

   double tickSize   = SymbolInfoDouble(gSymbol,SYMBOL_TRADE_TICK_SIZE);
   double tickValue  = SymbolInfoDouble(gSymbol,SYMBOL_TRADE_TICK_VALUE);
   if(tickSize<=0 || tickValue<=0)
      return(0.0);

   double slDistance = MathAbs(entryPrice - stopLossPrice);
   if(slDistance<=0)
      return(0.0);

   // Value per lot for this SL distance
   double points_per_tick = tickSize / gPoint;
   if(points_per_tick<=0)
      points_per_tick = 1.0;

   double ticks_for_sl = slDistance / tickSize;
   double loss_per_lot = ticks_for_sl * tickValue;

   if(loss_per_lot<=0.0)
      return(0.0);

   // If even the minimum lot would risk more than allowed, skip the trade
   double volMin   = SymbolInfoDouble(gSymbol,SYMBOL_VOLUME_MIN);
   double volMax   = SymbolInfoDouble(gSymbol,SYMBOL_VOLUME_MAX);
   double volStep  = SymbolInfoDouble(gSymbol,SYMBOL_VOLUME_STEP);

   double risk_with_min = loss_per_lot * volMin;
   if(risk_with_min > riskMoney)
      return(0.0);

   double lots = riskMoney / loss_per_lot;

   // Normalize lot to step
   lots = MathFloor(lots/volStep)*volStep;
   if(lots<volMin) lots = volMin;
   if(lots>volMax) lots = volMax;

   // Final safety: ensure resulting risk does not exceed riskMoney
   double finalRisk = lots * loss_per_lot;
   if(finalRisk > riskMoney)
     {
      // Try step-down once more
      double adjustedLots = MathFloor((riskMoney / loss_per_lot)/volStep)*volStep;
      if(adjustedLots>=volMin && adjustedLots<=volMax)
        {
         lots = adjustedLots;
         finalRisk = lots * loss_per_lot;
        }
     }

   if(finalRisk > riskMoney)
      return(0.0);

   return(lots);
  }

//+------------------------------------------------------------------+
//| Count open positions for symbol/magic                            |
//+------------------------------------------------------------------+
int CountOpenPositions()
  {
   int total = PositionsTotal();
   int count = 0;
   for(int i=0;i<total;i++)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket==0) continue;
      if(!PositionSelectByTicket(ticket)) continue;

      string sym   = PositionGetString(POSITION_SYMBOL);
      ulong  magic = (ulong)PositionGetInteger(POSITION_MAGIC);

      if(sym==gSymbol && magic==InpMagicNumber)
         count++;
     }
   return(count);
  }

//+------------------------------------------------------------------+
//| Check recent history for SL hit on this session                  |
//+------------------------------------------------------------------+
void UpdateSLStateFromHistory()
  {
   gLastTradeWasSL = false;

   datetime fromTime = gSessionRange.nyDate; // from start of NY day
   datetime toTime   = TimeTradeServer();

   HistorySelect(fromTime,toTime);

   int deals = HistoryDealsTotal();
   for(int i=deals-1;i>=0;i--)
     {
      ulong dealTicket = HistoryDealGetTicket(i);
      if(dealTicket==0) continue;

      string sym  = HistoryDealGetString(dealTicket,DEAL_SYMBOL);
      ulong magic = (ulong)HistoryDealGetInteger(dealTicket,DEAL_MAGIC);

      if(sym!=gSymbol || magic!=InpMagicNumber)
         continue;

      long reason = HistoryDealGetInteger(dealTicket,DEAL_REASON);
      int  entry  = (int)HistoryDealGetInteger(dealTicket,DEAL_ENTRY);

      // In MT5 we treat DEAL_REASON_SL as sufficient to flag a stop-loss exit.
      if(entry==DEAL_ENTRY_OUT && reason==DEAL_REASON_SL)
        {
         gLastTradeWasSL = true;
         // After first SL found for this session we can break
         break;
        }
     }

   if(gLastTradeWasSL)
     {
      gReversalsAllowed = false;
      if(InpDisableTradingAfterSL)
         gAllTradingDisabled = true;

      // Log only once per NY session to avoid spam
      if(!gSLDetectedThisSession || gLastSLLogNYDate!=gSessionRange.nyDate)
        {
         if(InpDisableTradingAfterSL)
            Log("Stop-loss detected in history for current NY session. All new trades disabled for the rest of session.");
         else
            Log("Stop-loss detected in history for current NY session. Reversal trades disabled for the rest of session.");
         gLastSLLogNYDate       = gSessionRange.nyDate;
         gSLDetectedThisSession = true;
        }

      // If trading is disabled after SL, exit early to prevent any further action this tick
      if(gAllTradingDisabled)
         return;
     }
  }

//+------------------------------------------------------------------+
//| Diagnostic logging: full trade decision context (read-only)      |
//+------------------------------------------------------------------+
void LogTradeDecisionDiagnostics(int direction,double entryPrice,double slPrice,bool authorized,string reason)
  {
   string dirStr = (direction==DIR_BUY ? "BUY" : "SELL");

   //--- Time context (server, UTC, NY)
   datetime server_time = TimeTradeServer();
   datetime utc_time=0, ny_time=0;
   if(!ServerTimeToUTC(server_time,utc_time))
      utc_time = 0;
   if(!ConvertServerTimeToNY(server_time,ny_time))
      ny_time = 0;

   MqlDateTime ny_struct;
   TimeToStruct(ny_time,ny_struct);
   int nyHour   = ny_struct.hour;
   int nyMinute = ny_struct.min;
   MqlDateTime ny_date_struct = ny_struct;
   ny_date_struct.hour = 0;
   ny_date_struct.min  = 0;
   ny_date_struct.sec  = 0;
   datetime nyDate = StructToTime(ny_date_struct);

   bool nyWindowOpen = (nyHour>9 || (nyHour==9 && nyMinute>=15));

   Log("[TIME] Server="+TimeToString(server_time,TIME_DATE|TIME_SECONDS)+
       " UTC="+TimeToString(utc_time,TIME_DATE|TIME_SECONDS)+
       " NY="+StringFormat("%02d:%02d",nyHour,nyMinute)+
       " NYDate="+TimeToString(nyDate,TIME_DATE)+
       " Window="+(nyWindowOpen ? "OPEN" : "CLOSED"));

   //--- Direction / session context
   bool firstTradeThisNY = (!gTradeExecutedToday || gTradeNYDate!=gSessionRange.nyDate);
   bool blockedByDailyLimit = (gTradeExecutedToday && gTradeNYDate==gSessionRange.nyDate);

   Log("[SESSION] Direction="+dirStr+
       " FirstTradeNY="+(firstTradeThisNY ? "YES" : "NO")+
       " BlockedByDailyLimit="+(blockedByDailyLimit ? "YES" : "NO")+
       " SetupLocked="+(gSetupLocked ? "YES" : "NO"));

   //--- Final authorization statement (diagnostic only)
   if(authorized)
      Log("[DECISION] TRADE AUTHORIZED \xE2\x86\x92 EXECUTING "+dirStr+
          " Entry="+DoubleToString(entryPrice,_Digits)+
          " SL="+DoubleToString(slPrice,_Digits)+
          (StringLen(reason)>0 ? " Note="+reason : ""));
   else
      Log("[DECISION] TRADE BLOCKED \xE2\x86\x92 Reason: "+reason+
          " Direction="+dirStr+
          " Entry="+DoubleToString(entryPrice,_Digits)+
          " SL="+DoubleToString(slPrice,_Digits));
  }

//+------------------------------------------------------------------+
//| Send trade with TP1/TP2 and management via virtual levels        |
//+------------------------------------------------------------------+
bool OpenTrade(int direction,double entryPrice,double slPrice)
  {
   if(direction==DIR_NONE)
      return(false);

   double lots = CalculateLotSize(entryPrice,slPrice);
   if(lots<=0.0)
      return(false);

   int    type = (direction==DIR_BUY ? ORDER_TYPE_BUY : ORDER_TYPE_SELL);

  // SL distance and single TP at 1:2 RR
  double slDistance = MathAbs(entryPrice - slPrice);
  double tp;
  if(direction==DIR_BUY)
    tp = entryPrice + 2.0*slDistance;
  else
    tp = entryPrice - 2.0*slDistance;

   if(gSessionRange.initialized)
     {
      double guide = (direction==DIR_BUY ? gSessionRange.asianHigh : gSessionRange.asianLow);
      VerboseLog("TP guidance. Dir="+string(direction==DIR_BUY ? "BUY" : "SELL")+
          " TP="+DoubleToString(tp,_Digits)+
          " AsianHigh="+DoubleToString(gSessionRange.asianHigh,_Digits)+
          " AsianLow="+DoubleToString(gSessionRange.asianLow,_Digits)+
          " Guide="+DoubleToString(guide,_Digits));
     }

  string dirStr = (direction==DIR_BUY ? "BUY" : "SELL");
   Log("Opening "+dirStr+" trade. Planned entry="+DoubleToString(entryPrice,_Digits)+
      " SL="+DoubleToString(slPrice,_Digits)+
      " TP="+DoubleToString(tp,_Digits)+
       " Lots="+DoubleToString(lots,2));

   MqlTradeRequest  req;
   MqlTradeResult   res;
   ZeroMemory(req);
   ZeroMemory(res);

   req.action      = TRADE_ACTION_DEAL;
   req.symbol      = gSymbol;
   req.volume      = lots;
   req.type        = (ENUM_ORDER_TYPE)type;
   req.price       = (type==ORDER_TYPE_BUY ? SymbolInfoDouble(gSymbol,SYMBOL_ASK)
                                           : SymbolInfoDouble(gSymbol,SYMBOL_BID));
   req.sl          = slPrice;
  // Single TP at 1:2 RR
  req.tp          = tp;
   req.magic       = InpMagicNumber;
   req.deviation   = 20;
   req.type_filling= ORDER_FILLING_FOK;
   req.type_time   = ORDER_TIME_GTC;
   req.comment     = "9AM_CR_Model";

  LogTradeDecisionDiagnostics(direction,entryPrice,slPrice,true,"");

   if(!OrderSend(req,res) || res.retcode!=TRADE_RETCODE_DONE)
     {
      Log("OrderSend FAILED. Retcode="+IntegerToString((int)res.retcode)+
          " Volume="+DoubleToString(req.volume,2)+
          " Price="+DoubleToString(req.price,_Digits));
      return(false);
     }

   Log("OrderSend SUCCESS. Ticket="+IntegerToString((int)res.order)+
       " Price="+DoubleToString(req.price,_Digits)+
       " SL="+DoubleToString(req.sl,_Digits)+
      " TP="+DoubleToString(req.tp,_Digits));

   // Mark that a trade has been executed for this NY session/day
   gTradeExecutedToday = true;
   gTradeNYDate        = gSessionRange.nyDate;

   return(true);
  }

//+------------------------------------------------------------------+
//| Manage open trades: move SL to BE when TP1 hit                   |
//+------------------------------------------------------------------+
void ManageOpenTrades()
  {
   // Breakeven / partial TP1 management removed per spec (single TP only).
   return;
  }

//+------------------------------------------------------------------+
//| Sweep invalidation rule (hard stop after setup lock)             |
//+------------------------------------------------------------------+
void CheckSweepInvalidationRule()
  {
   if(!gSessionRange.initialized)
      return;
   if(!gSetupLocked || !gMSSSetupActive)
      return;
   if(gTradeExecutedToday && gTradeNYDate==gSessionRange.nyDate)
      return;

   datetime t;
   double o,h,l,c;
   if(!GetCandle(gSymbol,PERIOD_M15,1,t,o,h,l,c))
      return;
   if(t<=gMSSBarTime)
      return;

   bool invalidated = false;
   if(gMSSDirection==DIR_BUY && c<gSessionRange.sweepExtreme)
      invalidated = true;
   else if(gMSSDirection==DIR_SELL && c>gSessionRange.sweepExtreme)
      invalidated = true;

   if(!invalidated)
      return;

   gMSSSetupActive     = false;
   gMSSDirection       = DIR_NONE;
   gMSSEntryLow        = 0.0;
   gMSSEntryHigh       = 0.0;
   gMSSBarTime         = 0;
   gAllTradingDisabled = true;

   Log("Sweep invalidated: price closed back beyond sweep extreme - setup cancelled, trading disabled for rest of NY day.");
  }

//+------------------------------------------------------------------+
//| MSS-based M1 entry execution                                     |
//+------------------------------------------------------------------+
void TryExecuteEntryOnM1()
  {
   if(!gMSSSetupActive || gMSSDirection==DIR_NONE)
      return;

   double entryPrice = (gMSSDirection==DIR_BUY ?
                        SymbolInfoDouble(gSymbol,SYMBOL_ASK) :
                        SymbolInfoDouble(gSymbol,SYMBOL_BID));
   if(!MathIsValidNumber(entryPrice))
      return;

   if(!(entryPrice>=gMSSEntryLow && entryPrice<=gMSSEntryHigh))
      return;

   double slPrice = CalculateStructuralSL(gMSSDirection,entryPrice);
   if(slPrice<=0.0)
      return;

   if(OpenTrade(gMSSDirection,entryPrice,slPrice))
     {
      gMSSSetupActive = false;
      gMSSDirection   = DIR_NONE;
      gMSSEntryLow    = 0.0;
      gMSSEntryHigh   = 0.0;
      gMSSBarTime     = 0;
     }
  }

//+------------------------------------------------------------------+
//| Expert initialization                                             |
//+------------------------------------------------------------------+
int OnInit()
  {
   gSymbol = _Symbol;
   gDigits = (int)SymbolInfoInteger(gSymbol,SYMBOL_DIGITS);
   gPoint  = SymbolInfoDouble(gSymbol,SYMBOL_POINT);

   RefreshOffsets();

   gSessionRange.initialized   = false;
   gSessionRange.hasMicroRange = false;
   gSessionRange.nyDate        = 0;

   gSessionActive              = true;
   gReversalsAllowed           = true;
   gAllTradingDisabled         = false;
   gLastProcessedBarTime       = 0;

   gSetupLocked                = false;
   gLockedDirection            = DIR_NONE;
   gLockedIsReversal           = false;
   gSetupLockedBarTime         = 0;

   VerboseLog("EA initialized for symbol "+gSymbol);
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
//| Expert deinitialization                                           |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   VerboseLog("EA deinitialized. Reason code="+IntegerToString(reason));
  }

//+------------------------------------------------------------------+
//| Expert tick function                                              |
//+------------------------------------------------------------------+
void OnTick()
  {
   // Only operate on XAUUSD (or chart symbol)
   if(gSymbol!=_Symbol)
      gSymbol = _Symbol;

   // Update ranges based on server/NY time
   UpdateSessionRanges();

   // Check if any SL was hit this session and enforce safety rules
   UpdateSLStateFromHistory();

   // Manage open trades (TP1 -> BE)
   ManageOpenTrades();

   if(gAllTradingDisabled)
      return;

   datetime current_server = TimeTradeServer();
   int nyHour,nyMin;
   datetime nyDate;
   if(!GetNYComponents(current_server,nyHour,nyMin,nyDate))
     {
      Log("NY TIME ERROR | Unable to compute NY session time. Skipping tick.");
      return;
     }

   // Enforce at most one trade per NY day/session
   if(gTradeExecutedToday && gTradeNYDate==nyDate)
      return;

   // No trading if already in position (one active trade per symbol)
   if(CountOpenPositions()>0)
      return;

   DetectSweep();
   DetectMSS();

   CheckSweepInvalidationRule();

   if(gAllTradingDisabled)
      return;

   TryExecuteEntryOnM1();
  }

//+------------------------------------------------------------------+
