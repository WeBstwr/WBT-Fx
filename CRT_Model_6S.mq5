//+------------------------------------------------------------------+
//|                                                CRT_Model.mq5 |
//|                           9 AM CR Model – XAUUSD (HFM | MT5)     |
//|                         Session-based NY Liquidity Breakout EA   |
//+------------------------------------------------------------------+
#property copyright "User"
#property link      "https://"
#property version   "1.00"
#property strict

//--- input parameters
input bool   EnableTelegram          = true;
input string TelegramBotToken        = "8642823608:AAFoKeg-LXN-IWIA3rQbkF2vEN8mXSBiZkY";
input string TelegramChatID          = "1891725161";
input string TelegramSignalChannelID = "-1003879295186";
input ulong   InpMagicNumber          = 900915;     // Magic number
input bool    InpEnableSession1       = true;      // Enable Session 1 (3:15 AM NY)
input bool    InpEnableSession2       = true;      // Enable Session 2 (6:15 AM NY)
input bool    InpEnableSession3       = true;       // Enable Session 3 (9:15 AM NY)
input bool    InpEnableSession4       = true;       // Enable Session 4 (12:15 PM NY)
input bool    InpEnableSession5       = true;       // Enable Session 5 (3:15 PM NY)
input bool    InpEnableSession6       = true;       // Enable Session 6 (6:15 PM NY)
input double  InpRiskPercent          = 2.0;        // Risk per trade (% of balance)
input int     InpMaxConcurrentTrades  = 2;          // Max total open trades across all sessions
input int     InpMaxStartupDelayMinutes = 5;        // Session auto-cancelled if EA (re)started more than N minutes after its range-hour began
input int     InpSetupDetectWindowCandles = 4;      // Closed M15 candles after trade start in which a setup may lock
input int     InpOBEntryWindowCandles     = 8;      // Closed M15 candles after the setup candle in which entry is allowed
input bool    InpEnableH1Invalidation     = false;  // Cancel setup if price touches session H1 high/low after setup lock
input bool    InpDisableTradingAfterSL    = true;   // Disable all trades after SL hit (default: true)
input bool    InpVerboseLogging       = true;       // Verbose logging to Experts log
input bool    InpDrawOnChart          = true;       // Draw session levels/zones/trades on chart
input int     InpChartKeepDays        = 3;          // Delete drawings older than N NY days
input color   InpColorH1Range         = clrDodgerBlue;
input color   InpColorMicroRange      = clrOrange;
input color   InpColorOB              = clrMediumPurple;
input color   InpColorSL              = clrRed;
input color   InpColorTP              = clrLimeGreen;
// Note: Time handling is now UTC-based and deterministic. These inputs are kept for backward compatibility
// but are NOT used in time logic. All time conversions use ServerTimeToUTC() -> UTCToNYTime() flow.
input bool    InpAutoServerToNYOffset     = true;   // [DEPRECATED - UTC-based time handling used instead]
input int     InpServerToNYOffsetHours    = 7;      // [DEPRECATED - UTC-based time handling used instead]
input int     InpRSIPeriod           = 14;          // RSI period
input ENUM_APPLIED_PRICE InpRSIPrice = PRICE_CLOSE;// RSI applied price
input int     InpRSIOverbought       = 70;          // RSI SELL confirmation level (>=)
input int     InpRSIOversold         = 30;          // RSI BUY confirmation level (<=)
//--- news filter inputs
input bool    EnableNewsFilter       = true;        // Enable high-impact USD news filter
input string  NewsCurrencyFilter     = "USD";       // Currency code to filter
input int     NewsImpactLevel        = 3;           // 1=Low,2=Medium,3=High
input int     NewsBufferMinutes      = 15;          // Symmetric buffer around session window
input int     NewsCacheMinutes       = 30;          // Refresh downloaded calendar every N minutes
input int     NewsRetryMinutes       = 3;           // Retry failed calendar downloads every N minutes
input bool    NewsFailSafeOnError    = true;        // Skip session if calendar cannot be loaded
input int     NewsFeedUtcOffsetHours = 0;           // Feed timestamp offset vs UTC (ForexFactory XML normally 0)

//--- constants
enum TradeDirection
  {
   DIR_NONE = 0,
   DIR_BUY  = 1,
   DIR_SELL = -1
  };

int SessionWindowMinutes()
  {
   return((InpSetupDetectWindowCandles + InpOBEntryWindowCandles) * 15);
  }

//--- session lifecycle (telegram notifications)
enum SessionLifecycleState
  {
   SESSION_IDLE,
   SESSION_STARTED,
   H1_LOCKED,
   MICRO_LOCKED,
   BREAKOUT_DETECTED,
   SETUP_LOCKED,
   TRADE_EXECUTED,
   SESSION_EXPIRED,
   SESSION_SKIPPED,
   SESSION_COMPLETED,
   SESSION_CANCELLED
  };

//--- session configuration
struct SessionConfig
  {
   int rangeHour;
   int microHour;
   int microMinute;
   int tradeStartHour;
   int tradeStartMinute;
  };

const SessionConfig gSessionConfigs[6] =
  {
   {2, 3, 0, 3, 15},
   {5, 6, 0, 6, 15},
   {8, 9, 0, 9, 15},
   {11, 12, 0, 12, 15},
   {14, 15, 0, 15, 15},
   {17, 18, 0, 18, 15}
  };

//--- per-session state (all previously single-instance variables)
struct SessionState
  {
   // H1/M15 range data
   bool      initialized;
   datetime  nyDate;          // NY calendar date of the session (00:00 NY)
   double    open8;           // H1 range open (session-specific)
   double    high8;           // H1 range high (session-specific)
   double    low8;            // H1 range low (session-specific)
   double    close8;          // H1 range close (session-specific)
   double    high9_15;        // Micro-range high (session-specific)
   double    low9_15;         // Micro-range low (session-specific)
   bool      hasMicroRange;   // true when micro-range is set

   // H1 bias / observation state
   int      h1Bias;                // Fixed H1 bias for the session (DIR_BUY / DIR_SELL / DIR_NONE)
   bool     noBreakoutToday;       // Terminal flag when both first two M15s stayed inside H1
   int      m15ObservationState;   // 0=none,1=firstInsideObserved,3=breakoutLocked,99=no-breakout terminal

   // session control
   bool     sessionActive;         // NY session trading flag for the day
   bool     reversalsAllowed;      // disabled after SL
   bool     allTradingDisabled;    // optional full disable after SL (per session)
   datetime lastProcessedBarTime;
   datetime lastSLLogNYDate;       // prevents repeated SL logs per NY date
   bool     slDetectedThisSession; // indicates SL found this NY session
   SessionLifecycleState lifecycleState;
   int      lastTradeDirection;
   string   dailySummaryText;
   datetime dailySummaryNYDate;

   // trade / SL tracking
   double   lastTradeStopLossPrice;
   bool     lastTradeWasSL;
   bool     tradeExecutedToday;    // one trade per NY day/session
   datetime tradeNYDate;           // NY date of day when trade executed
   ulong    tradeOrderTicket;      // last trade order ticket for this session
   ulong    tradePositionId;       // position identifier for this session trade

   // anchor / OB-based execution state (spec 2026-02 update)
   bool     microRangeInitialized;  // true once micro-range anchor is recorded
   datetime microRangeBarTime;      // NY time of micro-range bar open

   bool     obSetupActive;          // true when a breakout/reversal OB has been defined
   int      obDirection;
   bool     obIsReversal;
   double   obLow;
   double   obHigh;
   datetime obSourceBarTime;        // M15 bar that produced the OB

   bool     setupDefinedToday;      // at least one breakout/reversal detected for the NY day
   bool     h1InvalidatedToday;     // H1 range touched after setup (hard stop)
   bool     setupLocked;            // lock after first valid M15 setup for the NY day
   int      lockedDirection;
   bool     lockedIsReversal;
   datetime setupLockedBarTime;

   // Chart-only metadata; never used by trading decisions.
   datetime chartSwingBarTime;
   double   chartSwingPrice;
   int      chartSwingDirection;

   // logging throttle
   datetime lastLoggedNYDate;

   // news filter state
   bool     newsBlocked;
   bool     newsChecked;
   bool     newsSkipLogged;
   datetime newsBlockEventTimeNY;
   string   newsBlockEventName;
  };

SessionState gSessions[6];
const int SESSION_COUNT = 6;

//--- symbol / digits helpers
string   gSymbol;
int      gDigits;
double   gPoint;
// Note: Offset variables below are for logging/debugging only.
// All time logic uses UTC as single source of truth via ServerTimeToUTC() -> UTCToNYTime()
double   gServerUtcOffsetHours = 0.0;   // Server - UTC (logging only)
double   gNyUtcOffsetHours     = -4.0;  // NY - UTC (logging only, DST-aware)
int      gServerToNyOffsetHrs  = 7;     // Server - NY (logging only, UTC-based calc)
bool     gWasTerminalConnected = true;
datetime gLastDailySummaryNYDate = 0;
datetime gEAInitServerTime = 0;
bool     gRecoveryDone = false;
const string FOREX_FACTORY_NEWS_URL = "https://nfs.faireconomy.media/ff_calendar_thisweek.xml";
const string FOREX_FACTORY_ALLOWED_HOST = "https://nfs.faireconomy.media";

struct FFNewsEvent
  {
   datetime timeUTC;
   datetime timeNY;
   string   currency;
   int      impactLevel;
   string   impactLabel;
   string   eventName;
  };

FFNewsEvent gCachedNewsEvents[];
datetime    gNewsCacheLoadedServerTime  = 0;
datetime    gNewsLastAttemptServerTime  = 0;
bool        gNewsCacheValid             = false;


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
//| Helper: Session tag for logging                                  |
//+------------------------------------------------------------------+
string SessionTag(int sessionIndex)
  {
   return("S"+IntegerToString(sessionIndex+1));
  }

//+------------------------------------------------------------------+
//| Chart drawing helpers (best-effort visual layer only)            |
//+------------------------------------------------------------------+
string ChartDateTag(datetime nyDate)
  {
   MqlDateTime stamp;
   TimeToStruct(nyDate,stamp);
   return(StringFormat("%04d%02d%02d",stamp.year,stamp.mon,stamp.day));
  }

string ChartObjectName(int sessionIndex,string type)
  {
   return("CRT6S_"+SessionTag(sessionIndex)+"_"+
          ChartDateTag(gSessions[sessionIndex].nyDate)+"_"+type);
  }

bool DrawRect(string name,datetime time1,double price1,datetime time2,double price2,color clr,bool filled=false)
  {
   if(!InpDrawOnChart)
      return(false);
   if(ObjectFind(0,name)<0 && !ObjectCreate(0,name,OBJ_RECTANGLE,0,time1,price1,time2,price2))
      return(false);
   ObjectMove(0,name,0,time1,price1);
   ObjectMove(0,name,1,time2,price2);
   ObjectSetInteger(0,name,OBJPROP_COLOR,(long)(filled ? ColorToARGB(clr,80) : clr));
   ObjectSetInteger(0,name,OBJPROP_STYLE,STYLE_SOLID);
   ObjectSetInteger(0,name,OBJPROP_WIDTH,1);
   ObjectSetInteger(0,name,OBJPROP_FILL,filled);
   ObjectSetInteger(0,name,OBJPROP_BACK,true);
   return(true);
  }

bool DrawLine(string name,datetime time1,double price1,datetime time2,double price2,color clr,ENUM_LINE_STYLE style=STYLE_SOLID,int width=1,bool rayRight=false)
  {
   if(!InpDrawOnChart)
      return(false);
   if(ObjectFind(0,name)<0 && !ObjectCreate(0,name,OBJ_TREND,0,time1,price1,time2,price2))
      return(false);
   ObjectMove(0,name,0,time1,price1);
   ObjectMove(0,name,1,time2,price2);
   ObjectSetInteger(0,name,OBJPROP_COLOR,clr);
   ObjectSetInteger(0,name,OBJPROP_STYLE,style);
   ObjectSetInteger(0,name,OBJPROP_WIDTH,width);
   ObjectSetInteger(0,name,OBJPROP_RAY_RIGHT,rayRight);
   return(true);
  }

bool DrawLabel(string name,datetime time,double price,string label,color clr)
  {
   if(!InpDrawOnChart)
      return(false);
   if(ObjectFind(0,name)<0 && !ObjectCreate(0,name,OBJ_TEXT,0,time,price))
      return(false);
   ObjectMove(0,name,0,time,price);
   ObjectSetString(0,name,OBJPROP_TEXT,label);
   ObjectSetInteger(0,name,OBJPROP_COLOR,clr);
   ObjectSetInteger(0,name,OBJPROP_FONTSIZE,8);
   ObjectSetInteger(0,name,OBJPROP_ANCHOR,ANCHOR_LEFT_UPPER);
   return(true);
  }

bool DrawArrow(string name,datetime time,double price,bool up,color clr)
  {
   if(!InpDrawOnChart)
      return(false);
   if(ObjectFind(0,name)<0 && !ObjectCreate(0,name,OBJ_ARROW,0,time,price))
      return(false);
   ObjectMove(0,name,0,time,price);
   ObjectSetInteger(0,name,OBJPROP_ARROWCODE,(up ? 233 : 234));
   ObjectSetInteger(0,name,OBJPROP_COLOR,clr);
   ObjectSetInteger(0,name,OBJPROP_WIDTH,1);
   return(true);
  }

void DrawH1Range(int sessionIndex,datetime h1BarTime)
  {
   if(!InpDrawOnChart)
      return;
   int secondsToEnd = (gSessionConfigs[sessionIndex].tradeStartHour-
                       gSessionConfigs[sessionIndex].rangeHour+2)*3600+
                      gSessionConfigs[sessionIndex].tradeStartMinute*60;
   datetime endTime = h1BarTime+secondsToEnd;
   DrawRect(ChartObjectName(sessionIndex,"H1"),h1BarTime,gSessions[sessionIndex].high8,
            endTime,gSessions[sessionIndex].low8,InpColorH1Range,false);
   DrawLabel(ChartObjectName(sessionIndex,"H1_LABEL"),h1BarTime,gSessions[sessionIndex].high8,
             SessionTag(sessionIndex)+" H1",InpColorH1Range);
   ChartRedraw();
  }

void DrawMicroRange(int sessionIndex)
  {
   if(!InpDrawOnChart || gSessions[sessionIndex].microRangeBarTime==0)
      return;
   datetime startTime = gSessions[sessionIndex].microRangeBarTime;
   datetime endTime   = startTime+15*60;
   DrawRect(ChartObjectName(sessionIndex,"MICRO"),startTime,gSessions[sessionIndex].high9_15,
            endTime,gSessions[sessionIndex].low9_15,InpColorMicroRange,false);
   DrawLine(ChartObjectName(sessionIndex,"MICRO_HIGH"),startTime,gSessions[sessionIndex].high9_15,
            endTime,gSessions[sessionIndex].high9_15,InpColorMicroRange,STYLE_DOT,1,true);
   DrawLine(ChartObjectName(sessionIndex,"MICRO_LOW"),startTime,gSessions[sessionIndex].low9_15,
            endTime,gSessions[sessionIndex].low9_15,InpColorMicroRange,STYLE_DOT,1,true);
   ChartRedraw();
  }

void DrawBreakout(int sessionIndex,string detail)
  {
   if(!InpDrawOnChart || gSessions[sessionIndex].lastProcessedBarTime==0)
      return;
   datetime barTime = gSessions[sessionIndex].lastProcessedBarTime;
   int shift = iBarShift(gSymbol,PERIOD_M15,barTime,true);
   if(shift<0)
      return;
   bool isBuy = (StringFind(detail,"BUY")>=0);
   bool reversal = (StringFind(detail,"Reversal")>=0);
   double high = iHigh(gSymbol,PERIOD_M15,shift);
   double low  = iLow(gSymbol,PERIOD_M15,shift);
   if(high<=0.0 || low<=0.0)
      return;
   string kind = (reversal ? "Reversal " : "Breakout ")+(isBuy ? "BUY" : "SELL");
   double markerPrice = (isBuy ? low-5*gPoint : high+5*gPoint);
   string type = "SIGNAL_"+(isBuy ? "BUY" : "SELL");
   color markerColor = (isBuy ? InpColorTP : InpColorSL);
   DrawArrow(ChartObjectName(sessionIndex,type),barTime,markerPrice,isBuy,markerColor);
   DrawLabel(ChartObjectName(sessionIndex,type+"_LABEL"),barTime,markerPrice,kind,markerColor);
   ChartRedraw();
  }

void DrawOrderBlock(int sessionIndex,datetime endTime)
  {
   if(!InpDrawOnChart || gSessions[sessionIndex].obSourceBarTime==0)
      return;
   DrawRect(ChartObjectName(sessionIndex,"OB"),gSessions[sessionIndex].obSourceBarTime,
            gSessions[sessionIndex].obHigh,endTime,gSessions[sessionIndex].obLow,InpColorOB,true);
   DrawLabel(ChartObjectName(sessionIndex,"OB_LABEL"),gSessions[sessionIndex].obSourceBarTime,
             gSessions[sessionIndex].obHigh,SessionTag(sessionIndex)+" OB "+
             DirectionLabel(gSessions[sessionIndex].obDirection),InpColorOB);
   ChartRedraw();
  }

void DrawTradeVisuals(int sessionIndex,int direction,datetime entryTime,double entryPrice,double slPrice,double tpPrice)
  {
   if(!InpDrawOnChart)
      return;
   datetime lineEnd = entryTime+2*3600;
   bool isBuy = (direction==DIR_BUY);
   color entryColor = (isBuy ? InpColorTP : InpColorSL);
   DrawArrow(ChartObjectName(sessionIndex,"ENTRY"),entryTime,entryPrice,isBuy,entryColor);
   DrawLabel(ChartObjectName(sessionIndex,"ENTRY_LABEL"),entryTime,entryPrice,
             SessionTag(sessionIndex)+" "+DirectionLabel(direction)+" entry",entryColor);
   DrawLine(ChartObjectName(sessionIndex,"SL"),entryTime,slPrice,lineEnd,slPrice,InpColorSL,STYLE_SOLID,1,true);
   DrawLine(ChartObjectName(sessionIndex,"TP"),entryTime,tpPrice,lineEnd,tpPrice,InpColorTP,STYLE_SOLID,1,true);
   DrawLabel(ChartObjectName(sessionIndex,"SL_LABEL"),lineEnd,slPrice,"SL "+DoubleToString(slPrice,gDigits),InpColorSL);
   DrawLabel(ChartObjectName(sessionIndex,"TP_LABEL"),lineEnd,tpPrice,"TP "+DoubleToString(tpPrice,gDigits),InpColorTP);
   if(gSessions[sessionIndex].chartSwingBarTime>0)
     {
      bool swingIsLow = (gSessions[sessionIndex].chartSwingDirection==DIR_BUY);
      DrawArrow(ChartObjectName(sessionIndex,"SWING"),gSessions[sessionIndex].chartSwingBarTime,
                gSessions[sessionIndex].chartSwingPrice,!swingIsLow,InpColorSL);
     }
   ChartRedraw();
  }

void DrawTradeResult(int sessionIndex,datetime closeTime,double closePrice,bool tpHit)
  {
   if(!InpDrawOnChart || closeTime==0)
      return;
   string slName = ChartObjectName(sessionIndex,"SL");
   string tpName = ChartObjectName(sessionIndex,"TP");
   if(ObjectFind(0,slName)>=0)
     {
      ObjectMove(0,slName,1,closeTime,ObjectGetDouble(0,slName,OBJPROP_PRICE,1));
      ObjectSetInteger(0,slName,OBJPROP_RAY_RIGHT,false);
     }
   if(ObjectFind(0,tpName)>=0)
     {
      ObjectMove(0,tpName,1,closeTime,ObjectGetDouble(0,tpName,OBJPROP_PRICE,1));
      ObjectSetInteger(0,tpName,OBJPROP_RAY_RIGHT,false);
     }
   string slLabel = ChartObjectName(sessionIndex,"SL_LABEL");
   string tpLabel = ChartObjectName(sessionIndex,"TP_LABEL");
   if(ObjectFind(0,slLabel)>=0)
      ObjectMove(0,slLabel,0,closeTime,ObjectGetDouble(0,slLabel,OBJPROP_PRICE,0));
   if(ObjectFind(0,tpLabel)>=0)
      ObjectMove(0,tpLabel,0,closeTime,ObjectGetDouble(0,tpLabel,OBJPROP_PRICE,0));
   DrawLabel(ChartObjectName(sessionIndex,"RESULT"),closeTime,closePrice,
             (tpHit ? "TP hit" : "SL hit"),(tpHit ? InpColorTP : InpColorSL));
   ChartRedraw();
  }

string ShortChartReason(string reason)
  {
   string clean = StripReasonPrefix(reason);
   if(StringFind(clean,"News")>=0 || StringFind(clean,"news")>=0)
      return("News skip");
   if(StringFind(clean,"H1 range touched")>=0)
      return("H1 touched");
   if(StringFind(clean,"No retrace")>=0)
      return("OB expired");
   if(StringFind(clean,"No setup")>=0)
      return("No setup");
   if(StringFind(clean,"started more")>=0)
      return("Late start");
   return(clean);
  }

void DrawTerminalStateLabel(int sessionIndex,string reason)
  {
   if(!InpDrawOnChart)
      return;
   double price = SymbolInfoDouble(gSymbol,SYMBOL_BID);
   if(!MathIsValidNumber(price) || price<=0.0)
      return;
   DrawLabel(ChartObjectName(sessionIndex,"STATUS"),TimeTradeServer(),price,
             SessionTag(sessionIndex)+" "+ShortChartReason(reason),InpColorSL);
   ChartRedraw();
  }

void DeleteOldChartObjects(datetime nyDate)
  {
   if(!InpDrawOnChart)
      return;
   datetime cutoff = nyDate-MathMax(0,InpChartKeepDays)*86400;
   MqlDateTime cutoffStamp;
   TimeToStruct(cutoff,cutoffStamp);
   int cutoffTag = cutoffStamp.year*10000+cutoffStamp.mon*100+cutoffStamp.day;
   for(int i=ObjectsTotal(0,-1,-1)-1;i>=0;i--)
     {
      string name = ObjectName(0,i,-1,-1);
      if(StringFind(name,"CRT6S_")!=0 || StringLen(name)<17)
         continue;
      int dateTag = (int)StringToInteger(StringSubstr(name,9,8));
      if(dateTag>0 && dateTag<cutoffTag)
         ObjectDelete(0,name);
     }
   ChartRedraw();
  }

void DeleteAllChartObjects()
  {
   for(int i=ObjectsTotal(0,-1,-1)-1;i>=0;i--)
     {
      string name = ObjectName(0,i,-1,-1);
      if(StringFind(name,"CRT6S_")==0)
         ObjectDelete(0,name);
     }
   ChartRedraw();
  }

//+------------------------------------------------------------------+
//| Essential logging (always visible)                                |
//+------------------------------------------------------------------+
void Log(string msg)
  {
   Print("9AM_CR | "+FormatNYTime()+" | ",msg);
  }

void Log(int sessionIndex,string msg)
  {
   Print("9AM_CR | "+SessionTag(sessionIndex)+" | "+FormatNYTime()+" | ",msg);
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

void VerboseLog(int sessionIndex,string msg)
  {
   if(!InpVerboseLogging)
      return;
   Print("9AM_CR | "+SessionTag(sessionIndex)+" | [DEBUG] "+FormatNYTime()+" | ",msg);
  }

//+------------------------------------------------------------------+
//| Helper: direction label                                          |
//+------------------------------------------------------------------+
string DirectionLabel(int direction)
  {
   if(direction==DIR_BUY)  return("BUY");
   if(direction==DIR_SELL) return("SELL");
   return("NONE");
  }

//+------------------------------------------------------------------+
//| Helper: format NY date string                                    |
//+------------------------------------------------------------------+
string FormatNYDateString(datetime ny_date)
  {
   if(ny_date==0)
      return("0000.00.00");
   return(TimeToString(ny_date,TIME_DATE));
  }

//+------------------------------------------------------------------+
//| Helper: session header tag                                       |
//+------------------------------------------------------------------+
string SessionHeader(int sessionIndex)
  {
   string dateStr = FormatNYDateString(gSessions[sessionIndex].nyDate);
   return("[CRT_Model | "+SessionTag(sessionIndex)+" | "+dateStr+"]");
  }

//+------------------------------------------------------------------+
//| Helper: max-wait label (messaging only)                          |
//+------------------------------------------------------------------+
string BuildMaxWaitInfo(datetime setupBarTime)
  {
   datetime ny_time;
   if(!ConvertServerTimeToNY(setupBarTime,ny_time))
      return("Max Wait: Until NY time unavailable");
   datetime ny_expire = ny_time + ((InpOBEntryWindowCandles+1)*15*60);
   MqlDateTime s;
   TimeToStruct(ny_expire,s);
   return("Max Wait: Until "+StringFormat("%02d:%02d NY",s.hour,s.min));
  }

//+------------------------------------------------------------------+
//| Helper: strip "Reason: " prefix                                 |
//+------------------------------------------------------------------+
string StripReasonPrefix(string text)
  {
   if(StringFind(text,"Reason: ")==0)
      return(StringSubstr(text,8));
   return(text);
  }

//+------------------------------------------------------------------+
//| Helper: build daily summary text                                 |
//+------------------------------------------------------------------+
string BuildDailySummaryText(SessionLifecycleState state,string extraInfo)
  {
   if(state==SESSION_CANCELLED)
      return("Cancelled ("+StripReasonPrefix(extraInfo)+")");
   if(state==SESSION_SKIPPED)
      return("Skipped ("+StripReasonPrefix(extraInfo)+")");
   if(state==SESSION_EXPIRED)
      return("Expired ("+StripReasonPrefix(extraInfo)+")");
   if(state==SESSION_COMPLETED)
     {
      string line1 = extraInfo;
      string line2 = "";
      int pos = StringFind(extraInfo,"\n");
      if(pos>=0)
        {
         line1 = StringSubstr(extraInfo,0,pos);
         line2 = StringSubstr(extraInfo,pos+1);
        }
      if(line2!="")
         return(line1+" ("+line2+")");
      return(line1);
     }
   return("");
  }

//+------------------------------------------------------------------+
//| Helper: URL encode (UTF-8)                                       |
//+------------------------------------------------------------------+
string UrlEncode(const string text)
  {
   uchar bytes[];
   StringToCharArray(text,bytes,0,WHOLE_ARRAY,CP_UTF8);

   string out="";
   int len = ArraySize(bytes);
   for(int i=0;i<len;i++)
     {
      int c = bytes[i];
      if(c==0)
         break;

      bool isAlphaNum =
         ((c>='a' && c<='z') ||
          (c>='A' && c<='Z') ||
          (c>='0' && c<='9'));

      if(isAlphaNum || c=='-' || c=='_' || c=='.' || c=='~')
        {
         out += StringFormat("%c",c);
        }
      else if(c==' ')
        {
         out += "%20";
        }
      else
        {
         out += StringFormat("%%%02X",c);
        }
     }
   return(out);
  }

//+------------------------------------------------------------------+
//| Telegram: send message (safe, state-based)                       |
//+------------------------------------------------------------------+
bool SendTelegramRequest(string chat_id,string message)
  {
   if(!EnableTelegram)
      return(false);
   if(StringLen(TelegramBotToken)==0 || StringLen(chat_id)==0)
      return(false);
   if(MQLInfoInteger(MQL_TESTER)==1)
      return(false);

string url  = "https://api.telegram.org/bot"+TelegramBotToken+"/sendMessage";
string post = "chat_id="+chat_id+"&text="+UrlEncode(message);

uchar data[];
StringToCharArray(post,data,0,WHOLE_ARRAY,CP_UTF8);
int dataSize = ArraySize(data);
if(dataSize>0 && data[dataSize-1]==0)
   ArrayResize(data,dataSize-1);

uchar  result[];
string result_headers;
string headers = "Content-Type: application/x-www-form-urlencoded\r\n";

ResetLastError();
int res = WebRequest("POST",url,headers,5000,data,result,result_headers);
   if(res==-1)
     {
      Print("Telegram WebRequest failed. Error="+IntegerToString(GetLastError()));
      return(false);
     }
   if(res!=200)
     {
      Print("Telegram WebRequest HTTP code="+IntegerToString(res));
      return(false);
     }
   return(true);
  }

void SendTelegram(string chat_id,string message)
  {
   SendTelegramRequest(chat_id,message);
  }

bool SendTelegramMessage(string message)
  {
   return(SendTelegramRequest(TelegramChatID,message));
  }

void SendDebugLog(string message)
  {
   SendTelegram(TelegramChatID,message);
  }

void SendSignal(string message)
  {
   SendTelegram(TelegramChatID,message);
   if(StringLen(TelegramSignalChannelID)>0 && TelegramSignalChannelID!=TelegramChatID)
      SendTelegram(TelegramSignalChannelID,message);
  }

//+------------------------------------------------------------------+
//| Build formatted session message                                  |
//+------------------------------------------------------------------+
string BuildSessionMessage(int sessionIndex,SessionLifecycleState newState,string extraInfo)
  {
   string msg="";

   switch(newState)
     {
      case SESSION_STARTED:
        {
         string timeLabel = StringFormat("%02d:%02d NY",
                            gSessionConfigs[sessionIndex].microHour,
                            gSessionConfigs[sessionIndex].microMinute);
         msg = "Session "+IntegerToString(sessionIndex+1)+" Started\nSymbol: "+gSymbol+"\nTime: "+timeLabel;
         if(extraInfo!="")
            msg += "\n"+extraInfo;
         break;
        }
      case H1_LOCKED:
        {
         double range = MathAbs(gSessions[sessionIndex].high8 - gSessions[sessionIndex].low8);
         msg = "H1 Range Locked\nHigh: "+DoubleToString(gSessions[sessionIndex].high8,_Digits)+
               "\nLow: "+DoubleToString(gSessions[sessionIndex].low8,_Digits)+
               "\nRange: "+DoubleToString(range,_Digits);
         if(extraInfo!="")
            msg += "\n"+extraInfo;
         break;
        }
      case MICRO_LOCKED:
        {
         double range = MathAbs(gSessions[sessionIndex].high9_15 - gSessions[sessionIndex].low9_15);
         msg = "Micro Range Locked\nHigh: "+DoubleToString(gSessions[sessionIndex].high9_15,_Digits)+
               "\nLow: "+DoubleToString(gSessions[sessionIndex].low9_15,_Digits)+
               "\nRange: "+DoubleToString(range,_Digits);
         if(extraInfo!="")
            msg += "\n"+extraInfo;
         break;
        }
      case BREAKOUT_DETECTED:
        {
         msg = "Breakout Detected";
         if(extraInfo!="")
            msg += "\n"+extraInfo;
         msg += "\nAwaiting Retrace Entry";
         break;
        }
      case SETUP_LOCKED:
        {
         msg = "Setup Locked";
         if(extraInfo!="")
            msg += "\n"+extraInfo;
         break;
        }
      case TRADE_EXECUTED:
        {
         string dirLabel = DirectionLabel(gSessions[sessionIndex].lastTradeDirection);
         msg = dirLabel+" Executed";
         if(extraInfo!="")
            msg += "\n"+extraInfo;
         break;
        }
      case SESSION_COMPLETED:
        {
         msg = extraInfo;
         break;
        }
      case SESSION_EXPIRED:
        {
         msg = "Setup Expired";
         if(extraInfo!="")
            msg += "\n"+extraInfo;
         break;
        }
      case SESSION_SKIPPED:
        {
         msg = "Session Skipped";
         if(extraInfo!="")
            msg += "\n"+extraInfo;
         break;
        }
      case SESSION_CANCELLED:
        {
         msg = "Session Cancelled";
         if(extraInfo!="")
            msg += "\n"+extraInfo;
         break;
        }
      default:
        break;
     }

   if(msg!="")
      msg = SessionHeader(sessionIndex)+"\n"+msg;
   return(msg);
  }

//+------------------------------------------------------------------+
//| Update session state + send telegram once per transition         |
//+------------------------------------------------------------------+
void UpdateSessionState(int sessionIndex,SessionLifecycleState newState,string extraInfo="")
  {
   if(sessionIndex<0 || sessionIndex>=SESSION_COUNT)
      return;
   if(gSessions[sessionIndex].lifecycleState==newState)
      return;

   gSessions[sessionIndex].lifecycleState = newState;
   if(newState==MICRO_LOCKED)
      DrawMicroRange(sessionIndex);
   else if(newState==BREAKOUT_DETECTED)
      DrawBreakout(sessionIndex,extraInfo);
   else if(newState==SESSION_CANCELLED || newState==SESSION_SKIPPED || newState==SESSION_EXPIRED)
      DrawTerminalStateLabel(sessionIndex,extraInfo);
   if(newState==SESSION_COMPLETED || newState==SESSION_CANCELLED ||
      newState==SESSION_SKIPPED || newState==SESSION_EXPIRED)
     {
      string summary = BuildDailySummaryText(newState,extraInfo);
      if(summary!="")
        {
         gSessions[sessionIndex].dailySummaryText  = summary;
         gSessions[sessionIndex].dailySummaryNYDate = gSessions[sessionIndex].nyDate;
        }
     }
   bool isSignal = (newState==SETUP_LOCKED ||
                    newState==TRADE_EXECUTED ||
                    newState==SESSION_COMPLETED ||
                    newState==SESSION_EXPIRED ||
                    newState==SESSION_SKIPPED ||
                    newState==SESSION_CANCELLED);

   if(isSignal)
     {
      string msg = BuildSessionMessage(sessionIndex,newState,extraInfo);
      if(msg!="")
         SendSignal(msg);
     }
  }

//+------------------------------------------------------------------+
//| Daily summary (sent once per NY day rollover)                    |
//+------------------------------------------------------------------+
void MaybeSendDailySummary(datetime currentNyDate)
  {
   if(gLastDailySummaryNYDate==0)
     {
      gLastDailySummaryNYDate = currentNyDate;
      return;
     }
   if(currentNyDate==gLastDailySummaryNYDate)
      return;

   datetime summaryDate = gLastDailySummaryNYDate;
   string dateStr = FormatNYDateString(summaryDate);
   string msg = "[CRT_Model | DAILY | "+dateStr+"]\nDaily Summary";

   for(int s=0; s<SESSION_COUNT; s++)
     {
      string line = "No Final State";
      if(gSessions[s].dailySummaryNYDate==summaryDate && gSessions[s].dailySummaryText!="")
         line = gSessions[s].dailySummaryText;
      msg += "\nS"+IntegerToString(s+1)+": "+line;
     }

   SendDebugLog(msg);
   gLastDailySummaryNYDate = currentNyDate;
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
//| Convert NY time to UTC (DST-aware, iterative)                    |
//+------------------------------------------------------------------+
bool NYToUTCTime(datetime ny_time,datetime &utc_time)
  {
   double offset = -5.0;
   for(int i=0;i<2;i++)
     {
      utc_time = ny_time - (int)MathRound(offset*3600.0);
      double newOffset = ComputeNyUtcOffset(utc_time);
      if(MathAbs(newOffset - offset) < 0.1)
         break;
      offset = newOffset;
     }
   return(true);
  }

//+------------------------------------------------------------------+
//| News XML helpers                                                  |
//+------------------------------------------------------------------+
string TrimText(string value)
  {
   StringTrimLeft(value);
   StringTrimRight(value);
   return(value);
  }

string NormalizeCurrencyCode(string value)
  {
   value = TrimText(value);
   StringToUpper(value);
   return(value);
  }

string DecodeXmlText(string value)
  {
   value = TrimText(value);

   if(StringFind(value,"<![CDATA[")==0)
     {
      int cdataEnd = StringFind(value,"]]>");
      if(cdataEnd>=9)
         value = StringSubstr(value,9,cdataEnd-9);
     }

   StringReplace(value,"&amp;","&");
   StringReplace(value,"&lt;","<");
   StringReplace(value,"&gt;",">");
   StringReplace(value,"&quot;","\"");
   StringReplace(value,"&apos;","'");
   return(TrimText(value));
  }

bool ExtractXmlTagValue(const string xmlBlock,const string tag,string &value)
  {
   value = "";

   string openTag = "<"+tag+">";
   string closeTag = "</"+tag+">";
   int openPos = StringFind(xmlBlock,openTag);
   if(openPos<0)
     {
      string selfCloseA = "<"+tag+"/>";
      string selfCloseB = "<"+tag+" />";
      if(StringFind(xmlBlock,selfCloseA)>=0 || StringFind(xmlBlock,selfCloseB)>=0)
         return(true);
      return(false);
     }

   int valueStart = openPos + StringLen(openTag);
   int closePos = StringFind(xmlBlock,closeTag,valueStart);
   if(closePos<valueStart)
      return(false);

   value = StringSubstr(xmlBlock,valueStart,closePos-valueStart);
   value = DecodeXmlText(value);
   return(true);
  }

int NewsImpactTextToLevel(string impactText)
  {
   string v = TrimText(impactText);
   StringToLower(v);
   if(StringFind(v,"high")>=0)
      return(3);
   if(StringFind(v,"medium")>=0 || StringFind(v,"moderate")>=0)
      return(2);
   if(StringFind(v,"low")>=0)
      return(1);
   return(0);
  }

string NewsImpactLevelToText(int impactLevel)
  {
   if(impactLevel>=3) return("High");
   if(impactLevel==2) return("Medium");
   if(impactLevel==1) return("Low");
   return("None");
  }

bool ParseNewsDateMMDDYYYY(const string dateText,int &year,int &month,int &day)
  {
   year = 0;
   month = 0;
   day = 0;

   string parts[];
   int n = StringSplit(TrimText(dateText),StringGetCharacter("-",0),parts);
   if(n!=3)
      return(false);

   month = (int)StringToInteger(TrimText(parts[0]));
   day   = (int)StringToInteger(TrimText(parts[1]));
   year  = (int)StringToInteger(TrimText(parts[2]));

   if(year<1970 || month<1 || month>12 || day<1 || day>31)
      return(false);
   return(true);
  }

bool ParseNewsTime12h(const string timeText,int &hour24,int &minute)
  {
   hour24 = -1;
   minute = -1;

   string v = TrimText(timeText);
   StringToLower(v);
   if(v=="")
      return(false);
   if(StringFind(v,"all day")>=0 || StringFind(v,"tentative")>=0)
      return(false);

   StringReplace(v," ","");

   bool isAM = (StringFind(v,"am")>=0);
   bool isPM = (StringFind(v,"pm")>=0);
   if(!isAM && !isPM)
      return(false);

   StringReplace(v,"am","");
   StringReplace(v,"pm","");

   int hour12 = 0;
   int colon = StringFind(v,":");
   if(colon<0)
     {
      hour12 = (int)StringToInteger(v);
      minute = 0;
     }
   else
     {
      hour12 = (int)StringToInteger(StringSubstr(v,0,colon));
      minute = (int)StringToInteger(StringSubstr(v,colon+1));
     }

   if(hour12<1 || hour12>12 || minute<0 || minute>59)
      return(false);

   hour24 = hour12 % 12;
   if(isPM)
      hour24 += 12;
   return(true);
  }

bool IsLeapYear(int year)
  {
   if((year%4)==0 && (year%100)!=0)
      return(true);
   if((year%400)==0)
      return(true);
   return(false);
  }

int DaysInMonth(int year,int month)
  {
   switch(month)
     {
      case 1:  return(31);
      case 2:  return(IsLeapYear(year) ? 29 : 28);
      case 3:  return(31);
      case 4:  return(30);
      case 5:  return(31);
      case 6:  return(30);
      case 7:  return(31);
      case 8:  return(31);
      case 9:  return(30);
      case 10: return(31);
      case 11: return(30);
      case 12: return(31);
      default: return(30);
     }
  }

datetime BuildUtcDateTime(int year,int month,int day,int hour,int minute)
  {
   long days = 0;
   for(int y=1970; y<year; y++)
      days += (IsLeapYear(y) ? 366 : 365);
   for(int m=1; m<month; m++)
      days += DaysInMonth(year,m);
   days += (day-1);

   long seconds = days*86400 + (long)hour*3600 + (long)minute*60;
   return((datetime)seconds);
  }

bool LoadForexFactoryXmlFromCommonFile(string &xmlContent)
  {
   xmlContent = "";

   int handle = FileOpen("ff_calendar_thisweek.xml",FILE_READ|FILE_BIN|FILE_COMMON);
   if(handle==INVALID_HANDLE)
      return(false);

   int sz = (int)FileSize(handle);
   if(sz<=0)
     {
      FileClose(handle);
      return(false);
     }

   uchar data[];
   ArrayResize(data,sz);
   uint read = FileReadArray(handle,data,0,sz);
   FileClose(handle);
   if(read<=0)
      return(false);

   xmlContent = CharArrayToString(data,0,(int)read,CP_ACP);
   return(StringLen(xmlContent)>0);
  }

bool DownloadForexFactoryXml(string &xmlContent)
  {
   xmlContent = "";

   uchar requestBody[];
   uchar responseBody[];
   string responseHeaders;

   ResetLastError();
   int code = WebRequest("GET",FOREX_FACTORY_NEWS_URL,"",10000,requestBody,responseBody,responseHeaders);
   if(code==-1)
     {
      int err = GetLastError();
      if(MQLInfoInteger(MQL_TESTER)==1 && LoadForexFactoryXmlFromCommonFile(xmlContent))
        {
         VerboseLog("News filter: loaded ForexFactory XML from Common\\Files\\ff_calendar_thisweek.xml (tester fallback).");
         return(true);
        }
      Log("NEWS FILTER ERROR | WebRequest failed. Error="+IntegerToString(err)+
          " | Allow URL: "+FOREX_FACTORY_ALLOWED_HOST+
          " | Tester fallback file: Common\\Files\\ff_calendar_thisweek.xml");
      return(false);
     }

   if(code!=200)
     {
      Log("NEWS FILTER ERROR | HTTP code="+IntegerToString(code)+" from ForexFactory feed.");
      return(false);
     }

   if(ArraySize(responseBody)<=0)
     {
      Log("NEWS FILTER ERROR | Empty ForexFactory XML response.");
      return(false);
     }

   xmlContent = CharArrayToString(responseBody,0,ArraySize(responseBody),CP_ACP);
   if(StringLen(xmlContent)==0)
     {
      Log("NEWS FILTER ERROR | Unable to decode ForexFactory XML response.");
      return(false);
     }

   return(true);
  }

bool ParseForexFactoryEventsFromXml(const string xmlContent,FFNewsEvent &events[])
  {
   ArrayResize(events,0);

   int cursor = 0;
   int parsed = 0;
   while(true)
     {
      int eventStart = StringFind(xmlContent,"<event>",cursor);
      if(eventStart<0)
         break;
      int eventEnd = StringFind(xmlContent,"</event>",eventStart);
      if(eventEnd<0)
         break;

      string eventNode = StringSubstr(xmlContent,eventStart,eventEnd-eventStart+8);
      cursor = eventEnd + 8;

      string title,country,dateValue,timeValue,impactValue;
      if(!ExtractXmlTagValue(eventNode,"country",country))
         continue;
      if(!ExtractXmlTagValue(eventNode,"date",dateValue))
         continue;
      if(!ExtractXmlTagValue(eventNode,"time",timeValue))
         continue;
      if(!ExtractXmlTagValue(eventNode,"impact",impactValue))
         continue;
      ExtractXmlTagValue(eventNode,"title",title);

      int year,month,day,hour24,minute;
      if(!ParseNewsDateMMDDYYYY(dateValue,year,month,day))
         continue;
      if(!ParseNewsTime12h(timeValue,hour24,minute))
         continue;
      if(day>DaysInMonth(year,month))
         continue;

      datetime eventUTC = BuildUtcDateTime(year,month,day,hour24,minute) -
                          (int)MathRound((double)NewsFeedUtcOffsetHours*3600.0);
      datetime eventNY = 0;
      if(!UTCToNYTime(eventUTC,eventNY))
         continue;

      int newSize = ArraySize(events)+1;
      ArrayResize(events,newSize);

      events[newSize-1].timeUTC      = eventUTC;
      events[newSize-1].timeNY       = eventNY;
      events[newSize-1].currency     = NormalizeCurrencyCode(country);
      events[newSize-1].impactLevel  = NewsImpactTextToLevel(impactValue);
      events[newSize-1].impactLabel  = NewsImpactLevelToText(events[newSize-1].impactLevel);
      events[newSize-1].eventName    = title;
      parsed++;
     }

   VerboseLog("News filter: parsed "+IntegerToString(parsed)+" ForexFactory events.");
   return(parsed>0);
  }

bool EnsureForexFactoryEventsLoaded()
  {
   datetime now = TimeTradeServer();
   int cacheSeconds = (int)MathMax(1,NewsCacheMinutes) * 60;
   if(gNewsCacheValid && gNewsCacheLoadedServerTime>0 &&
      (now-gNewsCacheLoadedServerTime) < cacheSeconds)
      return(true);

   int retrySeconds = (int)MathMax(1,NewsRetryMinutes) * 60;
   if(gNewsLastAttemptServerTime>0 &&
      (now-gNewsLastAttemptServerTime) < retrySeconds)
      return(gNewsCacheValid);

   gNewsLastAttemptServerTime = now;

   string xmlContent;
   if(!DownloadForexFactoryXml(xmlContent))
     {
      if(gNewsCacheValid)
         VerboseLog("News filter: refresh failed; using last cached ForexFactory calendar.");
      return(gNewsCacheValid);
     }

   FFNewsEvent parsedEvents[];
   if(!ParseForexFactoryEventsFromXml(xmlContent,parsedEvents))
     {
      Log("NEWS FILTER ERROR | ForexFactory XML parsed zero usable events.");
      return(gNewsCacheValid);
     }

   int total = ArraySize(parsedEvents);
   ArrayResize(gCachedNewsEvents,total);
   for(int i=0; i<total; i++)
      gCachedNewsEvents[i] = parsedEvents[i];

   gNewsCacheLoadedServerTime = now;
   gNewsCacheValid = true;
   VerboseLog("News filter: calendar cache refreshed. Events="+IntegerToString(total));
   return(true);
  }

bool LoadForexFactoryEvents(FFNewsEvent &events[])
  {
   ArrayResize(events,0);
   if(!EnsureForexFactoryEventsLoaded())
      return(false);

   int total = ArraySize(gCachedNewsEvents);
   ArrayResize(events,total);
   for(int i=0; i<total; i++)
      events[i] = gCachedNewsEvents[i];

   return(total>0);
  }

//+------------------------------------------------------------------+
//| News filter: evaluate calendar events for this session           |
//+------------------------------------------------------------------+
void UpdateNewsFilterForSession(int sessionIndex,datetime nyDate)
  {
   gSessions[sessionIndex].newsChecked          = false;
   gSessions[sessionIndex].newsBlocked          = false;
   gSessions[sessionIndex].newsSkipLogged       = false;
   gSessions[sessionIndex].newsBlockEventTimeNY = 0;
   gSessions[sessionIndex].newsBlockEventName   = "";

   if(!EnableNewsFilter)
      return;

   int bufferMinutes = (int)MathMax(0,NewsBufferMinutes);
   int minImpact = (int)MathMax(1,MathMin(3,NewsImpactLevel));
   string currencyFilter = NormalizeCurrencyCode(NewsCurrencyFilter);
   if(currencyFilter=="")
      currencyFilter = "USD";

   datetime sessionStartNY = nyDate + gSessionConfigs[sessionIndex].rangeHour*3600;
   datetime sessionEndNY   = nyDate +
                             gSessionConfigs[sessionIndex].tradeStartHour*3600 +
                             gSessionConfigs[sessionIndex].tradeStartMinute*60 +
                             SessionWindowMinutes()*60;
   datetime windowStartNY  = sessionStartNY - bufferMinutes*60;
   datetime windowEndNY    = sessionEndNY + bufferMinutes*60;

   VerboseLog(sessionIndex,"News filter window NY "+
       TimeToString(windowStartNY,TIME_DATE|TIME_MINUTES)+" -> "+
       TimeToString(windowEndNY,TIME_DATE|TIME_MINUTES)+
       " | Currency="+currencyFilter+
       " | MinImpact="+NewsImpactLevelToText(minImpact));

   FFNewsEvent events[];
   if(!LoadForexFactoryEvents(events))
     {
      datetime nowNY = 0;
      ConvertServerTimeToNY(TimeTradeServer(),nowNY);
      datetime failSafeDeadlineNY = nyDate +
                                    gSessionConfigs[sessionIndex].tradeStartHour*3600 +
                                    gSessionConfigs[sessionIndex].tradeStartMinute*60;

      if(NewsFailSafeOnError && nowNY>=failSafeDeadlineNY)
        {
         gSessions[sessionIndex].newsChecked          = true;
         gSessions[sessionIndex].newsBlocked          = true;
         gSessions[sessionIndex].newsBlockEventTimeNY = 0;
         gSessions[sessionIndex].newsBlockEventName   = "Calendar unavailable";

         string reason = "Reason: News calendar unavailable";
         Log(sessionIndex,"Session skipped by news filter | "+reason);
         UpdateSessionState(sessionIndex,SESSION_SKIPPED,reason);
        }
      else
        {
         VerboseLog(sessionIndex,"News filter: ForexFactory XML unavailable. Will retry before trading.");
        }
      return;
     }

   gSessions[sessionIndex].newsChecked = true;

   datetime earliestEventNY = 0;
   string earliestEventName = "";
   string earliestImpact = "";

   int total = ArraySize(events);
   for(int i=0; i<total; i++)
     {
      if(events[i].currency!=currencyFilter)
         continue;
      if(events[i].impactLevel<minImpact)
         continue;
      if(events[i].timeNY<windowStartNY || events[i].timeNY>windowEndNY)
         continue;

      Log(sessionIndex,"News detected | News time="+TimeToString(events[i].timeNY,TIME_DATE|TIME_MINUTES)+
          " NY | Currency="+events[i].currency+
          " | Impact="+events[i].impactLabel+
          (events[i].eventName!="" ? " | Event="+events[i].eventName : ""));

      if(earliestEventNY==0 || events[i].timeNY<earliestEventNY)
        {
         earliestEventNY = events[i].timeNY;
         earliestEventName = events[i].eventName;
         earliestImpact = events[i].impactLabel;
        }
     }

   if(earliestEventNY!=0)
     {
      gSessions[sessionIndex].newsBlocked          = true;
      gSessions[sessionIndex].newsBlockEventTimeNY = earliestEventNY;
      gSessions[sessionIndex].newsBlockEventName   = earliestEventName;

      string impactLabel = earliestImpact;
      if(impactLabel=="")
         impactLabel = NewsImpactLevelToText(minImpact);

      string telegramMsg = impactLabel+" Impact "+currencyFilter+
                           " News detected at "+TimeToString(earliestEventNY,TIME_MINUTES)+
                           " NY";
      if(earliestEventName!="")
         telegramMsg += " ("+earliestEventName+")";
      telegramMsg += " -> Session "+SessionTag(sessionIndex)+" skipped";

      Log(sessionIndex,"Session skipped by news filter | "+telegramMsg);

      string reason = "Reason: "+impactLabel+" Impact "+currencyFilter+
                      " News at "+TimeToString(earliestEventNY,TIME_DATE|TIME_MINUTES);
      if(earliestEventName!="")
         reason += " | "+earliestEventName;
      UpdateSessionState(sessionIndex,SESSION_SKIPPED,reason);
     }
   else
     {
      VerboseLog(sessionIndex,"News filter: no blocking news found for this session.");
     }
  }

//+------------------------------------------------------------------+
//| Initialize / reset session state for new NY day                  |
//+------------------------------------------------------------------+
void ResetSessionState(int sessionIndex,datetime nyDate)
  {
   // If rolling to a new NY day, emit "expired" for prior locked setup without a trade.
   if(gSessions[sessionIndex].nyDate!=0 && gSessions[sessionIndex].nyDate!=nyDate)
     {
      bool tradeDone = (gSessions[sessionIndex].tradeExecutedToday &&
                        gSessions[sessionIndex].tradeNYDate==gSessions[sessionIndex].nyDate);
      bool isTerminal = (gSessions[sessionIndex].lifecycleState==SESSION_COMPLETED ||
                         gSessions[sessionIndex].lifecycleState==SESSION_CANCELLED ||
                         gSessions[sessionIndex].lifecycleState==SESSION_SKIPPED);
      if(gSessions[sessionIndex].setupLocked && !tradeDone &&
         !gSessions[sessionIndex].h1InvalidatedToday &&
         !gSessions[sessionIndex].newsBlocked &&
         !isTerminal)
        {
         DrawOrderBlock(sessionIndex,TimeTradeServer());
         UpdateSessionState(sessionIndex,SESSION_EXPIRED,"Reason: No retrace within allowed candles");
        }
     }

   gSessions[sessionIndex].initialized   = false;
   gSessions[sessionIndex].hasMicroRange = false;
   gSessions[sessionIndex].nyDate        = nyDate;
   gSessions[sessionIndex].open8         = 0.0;
   gSessions[sessionIndex].high8         = 0.0;
   gSessions[sessionIndex].low8          = 0.0;
   gSessions[sessionIndex].close8        = 0.0;
   gSessions[sessionIndex].high9_15      = 0.0;
   gSessions[sessionIndex].low9_15       = 0.0;

   gSessions[sessionIndex].sessionActive           = true;
   gSessions[sessionIndex].reversalsAllowed        = true;
   gSessions[sessionIndex].allTradingDisabled      = false;
   gSessions[sessionIndex].lastTradeWasSL          = false;
   gSessions[sessionIndex].lastTradeStopLossPrice  = 0.0;
   gSessions[sessionIndex].lastSLLogNYDate         = 0;
   gSessions[sessionIndex].slDetectedThisSession   = false;
   gSessions[sessionIndex].lifecycleState          = SESSION_IDLE;
   gSessions[sessionIndex].lastTradeDirection      = DIR_NONE;
   gSessions[sessionIndex].dailySummaryText        = "";
   gSessions[sessionIndex].dailySummaryNYDate      = nyDate;
   gSessions[sessionIndex].tradeExecutedToday      = false;
   gSessions[sessionIndex].tradeNYDate             = nyDate;
   gSessions[sessionIndex].tradePositionId         = 0;
   gSessions[sessionIndex].h1Bias                  = DIR_NONE;
   gSessions[sessionIndex].noBreakoutToday         = false;
   gSessions[sessionIndex].m15ObservationState     = 0;
   gSessions[sessionIndex].lastProcessedBarTime    = 0;

   // reset OB/anchor execution state for the new NY session
   gSessions[sessionIndex].microRangeInitialized   = false;
   gSessions[sessionIndex].microRangeBarTime       = 0;

   gSessions[sessionIndex].obSetupActive           = false;
   gSessions[sessionIndex].obDirection             = DIR_NONE;
   gSessions[sessionIndex].obIsReversal            = false;
   gSessions[sessionIndex].obLow                   = 0.0;
   gSessions[sessionIndex].obHigh                  = 0.0;
   gSessions[sessionIndex].obSourceBarTime         = 0;

   gSessions[sessionIndex].setupDefinedToday       = false;
   gSessions[sessionIndex].h1InvalidatedToday      = false;
   gSessions[sessionIndex].setupLocked             = false;
   gSessions[sessionIndex].lockedDirection         = DIR_NONE;
   gSessions[sessionIndex].lockedIsReversal        = false;
   gSessions[sessionIndex].setupLockedBarTime      = 0;
   gSessions[sessionIndex].chartSwingBarTime       = 0;
   gSessions[sessionIndex].chartSwingPrice         = 0.0;
   gSessions[sessionIndex].chartSwingDirection     = DIR_NONE;
   gSessions[sessionIndex].newsBlocked             = false;
   gSessions[sessionIndex].newsChecked             = false;
   gSessions[sessionIndex].newsSkipLogged          = false;
   gSessions[sessionIndex].newsBlockEventTimeNY    = 0;
   gSessions[sessionIndex].newsBlockEventName      = "";

   if(sessionIndex==0)
      DeleteOldChartObjects(nyDate);

   // Throttle session-start logging: only once per NY date.
   if(gSessions[sessionIndex].lastLoggedNYDate!=nyDate)
     {
      VerboseLog(sessionIndex,"New NY session started. NY date = "+(string)nyDate);
      gSessions[sessionIndex].lastLoggedNYDate = nyDate;
      UpdateSessionState(sessionIndex,SESSION_STARTED,"");
     }

   datetime initNY;
   if(ConvertServerTimeToNY(gEAInitServerTime,initNY))
     {
      MqlDateTime initStruct;
      TimeToStruct(initNY,initStruct);
      initStruct.hour = 0;
      initStruct.min  = 0;
      initStruct.sec  = 0;
      datetime initNYDate = StructToTime(initStruct);
      datetime maxAllowedStartNY = nyDate +
                                   gSessionConfigs[sessionIndex].rangeHour*3600 +
                                   InpMaxStartupDelayMinutes*60;

      if(initNYDate==nyDate && initNY>maxAllowedStartNY)
        {
         gSessions[sessionIndex].allTradingDisabled = true;
         UpdateSessionState(sessionIndex,SESSION_CANCELLED,
            "Reason: EA started more than "+IntegerToString(InpMaxStartupDelayMinutes)+
            " minutes after session range hour; data may be incomplete");
        }
     }
  }

//+------------------------------------------------------------------+
//| Update NY session ranges (H1 + micro) for all sessions           |
//| M15 breakout is evaluated relative to each session's H1 range.   |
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

   MaybeSendDailySummary(nyDate);

   for(int s=0; s<SESSION_COUNT; s++)
     {

      // Detect new NY day per session
      if(gSessions[s].nyDate!=nyDate)
         ResetSessionState(s,nyDate);

      // H1 range: closed H1 candle that opens at session rangeHour (covers rangeHour–rangeHour+1).
      if(!gSessions[s].initialized && (nyHour*60+nyMin) >= (gSessionConfigs[s].rangeHour+1)*60)
        {
         for(int i=1;i<=30 && !gSessions[s].initialized;i++)
           {
            datetime t;
            double o,h,l,c;
            if(!GetCandle(gSymbol,PERIOD_H1,i,t,o,h,l,c))
               break;
            int hNY,mNY;
            datetime dNY;
            if(!GetNYComponents(t,hNY,mNY,dNY))
               continue;
            if(hNY==gSessionConfigs[s].rangeHour && dNY==nyDate)
              {
               gSessions[s].open8  = o;
               gSessions[s].high8  = h;
               gSessions[s].low8   = l;
               gSessions[s].close8 = c;
               gSessions[s].initialized = true;
               // H1 candle is bias-neutral; only range is used for context / invalidation.
               gSessions[s].h1Bias = DIR_NONE;

               int rangeEndHour = (gSessionConfigs[s].rangeHour+1)%24;
               string h1Label = StringFormat("%02d:00-%02d:00",gSessionConfigs[s].rangeHour,rangeEndHour);
               VerboseLog(s,"Recorded "+h1Label+" NY H1 OHLC (bias-neutral). O="+DoubleToString(gSessions[s].open8,_Digits)+
                   " H="+DoubleToString(gSessions[s].high8,_Digits)+
                   " L="+DoubleToString(gSessions[s].low8,_Digits)+
                   " C="+DoubleToString(gSessions[s].close8,_Digits));
               UpdateSessionState(s,H1_LOCKED,"");
               DrawH1Range(s,t);
              }
           }
        }

      // Micro-range: first M15 candle that opens at session microHour:microMinute for this day.
      if(!gSessions[s].hasMicroRange && (nyHour*60+nyMin) >= (gSessionConfigs[s].microHour*60+gSessionConfigs[s].microMinute+15))
        {
         for(int i=1;i<=120 && !gSessions[s].hasMicroRange;i++)
           {
            datetime t;
            double o,h,l,c;
            if(!GetCandle(gSymbol,PERIOD_M15,i,t,o,h,l,c))
               break;

            int hNY,mNY;
            datetime dNY;
            if(!GetNYComponents(t,hNY,mNY,dNY))
               continue;

            if(hNY==gSessionConfigs[s].microHour && mNY==gSessionConfigs[s].microMinute && dNY==nyDate)
              {
               gSessions[s].high9_15   = h;
               gSessions[s].low9_15    = l;
               gSessions[s].hasMicroRange = true;

               gSessions[s].microRangeInitialized   = true;
               gSessions[s].microRangeBarTime       = t;

               int microEndHour = gSessionConfigs[s].microHour;
               int microEndMin  = gSessionConfigs[s].microMinute + 15;
               if(microEndMin>=60)
                 {
                  microEndMin -= 60;
                  microEndHour = (microEndHour+1)%24;
                 }
               string microLabel = StringFormat("%02d:%02d-%02d:%02d",gSessionConfigs[s].microHour,gSessionConfigs[s].microMinute,microEndHour,microEndMin);
               VerboseLog(s,"Recorded "+microLabel+" NY M15 micro-range. High="+DoubleToString(gSessions[s].high9_15,_Digits)+
                   " Low="+DoubleToString(gSessions[s].low9_15,_Digits));
               if(!gSessions[s].newsBlocked)
                  UpdateSessionState(s,MICRO_LOCKED,"");
              }
           }
        }

      // Evaluate news filter once per session (after H1 range is available)
      if(gSessions[s].initialized && EnableNewsFilter && !gSessions[s].newsChecked)
         UpdateNewsFilterForSession(s,nyDate);
     }
  }

//+------------------------------------------------------------------+
//| Check if M15 bar is inside the micro-range                       |
//+------------------------------------------------------------------+
bool IsInsideBar(int sessionIndex,double high,double low)
  {
   if(!gSessions[sessionIndex].initialized || !gSessions[sessionIndex].hasMicroRange)
      return(false);
   // Inside bar = does NOT break the micro-range high/low (neither body nor wick).
   if(high<=gSessions[sessionIndex].high9_15 && low>=gSessions[sessionIndex].low9_15)
      return(true);
   return(false);
  }

//+------------------------------------------------------------------+
//| Define M15 Order Block from recent impulse around a signal bar   |
//| Spec: OB is the ONLY execution zone.                             |
//| For BUY: last bearish M15 before impulse; for SELL: last bullish |
//| M15 before impulse. Fallback: use signal bar itself.             |
//+------------------------------------------------------------------+
bool DefineM15OrderBlock(int sessionIndex,int direction,datetime signalBarTime)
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

   gSessions[sessionIndex].obDirection      = direction;
   gSessions[sessionIndex].obSourceBarTime  = t;

   // OB zone is the full candle range of the OB source.
   gSessions[sessionIndex].obLow  = l;
   gSessions[sessionIndex].obHigh = h;

   gSessions[sessionIndex].obSetupActive     = true;
   DrawOrderBlock(sessionIndex,t+InpOBEntryWindowCandles*15*60);

   VerboseLog(sessionIndex,"Defined M15 OB. Dir="+string(direction==DIR_BUY ? "BUY" : "SELL")+
       " OB["+DoubleToString(gSessions[sessionIndex].obLow,_Digits)+","+DoubleToString(gSessions[sessionIndex].obHigh,_Digits)+"]"+
       " SourceTime="+TimeToString(gSessions[sessionIndex].obSourceBarTime,TIME_DATE|TIME_MINUTES));

   return(true);
  }

//+------------------------------------------------------------------+
//| Detect breakout or reversal on the just closed M15 candle        |
//| Spec update:                                                     |
//|  - Anchor = first micro-range M15 high/low (fixed per day)       |
//|  - From tradeStart onward, each M15 is classified as:            |
//|      * Breakout: BODY completely outside anchor range            |
//|      * Reversal: wick outside, close back inside                 |
//|      * Inside/invalid: ignore and wait for next M15              |
//|  - On breakout/reversal, define an OB from the impulse and       |
//|    arm OB-based M1 execution (entries are NOT on M15).           |
//+------------------------------------------------------------------+
void DetectSetupOnClosedBar(int sessionIndex,int &direction,bool &isReversal)
  {
   direction  = DIR_NONE;
   isReversal = false;


   if(!gSessions[sessionIndex].initialized || !gSessions[sessionIndex].hasMicroRange)
      return;
   if(gSessions[sessionIndex].setupLocked)
      return;

   datetime t;
   double o,h,l,c;
   if(!GetCandle(gSymbol,PERIOD_M15,1,t,o,h,l,c)) // shift=1 = last closed
      return;

   int barNYH, barNYM;
   datetime barNYD;
   if(!GetNYComponents(t,barNYH,barNYM,barNYD))
      return;

   // Only observe M15 candles on the current NY session date from tradeStart onwards.
   if(barNYD!=gSessions[sessionIndex].nyDate)
      return;
   if(barNYH<gSessionConfigs[sessionIndex].tradeStartHour || (barNYH==gSessionConfigs[sessionIndex].tradeStartHour && barNYM<gSessionConfigs[sessionIndex].tradeStartMinute))
      return;

   int barMinutes   = barNYH*60 + barNYM;
   int startMinutes = gSessionConfigs[sessionIndex].tradeStartHour*60 + gSessionConfigs[sessionIndex].tradeStartMinute;
   if(barMinutes >= startMinutes + InpSetupDetectWindowCandles*15)
     {
      UpdateSessionState(sessionIndex,SESSION_EXPIRED,"Reason: No setup within detection window");
      return;
     }

   // Prevent re-processing same closed M15 bar
   if(t==gSessions[sessionIndex].lastProcessedBarTime)
      return;
   gSessions[sessionIndex].lastProcessedBarTime = t;

   double range = h-l;
   if(range<=0.0)
      return;

   double anchorHigh = gSessions[sessionIndex].high9_15;
   double anchorLow  = gSessions[sessionIndex].low9_15;

   // Inside / invalid relative to micro-range: skip and wait for next M15
   if(IsInsideBar(sessionIndex,h,l))
     {
      VerboseLog(sessionIndex,"Inside M15 bar vs micro-range at "+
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
      Log(sessionIndex,"Bullish breakout detected vs micro-range. BodyLow="+DoubleToString(bodyLow,_Digits)+
          " AnchorHigh="+DoubleToString(anchorHigh,_Digits));

      if(!DefineM15OrderBlock(sessionIndex,direction,t))
        {
         Log(sessionIndex,"Failed to define BUY OB from breakout impulse ??? setup discarded.");
         direction  = DIR_NONE;
         isReversal = false;
         return;
        }
      UpdateSessionState(sessionIndex,BREAKOUT_DETECTED,"Direction: BUY");
      gSessions[sessionIndex].obIsReversal       = false;
      gSessions[sessionIndex].setupDefinedToday  = true;
      gSessions[sessionIndex].setupLocked        = true;
      gSessions[sessionIndex].lockedDirection    = direction;
      gSessions[sessionIndex].lockedIsReversal   = isReversal;
      gSessions[sessionIndex].setupLockedBarTime = t;
      string setupInfo = "Direction: BUY\nEntry Zone: "+
                         DoubleToString(gSessions[sessionIndex].obLow,_Digits)+"-"+
                         DoubleToString(gSessions[sessionIndex].obHigh,_Digits)+
                         "\n"+BuildMaxWaitInfo(t);
      UpdateSessionState(sessionIndex,SETUP_LOCKED,setupInfo);
      VerboseLog(sessionIndex,"Setup LOCKED (breakout). Dir=BUY OB=["+
          DoubleToString(gSessions[sessionIndex].obLow,_Digits)+","+DoubleToString(gSessions[sessionIndex].obHigh,_Digits)+"]"+
          " BarTime="+TimeToString(t,TIME_DATE|TIME_MINUTES));
      return;
     }

   if(breakoutDown)
     {
      direction   = DIR_SELL;
      isReversal  = false;
      Log(sessionIndex,"Bearish breakout detected vs micro-range. BodyHigh="+DoubleToString(bodyHigh,_Digits)+
          " AnchorLow="+DoubleToString(anchorLow,_Digits));

      if(!DefineM15OrderBlock(sessionIndex,direction,t))
        {
         Log(sessionIndex,"Failed to define SELL OB from breakout impulse ??? setup discarded.");
         direction  = DIR_NONE;
         isReversal = false;
         return;
        }
      UpdateSessionState(sessionIndex,BREAKOUT_DETECTED,"Direction: SELL");
      gSessions[sessionIndex].obIsReversal       = false;
      gSessions[sessionIndex].setupDefinedToday  = true;
      gSessions[sessionIndex].setupLocked        = true;
      gSessions[sessionIndex].lockedDirection    = direction;
      gSessions[sessionIndex].lockedIsReversal   = isReversal;
      gSessions[sessionIndex].setupLockedBarTime = t;
      string setupInfo = "Direction: SELL\nEntry Zone: "+
                         DoubleToString(gSessions[sessionIndex].obLow,_Digits)+"-"+
                         DoubleToString(gSessions[sessionIndex].obHigh,_Digits)+
                         "\n"+BuildMaxWaitInfo(t);
      UpdateSessionState(sessionIndex,SETUP_LOCKED,setupInfo);
      VerboseLog(sessionIndex,"Setup LOCKED (breakout). Dir=SELL OB=["+
          DoubleToString(gSessions[sessionIndex].obLow,_Digits)+","+DoubleToString(gSessions[sessionIndex].obHigh,_Digits)+"]"+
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
         Log(sessionIndex,"Bearish reversal detected vs micro-range. Wick high="+
             DoubleToString(h,_Digits)+" AnchorHigh="+
             DoubleToString(anchorHigh,_Digits));

         if(!DefineM15OrderBlock(sessionIndex,direction,t))
           {
            Log(sessionIndex,"Failed to define SELL OB from reversal impulse ??? setup discarded.");
            direction  = DIR_NONE;
            isReversal = false;
            return;
           }
         UpdateSessionState(sessionIndex,BREAKOUT_DETECTED,"Direction: SELL\nType: Reversal");
         gSessions[sessionIndex].obIsReversal       = true;
         gSessions[sessionIndex].setupDefinedToday  = true;
         gSessions[sessionIndex].setupLocked        = true;
         gSessions[sessionIndex].lockedDirection    = direction;
         gSessions[sessionIndex].lockedIsReversal   = isReversal;
         gSessions[sessionIndex].setupLockedBarTime = t;
         string setupInfo = "Direction: SELL\nEntry Zone: "+
                            DoubleToString(gSessions[sessionIndex].obLow,_Digits)+"-"+
                            DoubleToString(gSessions[sessionIndex].obHigh,_Digits)+
                            "\n"+BuildMaxWaitInfo(t);
         UpdateSessionState(sessionIndex,SETUP_LOCKED,setupInfo);
         VerboseLog(sessionIndex,"Setup LOCKED (reversal). Dir=SELL OB=["+
             DoubleToString(gSessions[sessionIndex].obLow,_Digits)+","+DoubleToString(gSessions[sessionIndex].obHigh,_Digits)+"]"+
             " BarTime="+TimeToString(t,TIME_DATE|TIME_MINUTES));
         return;
        }
      else if(wickBelow && !wickAbove)
        {
         direction   = DIR_BUY;
         isReversal  = true;
         Log(sessionIndex,"Bullish reversal detected vs micro-range. Wick low="+
             DoubleToString(l,_Digits)+" AnchorLow="+
             DoubleToString(anchorLow,_Digits));

         if(!DefineM15OrderBlock(sessionIndex,direction,t))
           {
            Log(sessionIndex,"Failed to define BUY OB from reversal impulse ??? setup discarded.");
            direction  = DIR_NONE;
            isReversal = false;
            return;
           }
         UpdateSessionState(sessionIndex,BREAKOUT_DETECTED,"Direction: BUY\nType: Reversal");
         gSessions[sessionIndex].obIsReversal       = true;
         gSessions[sessionIndex].setupDefinedToday  = true;
         gSessions[sessionIndex].setupLocked        = true;
         gSessions[sessionIndex].lockedDirection    = direction;
         gSessions[sessionIndex].lockedIsReversal   = isReversal;
         gSessions[sessionIndex].setupLockedBarTime = t;
         string setupInfo = "Direction: BUY\nEntry Zone: "+
                            DoubleToString(gSessions[sessionIndex].obLow,_Digits)+"-"+
                            DoubleToString(gSessions[sessionIndex].obHigh,_Digits)+
                            "\n"+BuildMaxWaitInfo(t);
         UpdateSessionState(sessionIndex,SETUP_LOCKED,setupInfo);
         VerboseLog(sessionIndex,"Setup LOCKED (reversal). Dir=BUY OB=["+
             DoubleToString(gSessions[sessionIndex].obLow,_Digits)+","+DoubleToString(gSessions[sessionIndex].obHigh,_Digits)+"]"+
             " BarTime="+TimeToString(t,TIME_DATE|TIME_MINUTES));
         return;
        }
     }

   // If we reach here, pattern is invalid relative to micro-range ? ignore.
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
double CalculateStructuralSL(int sessionIndex,int direction,double entryPrice)
  {
   double sl=0.0;
   gSessions[sessionIndex].chartSwingBarTime   = 0;
   gSessions[sessionIndex].chartSwingPrice     = 0.0;
   gSessions[sessionIndex].chartSwingDirection = DIR_NONE;

   // 1) Nearest valid M15 structure (swing high/low over recent bars)
   {
   const int lookback = 10;
   double highs[],lows[];
   datetime swingTimes[];
      if(CopyHigh(gSymbol,PERIOD_M15,1,lookback,highs)==lookback &&
         CopyLow (gSymbol,PERIOD_M15,1,lookback,lows) ==lookback)
        {
   if(direction==DIR_BUY)
     {
      int swingIndex = ArrayMinimum(lows,0,lookback);
      double swingLow = lows[swingIndex];
            sl = NormalizeDouble(swingLow-2*gPoint,gDigits);
      if(CopyTime(gSymbol,PERIOD_M15,1,lookback,swingTimes)==lookback)
        {
         gSessions[sessionIndex].chartSwingBarTime   = swingTimes[swingIndex];
         gSessions[sessionIndex].chartSwingPrice     = swingLow;
         gSessions[sessionIndex].chartSwingDirection = DIR_BUY;
        }
     }
         else if(direction==DIR_SELL)
     {
      int swingIndex = ArrayMaximum(highs,0,lookback);
      double swingHigh = highs[swingIndex];
            sl = NormalizeDouble(swingHigh+2*gPoint,gDigits);
      if(CopyTime(gSymbol,PERIOD_M15,1,lookback,swingTimes)==lookback)
        {
         gSessions[sessionIndex].chartSwingBarTime   = swingTimes[swingIndex];
         gSessions[sessionIndex].chartSwingPrice     = swingHigh;
         gSessions[sessionIndex].chartSwingDirection = DIR_SELL;
        }
           }
        }
   }

   // 2) Fallback to 8–9 AM session High/Low if no valid M15 structure
   if(sl<=0.0 && gSessions[sessionIndex].initialized)
     {
      double low8  = gSessions[sessionIndex].low8;
      double high8 = gSessions[sessionIndex].high8;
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

   double minSLDistance = 300.0 * gPoint;
   if(sl>0.0 && direction==DIR_BUY && (entryPrice-sl)<minSLDistance)
      sl = NormalizeDouble(entryPrice-minSLDistance,gDigits);
   else if(sl>0.0 && direction==DIR_SELL && (sl-entryPrice)<minSLDistance)
      sl = NormalizeDouble(entryPrice+minSLDistance,gDigits);

   double maxSLDistance = 1500.0 * gPoint;
   if(sl>0.0 && direction==DIR_BUY && (entryPrice-sl)>maxSLDistance)
      sl = NormalizeDouble(entryPrice-maxSLDistance,gDigits);
   else if(sl>0.0 && direction==DIR_SELL && (sl-entryPrice)>maxSLDistance)
      sl = NormalizeDouble(entryPrice+maxSLDistance,gDigits);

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
//| Check if this session's last position is still open              |
//+------------------------------------------------------------------+
bool IsSessionPositionOpen(int sessionIndex)
  {
   if(gSessions[sessionIndex].tradePositionId==0)
      return(false);

   int total = PositionsTotal();
   for(int i=0;i<total;i++)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket==0) continue;
      if(!PositionSelectByTicket(ticket)) continue;

      string sym   = PositionGetString(POSITION_SYMBOL);
      ulong  magic = (ulong)PositionGetInteger(POSITION_MAGIC);
      if(sym!=gSymbol || magic!=InpMagicNumber)
         continue;

      ulong posId = (ulong)PositionGetInteger(POSITION_IDENTIFIER);
      if(posId==gSessions[sessionIndex].tradePositionId)
         return(true);
     }

   gSessions[sessionIndex].tradePositionId = 0;
   gSessions[sessionIndex].tradeOrderTicket = 0;
   return(false);
  }

//+------------------------------------------------------------------+
//| Check recent history for SL hit on this session                  |
//+------------------------------------------------------------------+
void UpdateSLStateFromHistory(int sessionIndex)
  {
   gSessions[sessionIndex].lastTradeWasSL = false;

   datetime fromTime = gSessions[sessionIndex].nyDate; // from start of NY day
   datetime toTime   = TimeTradeServer();

   HistorySelect(fromTime,toTime);

   if(gSessions[sessionIndex].tradePositionId==0 && gSessions[sessionIndex].tradeOrderTicket>0)
     {
      int dealsRecover = HistoryDealsTotal();
      for(int i=dealsRecover-1;i>=0;i--)
        {
         ulong dealTicket = HistoryDealGetTicket(i);
         if(dealTicket==0) continue;

         string sym  = HistoryDealGetString(dealTicket,DEAL_SYMBOL);
         ulong magic = (ulong)HistoryDealGetInteger(dealTicket,DEAL_MAGIC);
         if(sym!=gSymbol || magic!=InpMagicNumber)
            continue;

         int entry = (int)HistoryDealGetInteger(dealTicket,DEAL_ENTRY);
         long orderId = HistoryDealGetInteger(dealTicket,DEAL_ORDER);
         if(entry==DEAL_ENTRY_IN && (ulong)orderId==gSessions[sessionIndex].tradeOrderTicket)
           {
            long posId = HistoryDealGetInteger(dealTicket,DEAL_POSITION_ID);
            if(posId>0)
              {
               gSessions[sessionIndex].tradePositionId = (ulong)posId;
               break;
              }
           }
        }
     }

   if(gSessions[sessionIndex].tradePositionId==0)
      return;

   bool   closeFound = false;
   bool   closeIsSL  = false;
   bool   closeIsTP  = false;
   double closeProfit = 0.0;
   datetime closeTime = 0;
   double closePrice = 0.0;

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
      long posId  = HistoryDealGetInteger(dealTicket,DEAL_POSITION_ID);

      if(entry==DEAL_ENTRY_OUT && (ulong)posId==gSessions[sessionIndex].tradePositionId)
        {
         if(reason==DEAL_REASON_SL || reason==DEAL_REASON_TP)
           {
            closeFound = true;
            closeIsSL  = (reason==DEAL_REASON_SL);
            closeIsTP  = (reason==DEAL_REASON_TP);
            double profit     = HistoryDealGetDouble(dealTicket,DEAL_PROFIT);
            double swap       = HistoryDealGetDouble(dealTicket,DEAL_SWAP);
            double commission = HistoryDealGetDouble(dealTicket,DEAL_COMMISSION);
            closeProfit = profit + swap + commission;
            closeTime   = (datetime)HistoryDealGetInteger(dealTicket,DEAL_TIME);
            closePrice  = HistoryDealGetDouble(dealTicket,DEAL_PRICE);
            if(closeIsSL)
               gSessions[sessionIndex].lastTradeWasSL = true;
            break;
           }
        }
     }

   if(closeFound)
     {
      double pct = 0.0;
      double bal = AccountInfoDouble(ACCOUNT_BALANCE);
      if(bal>0.0)
         pct = (closeProfit / bal) * 100.0;
      string pctStr = DoubleToString(MathAbs(pct),2)+"%";
      string closeMsg = "";
      if(closeIsTP)
         closeMsg = "TP Hit\nGain: +"+pctStr;
      else if(closeIsSL)
         closeMsg = "SL Hit\nLoss: -"+pctStr;
      if(closeMsg!="")
        {
         bool alreadyCompleted = (gSessions[sessionIndex].lifecycleState==SESSION_COMPLETED);
         UpdateSessionState(sessionIndex,SESSION_COMPLETED,closeMsg);
         if(!alreadyCompleted)
            DrawTradeResult(sessionIndex,closeTime,closePrice,closeIsTP);
        }
     }

   if(gSessions[sessionIndex].lastTradeWasSL)
     {
      gSessions[sessionIndex].reversalsAllowed = false;
      if(InpDisableTradingAfterSL)
         gSessions[sessionIndex].allTradingDisabled = true;

      // Log only once per NY session to avoid spam
      if(!gSessions[sessionIndex].slDetectedThisSession || gSessions[sessionIndex].lastSLLogNYDate!=gSessions[sessionIndex].nyDate)
        {
         if(InpDisableTradingAfterSL)
            Log(sessionIndex,"Stop-loss detected in history for current NY session. All new trades disabled for the rest of session.");
         else
            Log(sessionIndex,"Stop-loss detected in history for current NY session. Reversal trades disabled for the rest of session.");
         gSessions[sessionIndex].lastSLLogNYDate       = gSessions[sessionIndex].nyDate;
         gSessions[sessionIndex].slDetectedThisSession = true;
        }

      // If trading is disabled after SL, exit early to prevent any further action this tick
      if(gSessions[sessionIndex].allTradingDisabled)
         return;
     }
  }

//+------------------------------------------------------------------+
//| Diagnostic logging: full trade decision context (read-only)      |
//+------------------------------------------------------------------+
void LogTradeDecisionDiagnostics(int sessionIndex,int direction,double entryPrice,double slPrice,bool authorized,string reason)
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

   bool nyWindowOpen = (nyHour>gSessionConfigs[sessionIndex].tradeStartHour || (nyHour==gSessionConfigs[sessionIndex].tradeStartHour && nyMinute>=gSessionConfigs[sessionIndex].tradeStartMinute));

   Log(sessionIndex,"[TIME] Server="+TimeToString(server_time,TIME_DATE|TIME_SECONDS)+
       " UTC="+TimeToString(utc_time,TIME_DATE|TIME_SECONDS)+
       " NY="+StringFormat("%02d:%02d",nyHour,nyMinute)+
       " NYDate="+TimeToString(nyDate,TIME_DATE)+
       " Window="+(nyWindowOpen ? "OPEN" : "CLOSED"));

   //--- Direction / session context
   bool firstTradeThisNY = (!gSessions[sessionIndex].tradeExecutedToday || gSessions[sessionIndex].tradeNYDate!=gSessions[sessionIndex].nyDate);
   bool blockedByDailyLimit = (gSessions[sessionIndex].tradeExecutedToday && gSessions[sessionIndex].tradeNYDate==gSessions[sessionIndex].nyDate);

   Log(sessionIndex,"[SESSION] Direction="+dirStr+
       " FirstTradeNY="+(firstTradeThisNY ? "YES" : "NO")+
       " BlockedByDailyLimit="+(blockedByDailyLimit ? "YES" : "NO")+
       " SetupLocked="+(gSessions[sessionIndex].setupLocked ? "YES" : "NO"));

   //--- RSI context (M1 directional snapshot)
   double rsiLast = 0.0;
   double rsiPrev = 0.0;
   bool   hasRSI = GetLastTwoRSI_M1(rsiLast,rsiPrev);
   string rsiInfo = (hasRSI ? (DoubleToString(rsiPrev,2)+"->"+DoubleToString(rsiLast,2)) : "UNAVAILABLE");

   Log(sessionIndex,"[RSI] M1 Prev->Last="+rsiInfo+
       " OS="+DoubleToString(InpRSIOversold,2)+
       " OB="+DoubleToString(InpRSIOverbought,2));

   //--- Final authorization statement (diagnostic only)
   if(authorized)
      Log(sessionIndex,"[DECISION] TRADE AUTHORIZED \xE2\x86\x92 EXECUTING "+dirStr+
          " Entry="+DoubleToString(entryPrice,_Digits)+
          " SL="+DoubleToString(slPrice,_Digits)+
          (StringLen(reason)>0 ? " Note="+reason : ""));
   else
      Log(sessionIndex,"[DECISION] TRADE BLOCKED \xE2\x86\x92 Reason: "+reason+
          " Direction="+dirStr+
          " Entry="+DoubleToString(entryPrice,_Digits)+
          " SL="+DoubleToString(slPrice,_Digits));
  }

//+------------------------------------------------------------------+
//| Send trade with one TP and one SL                                |
//+------------------------------------------------------------------+
bool OpenTrade(int sessionIndex,int direction,double entryPrice,double slPrice)
  {
   if(direction==DIR_NONE)
      return(false);

   double lots = CalculateLotSize(entryPrice,slPrice);
   if(lots<=0.0)
      return(false);

   int    type = (direction==DIR_BUY ? ORDER_TYPE_BUY : ORDER_TYPE_SELL);

   double slDistance = MathAbs(entryPrice - slPrice);
   double tpPrice    = NormalizeDouble(direction==DIR_BUY ?
                        entryPrice + slDistance * 2.0 :
                        entryPrice - slDistance * 2.0, gDigits);

   if(gSessions[sessionIndex].initialized)
     {
      double guide = (direction==DIR_BUY ? gSessions[sessionIndex].high8 : gSessions[sessionIndex].low8);
      VerboseLog(sessionIndex,"TP guidance. Dir="+string(direction==DIR_BUY ? "BUY" : "SELL")+
          " TP="+DoubleToString(tpPrice,_Digits)+
          " H1High="+DoubleToString(gSessions[sessionIndex].high8,_Digits)+
          " H1Low="+DoubleToString(gSessions[sessionIndex].low8,_Digits)+
          " Guide="+DoubleToString(guide,_Digits));
     }

  string dirStr = (direction==DIR_BUY ? "BUY" : "SELL");
   Log(sessionIndex,"Opening "+dirStr+" trade. Planned entry="+DoubleToString(entryPrice,_Digits)+
      " SL="+DoubleToString(slPrice,_Digits)+
      " TP="+DoubleToString(tpPrice,_Digits)+
      " Lots="+DoubleToString(lots,2));

   LogTradeDecisionDiagnostics(sessionIndex,direction,entryPrice,slPrice,true,"");

   MqlTradeRequest req1;
   MqlTradeResult  res1;
   ZeroMemory(req1);
   ZeroMemory(res1);
   req1.action       = TRADE_ACTION_DEAL;
   req1.symbol       = gSymbol;
   req1.volume       = lots;
   req1.type         = (ENUM_ORDER_TYPE)type;
   req1.price        = entryPrice;
   req1.sl           = slPrice;
   req1.tp           = tpPrice;
   req1.deviation    = 10;
   req1.magic        = InpMagicNumber;
   req1.type_filling = ORDER_FILLING_FOK;
   req1.type_time    = ORDER_TIME_GTC;
   req1.comment      = "CRT_S"+IntegerToString(sessionIndex+1);
   bool sent1 = (OrderSend(req1,res1) && res1.retcode==TRADE_RETCODE_DONE);

   if(sent1)
     {
      VerboseLog("Trade order placed. Lots="+DoubleToString(lots,2)+
                 " TP="+DoubleToString(tpPrice,gDigits)+
                 " SL="+DoubleToString(slPrice,gDigits));
     }
   else
     {
      VerboseLog("Trade order failed. Sent="+string(sent1)+
                 " Retcode="+IntegerToString((int)res1.retcode));
      return(false);
     }

   Log(sessionIndex,"OrderSend SUCCESS. Ticket="+IntegerToString((int)res1.order)+
       " Price="+DoubleToString(entryPrice,_Digits)+
       " SL="+DoubleToString(slPrice,_Digits)+
       " TP="+DoubleToString(tpPrice,_Digits));

   DrawOrderBlock(sessionIndex,TimeTradeServer());
   double chartEntryPrice = (res1.price>0.0 ? res1.price : entryPrice);
   DrawTradeVisuals(sessionIndex,direction,TimeTradeServer(),chartEntryPrice,slPrice,tpPrice);

   // Mark that a trade has been executed for this NY session/day
   gSessions[sessionIndex].tradeExecutedToday = true;
   gSessions[sessionIndex].tradeNYDate        = gSessions[sessionIndex].nyDate;
   gSessions[sessionIndex].tradeOrderTicket   = (ulong)res1.order;
   gSessions[sessionIndex].tradePositionId    = 0;
   gSessions[sessionIndex].lastTradeDirection = direction;

   string execInfo = "Entry: "+DoubleToString(entryPrice,_Digits)+
                     "\nSL: "+DoubleToString(slPrice,_Digits)+
                     "\nTP: "+DoubleToString(tpPrice,_Digits)+
                     "\nLot: "+DoubleToString(lots,2);
   UpdateSessionState(sessionIndex,TRADE_EXECUTED,execInfo);

   if(res1.deal>0)
     {
      datetime now = TimeTradeServer();
      HistorySelect(now-86400,now);
      long posId = HistoryDealGetInteger(res1.deal,DEAL_POSITION_ID);
      if(posId>0)
         gSessions[sessionIndex].tradePositionId = (ulong)posId;
     }

   if(gSessions[sessionIndex].tradePositionId==0)
     {
      datetime now = TimeTradeServer();
      int total = PositionsTotal();
      for(int i=0;i<total;i++)
        {
         ulong ticket = PositionGetTicket(i);
         if(ticket==0) continue;
         if(!PositionSelectByTicket(ticket)) continue;

         string sym   = PositionGetString(POSITION_SYMBOL);
         ulong  magic = (ulong)PositionGetInteger(POSITION_MAGIC);
         if(sym!=gSymbol || magic!=InpMagicNumber)
            continue;

         datetime posTime = (datetime)PositionGetInteger(POSITION_TIME);
         if(MathAbs((double)(posTime-now))<=5)
           {
            gSessions[sessionIndex].tradePositionId = (ulong)PositionGetInteger(POSITION_IDENTIFIER);
            break;
           }
        }
     }

   return(true);
  }

//+------------------------------------------------------------------+
//| Manage open trades: move SL to BE when TP1 hit                   |
//+------------------------------------------------------------------+
void ManageOpenTrades()
  {
   return; // TEMP: breakeven disabled for A/B backtest comparison
   double bid = SymbolInfoDouble(gSymbol,SYMBOL_BID);
   double ask = SymbolInfoDouble(gSymbol,SYMBOL_ASK);
   if(!MathIsValidNumber(bid) || !MathIsValidNumber(ask))
      return;

   int total = PositionsTotal();
   for(int i=0;i<total;i++)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket==0) continue;
      if(!PositionSelectByTicket(ticket)) continue;

      string sym   = PositionGetString(POSITION_SYMBOL);
      ulong  magic = (ulong)PositionGetInteger(POSITION_MAGIC);
      if(sym!=gSymbol || magic!=InpMagicNumber)
         continue;

      long   type      = PositionGetInteger(POSITION_TYPE);
      ulong  posTicket = (ulong)PositionGetInteger(POSITION_TICKET);
      double openPrice = PositionGetDouble(POSITION_PRICE_OPEN);
      double currentSL = PositionGetDouble(POSITION_SL);
      double currentTP = PositionGetDouble(POSITION_TP);
      double slDistance = MathAbs(currentTP-openPrice)/2.0;
      if(slDistance<=0.0)
         continue;

      bool moveToBE = false;
      if(type==POSITION_TYPE_BUY)
         moveToBE = (bid>=openPrice+slDistance && currentSL<openPrice);
      else if(type==POSITION_TYPE_SELL)
         moveToBE = (ask<=openPrice-slDistance && currentSL>openPrice);

      if(!moveToBE)
         continue;

      MqlTradeRequest req;
      MqlTradeResult  res;
      ZeroMemory(req);
      ZeroMemory(res);

      req.action   = TRADE_ACTION_SLTP;
      req.symbol   = gSymbol;
      req.position = posTicket;
      req.sl       = NormalizeDouble(openPrice,gDigits);
      req.tp       = currentTP;
      req.magic    = InpMagicNumber;

      if(OrderSend(req,res) && res.retcode==TRADE_RETCODE_DONE)
         VerboseLog("Breakeven SL moved to open price. Ticket="+IntegerToString((int)posTicket)+
             " SL="+DoubleToString(req.sl,_Digits));
     }
  }

//+------------------------------------------------------------------+
//| H1 invalidation rule (hard stop after setup lock)                |
//| If, after a valid setup is locked and before entry, price touches|
//| the session H1 high or low, cancel all setups and disable        |
//| trading for the rest of the NY session.                          |
//+------------------------------------------------------------------+
void CheckH1InvalidationRule(int sessionIndex)
  {
   if(!InpEnableH1Invalidation)
      return;

   if(!gSessions[sessionIndex].initialized)
      return;

   // Only enforce after the first valid setup is locked and before any entry is executed.
   if(!gSessions[sessionIndex].setupLocked || gSessions[sessionIndex].h1InvalidatedToday)
      return;
   if(gSessions[sessionIndex].tradeExecutedToday && gSessions[sessionIndex].tradeNYDate==gSessions[sessionIndex].nyDate)
      return;
   if(!gSessions[sessionIndex].obSetupActive)
      return;

   double high8 = gSessions[sessionIndex].high8;
   double low8  = gSessions[sessionIndex].low8;
   if(high8<=low8)
      return;

   double bid = SymbolInfoDouble(gSymbol,SYMBOL_BID);
   double ask = SymbolInfoDouble(gSymbol,SYMBOL_ASK);
   if(!MathIsValidNumber(bid) || !MathIsValidNumber(ask))
      return;

   bool touched = (bid>=high8 || ask>=high8 || bid<=low8 || ask<=low8);
   if(!touched)
      return;

   gSessions[sessionIndex].h1InvalidatedToday = true;

   // Cancel any active OB setup and disable further trading for the session.
   DrawOrderBlock(sessionIndex,TimeTradeServer());
   gSessions[sessionIndex].obSetupActive      = false;
   gSessions[sessionIndex].obDirection        = DIR_NONE;
   gSessions[sessionIndex].obIsReversal       = false;
   gSessions[sessionIndex].obLow              = 0.0;
   gSessions[sessionIndex].obHigh             = 0.0;
   gSessions[sessionIndex].obSourceBarTime    = 0;

   gSessions[sessionIndex].allTradingDisabled = true;

   UpdateSessionState(sessionIndex,SESSION_CANCELLED,"Reason: H1 range touched after setup lock");

   VerboseLog(sessionIndex,"H1 invalidation triggered. High8="+DoubleToString(high8,_Digits)+
       " Low8="+DoubleToString(low8,_Digits)+
       " Bid="+DoubleToString(bid,_Digits)+
       " Ask="+DoubleToString(ask,_Digits));
   Log(sessionIndex,"H1 range touched after setup lock ??? setup cancelled, trading disabled for rest of NY session.");
  }

//+------------------------------------------------------------------+
//| OB-based M1 entry execution                                      |
//| Entries:                                                         |
//|  - Price retraces into active OB zone (M1)                       |
//|  - RSI (M1) confirms directional alignment                       |
//| Uses existing risk/lot/SL/TP and order execution unchanged.      |
//+------------------------------------------------------------------+
void TryExecuteEntryOnM1(int sessionIndex)
  {
   if(!gSessions[sessionIndex].obSetupActive || gSessions[sessionIndex].obDirection==DIR_NONE)
      return;

   int closedM15SinceSetup = 0;
   for(int shift=1; shift<=InpOBEntryWindowCandles+2; shift++)
     {
      datetime barTime;
      double open,high,low,close;
      if(!GetCandle(gSymbol,PERIOD_M15,shift,barTime,open,high,low,close))
         break;
      if(barTime<=gSessions[sessionIndex].setupLockedBarTime)
         break;
      closedM15SinceSetup++;
      if(closedM15SinceSetup>=InpOBEntryWindowCandles)
        {
         DrawOrderBlock(sessionIndex,TimeTradeServer());
         gSessions[sessionIndex].obSetupActive   = false;
         gSessions[sessionIndex].obDirection     = DIR_NONE;
         gSessions[sessionIndex].obIsReversal    = false;
         gSessions[sessionIndex].obLow           = 0.0;
         gSessions[sessionIndex].obHigh          = 0.0;
         gSessions[sessionIndex].obSourceBarTime = 0;
         VerboseLog(sessionIndex,"OB setup expired after "+IntegerToString(InpOBEntryWindowCandles)+" closed M15 candles from setup candle.");
         UpdateSessionState(sessionIndex,SESSION_EXPIRED,"Reason: No retrace within allowed candles");
         return;
        }
     }

   // Use current bid/ask for entry price, consistent with trade direction.
   double entryPrice = (gSessions[sessionIndex].obDirection==DIR_BUY ?
                        SymbolInfoDouble(gSymbol,SYMBOL_ASK) :
                        SymbolInfoDouble(gSymbol,SYMBOL_BID));
   if(!MathIsValidNumber(entryPrice))
      return;

   // Require price to be inside the defined OB zone.
   if(!(entryPrice>=gSessions[sessionIndex].obLow && entryPrice<=gSessions[sessionIndex].obHigh))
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

   if(gSessions[sessionIndex].obDirection==DIR_BUY)
     {
      rsiConfirmed = (rsiLast<=oversold);
     }
   else if(gSessions[sessionIndex].obDirection==DIR_SELL)
     {
      rsiConfirmed = (rsiLast>=overbought);
     }

   VerboseLog(sessionIndex,"RSI M1 directional check. Dir="+string(gSessions[sessionIndex].obDirection==DIR_BUY ? "BUY" : "SELL")+
       " Prev="+DoubleToString(rsiPrev,2)+
       " Last="+DoubleToString(rsiLast,2)+
       " OS="+DoubleToString(oversold,2)+
       " OB="+DoubleToString(overbought,2)+
       " Move="+string(movingDown ? "DOWN" : (movingUp ? "UP" : "FLAT"))+
       " Confirm="+string(rsiConfirmed ? "YES" : "NO"));

   if(!rsiConfirmed)
      return;

   // Use existing structural SL / risk / TP logic unchanged.
   double slPrice = CalculateStructuralSL(sessionIndex,gSessions[sessionIndex].obDirection,entryPrice);
   if(slPrice<=0.0)
      return;

   int openTrades = CountOpenPositions();
   if(openTrades>=InpMaxConcurrentTrades)
     {
      VerboseLog(sessionIndex,"Max concurrent trade cap reached. OpenTrades="+IntegerToString(openTrades)+
          " Cap="+IntegerToString(InpMaxConcurrentTrades)+". Entry attempt skipped; OB setup remains active.");
      return;
     }

   if(OpenTrade(sessionIndex,gSessions[sessionIndex].obDirection,entryPrice,slPrice))
     {
      // After a successful entry, clear current OB setup (one trade per setup).
      gSessions[sessionIndex].obSetupActive      = false;
      gSessions[sessionIndex].obDirection        = DIR_NONE;
      gSessions[sessionIndex].obIsReversal       = false;
      gSessions[sessionIndex].obLow              = 0.0;
      gSessions[sessionIndex].obHigh             = 0.0;
      gSessions[sessionIndex].obSourceBarTime    = 0;
     }
  }

//+------------------------------------------------------------------+
//| Expert initialization                                             |
//+------------------------------------------------------------------+
void RecoverSessionTradesFromHistory()
  {
   datetime nowServer = TimeTradeServer();
   int      nyH,nyM;
   datetime nyToday;
   if(!GetNYComponents(nowServer,nyH,nyM,nyToday))
      return;
   if(!HistorySelect(nyToday-2*86400,nowServer))
      return;

   int deals = HistoryDealsTotal();
   for(int i=0;i<deals;i++)
     {
      ulong dealTicket = HistoryDealGetTicket(i);
      if(dealTicket==0) continue;
      if(HistoryDealGetString(dealTicket,DEAL_SYMBOL)!=gSymbol) continue;
      if((ulong)HistoryDealGetInteger(dealTicket,DEAL_MAGIC)!=InpMagicNumber) continue;
      if((int)HistoryDealGetInteger(dealTicket,DEAL_ENTRY)!=(int)DEAL_ENTRY_IN) continue;

      string cmt = HistoryDealGetString(dealTicket,DEAL_COMMENT);
      int tagPos = StringFind(cmt,"CRT_S");
      if(tagPos<0) continue;
      int sIdx = (int)StringToInteger(StringSubstr(cmt,tagPos+5,1)) - 1;
      if(sIdx<0 || sIdx>=SESSION_COUNT) continue;

      datetime dealTime = (datetime)HistoryDealGetInteger(dealTicket,DEAL_TIME);
      int      dH,dM;
      datetime dealNYDate;
      if(!GetNYComponents(dealTime,dH,dM,dealNYDate)) continue;
      if(dealNYDate!=gSessions[sIdx].nyDate) continue;

      gSessions[sIdx].tradeExecutedToday = true;
      gSessions[sIdx].tradeNYDate        = dealNYDate;
      gSessions[sIdx].tradeOrderTicket   = (ulong)HistoryDealGetInteger(dealTicket,DEAL_ORDER);
      gSessions[sIdx].tradePositionId    = (ulong)HistoryDealGetInteger(dealTicket,DEAL_POSITION_ID);
      gSessions[sIdx].lastTradeDirection = ((ENUM_DEAL_TYPE)HistoryDealGetInteger(dealTicket,DEAL_TYPE)==DEAL_TYPE_BUY ? DIR_BUY : DIR_SELL);
      gSessions[sIdx].lifecycleState     = TRADE_EXECUTED;
      Log(sIdx,"Recovered trade after restart. PositionId="+IntegerToString((int)gSessions[sIdx].tradePositionId));
     }
  }

int OnInit()
  {
   gSymbol = _Symbol;
   gDigits = (int)SymbolInfoInteger(gSymbol,SYMBOL_DIGITS);
   gPoint  = SymbolInfoDouble(gSymbol,SYMBOL_POINT);

   RefreshOffsets();
   gEAInitServerTime = TimeTradeServer();
   gRecoveryDone = false;
   gWasTerminalConnected = (TerminalInfoInteger(TERMINAL_CONNECTED)==1);
   gLastDailySummaryNYDate = 0;

   for(int s=0; s<SESSION_COUNT; s++)
     {
      ZeroMemory(gSessions[s]);
      gSessions[s].sessionActive    = true;
      gSessions[s].reversalsAllowed = true;
      gSessions[s].lifecycleState   = SESSION_IDLE;
      gSessions[s].lastTradeDirection = DIR_NONE;
     }

   if(EnableNewsFilter)
      Log("NEWS FILTER | Ensure WebRequest URL is allowed: "+FOREX_FACTORY_ALLOWED_HOST);

   VerboseLog("EA initialized for symbol "+gSymbol);
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
//| Expert deinitialization                                           |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(reason!=REASON_CHARTCHANGE && reason!=REASON_PARAMETERS)
      DeleteAllChartObjects();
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

   MqlDateTime serverTimeStruct;
   TimeToStruct(TimeTradeServer(),serverTimeStruct);
   if(serverTimeStruct.day_of_week==6 || serverTimeStruct.day_of_week==0)
      return;

   bool isConnected = (TerminalInfoInteger(TERMINAL_CONNECTED)==1);
   if(EnableTelegram && !gWasTerminalConnected && isConnected)
     {
      datetime ny_now;
      string dateStr = "0000.00.00";
      if(ConvertServerTimeToNY(TimeTradeServer(),ny_now))
         dateStr = TimeToString(ny_now,TIME_DATE);
      string msg = "[CRT_Model | VPS | "+dateStr+"]\nTerminal reconnected";
      SendDebugLog(msg);
     }
   gWasTerminalConnected = isConnected;

   // Update ranges based on server/NY time
   UpdateSessionRanges();

   if(!gRecoveryDone && gSessions[0].nyDate!=0)
     {
      RecoverSessionTradesFromHistory();
      gRecoveryDone = true;
     }

   // Manage open trades (TP1 -> BE)
   ManageOpenTrades();

   datetime current_server = TimeTradeServer();
   int nyHour,nyMin;
   datetime nyDate;
   if(!GetNYComponents(current_server,nyHour,nyMin,nyDate))
     {
      Log("NY TIME ERROR | Unable to compute NY session time. Skipping tick.");
      return;
     }

   for(int s=0; s<SESSION_COUNT; s++)
     {

      // Skip this session entirely if disabled via input flag
      if(s==0 && !InpEnableSession1) continue;
      if(s==1 && !InpEnableSession2) continue;
      if(s==2 && !InpEnableSession3) continue;
      if(s==3 && !InpEnableSession4) continue;
      if(s==4 && !InpEnableSession5) continue;
      if(s==5 && !InpEnableSession6) continue;

      // Check if any SL was hit for this session and enforce safety rules
      UpdateSLStateFromHistory(s);

      if(gSessions[s].allTradingDisabled)
         continue;

      // Enforce session trade start time
      if(!(nyHour>gSessionConfigs[s].tradeStartHour || (nyHour==gSessionConfigs[s].tradeStartHour && nyMin>=gSessionConfigs[s].tradeStartMinute)))
         continue;

      // Enforce at most one trade per NY day/session
      if(gSessions[s].tradeExecutedToday && gSessions[s].tradeNYDate==nyDate)
         continue;

      // No trading if this session already has an open position
      if(IsSessionPositionOpen(s))
         continue;

      // News filter: skip all session processing if blocked
      if(EnableNewsFilter && gSessions[s].newsBlocked)
        {
         if(!gSessions[s].newsSkipLogged)
           {
            string msg = "Session skipped due to "+NormalizeCurrencyCode(NewsCurrencyFilter)+" news";
            if(gSessions[s].newsBlockEventTimeNY>0)
               msg += " at "+TimeToString(gSessions[s].newsBlockEventTimeNY,TIME_DATE|TIME_MINUTES);
            else
               msg += " filter fail-safe";
            if(gSessions[s].newsBlockEventName!="")
               msg += " | "+gSessions[s].newsBlockEventName;
            Log(s,msg);
            gSessions[s].newsSkipLogged = true;
           }
         continue;
        }

      // Evaluate new M15 breakout / reversal vs fixed micro-range anchor.
      int  direction;
      bool isReversal;
      DetectSetupOnClosedBar(s,direction,isReversal);

      // Enforce H1 invalidation rule (hard stop) once a setup exists.
      CheckH1InvalidationRule(s);

      if(gSessions[s].allTradingDisabled)
         continue;

      // If we have an active OB setup, monitor M1 for OB + RSI confirmation and execute at market.
      TryExecuteEntryOnM1(s);
     }
  }

//+------------------------------------------------------------------+
