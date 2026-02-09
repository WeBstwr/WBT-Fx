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
input int     InpRSIPeriod           = 14;          // RSI period
input ENUM_APPLIED_PRICE InpRSIPrice = PRICE_CLOSE;// RSI applied price
input int     InpRSIOverbought       = 60;          // RSI SELL confirmation level (>=)
input int     InpRSIOversold         = 40;          // RSI BUY confirmation level (<=)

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
   datetime  nyDate;          // NY calendar date of the session (00:00 NY)
   double    open8;           // 8:00–9:00 H1 open
   double    high8;           // 8:00–9:00 H1 high
   double    low8;            // 8:00–9:00 H1 low
   double    close8;          // 8:00–9:00 H1 close
   double    high9_15;        // 9:00–9:15 M15 high
   double    low9_15;         // 9:00–9:15 M15 low
   bool      hasMicroRange;   // true when 9:00–9:15 range is set
  };

SessionRange gSessionRange;

//--- H1 bias / observation state
int      gH1Bias                     = DIR_NONE; // Fixed H1 bias for the NY session (DIR_BUY / DIR_SELL / DIR_NONE)
bool     gNoBreakoutToday            = false;     // Terminal flag when both first two M15s stayed inside H1
int      gM15ObservationState        = 0;         // 0=none,1=firstInsideObserved,3=breakoutLocked,99=no-breakout terminal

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

//--- new anchor / OB-based execution state (spec 2026-02 update)
bool     gMicroRangeInitialized      = false;  // true once 09:00–09:15 M15 anchor is recorded
datetime gMicroRangeBarTime          = 0;      // NY time of 09:00 M15 bar open

bool     gOBSetupActive              = false;  // true when a breakout/reversal OB has been defined
int      gOBDirection                = DIR_NONE;
bool     gOBIsReversal               = false;
double   gOBLow                      = 0.0;
double   gOBHigh                     = 0.0;
datetime gOBSourceBarTime            = 0;      // M15 bar that produced the OB

bool     gSetupDefinedToday          = false;  // at least one breakout/reversal detected for the NY day
bool     gH1InvalidatedToday         = false;  // H1 08:00–09:00 range touched after setup (hard stop)
bool     gSetupLocked                = false;  // lock after first valid M15 setup for the NY day
int      gLockedDirection            = DIR_NONE;
bool     gLockedIsReversal           = false;
datetime gSetupLockedBarTime         = 0;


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
   gSessionRange.initialized   = false;
   gSessionRange.hasMicroRange = false;
   gSessionRange.nyDate        = nyDate;
   gSessionRange.open8         = 0.0;
   gSessionRange.close8        = 0.0;
   gSessionActive              = true;
   gReversalsAllowed           = true;
   gAllTradingDisabled         = false;
   gLastTradeWasSL             = false;
   gLastTradeStopLossPrice     = 0.0;
   gLastSLLogNYDate            = 0;
   gSLDetectedThisSession      = false;
   gTradeExecutedToday         = false;
   gTradeNYDate                = nyDate;
   gH1Bias                     = DIR_NONE;
   gNoBreakoutToday            = false;
   gM15ObservationState        = 0;
   gLastProcessedBarTime       = 0; 

   // reset OB/anchor execution state for the new NY session
   gMicroRangeInitialized   = false;
   gMicroRangeBarTime       = 0;

   gOBSetupActive           = false;
   gOBDirection             = DIR_NONE;
   gOBIsReversal            = false;
   gOBLow                   = 0.0;
   gOBHigh                  = 0.0;
   gOBSourceBarTime         = 0;

   gSetupDefinedToday       = false;
   gH1InvalidatedToday      = false;
   gSetupLocked             = false;
   gLockedDirection         = DIR_NONE;
   gLockedIsReversal        = false;
   gSetupLockedBarTime      = 0;

   // Throttle session-start logging: only once per NY date.
   static datetime lastLoggedNYDate = 0;
   if(lastLoggedNYDate!=nyDate)
     {
      VerboseLog("New NY session started. NY date = "+(string)nyDate);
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

   // Detect new NY day
   if(!gSessionRange.initialized || gSessionRange.nyDate!=nyDate)
     {
      ResetSessionRange(nyDate);
     }

   // 08:00–09:00 NY H1 range (parent reference): closed H1 candle that opens at 08:00 NY (covers 08–09).
   // In MQL5 bar time is bar open; so the candle that opens at 08:00 NY has NY hour == 8.
   // Per latest spec, this H1 candle provides only contextual high/low and hard-stop invalidation.
   // It does NOT define directional bias and is NOT used directly for entries.
   if(!gSessionRange.initialized)
     {
      for(int i=0;i<10 && !gSessionRange.initialized;i++)
        {
         datetime t;
         double o,h,l,c;
         if(!GetCandle(gSymbol,PERIOD_H1,i,t,o,h,l,c))
            break;
         int hNY,mNY;
         datetime dNY;
         if(!GetNYComponents(t,hNY,mNY,dNY))
            continue;
         // Candle that opens at 08:00 NY (covers 08–09) has NY hour == 8
         if(hNY==8 && dNY==nyDate)
           {
            gSessionRange.open8  = o;
            gSessionRange.high8  = h;
            gSessionRange.low8   = l;
            gSessionRange.close8 = c;
            gSessionRange.initialized = true;
            // H1 candle is now bias-neutral; only range is used for context / invalidation.
            gH1Bias = DIR_NONE;
            VerboseLog("Recorded 08:00-09:00 NY H1 OHLC (bias-neutral). O="+DoubleToString(gSessionRange.open8,_Digits)+
                " H="+DoubleToString(gSessionRange.high8,_Digits)+
                " L="+DoubleToString(gSessionRange.low8,_Digits)+
                " C="+DoubleToString(gSessionRange.close8,_Digits));
           }
        }
     }

   // 09:00–09:15 NY M15 anchor: first M15 candle that opens at 09:00 NY for this day.
   // This micro-range is recorded ONCE per NY date and never replaced.
   if(!gSessionRange.hasMicroRange)
     {
      // Scan a small window of recent M15 bars to find today's 09:00 NY open bar.
      for(int i=0;i<20 && !gSessionRange.hasMicroRange;i++)
        {
         datetime t;
         double o,h,l,c;
         if(!GetCandle(gSymbol,PERIOD_M15,i,t,o,h,l,c))
            break;

         int hNY,mNY;
         datetime dNY;
         if(!GetNYComponents(t,hNY,mNY,dNY))
            continue;

         // Candle that opens at 09:00 NY (covers 09:00–09:15) has NY hour==9 and minute==0.
         if(hNY==9 && mNY==0 && dNY==nyDate)
           {
            gSessionRange.high9_15   = h;
            gSessionRange.low9_15    = l;
            gSessionRange.hasMicroRange = true;

            gMicroRangeInitialized   = true;
            gMicroRangeBarTime       = t;

            VerboseLog("Recorded 09:00-09:15 NY M15 micro-range. High="+DoubleToString(gSessionRange.high9_15,_Digits)+
                " Low="+DoubleToString(gSessionRange.low9_15,_Digits));
           }
        }
     }
  }

//+------------------------------------------------------------------+
//| Check if M15 bar is inside the 09:00–09:15 micro-range           |
//+------------------------------------------------------------------+
bool IsInsideBar(double high,double low)
  {
   if(!gSessionRange.initialized || !gSessionRange.hasMicroRange)
      return(false);
   // Inside bar = does NOT break 09:00–09:15 high/low (neither body nor wick).
   if(high<=gSessionRange.high9_15 && low>=gSessionRange.low9_15)
      return(true);
   return(false);
  }

//+------------------------------------------------------------------+
//| Define M15 Order Block from recent impulse around a signal bar   |
//| Spec: OB is the ONLY execution zone.                             |
//| For BUY: last bearish M15 before impulse; for SELL: last bullish |
//| M15 before impulse. Fallback: use signal bar itself.             |
//+------------------------------------------------------------------+
bool DefineM15OrderBlock(int direction,datetime signalBarTime)
  {
   const int lookback = 10;
   datetime t;
   double o,h,l,c;

   // Locate shift of the signal M15 bar
   int signalShift = -1;
   for(int i=1;i<=lookback;i++)
     {
      if(!GetCandle(gSymbol,PERIOD_M15,i,t,o,h,l,c))
         break;
      if(t==signalBarTime)
        {
         signalShift = i;
         break;
        }
     }
   if(signalShift<0)
      return(false);

   // Find last opposite-colour candle before the signal as the OB source.
   int obShift = -1;
   for(int s=signalShift+1; s<=signalShift+5; s++)
     {
      if(!GetCandle(gSymbol,PERIOD_M15,s,t,o,h,l,c))
         break;

      if(direction==DIR_BUY && c<o)        // last bearish before bullish impulse
        {
         obShift = s;
         break;
        }
      if(direction==DIR_SELL && c>o)       // last bullish before bearish impulse
        {
         obShift = s;
         break;
        }
     }

   // Fallback: use the signal bar itself if no opposite candle found.
   if(obShift<0)
      obShift = signalShift;

   if(!GetCandle(gSymbol,PERIOD_M15,obShift,t,o,h,l,c))
      return(false);

   gOBDirection      = direction;
   gOBSourceBarTime  = t;

   // OB zone is the full candle range of the OB source.
   gOBLow  = l;
   gOBHigh = h;

   gOBSetupActive     = true;

   VerboseLog("Defined M15 OB. Dir="+string(direction==DIR_BUY ? "BUY" : "SELL")+
       " OB["+DoubleToString(gOBLow,_Digits)+","+DoubleToString(gOBHigh,_Digits)+"]"+
       " SourceTime="+TimeToString(gOBSourceBarTime,TIME_DATE|TIME_MINUTES));

   return(true);
  }

//+------------------------------------------------------------------+
//| Detect breakout or reversal on the just closed M15 candle        |
//| Spec update:                                                     |
//|  - Anchor = first 09:00–09:15 M15 high/low (fixed per day)       |
//|  - From 09:15 onward, each M15 is classified as:                 |
//|      * Breakout: BODY completely outside anchor range            |
//|      * Reversal: wick outside, close back inside                 |
//|      * Inside/invalid: ignore and wait for next M15              |
//|  - On breakout/reversal, define an OB from the impulse and       |
//|    arm OB-based M1 execution (entries are NOT on M15).           |
//+------------------------------------------------------------------+
void DetectSetupOnClosedBar(int &direction,bool &isReversal)
  {
   direction  = DIR_NONE;
   isReversal = false;

   if(!gSessionRange.initialized || !gSessionRange.hasMicroRange)
      return;
   if(gSetupLocked)
      return;

   datetime t;
   double o,h,l,c;
   if(!GetCandle(gSymbol,PERIOD_M15,1,t,o,h,l,c)) // shift=1 = last closed
      return;

   int barNYH, barNYM;
   datetime barNYD;
   if(!GetNYComponents(t,barNYH,barNYM,barNYD))
      return;

   // Only observe M15 candles on the current NY session date from 09:15 onwards.
   if(barNYD!=gSessionRange.nyDate)
      return;
   if(barNYH<9 || (barNYH==9 && barNYM<15))
      return;

   // Prevent re-processing same closed M15 bar
   if(t==gLastProcessedBarTime)
      return;
   gLastProcessedBarTime = t;

   double range = h-l;
   if(range<=0.0)
      return;

   double anchorHigh = gSessionRange.high9_15;
   double anchorLow  = gSessionRange.low9_15;

   // Inside / invalid relative to micro-range: skip and wait for next M15
   if(IsInsideBar(h,l))
     {
      VerboseLog("Inside M15 bar vs 09:00-09:15 range at "+
          TimeToString(t,TIME_DATE|TIME_MINUTES)+". Skipping.");
      return;
     }

   // Compute body position
   double bodyHigh = MathMax(o,c);
   double bodyLow  = MathMin(o,c);

   bool breakoutUp   = (bodyLow  > anchorHigh);
   bool breakoutDown = (bodyHigh < anchorLow);

   bool wickAbove    = (h>anchorHigh);
   bool wickBelow    = (l<anchorLow);
   bool closeInside  = (c<=anchorHigh && c>=anchorLow);

   // --- Breakout: BODY completely outside micro-range ---
   if(breakoutUp)
     {
      direction   = DIR_BUY;
      isReversal  = false;
      Log("Bullish breakout detected vs 09:00-09:15 range. BodyLow="+DoubleToString(bodyLow,_Digits)+
          " AnchorHigh="+DoubleToString(anchorHigh,_Digits));

      if(!DefineM15OrderBlock(direction,t))
        {
         Log("Failed to define BUY OB from breakout impulse – setup discarded.");
         direction  = DIR_NONE;
         isReversal = false;
         return;
        }
      gOBIsReversal       = false;
      gSetupDefinedToday  = true;
      gSetupLocked        = true;
      gLockedDirection    = direction;
      gLockedIsReversal   = isReversal;
      gSetupLockedBarTime = t;
      VerboseLog("Setup LOCKED (breakout). Dir=BUY OB=["+
          DoubleToString(gOBLow,_Digits)+","+DoubleToString(gOBHigh,_Digits)+"]"+
          " BarTime="+TimeToString(t,TIME_DATE|TIME_MINUTES));
      return;
     }

   if(breakoutDown)
     {
      direction   = DIR_SELL;
      isReversal  = false;
      Log("Bearish breakout detected vs 09:00-09:15 range. BodyHigh="+DoubleToString(bodyHigh,_Digits)+
          " AnchorLow="+DoubleToString(anchorLow,_Digits));

      if(!DefineM15OrderBlock(direction,t))
        {
         Log("Failed to define SELL OB from breakout impulse – setup discarded.");
         direction  = DIR_NONE;
         isReversal = false;
         return;
        }
      gOBIsReversal       = false;
      gSetupDefinedToday  = true;
      gSetupLocked        = true;
      gLockedDirection    = direction;
      gLockedIsReversal   = isReversal;
      gSetupLockedBarTime = t;
      VerboseLog("Setup LOCKED (breakout). Dir=SELL OB=["+
          DoubleToString(gOBLow,_Digits)+","+DoubleToString(gOBHigh,_Digits)+"]"+
          " BarTime="+TimeToString(t,TIME_DATE|TIME_MINUTES));
      return;
     }

   // --- Reversal: wick outside micro-range, close back inside ---
   if(closeInside)
     {
      if(wickAbove && !wickBelow)
        {
         direction   = DIR_SELL;
         isReversal  = true;
         Log("Bearish reversal detected vs 09:00-09:15 range. Wick high="+
             DoubleToString(h,_Digits)+" AnchorHigh="+
             DoubleToString(anchorHigh,_Digits));

         if(!DefineM15OrderBlock(direction,t))
           {
            Log("Failed to define SELL OB from reversal impulse – setup discarded.");
            direction  = DIR_NONE;
            isReversal = false;
            return;
           }
         gOBIsReversal       = true;
         gSetupDefinedToday  = true;
         gSetupLocked        = true;
         gLockedDirection    = direction;
         gLockedIsReversal   = isReversal;
         gSetupLockedBarTime = t;
         VerboseLog("Setup LOCKED (reversal). Dir=SELL OB=["+
             DoubleToString(gOBLow,_Digits)+","+DoubleToString(gOBHigh,_Digits)+"]"+
             " BarTime="+TimeToString(t,TIME_DATE|TIME_MINUTES));
         return;
        }
      else if(wickBelow && !wickAbove)
        {
         direction   = DIR_BUY;
         isReversal  = true;
         Log("Bullish reversal detected vs 09:00-09:15 range. Wick low="+
             DoubleToString(l,_Digits)+" AnchorLow="+
             DoubleToString(anchorLow,_Digits));

         if(!DefineM15OrderBlock(direction,t))
           {
            Log("Failed to define BUY OB from reversal impulse – setup discarded.");
            direction  = DIR_NONE;
            isReversal = false;
            return;
           }
         gOBIsReversal       = true;
         gSetupDefinedToday  = true;
         gSetupLocked        = true;
         gLockedDirection    = direction;
         gLockedIsReversal   = isReversal;
         gSetupLockedBarTime = t;
         VerboseLog("Setup LOCKED (reversal). Dir=BUY OB=["+
             DoubleToString(gOBLow,_Digits)+","+DoubleToString(gOBHigh,_Digits)+"]"+
             " BarTime="+TimeToString(t,TIME_DATE|TIME_MINUTES));
         return;
        }
     }

   // If we reach here, pattern is invalid relative to micro-range – ignore.
  }

//+------------------------------------------------------------------+
//| RSI bias filter (probability enhancer, light veto only)          |
//+------------------------------------------------------------------+
bool RSIFilterAllows(int direction)
  {
   // RSI is now contextual (used inside confluence logic) and should not
   // act as a hard veto at this stage. Always allow here.
   return(true);
  }

//+------------------------------------------------------------------+
//| Helper: get current M15 RSI value                                |
//+------------------------------------------------------------------+
bool GetCurrentRSI(double &value)
  {
   int    rsiHandle = iRSI(gSymbol,PERIOD_M15,InpRSIPeriod,InpRSIPrice);
   if(rsiHandle==INVALID_HANDLE)
      return(false);

   double rsi[];
   if(CopyBuffer(rsiHandle,0,1,1,rsi)!=1)
     {
      IndicatorRelease(rsiHandle);
      return(false);
     }
   value = rsi[0];
   IndicatorRelease(rsiHandle);
   return(true);
  }

//+------------------------------------------------------------------+
//| Helper: get current M1 RSI value (entry confirmation)            |
//+------------------------------------------------------------------+
bool GetCurrentRSI_M1(double &value)
  {
   int    rsiHandle = iRSI(gSymbol,PERIOD_M1,InpRSIPeriod,InpRSIPrice);
   if(rsiHandle==INVALID_HANDLE)
      return(false);

   double rsi[];
   if(CopyBuffer(rsiHandle,0,1,1,rsi)!=1)
     {
      IndicatorRelease(rsiHandle);
      return(false);
     }
   value = rsi[0];
   IndicatorRelease(rsiHandle);
   return(true);
  }

//+------------------------------------------------------------------+
//| Helper: get last two closed M1 RSI values                         |
//+------------------------------------------------------------------+
bool GetLastTwoRSI_M1(double &rsiLast,double &rsiPrev)
  {
   int rsiHandle = iRSI(gSymbol,PERIOD_M1,InpRSIPeriod,InpRSIPrice);
   if(rsiHandle==INVALID_HANDLE)
      return(false);

   double rsi[2];
   if(CopyBuffer(rsiHandle,0,1,2,rsi)!=2)
     {
      IndicatorRelease(rsiHandle);
      return(false);
     }
   rsiLast = rsi[0]; // most recent closed
   rsiPrev = rsi[1]; // prior closed
   IndicatorRelease(rsiHandle);
   return(true);
  }

//+------------------------------------------------------------------+
//| Recent H1 Order Block near current price                          |
//+------------------------------------------------------------------+
bool GetRecentH1OB(int direction,double &obLow,double &obHigh)
  {
   // Look at the last few closed H1 candles for a simple engulfing OB
   for(int shift=1; shift<=5; shift++)
     {
      datetime t1,t2;
      double o1,h1,l1,c1;
      double o2,h2,l2,c2;
      if(!GetCandle(gSymbol,PERIOD_H1,shift,  t1,o1,h1,l1,c1)) return(false);
      if(!GetCandle(gSymbol,PERIOD_H1,shift+1,t2,o2,h2,l2,c2)) return(false);

      if(direction==DIR_BUY)
        {
         // Bullish OB: previous candle bearish, current bullish engulfing its body
         if(c1>o1 && c2<o2 && c1>o2 && o1<=c2)
           {
            obLow  = l2;
            obHigh = h2;
            return(true);
           }
        }
      else if(direction==DIR_SELL)
        {
         // Bearish OB: previous candle bullish, current bearish engulfing its body
         if(c1<o1 && c2>o2 && c1<o2 && o1>=c2)
           {
            obLow  = l2;
            obHigh = h2;
            return(true);
           }
        }
     }
   return(false);
  }

//+------------------------------------------------------------------+
//| Choose structural Stop Loss with fallback hierarchy              |
//+------------------------------------------------------------------+
double CalculateStructuralSL(int direction,double entryPrice)
  {
   double sl=0.0;

   // 1) Nearest valid M15 structure (swing high/low over recent bars)
   {
   const int lookback = 10;
   double highs[],lows[];
      if(CopyHigh(gSymbol,PERIOD_M15,1,lookback,highs)==lookback &&
         CopyLow (gSymbol,PERIOD_M15,1,lookback,lows) ==lookback)
        {
   if(direction==DIR_BUY)
     {
      double swingLow = lows[ArrayMinimum(lows,0,lookback)];
            sl = NormalizeDouble(swingLow-2*gPoint,gDigits);
     }
         else if(direction==DIR_SELL)
     {
      double swingHigh = highs[ArrayMaximum(highs,0,lookback)];
            sl = NormalizeDouble(swingHigh+2*gPoint,gDigits);
           }
        }
   }

   // 2) Fallback to 8–9 AM session High/Low if no valid M15 structure
   if(sl<=0.0 && gSessionRange.initialized)
     {
      double low8  = gSessionRange.low8;
      double high8 = gSessionRange.high8;
      if(high8>low8)
        {
         if(direction==DIR_BUY)
            sl = NormalizeDouble(low8-2*gPoint,gDigits);
         else if(direction==DIR_SELL)
            sl = NormalizeDouble(high8+2*gPoint,gDigits);
        }
     }

   // 3) Fallback to OB extreme if still missing
   if(sl<=0.0)
     {
      double obLow=0.0, obHigh=0.0;
      if(GetRecentH1OB(direction,obLow,obHigh))
        {
         if(direction==DIR_BUY)
            sl = NormalizeDouble(obLow-2*gPoint,gDigits);
         else if(direction==DIR_SELL)
            sl = NormalizeDouble(obHigh+2*gPoint,gDigits);
     }
     }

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

   //--- RSI context (M1 directional snapshot)
   double rsiLast = 0.0;
   double rsiPrev = 0.0;
   bool   hasRSI = GetLastTwoRSI_M1(rsiLast,rsiPrev);
   string rsiInfo = (hasRSI ? (DoubleToString(rsiPrev,2)+"->"+DoubleToString(rsiLast,2)) : "UNAVAILABLE");

   Log("[RSI] M1 Prev->Last="+rsiInfo+
       " OS="+DoubleToString(InpRSIOversold,2)+
       " OB="+DoubleToString(InpRSIOverbought,2));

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
//| Central trade authorization gate (logging-only)                  |
//+------------------------------------------------------------------+
bool TradeAuthorizationGate(int direction,double entryPrice,double slPrice)
  {
   // This gate is purely diagnostic today and must not alter behavior.
   // It always authorizes trades that reach this point, after all
   // existing strategy filters have already passed.
   LogTradeDecisionDiagnostics(direction,entryPrice,slPrice,true,"");
   return(true);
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
      double guide = (direction==DIR_BUY ? gSessionRange.high8 : gSessionRange.low8);
      VerboseLog("TP guidance. Dir="+string(direction==DIR_BUY ? "BUY" : "SELL")+
          " TP="+DoubleToString(tp,_Digits)+
          " H1High="+DoubleToString(gSessionRange.high8,_Digits)+
          " H1Low="+DoubleToString(gSessionRange.low8,_Digits)+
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

  // Central trade authorization gate (logging-only, behavior-preserving)
  if(!TradeAuthorizationGate(direction,entryPrice,slPrice))
     return(false);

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
//| H1 invalidation rule (hard stop after setup lock)                |
//| If, after a valid setup is locked and before entry, price touches|
//| the 08:00–09:00 H1 high or low, cancel all setups and disable    |
//| trading for the rest of the NY day.                              |
//+------------------------------------------------------------------+
void CheckH1InvalidationRule()
  {
   if(!gSessionRange.initialized)
      return;

   // Only enforce after the first valid setup is locked and before any entry is executed.
   if(!gSetupLocked || gH1InvalidatedToday)
      return;
   if(gTradeExecutedToday && gTradeNYDate==gSessionRange.nyDate)
      return;
   if(!gOBSetupActive)
      return;

   double high8 = gSessionRange.high8;
   double low8  = gSessionRange.low8;
   if(high8<=low8)
      return;

   double bid = SymbolInfoDouble(gSymbol,SYMBOL_BID);
   double ask = SymbolInfoDouble(gSymbol,SYMBOL_ASK);
   if(!MathIsValidNumber(bid) || !MathIsValidNumber(ask))
      return;

   bool touched = (bid>=high8 || ask>=high8 || bid<=low8 || ask<=low8);
   if(!touched)
      return;

   gH1InvalidatedToday = true;

   // Cancel any active OB setup and disable further trading for the day.
   gOBSetupActive      = false;
   gOBDirection        = DIR_NONE;
   gOBIsReversal       = false;
   gOBLow              = 0.0;
   gOBHigh             = 0.0;
   gOBSourceBarTime    = 0;

   gAllTradingDisabled = true;

   VerboseLog("H1 invalidation triggered. High8="+DoubleToString(high8,_Digits)+
       " Low8="+DoubleToString(low8,_Digits)+
       " Bid="+DoubleToString(bid,_Digits)+
       " Ask="+DoubleToString(ask,_Digits));
   Log("H1 08:00–09:00 range touched after setup lock – all setups cancelled, trading disabled for rest of NY day.");
  }

//+------------------------------------------------------------------+
//| OB-based M1 entry execution                                      |
//| Entries:                                                         |
//|  - Price retraces into active OB zone (M1)                       |
//|  - RSI (M1) confirms directional alignment                       |
//| Uses existing risk/lot/SL/TP and order execution unchanged.      |
//+------------------------------------------------------------------+
void TryExecuteEntryOnM1()
  {
   if(!gOBSetupActive || gOBDirection==DIR_NONE)
      return;

   // Use current bid/ask for entry price, consistent with trade direction.
   double entryPrice = (gOBDirection==DIR_BUY ?
                        SymbolInfoDouble(gSymbol,SYMBOL_ASK) :
                        SymbolInfoDouble(gSymbol,SYMBOL_BID));
   if(!MathIsValidNumber(entryPrice))
      return;

   // Require price to be inside the defined OB zone.
   if(!(entryPrice>=gOBLow && entryPrice<=gOBHigh))
      return;

   // RSI confirmation on M1 only: directional toward oversold/overbought (inputs).
   double rsiLast = 0.0;
   double rsiPrev = 0.0;
   if(!GetLastTwoRSI_M1(rsiLast,rsiPrev))
      return;

   double oversold   = InpRSIOversold;
   double overbought = InpRSIOverbought;
   bool movingDown   = (rsiLast < rsiPrev);
   bool movingUp     = (rsiLast > rsiPrev);
   bool rsiConfirmed = false;

   if(gOBDirection==DIR_BUY)
     {
      double distNow  = MathAbs(rsiLast - oversold);
      double distPrev = MathAbs(rsiPrev - oversold);
      rsiConfirmed = (movingDown && (rsiLast<=oversold || distNow < distPrev));
     }
   else if(gOBDirection==DIR_SELL)
     {
      double distNow  = MathAbs(rsiLast - overbought);
      double distPrev = MathAbs(rsiPrev - overbought);
      rsiConfirmed = (movingUp && (rsiLast>=overbought || distNow < distPrev));
     }

   VerboseLog("RSI M1 directional check. Dir="+string(gOBDirection==DIR_BUY ? "BUY" : "SELL")+
       " Prev="+DoubleToString(rsiPrev,2)+
       " Last="+DoubleToString(rsiLast,2)+
       " OS="+DoubleToString(oversold,2)+
       " OB="+DoubleToString(overbought,2)+
       " Move="+string(movingDown ? "DOWN" : (movingUp ? "UP" : "FLAT"))+
       " Confirm="+string(rsiConfirmed ? "YES" : "NO"));

   if(!rsiConfirmed)
      return;

   // Use existing structural SL / risk / TP logic unchanged.
   double slPrice = CalculateStructuralSL(gOBDirection,entryPrice);
   if(slPrice<=0.0)
      return;

   if(OpenTrade(gOBDirection,entryPrice,slPrice))
     {
      // After a successful entry, clear current OB setup (one trade per setup).
      gOBSetupActive      = false;
      gOBDirection        = DIR_NONE;
      gOBIsReversal       = false;
      gOBLow              = 0.0;
      gOBHigh             = 0.0;
      gOBSourceBarTime    = 0;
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

   // NY session trading window:
   // Strategy defined for NY session. Here we enforce from 09:15 NY onwards.
   datetime current_server = TimeTradeServer();
   int nyHour,nyMin;
   datetime nyDate;
   if(!GetNYComponents(current_server,nyHour,nyMin,nyDate))
     {
      Log("NY TIME ERROR | Unable to compute NY session time. Skipping tick.");
      return;
     }

  // Ensure we are not before 09:15 NY overall.
  if(!(nyHour>9 || (nyHour==9 && nyMin>=15)))
     return;

   // Enforce at most one trade per NY day/session
   if(gTradeExecutedToday && gTradeNYDate==nyDate)
      return;

   // No trading if already in position (one active trade per symbol)
   if(CountOpenPositions()>0)
      return;

   // Evaluate new M15 breakout / reversal vs fixed 09:00–09:15 anchor.
   int  direction;
   bool isReversal;
   DetectSetupOnClosedBar(direction,isReversal);

   // Enforce H1 invalidation rule (hard stop) once a setup exists.
   CheckH1InvalidationRule();

   if(gAllTradingDisabled)
      return;

   // If we have an active OB setup, monitor M1 for OB + RSI confirmation and execute at market.
   TryExecuteEntryOnM1();
  }

//+------------------------------------------------------------------+
