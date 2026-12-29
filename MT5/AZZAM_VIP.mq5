//+------------------------------------------------------------------+
//| AZZAM_VIP - MT5 XAUUSD execution and management EA                |
//| Real broker orders via CTrade. Compile and verify before live use.|
//+------------------------------------------------------------------+
#property strict
#property version   "3.04"
#property description "AZZAM_VIP Telegram bridge - XAUUSD live execution"

#include <Trade/Trade.mqh>
CTrade trade;

input string BridgeBaseURL       = "https://azzam-vip.onrender.com";
input string BridgeToken         = "";
input long   AllowedLogin        = 28913824;
input string AllowedServer       = "Weltrade-Real";
input string TradeSymbol         = "XAUUSD";
input double FixedLot            = 0.01;
input long   MagicNumber         = 7112026;
input int    PollSeconds         = 1;
input int    RequestTimeoutMs    = 7000;
input int    MaxDeviationPoints  = 30;
input bool   EnableLiveTrading   = false; // Enable only after successful compile and demo verification.
input bool   EnableStagedProfit  = true;

bool g_paused=false;
bool g_busy=false;

int OnInit()
{
   if(StringLen(BridgeToken)<16) { Print("AZZAM_VIP: BridgeToken is missing."); return INIT_PARAMETERS_INCORRECT; }
   if(AccountInfoInteger(ACCOUNT_LOGIN)!=AllowedLogin || AccountInfoString(ACCOUNT_SERVER)!=AllowedServer)
   { Print("AZZAM_VIP: account/server mismatch."); return INIT_FAILED; }
   if(_Symbol!=TradeSymbol || _Period!=PERIOD_M1)
   { Print("AZZAM_VIP: attach EA to XAUUSD M1."); return INIT_FAILED; }

   trade.SetExpertMagicNumber(MagicNumber);
   trade.SetDeviationInPoints(MaxDeviationPoints);
   trade.SetTypeFillingBySymbol(TradeSymbol);
   if(!EventSetTimer(MathMax(1,PollSeconds))) return INIT_FAILED;
   SyncAccountHistory(); // Import all historical closes, including manual trades, on startup.
   Print("AZZAM_VIP v3.05 initialized. Account-wide history sync completed. Live trading input=",EnableLiveTrading);
   return INIT_SUCCEEDED;
}
void OnDeinit(const int reason) { EventKillTimer(); }

string DealReasonCode(const long reason)
{
   if(reason==DEAL_REASON_TP) return "TP";
   if(reason==DEAL_REASON_SL) return "SL";
   return "CLOSE";
}
void ReportClosedDeal(const ulong deal,const bool notify=true)
{
   if(!HistoryDealSelect(deal)) return;
   long entryType=HistoryDealGetInteger(deal,DEAL_ENTRY);
   if(entryType!=DEAL_ENTRY_OUT && entryType!=DEAL_ENTRY_OUT_BY && entryType!=DEAL_ENTRY_INOUT) return;

   ulong positionId=(ulong)HistoryDealGetInteger(deal,DEAL_POSITION_ID);
   if(positionId==0 || !HistorySelectByPosition(positionId)) return;
   double weightedEntry=0,entryVolume=0;
   string side="";
   for(int i=0;i<HistoryDealsTotal();i++)
   {
      ulong item=HistoryDealGetTicket(i);
      if(item==0 || HistoryDealGetInteger(item,DEAL_ENTRY)!=DEAL_ENTRY_IN) continue;
      long dealType=HistoryDealGetInteger(item,DEAL_TYPE);
      if(dealType!=DEAL_TYPE_BUY && dealType!=DEAL_TYPE_SELL) continue;
      double vol=HistoryDealGetDouble(item,DEAL_VOLUME);
      weightedEntry+=HistoryDealGetDouble(item,DEAL_PRICE)*vol;
      entryVolume+=vol;
      side=(dealType==DEAL_TYPE_BUY)?"BUY":"SELL";
   }
   if(entryVolume<=0 || side=="") return;

   double entryPrice=weightedEntry/entryVolume;
   double closePrice=HistoryDealGetDouble(deal,DEAL_PRICE);
   double volume=HistoryDealGetDouble(deal,DEAL_VOLUME);
   string dealSymbol=HistoryDealGetString(deal,DEAL_SYMBOL);
   SymbolSelect(dealSymbol,true);
   double point=SymbolInfoDouble(dealSymbol,SYMBOL_POINT);
   int dealDigits=(int)SymbolInfoInteger(dealSymbol,SYMBOL_DIGITS);
   if(point<=0 || closePrice<=0) return;
   // AZZAM reporting convention: one account-currency dollar of P/L equals one point.
   double points=HistoryDealGetDouble(deal,DEAL_PROFIT)+
                 HistoryDealGetDouble(deal,DEAL_SWAP)+
                 HistoryDealGetDouble(deal,DEAL_COMMISSION);
   double profit=HistoryDealGetDouble(deal,DEAL_PROFIT)+
                 HistoryDealGetDouble(deal,DEAL_SWAP)+
                 HistoryDealGetDouble(deal,DEAL_COMMISSION);
   long closedAt=HistoryDealGetInteger(deal,DEAL_TIME);
   string reason=DealReasonCode(HistoryDealGetInteger(deal,DEAL_REASON));
   string payload="{";
   payload+="\"deal_ticket\":"+IntegerToString((long)deal)+",";
   payload+="\"position_ticket\":"+IntegerToString((long)positionId)+",";
   payload+="\"side\":\""+side+"\",";
   payload+="\"entry_price\":"+DoubleToString(entryPrice,dealDigits)+",";
   payload+="\"close_price\":"+DoubleToString(closePrice,dealDigits)+",";
   payload+="\"volume\":"+DoubleToString(volume,2)+",";
   payload+="\"profit\":"+DoubleToString(profit,2)+",";
   payload+="\"points\":"+DoubleToString(points,1)+",";
   payload+="\"reason\":\""+reason+"\",";
   payload+="\"closed_at\":"+IntegerToString(closedAt)+",";
   payload+="\"account_login\":"+IntegerToString((long)AccountInfoInteger(ACCOUNT_LOGIN))+",";
   payload+="\"account_server\":\""+AccountInfoString(ACCOUNT_SERVER)+"\"";
   payload+=",\"notify\":"+(notify ? "true" : "false");
   payload+="}";
   string response; int code=0;
   if(!HttpRequest("POST","/bridge/trade-closed",payload,response,code))
      Print("AZZAM_VIP: trade-close report failed. HTTP=",code," response=",response);
}
void SyncAccountHistory()
{
   datetime toTime=TimeCurrent();
   if(!HistorySelect(0,toTime))
   {
      Print("AZZAM_VIP: account history selection failed. Error=",GetLastError());
      return;
   }
   // Collect all exit deal tickets BEFORE ReportClosedDeal changes the selected history.
   int total=HistoryDealsTotal();
   ulong exitTickets[];
   int exitCount=0;
   ArrayResize(exitTickets,total);
   for(int i=0;i<total;i++)
   {
      ulong ticket=HistoryDealGetTicket(i);
      if(ticket==0) continue;
      long entry=(long)HistoryDealGetInteger(ticket,DEAL_ENTRY);
      if(entry==DEAL_ENTRY_OUT || entry==DEAL_ENTRY_OUT_BY || entry==DEAL_ENTRY_INOUT)
         exitTickets[exitCount++]=ticket;
   }
   int submitted=0;
   for(int i=0;i<exitCount;i++)
   {
      ReportClosedDeal(exitTickets[i],false);
      submitted++;
   }
   Print("AZZAM_VIP: account-wide historical close sync submitted ",submitted," exit deals.");
}

void SetStagedTargets(const ulong positionId,const double target1,const double target2,const double target3)
{
   if(positionId==0 || target1<=0 || target2<=0 || target3<=0) return;
   string suffix=IntegerToString((long)positionId);
   GlobalVariableSet("AZV_MANAGED_"+suffix,1.0);
   GlobalVariableSet("AZV_TP1_"+suffix,target1);
   GlobalVariableSet("AZV_TP2_"+suffix,target2);
   GlobalVariableSet("AZV_TP3_"+suffix,target3);
   GlobalVariableSet("AZV_STAGE_"+suffix,0.0);
}
void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
{
   if(trans.type!=TRADE_TRANSACTION_DEAL_ADD || trans.deal==0) return;
   if(HistoryDealSelect(trans.deal))
   {
      long entryType=HistoryDealGetInteger(trans.deal,DEAL_ENTRY);
      if(entryType==DEAL_ENTRY_IN)
      {
         ulong orderId=(ulong)HistoryDealGetInteger(trans.deal,DEAL_ORDER);
         ulong positionId=(ulong)HistoryDealGetInteger(trans.deal,DEAL_POSITION_ID);
         string sequenceKey="AZV_PENDING_SEQ_"+IntegerToString((long)orderId);
         if(GlobalVariableCheck(sequenceKey))
         {
            long tradeSequence=(long)GlobalVariableGet(sequenceKey);
            ReportPendingActivation(tradeSequence,orderId,positionId);
            GlobalVariableDel(sequenceKey);
         }
         string orderSuffix=IntegerToString((long)orderId);
         string key1="AZV_PENDING_TP1_"+orderSuffix;
         string key2="AZV_PENDING_TP2_"+orderSuffix;
         string key3="AZV_PENDING_TP3_"+orderSuffix;
         if(GlobalVariableCheck(key1) && GlobalVariableCheck(key2) && GlobalVariableCheck(key3))
         {
            SetStagedTargets(positionId,GlobalVariableGet(key1),GlobalVariableGet(key2),GlobalVariableGet(key3));
            GlobalVariableDel(key1);
            GlobalVariableDel(key2);
            GlobalVariableDel(key3);
         }
      }
   }
   ReportClosedDeal(trans.deal);
}

void ManageStagedProfit();
void PollBridge();

void OnTimer()
{
   if(g_busy) return;
   g_busy=true;
   if(EnableLiveTrading && EnableStagedProfit) ManageStagedProfit();
   PollBridge();
   g_busy=false;
}

string AuthHeaders() { return "Authorization: Bearer "+BridgeToken+"\r\n"; }
bool HttpRequest(const string method,const string path,const string payload,string &response,int &httpCode)
{
   char data[],result[];
   string responseHeaders,headers=AuthHeaders();
   if(method=="POST")
   {
      headers+="Content-Type: application/json\r\n";
      int n=StringToCharArray(payload,data,0,WHOLE_ARRAY,CP_UTF8);
      if(n>0) ArrayResize(data,n-1);
   }
   else ArrayResize(data,0);
   ResetLastError();
   httpCode=WebRequest(method,BridgeBaseURL+path,headers,RequestTimeoutMs,data,result,responseHeaders);
   if(httpCode==-1)
   {
      Print("AZZAM_VIP WebRequest failed. MT5 error=",GetLastError());
      return false;
   }
   response=CharArrayToString(result,0,-1,CP_UTF8);
   return (httpCode>=200 && httpCode<300);
}
string JsonString(const string json,const string key)
{
   string marker="\""+key+"\":";
   int p=StringFind(json,marker);
   if(p<0) return "";
   p+=StringLen(marker);
   while(p<StringLen(json) && StringGetCharacter(json,p)<=32) p++;
   if(p>=StringLen(json) || StringGetCharacter(json,p)!='"') return "";
   int e=StringFind(json,"\"",p+1);
   if(e<0) return "";
   return StringSubstr(json,p+1,e-p-1);
}
double JsonNumber(const string json,const string key,const double fallback=0.0)
{
   string marker="\""+key+"\":";
   int p=StringFind(json,marker);
   if(p<0) return fallback;
   p+=StringLen(marker);
   while(p<StringLen(json) && StringGetCharacter(json,p)<=32) p++;
   int e=p;
   while(e<StringLen(json))
   {
      ushort c=StringGetCharacter(json,e);
      if(!((c>='0'&&c<='9')||c=='-'||c=='+'||c=='.')) break;
      e++;
   }
   if(e==p) return fallback;
   return StringToDouble(StringSubstr(json,p,e-p));
}
long JsonLong(const string json,const string key,const long fallback=0)
{ return (long)JsonNumber(json,key,(double)fallback); }
bool Contains(const string value,const string part) { return StringFind(value,part)>=0; }
string UpperCase(string value) { StringToUpper(value); return value; }
int SymbolDigits() { return (int)SymbolInfoInteger(TradeSymbol,SYMBOL_DIGITS); }
double NormalizePrice(const double value) { return NormalizeDouble(value,SymbolDigits()); }
double NormalizeVolume(double volume)
{
   double step=SymbolInfoDouble(TradeSymbol,SYMBOL_VOLUME_STEP);
   double minv=SymbolInfoDouble(TradeSymbol,SYMBOL_VOLUME_MIN);
   double maxv=SymbolInfoDouble(TradeSymbol,SYMBOL_VOLUME_MAX);
   if(step<=0 || minv<=0) return 0;
   volume=MathFloor(volume/step+1e-8)*step;
   if(volume<minv) return 0;
   if(volume>maxv) volume=maxv;
   int digits=2;
   if(step<0.01) digits=3;
   if(step<0.001) digits=4;
   return NormalizeDouble(volume,digits);
}
bool IsOurPosition(const ulong ticket)
{
   if(!PositionSelectByTicket(ticket)) return false;
   return true;
}
bool IsOurOrder(const ulong ticket)
{
   if(!OrderSelect(ticket)) return false;
   return OrderGetString(ORDER_SYMBOL)==TradeSymbol &&
          OrderGetInteger(ORDER_MAGIC)==MagicNumber;
}
string LastTradeError()
{ return trade.ResultRetcodeDescription()+" ["+IntegerToString((int)trade.ResultRetcode())+"]"; }
ulong OpenedPositionTicket()
{
   ulong deal=trade.ResultDeal();
   if(deal==0 || !HistoryDealSelect(deal)) return 0;
   ulong positionId=(ulong)HistoryDealGetInteger(deal,DEAL_POSITION_ID);
   if(positionId==0) return 0;
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(ticket==0 || !PositionSelectByTicket(ticket)) continue;
      if((ulong)PositionGetInteger(POSITION_IDENTIFIER)==positionId &&
         PositionGetString(POSITION_SYMBOL)==TradeSymbol &&
         PositionGetInteger(POSITION_MAGIC)==MagicNumber)
         return ticket;
   }
   return 0;
}
string OpenSuccessMessage(const long tradeSequence)
{
   ulong positionTicket=OpenedPositionTicket();
   if(positionTicket==0)
      return "تم تنفيذ الصفقة، لكن تعذر قراءة رقم المركز المفتوح. راجع تبويب Trade في MT5.";
   return "تم تفعيل الصفقة بنجاح ✅\\n🆔: "+IntegerToString(tradeSequence);
}
string EscapeJson(string value)
{
   StringReplace(value,"\\","/");
   StringReplace(value,"\"","'");
   StringReplace(value,"\r","");
   StringReplace(value,"\n","\\n");
   return value;
}
void SendResult(const long commandId,const string message)
{
   string payload="{\"id\":"+IntegerToString(commandId)+",\"result\":{\"message\":\""+EscapeJson(message)+"\"}}";
   string response; int code=0;
   HttpRequest("POST","/bridge/result",payload,response,code);
}
void ReportOpenedTrade(const long tradeSequence,const ulong positionTicket)
{
   if(tradeSequence<=0 || positionTicket==0) return;
   string payload=StringFormat("{\"trade_seq\":%I64d,\"position_ticket\":%I64u}",tradeSequence,positionTicket);
   string response; int code=0;
   if(!HttpRequest("POST","/bridge/trade-opened",payload,response,code))
      Print("AZZAM_VIP: opened trade mapping failed. HTTP=",code);
}
void ReportPendingActivation(const long tradeSequence,const ulong orderTicket,const ulong positionTicket)
{
   if(tradeSequence<=0 || positionTicket==0) return;
   string payload=StringFormat("{\"trade_seq\":%I64d,\"order_ticket\":%I64u,\"position_ticket\":%I64u}",
                               tradeSequence,orderTicket,positionTicket);
   string response; int code=0;
   if(!HttpRequest("POST","/bridge/trade-activated",payload,response,code))
      Print("AZZAM_VIP: pending activation notification failed. HTTP=",code);
}
int CountPositions(const int side=-1)
{
   int count=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(!IsOurPosition(ticket)) continue;
      long type=PositionGetInteger(POSITION_TYPE);
      if(side<0 || (side==0 && type==POSITION_TYPE_BUY) || (side==1 && type==POSITION_TYPE_SELL)) count++;
   }
   return count;
}
string StatusMessage()
{
   int buys=CountPositions(0),sells=CountPositions(1);
   double floating=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(IsOurPosition(ticket)) floating+=PositionGetDouble(POSITION_PROFIT)+PositionGetDouble(POSITION_SWAP);
   }
   return "📊 حالة AZZAM_VIP\nشراء: "+IntegerToString(buys)+
          "\nبيع: "+IntegerToString(sells)+
          "\nالإجمالي: "+IntegerToString(buys+sells)+
          "\nالعائم: "+DoubleToString(floating,2);
}
string AccountMessage()
{
   return "💳 الرصيد: "+DoubleToString(AccountInfoDouble(ACCOUNT_BALANCE),2)+
          "\n💰 Equity: "+DoubleToString(AccountInfoDouble(ACCOUNT_EQUITY),2)+
          "\nالهامش المتاح: "+DoubleToString(AccountInfoDouble(ACCOUNT_MARGIN_FREE),2);
}
bool ChangeStop(const ulong ticket,double newSL)
{
   if(!IsOurPosition(ticket) || newSL<=0) return false;
   double oldTP=PositionGetDouble(POSITION_TP);
   double oldSL=PositionGetDouble(POSITION_SL);
   long type=PositionGetInteger(POSITION_TYPE);
   string symbol=PositionGetString(POSITION_SYMBOL);
   double bid=SymbolInfoDouble(symbol,SYMBOL_BID);
   double ask=SymbolInfoDouble(symbol,SYMBOL_ASK);
   double point=SymbolInfoDouble(symbol,SYMBOL_POINT);
   int digits=(int)SymbolInfoInteger(symbol,SYMBOL_DIGITS);
   double minGap=(double)SymbolInfoInteger(symbol,SYMBOL_TRADE_STOPS_LEVEL)*point;
   newSL=NormalizeDouble(newSL,digits);
   if(type==POSITION_TYPE_BUY)
   {
      if(newSL>=bid-minGap || (oldSL>0 && newSL<oldSL)) return false;
   }
   else
   {
      if(newSL<=ask+minGap || (oldSL>0 && newSL>oldSL)) return false;
   }
   return trade.PositionModify(ticket,newSL,oldTP);
}
bool ChangeTarget(const ulong ticket,double newTP)
{
   if(!IsOurPosition(ticket) || newTP<=0) return false;
   double oldSL=PositionGetDouble(POSITION_SL);
   long type=PositionGetInteger(POSITION_TYPE);
   string symbol=PositionGetString(POSITION_SYMBOL);
   double bid=SymbolInfoDouble(symbol,SYMBOL_BID);
   double ask=SymbolInfoDouble(symbol,SYMBOL_ASK);
   int digits=(int)SymbolInfoInteger(symbol,SYMBOL_DIGITS);
   newTP=NormalizeDouble(newTP,digits);
   if((type==POSITION_TYPE_BUY && newTP<=ask) || (type==POSITION_TYPE_SELL && newTP>=bid)) return false;
   return trade.PositionModify(ticket,oldSL,newTP);
}
bool OpenMarket(const string side,double lots,double tpPoints=10,double slPoints=10,double customSL=0,double customTP=0,double tpDistance=0,double slDistance=0)
{
   lots=NormalizeVolume(lots);
   if(lots<=0) return false;
   double ask=SymbolInfoDouble(TradeSymbol,SYMBOL_ASK);
   double bid=SymbolInfoDouble(TradeSymbol,SYMBOL_BID);
   if(ask<=0 || bid<=0) return false;
   double point=SymbolInfoDouble(TradeSymbol,SYMBOL_POINT);
   double tp=0,sl=0;
   if(side=="BUY")
   {
      sl=(customSL>0)?NormalizePrice(customSL):NormalizePrice(ask-(slDistance>0?slDistance:slPoints*point));
      tp=(customTP>0)?NormalizePrice(customTP):NormalizePrice(ask+(tpDistance>0?tpDistance:tpPoints*point));
      if(sl>=ask || tp<=ask) return false;
      return trade.Buy(lots,TradeSymbol,0,sl,tp,"AZZAM_VIP");
   }
   if(side=="SELL")
   {
      sl=(customSL>0)?NormalizePrice(customSL):NormalizePrice(bid+(slDistance>0?slDistance:slPoints*point));
      tp=(customTP>0)?NormalizePrice(customTP):NormalizePrice(bid-(tpDistance>0?tpDistance:tpPoints*point));
      if(sl<=bid || tp>=bid) return false;
      return trade.Sell(lots,TradeSymbol,0,sl,tp,"AZZAM_VIP");
   }
   return false;
}
bool OpenAtEntry(const string side,double lots,double entry,double sl,double tp,
                 const double tp1=0,const double tp2=0,const double tp3=0)
{
   lots=NormalizeVolume(lots);
   if(lots<=0 || entry<=0 || sl<=0 || tp<=0) return false;
   entry=NormalizePrice(entry); sl=NormalizePrice(sl); tp=NormalizePrice(tp);
   if(side=="BUY" && !(sl<entry && entry<tp)) return false;
   if(side=="SELL" && !(tp<entry && entry<sl)) return false;

   double ask=SymbolInfoDouble(TradeSymbol,SYMBOL_ASK);
   double bid=SymbolInfoDouble(TradeSymbol,SYMBOL_BID);
   double tolerance=SymbolInfoDouble(TradeSymbol,SYMBOL_TRADE_TICK_SIZE)*2;
   bool staged=(tp1>0 && tp2>0 && tp3>0);
   double brokerTP=staged?0.0:tp;
   bool ok=false;
   if(side=="BUY" && MathAbs(entry-ask)<=tolerance) ok=trade.Buy(lots,TradeSymbol,0,sl,brokerTP,"AZZAM_VIP");
   else if(side=="SELL" && MathAbs(entry-bid)<=tolerance) ok=trade.Sell(lots,TradeSymbol,0,sl,brokerTP,"AZZAM_VIP");
   else if(side=="BUY" && entry<ask) ok=trade.BuyLimit(lots,entry,TradeSymbol,sl,brokerTP,ORDER_TIME_GTC,0,"AZZAM_VIP");
   else if(side=="BUY") ok=trade.BuyStop(lots,entry,TradeSymbol,sl,brokerTP,ORDER_TIME_GTC,0,"AZZAM_VIP");
   else if(side=="SELL" && entry>bid) ok=trade.SellLimit(lots,entry,TradeSymbol,sl,brokerTP,ORDER_TIME_GTC,0,"AZZAM_VIP");
   else if(side=="SELL") ok=trade.SellStop(lots,entry,TradeSymbol,sl,brokerTP,ORDER_TIME_GTC,0,"AZZAM_VIP");

   if(ok && tp1>0 && tp2>0 && tp3>0)
   {
      if(trade.ResultDeal()>0)
      {
         ulong positionTicket=OpenedPositionTicket();
         if(positionTicket>0 && PositionSelectByTicket(positionTicket))
         {
            ulong positionId=(ulong)PositionGetInteger(POSITION_IDENTIFIER);
            SetStagedTargets(positionId,tp1,tp2,tp3);
         }
      }
      else
      {
         ulong orderTicket=(ulong)trade.ResultOrder();
         if(orderTicket>0)
         {
            string suffix=IntegerToString((long)orderTicket);
            GlobalVariableSet("AZV_PENDING_TP1_"+suffix,tp1);
            GlobalVariableSet("AZV_PENDING_TP2_"+suffix,tp2);
            GlobalVariableSet("AZV_PENDING_TP3_"+suffix,tp3);
         }
      }
   }
   return ok;
}
void ManageStagedProfit()
{
   // No partial closes: move SL only as price reaches staged targets.
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(!IsOurPosition(ticket)) continue;
      long type=PositionGetInteger(POSITION_TYPE);
      double entry=PositionGetDouble(POSITION_PRICE_OPEN);
      if(entry<=0) continue;

      string suffix=IntegerToString((long)PositionGetInteger(POSITION_IDENTIFIER));
      // Only explicitly tagged three-target signals may move their stop automatically.
      // Single-target and direct-market trades are intentionally left untouched.
      if(!GlobalVariableCheck("AZV_MANAGED_"+suffix)) continue;
      string stageKey="AZV_STAGE_"+suffix;
      int stage=(int)(GlobalVariableCheck(stageKey)?GlobalVariableGet(stageKey):0);

      double tp1=GlobalVariableGet("AZV_TP1_"+suffix);
      double tp2=GlobalVariableGet("AZV_TP2_"+suffix);
      double tp3=GlobalVariableGet("AZV_TP3_"+suffix);
      if(tp1<=0 || tp2<=0 || tp3<=0) continue;

      string symbol=PositionGetString(POSITION_SYMBOL);
      double current=(type==POSITION_TYPE_BUY)?SymbolInfoDouble(symbol,SYMBOL_BID):SymbolInfoDouble(symbol,SYMBOL_ASK);
      bool hit1=(type==POSITION_TYPE_BUY)?current>=tp1:current<=tp1;
      bool hit2=(type==POSITION_TYPE_BUY)?current>=tp2:current<=tp2;
      bool hit3=(type==POSITION_TYPE_BUY)?current>=tp3:current<=tp3;

      if(hit3 && stage<3)
      {
         double protectedSL=NormalizeDouble(tp2,(int)SymbolInfoInteger(symbol,SYMBOL_DIGITS));
         if(trade.PositionModify(ticket,protectedSL,0.0))
         {
            GlobalVariableSet(stageKey,3);
            Print("AZZAM_VIP: TP3 reached; stop moved to TP2 and final TP removed for position ",ticket);
         }
      }
      else if(hit2 && stage<2)
      {
         if(ChangeStop(ticket,tp1))
         {
            GlobalVariableSet(stageKey,2);
            Print("AZZAM_VIP: TP2 reached; stop moved to TP1 for position ",ticket);
         }
      }
      else if(hit1 && stage<1)
      {
         if(ChangeStop(ticket,entry))
         {
            GlobalVariableSet(stageKey,1);
            Print("AZZAM_VIP: TP1 reached; stop moved to breakeven for position ",ticket);
         }
      }
   }
}

double ClosedPositionNetProfit(const ulong positionId)
{
   if(positionId==0 || !HistorySelectByPosition(positionId)) return 0.0;
   double net=0.0;
   int totalDeals=HistoryDealsTotal();
   for(int i=0;i<totalDeals;i++)
   {
      ulong deal=HistoryDealGetTicket(i);
      if(deal==0) continue;
      net+=HistoryDealGetDouble(deal,DEAL_PROFIT)
          +HistoryDealGetDouble(deal,DEAL_SWAP)
          +HistoryDealGetDouble(deal,DEAL_COMMISSION)
          +HistoryDealGetDouble(deal,DEAL_FEE);
   }
   return net;
}

void ProcessCommand(const string json,const long commandId)
{
   string action=UpperCase(JsonString(json,"action"));
   string side=UpperCase(JsonString(json,"side"));
   ulong ticket=(ulong)JsonLong(json,"ticket",0);
   double lots=FixedLot; // AZZAM_VIP uses the configured fixed lot (0.01).
   double entry=JsonNumber(json,"entry",0);
   double sl=JsonNumber(json,"sl",0);
   double tp=JsonNumber(json,"tp",0);
   double tp1=JsonNumber(json,"tp1",0);
   double tp2=JsonNumber(json,"tp2",0);
   double price=JsonNumber(json,"price",0);
   long tradeSequence=JsonLong(json,"trade_seq",0);

   if(action=="SYNC_RESULTS")
   {
      SyncAccountHistory();
      string syncPayload="{\"id\":"+IntegerToString(commandId)+"}";
      string syncResponse; int syncCode=0;
      if(!HttpRequest("POST","/bridge/history-sync-complete",syncPayload,syncResponse,syncCode))
         SendResult(commandId,"تعذرت مزامنة سجل الحساب. HTTP="+IntegerToString(syncCode));
      return;
   }
   if(action=="STATUS") { SendResult(commandId,StatusMessage()); return; }
   if(action=="ACCOUNT" || action=="REPORT") { SendResult(commandId,AccountMessage()+"\n"+StatusMessage()); return; }
   if(action=="PAUSE") { g_paused=true; SendResult(commandId,"⏸ تم إيقاف استقبال أوامر التداول."); return; }
   if(action=="RESUME") { g_paused=false; SendResult(commandId,"▶️ تم استئناف استقبال أوامر التداول."); return; }
   bool ok=false;
   string message="";
   if(action=="OPEN_MARKET")
   {
      if(g_paused) { SendResult(commandId,"⏸ الناسخ متوقف؛ لم يتم فتح صفقة جديدة."); return; }
      if(!EnableLiveTrading) { SendResult(commandId,"❌ التداول الحقيقي غير مفعّل؛ لم يتم فتح صفقة."); return; }
      ok=OpenMarket(side,lots,JsonNumber(json,"tp_points",10),JsonNumber(json,"sl_points",10),sl,tp,JsonNumber(json,"tp_distance",0),JsonNumber(json,"sl_distance",0));
      if(ok && tradeSequence>0) ReportOpenedTrade(tradeSequence,OpenedPositionTicket());
      message=ok?OpenSuccessMessage(tradeSequence):
                 "❌ فشل فتح الصفقة: "+LastTradeError();
   }
   else if(action=="OPEN" || action=="PENDING_BUY" || action=="PENDING_SELL")
   {
      if(g_paused) { SendResult(commandId,"⏸ الناسخ متوقف؛ لم يتم إرسال صفقة أو أمر معلق."); return; }
      if(!EnableLiveTrading) { SendResult(commandId,"❌ التداول الحقيقي غير مفعّل؛ لم يتم إرسال الصفقة."); return; }
      if(action=="PENDING_BUY") side="BUY";
      if(action=="PENDING_SELL") side="SELL";
      double tp3=JsonNumber(json,"tp3",0);
      ok=OpenAtEntry(side,lots,entry,sl,tp,tp1,tp2,tp3);
      if(ok && trade.ResultDeal()==0 && trade.ResultOrder()>0 && tradeSequence>0)
      {
         string sequenceKey="AZV_PENDING_SEQ_"+IntegerToString((long)trade.ResultOrder());
         GlobalVariableSet(sequenceKey,(double)tradeSequence);
      }
      if(ok && trade.ResultDeal()>0 && tradeSequence>0) ReportOpenedTrade(tradeSequence,OpenedPositionTicket());
      message=ok?(trade.ResultDeal()>0?OpenSuccessMessage(tradeSequence):"تم قبول الأمر المعلق بنجاح ✅\\n🆔: "+IntegerToString(tradeSequence)):
                 "❌ فشل إرسال الصفقة: "+LastTradeError();
   }
   else if(action=="CLOSE_ALL" || action=="CLOSE_SIDE")
   {
      int closed=0,failed=0;
      double grossProfit=0.0,grossLoss=0.0,netProfit=0.0;
      for(int i=PositionsTotal()-1;i>=0;i--)
      {
         ulong pos=PositionGetTicket(i);
         if(!IsOurPosition(pos)) continue;
         long type=PositionGetInteger(POSITION_TYPE);
         if(action=="CLOSE_SIDE" && !((side=="BUY" && type==POSITION_TYPE_BUY)||(side=="SELL" && type==POSITION_TYPE_SELL))) continue;
         ulong positionId=(ulong)PositionGetInteger(POSITION_IDENTIFIER);
         bool closeOK=trade.PositionClose(pos);
         uint closeCode=trade.ResultRetcode();
         if(closeOK && (closeCode==TRADE_RETCODE_DONE || closeCode==TRADE_RETCODE_DONE_PARTIAL))
         {
            closed++;
            double tradeNet=ClosedPositionNetProfit(positionId);
            netProfit+=tradeNet;
            if(tradeNet>0.0) grossProfit+=tradeNet;
            else if(tradeNet<0.0) grossLoss+=MathAbs(tradeNet);
         }
         else failed++;
      }
      // Report ONLY positions captured and closed by this command. Per AZZAM convention,
      // one USD net P/L equals one result point; no account-history totals are queried here.
      double grossProfitPoints=grossProfit;
      double grossLossPoints=grossLoss;
      double netPoints=netProfit;
      string profitSign=(netProfit>0.000001)?"+":"";
      string pointSign=(netPoints>0.000001)?"+":"";
      string message="🎯 تم تنفيذ إغلاق الصفقات ✅";
      message+="\nتم الإغلاق. الناجح: "+IntegerToString(closed)+"، الفاشل: "+IntegerToString(failed)+".";
      message+="\n\n📊 نتيجة الصفقات التي أُغلقت الآن فقط:";
      message+="\n🟢 إجمالي الربح: +"+DoubleToString(grossProfitPoints,2)+" نقطة ($"+DoubleToString(grossProfit,2)+")";
      message+="\n🔻 إجمالي الخسارة: -"+DoubleToString(grossLossPoints,2)+" نقطة ($"+DoubleToString(grossLoss,2)+")";
      message+="\n💰 صافي النتيجة: "+pointSign+DoubleToString(netPoints,2)+" نقطة ("+profitSign+DoubleToString(netProfit,2)+" $)";
      SendResult(commandId,message);
      return;
   }
   else if(action=="CLOSE_TICKET")
   {
      ok=IsOurPosition(ticket) && trade.PositionClose(ticket);
      message=ok?"✅ تم إغلاق الصفقة رقم "+IntegerToString((long)ticket):
                 "❌ تعذر إغلاق الصفقة: "+LastTradeError();
   }
   else if(action=="MODIFY_SL" || action=="MOVE_STOP" || action=="PROTECT_ALL")
   {
      int changed=0;
      for(int i=PositionsTotal()-1;i>=0;i--)
      {
         ulong pos=PositionGetTicket(i);
         if(!IsOurPosition(pos) || (ticket>0 && pos!=ticket)) continue;
         double newSL=price;
         if(action=="PROTECT_ALL") newSL=PositionGetDouble(POSITION_PRICE_OPEN);
         if(action=="MOVE_STOP" && price<=0) newSL=PositionGetDouble(POSITION_PRICE_OPEN);
         if(ChangeStop(pos,newSL)) changed++;
      }
      SendResult(commandId,"🔒 تم نقل/تعديل الاستوب لعدد "+IntegerToString(changed)+" صفقة.");
      return;
   }
   else if(action=="MODIFY_TP")
   {
      int changed=0;
      for(int i=PositionsTotal()-1;i>=0;i--)
      {
         ulong pos=PositionGetTicket(i);
         if(!IsOurPosition(pos) || (ticket>0 && pos!=ticket)) continue;
         if(ChangeTarget(pos,price)) changed++;
      }
      SendResult(commandId,"🎯 تم تعديل الهدف لعدد "+IntegerToString(changed)+" صفقة.");
      return;
   }
   else if(action=="CANCEL_PENDING" || action=="CANCEL_PENDING_ALL")
   {
      int cancelled=0,failed=0;
      for(int i=OrdersTotal()-1;i>=0;i--)
      {
         ulong order=OrderGetTicket(i);
         if(!IsOurOrder(order) || (action=="CANCEL_PENDING" && ticket>0 && order!=ticket)) continue;
         if(trade.OrderDelete(order)) cancelled++; else failed++;
      }
      SendResult(commandId,"🚫 إلغاء المعلقات: "+IntegerToString(cancelled)+" ناجح، "+IntegerToString(failed)+" فاشل.");
      return;
   }
   else { SendResult(commandId,"❌ الأمر غير معروف أو غير مدعوم من الإكسبرت."); return; }

   SendResult(commandId,message);
}
void PollBridge()
{
   string body;
   int code=0;
   if(!HttpRequest("GET","/bridge/next","",body,code)) return;
   if(Contains(body,"\"command\":null")) return;
   long commandId=JsonLong(body,"id",0);
   if(commandId<=0) return;
   // Terminal Global Variables persist across EA/terminal restarts. Claim each
   // server command ID before execution so a repeated response cannot trade twice.
   string commandKey="AZV_CMD_DONE_"+IntegerToString(commandId);
   if(GlobalVariableCheck(commandKey)) return;
   GlobalVariableSet(commandKey,(double)TimeLocal());
   GlobalVariablesFlush();
   ProcessCommand(body,commandId);
}
