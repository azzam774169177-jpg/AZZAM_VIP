//+------------------------------------------------------------------+
//| AZZAM_VIP - MT5 live execution receiver                          |
//| Compile in MetaEditor; verify on demo before enabling live risk.  |
//+------------------------------------------------------------------+
#property strict
#property version "2.00"
#property description "AZZAM_VIP live XAUUSD execution and trade management"

#include <Trade/Trade.mqh>
CTrade trade;

input string BridgeBaseURL="https://azzam-vip.onrender.com";
input string BridgeToken="";
input long AllowedLogin=28913565;
input string AllowedServer="Weltrade-Real";
input string TradeSymbol="XAUUSD";
input double FixedLot=0.01;
input long MagicNumber=7112026;
input int PollSeconds=1;
input int RequestTimeoutMs=7000;
input int MaxDeviationPoints=30;
input bool EnableLiveTrading=false; // Set true only after successful compile + demo verification.
input bool EnableStagedProfit=false; // staged partial close requires explicit testing
input double TP1_Fraction=0.3333333333;
input double TP2_Fraction=0.6666666667;

bool paused=false, busy=false;

int OnInit()
{
 if(StringLen(BridgeToken)<16){Print("AZZAM_VIP: BridgeToken missing");return INIT_PARAMETERS_INCORRECT;}
 if(AccountInfoInteger(ACCOUNT_LOGIN)!=AllowedLogin || AccountInfoString(ACCOUNT_SERVER)!=AllowedServer){Print("AZZAM_VIP: account/server mismatch");return INIT_FAILED;}
 if(_Symbol!=TradeSymbol || _Period!=PERIOD_M1){Print("AZZAM_VIP: attach to XAUUSD M1");return INIT_FAILED;}
 trade.SetExpertMagicNumber(MagicNumber);
 trade.SetDeviationInPoints(MaxDeviationPoints);
 trade.SetTypeFillingBySymbol(TradeSymbol);
 if(!EventSetTimer(MathMax(1,PollSeconds))) return INIT_FAILED;
 Print("AZZAM_VIP v2.00 initialized. LIVE=",EnableLiveTrading);
 return INIT_SUCCEEDED;
}
void OnDeinit(const int reason){EventKillTimer();}
void OnTimer(){if(busy)return;busy=true;if(EnableLiveTrading && EnableStagedProfit && !paused) ManageStages(); Poll();busy=false;}

string Headers(){return "Authorization: Bearer "+BridgeToken+"\r\n";}
bool Http(string method,string path,string payload,string &out,int &code)
{
 char data[],res[];string rh,headers=Headers();
 if(method=="POST"){headers+="Content-Type: application/json\r\n";int n=StringToCharArray(payload,data,0,WHOLE_ARRAY,CP_UTF8);if(n>0)ArrayResize(data,n-1);}else ArrayResize(data,0);
 ResetLastError();code=WebRequest(method,BridgeBaseURL+path,headers,RequestTimeoutMs,data,res,rh);
 if(code==-1){Print("AZZAM_VIP WebRequest error ",GetLastError());return false;}
 out=CharArrayToString(res,0,-1,CP_UTF8);return code>=200 && code<300;
}
string JStr(string j,string k)
{
 string m="\""+k+"\":";int p=StringFind(j,m);if(p<0)return "";p+=StringLen(m);
 while(p<StringLen(j)&&StringGetCharacter(j,p)<=32)p++;
 if(p>=StringLen(j)||StringGetCharacter(j,p)!='"')return "";
 int e=StringFind(j,"\"",p+1);if(e<0)return "";return StringSubstr(j,p+1,e-p-1);
}
double JNum(string j,string k,double def=0)
{
 string m="\""+k+"\":";int p=StringFind(j,m);if(p<0)return def;p+=StringLen(m);
 while(p<StringLen(j)&&(StringGetCharacter(j,p)<=32))p++;
 int e=p;while(e<StringLen(j)){ushort c=StringGetCharacter(j,e);if(!((c>='0'&&c<='9')||c=='-'||c=='+'||c=='.'))break;e++;}
 if(e==p)return def;return StringToDouble(StringSubstr(j,p,e-p));
}
long JLong(string j,string k,long def=0){return (long)JNum(j,k,(double)def);}
bool Has(string j,string s){return StringFind(j,s)>=0;}
string Upper(string s){StringToUpper(s);return s;}
int Digits(){return (int)SymbolInfoInteger(TradeSymbol,SYMBOL_DIGITS);}
double Norm(double p){return NormalizeDouble(p,Digits());}
double LotNorm(double v)
{
 double step=SymbolInfoDouble(TradeSymbol,SYMBOL_VOLUME_STEP),mn=SymbolInfoDouble(TradeSymbol,SYMBOL_VOLUME_MIN),mx=SymbolInfoDouble(TradeSymbol,SYMBOL_VOLUME_MAX);
 if(step<=0)return 0;v=MathFloor(v/step+1e-8)*step;v=MathMax(mn,MathMin(mx,v));
 int d=2;if(step<0.01)d=3;if(step<0.001)d=4;return NormalizeDouble(v,d);
}
bool OwnPosition(ulong t){if(!PositionSelectByTicket(t))return false;return PositionGetString(POSITION_SYMBOL)==TradeSymbol && PositionGetInteger(POSITION_MAGIC)==MagicNumber;}
bool OwnOrder(ulong t){if(!OrderSelect(t))return false;return OrderGetString(ORDER_SYMBOL)==TradeSymbol && OrderGetInteger(ORDER_MAGIC)==MagicNumber;}
string TradeError(){return trade.ResultRetcodeDescription()+" ("+IntegerToString((int)trade.ResultRetcode())+")";}
void Reply(long id,string msg)
{
 StringReplace(msg,"\\","/");StringReplace(msg,"\"","'");StringReplace(msg,"\r","");StringReplace(msg,"\n","\\n");
 string b="{\"id\":"+IntegerToString(id)+",\"result\":{\"message\":\""+msg+"\"}}",o;int c;Http("POST","/bridge/result",b,o,c);
}
int CountPos(int side=-1)
{
 int n=0;for(int i=PositionsTotal()-1;i>=0;i--){ulong t=PositionGetTicket(i);if(!OwnPosition(t))continue;long ty=PositionGetInteger(POSITION_TYPE);if(side<0||(side==0&&ty==POSITION_TYPE_BUY)||(side==1&&ty==POSITION_TYPE_SELL))n++;}return n;
}
string StatusText()
{
 int b=CountPos(0),s=CountPos(1);double pl=0;
 for(int i=PositionsTotal()-1;i>=0;i--){ulong t=PositionGetTicket(i);if(OwnPosition(t))pl+=PositionGetDouble(POSITION_PROFIT)+PositionGetDouble(POSITION_SWAP);}
 return "📊 حالة الصفقات المفتوحة\n🟢 شراء: "+IntegerToString(b)+"\n🔴 بيع: "+IntegerToString(s)+"\n📌 الإجمالي: "+IntegerToString(b+s)+"\n💰 العائم: "+DoubleToString(pl,2);
}
string AccountText()
{
 return "💳 الرصيد: "+DoubleToString(AccountInfoDouble(ACCOUNT_BALANCE),2)+"\n💰 Equity: "+DoubleToString(AccountInfoDouble(ACCOUNT_EQUITY),2)+"\n📈 الهامش المتاح: "+DoubleToString(AccountInfoDouble(ACCOUNT_MARGIN_FREE),2);
}
bool ModifySL(ulong ticket,double price)
{
 if(!OwnPosition(ticket)||price<=0)return false;
 double tp=PositionGetDouble(POSITION_TP),old=PositionGetDouble(POSITION_SL);
 long ty=PositionGetInteger(POSITION_TYPE);double bid=SymbolInfoDouble(TradeSymbol,SYMBOL_BID),ask=SymbolInfoDouble(TradeSymbol,SYMBOL_ASK);
 int stop=(int)SymbolInfoInteger(TradeSymbol,SYMBOL_TRADE_STOPS_LEVEL);double gap=stop*_Point;
 price=Norm(price);
 if(ty==POSITION_TYPE_BUY){if(price>=bid-gap|| (old>0&&price<old))return false;}
 else {if(price<=ask+gap||(old>0&&price>old))return false;}
 return trade.PositionModify(ticket,price,tp);
}
bool ModifyTP(ulong ticket,double price)
{
 if(!OwnPosition(ticket)||price<=0)return false;
 double sl=PositionGetDouble(POSITION_SL);long ty=PositionGetInteger(POSITION_TYPE);
 double bid=SymbolInfoDouble(TradeSymbol,SYMBOL_BID),ask=SymbolInfoDouble(TradeSymbol,SYMBOL_ASK);
 if((ty==POSITION_TYPE_BUY&&price<=ask)||(ty==POSITION_TYPE_SELL&&price>=bid))return false;
 return trade.PositionModify(ticket,sl,Norm(price));
}
bool OpenMarket(string side,double lot,double tpPts=10,double slPts=10)
{
 lot=LotNorm(lot);if(lot<=0)return false;
 double ask=SymbolInfoDouble(TradeSymbol,SYMBOL_ASK),bid=SymbolInfoDouble(TradeSymbol,SYMBOL_BID);
 if(ask<=0||bid<=0)return false;
 double tp=0,sl=0;
 if(side=="BUY"){sl=Norm(ask-slPts*_Point);tp=Norm(ask+tpPts*_Point);return trade.Buy(lot,TradeSymbol,0,sl,tp,"AZZAM_VIP");}
 sl=Norm(bid+slPts*_Point);tp=Norm(bid-tpPts*_Point);return trade.Sell(lot,TradeSymbol,0,sl,tp,"AZZAM_VIP");
}
bool OpenSignal(string side,double lot,double entry,double sl,double tp)
{
 lot=LotNorm(lot);if(lot<=0||entry<=0||sl<=0||tp<=0)return false;
 entry=Norm(entry);sl=Norm(sl);tp=Norm(tp);
 double bid=SymbolInfoDouble(TradeSymbol,SYMBOL_BID),ask=SymbolInfoDouble(TradeSymbol,SYMBOL_ASK);
 if(side=="BUY" && !(sl<entry&&entry<tp))return false;
 if(side=="SELL" && !(tp<entry&&entry<sl))return false;
 double tol=SymbolInfoDouble(TradeSymbol,SYMBOL_TRADE_TICK_SIZE)*2;
 if(side=="BUY"&&MathAbs(entry-ask)<=tol)return trade.Buy(lot,TradeSymbol,0,sl,tp,"AZZAM_VIP");
 if(side=="SELL"&&MathAbs(entry-bid)<=tol)return trade.Sell(lot,TradeSymbol,0,sl,tp,"AZZAM_VIP");
 if(side=="BUY")return (entry<ask)?trade.BuyLimit(lot,entry,TradeSymbol,sl,tp,ORDER_TIME_GTC,0,"AZZAM_VIP"):trade.BuyStop(lot,entry,TradeSymbol,sl,tp,ORDER_TIME_GTC,0,"AZZAM_VIP");
 return (entry>bid)?trade.SellLimit(lot,entry,TradeSymbol,sl,tp,ORDER_TIME_GTC,0,"AZZAM_VIP"):trade.SellStop(lot,entry,TradeSymbol,sl,tp,ORDER_TIME_GTC,0,"AZZAM_VIP");
}
void ManageStages()
{
 for(int i=PositionsTotal()-1;i>=0;i--)
 {
  ulong t=PositionGetTicket(i);if(!OwnPosition(t))continue;
  double entry=PositionGetDouble(POSITION_PRICE_OPEN),tp3=PositionGetDouble(POSITION_TP),sl=PositionGetDouble(POSITION_SL),vol=PositionGetDouble(POSITION_VOLUME);
  long ty=PositionGetInteger(POSITION_TYPE);if(tp3<=0||entry<=0)continue;
  string key="AZV_STAGE_"+IntegerToString((long)t);int stage=(int)(GlobalVariableCheck(key)?GlobalVariableGet(key):0);
  double dist=MathAbs(tp3-entry);double tp1=(ty==POSITION_TYPE_BUY)?entry+dist*TP1_Fraction:entry-dist*TP1_Fraction;
  double tp2=(ty==POSITION_TYPE_BUY)?entry+dist*TP2_Fraction:entry-dist*TP2_Fraction;
  double px=(ty==POSITION_TYPE_BUY)?SymbolInfoDouble(TradeSymbol,SYMBOL_BID):SymbolInfoDouble(TradeSymbol,SYMBOL_ASK);
  bool hit2=(ty==POSITION_TYPE_BUY)?px>=tp2:px<=tp2;bool hit1=(ty==POSITION_TYPE_BUY)?px>=tp1:px<=tp1;
  if(hit2&&stage<2)
  {
   double closeVol=LotNorm(vol*0.5);double minv=SymbolInfoDouble(TradeSymbol,SYMBOL_VOLUME_MIN);
   if(vol-closeVol>=minv && trade.PositionClosePartial(t,closeVol)){ModifySL(t,tp1);GlobalVariableSet(key,2);}
   else if(ModifySL(t,tp1))GlobalVariableSet(key,2);
  }
  else if(hit1&&stage<1)
  {
   double closeVol=LotNorm(vol*0.3333333333);double minv=SymbolInfoDouble(TradeSymbol,SYMBOL_VOLUME_MIN);
   if(vol-closeVol>=minv && trade.PositionClosePartial(t,closeVol)){ModifySL(t,entry);GlobalVariableSet(key,1);}
   else if(ModifySL(t,entry))GlobalVariableSet(key,1);
  }
 }
}
void Process(string j,long id)
{
 string a=Upper(JStr(j,"action")),side=Upper(JStr(j,"side"));ulong ticket=(ulong)JLong(j,"ticket",0);
 double lot=JNum(j,"lot",FixedLot),entry=JNum(j,"entry",0),sl=JNum(j,"sl",0),tp=JNum(j,"tp",0),price=JNum(j,"price",0);
 if(a=="STATUS"){Reply(id,StatusText());return;}if(a=="ACCOUNT"){Reply(id,AccountText());return;}
 if(a=="PAUSE"){paused=true;Reply(id,"⏸ تم إيقاف استقبال أوامر التداول.");return;}
 if(a=="RESUME"){paused=false;Reply(id,"▶️ تم استئناف استقبال أوامر التداول.");return;}
 if(paused){Reply(id,"⏸ استقبال أوامر التداول متوقف حالياً.");return;}
 if(!EnableLiveTrading){Reply(id,"❌ التداول الحقيقي غير مفعّل في إعدادات MT5. لم تُرسل أي صفقة.");return;}
 bool ok=false;string msg="";
 if(a=="OPEN_MARKET"){ok=OpenMarket(side,lot,JNum(j,"tp_points",10),JNum(j,"sl_points",10));msg=ok?"✅ تم تفعيل الصفقة بنجاح\n🆔 "+IntegerToString((long)trade.ResultOrder()):"❌ تعذر تفعيل الصفقة: "+TradeError();}
 else if(a=="OPEN"){ok=OpenSignal(side,lot,entry,sl,tp);msg=ok?"✅ تم إرسال الصفقة/الأمر بنجاح\n🆔 "+IntegerToString((long)trade.ResultOrder()):"❌ تعذر تفعيل الصفقة: "+TradeError();}
 else if(a=="CLOSE_ALL"||a=="CLOSE_SIDE")
 {
  int done=0;for(int i=PositionsTotal()-1;i>=0;i--){ulong t=PositionGetTicket(i);if(!OwnPosition(t))continue;long ty=PositionGetInteger(POSITION_TYPE);if(a=="CLOSE_SIDE"&& !((side=="BUY"&&ty==POSITION_TYPE_BUY)||(side=="SELL"&&ty==POSITION_TYPE_SELL)))continue;if(trade.PositionClose(t))done++;}
  Reply(id,"✅ تم إغلاق "+IntegerToString(done)+" صفقة.");return;
 }
 else if(a=="CLOSE_TICKET"){ok=OwnPosition(ticket)&&trade.PositionClose(ticket);msg=ok?"✅ تم إغلاق الصفقة بنجاح.":"❌ تعذر إغلاق الصفقة: "+TradeError();}
 else if(a=="MODIFY_SL"||a=="PROTECT_ALL")
 {
  int done=0;if(a=="MODIFY_SL"&&ticket>0){if(ModifySL(ticket,price))done++;}
  else for(int i=PositionsTotal()-1;i>=0;i--){ulong t=PositionGetTicket(i);if(!OwnPosition(t))continue;double p=(a=="PROTECT_ALL")?PositionGetDouble(POSITION_PRICE_OPEN):price;if(ModifySL(t,p))done++;}
  Reply(id,"🔒 تم تعديل الاستوب لعدد "+IntegerToString(done)+" صفقة.");return;
 }
 else if(a=="MODIFY_TP")
 {
  int done=0;for(int i=PositionsTotal()-1;i>=0;i--){ulong t=PositionGetTicket(i);if(!OwnPosition(t))continue;if(ticket>0&&t!=ticket)continue;if(ModifyTP(t,price))done++;}
  Reply(id,"🎯 تم تعديل الهدف لعدد "+IntegerToString(done)+" صفقة.");return;
 }
 else if(a=="PENDING_BUY"||a=="PENDING_SELL")
 {
  string sd=(a=="PENDING_BUY")?"BUY":"SELL";ok=OpenSignal(sd,lot,entry,sl,tp);msg=ok?"⏳ تم تفعيل الأمر المعلق. رقم الأمر: "+IntegerToString((long)trade.ResultOrder()):"❌ تعذر تنفيذ الأمر المعلق: "+TradeError();
 }
 else if(a=="CANCEL_PENDING"||a=="CANCEL_PENDING_ALL")
 {
  int done=0;for(int i=OrdersTotal()-1;i>=0;i--){ulong t=OrderGetTicket(i);if(!OwnOrder(t))continue;if(a=="CANCEL_PENDING"&&ticket>0&&t!=ticket)continue;if(trade.OrderDelete(t))done++;}
  Reply(id,"🚫 تم إلغاء "+IntegerToString(done)+" أمر معلق.");return;
 }
 else {Reply(id,"❌ الأمر غير معروف أو غير مدعوم.");return;}
 Reply(id,msg);
}
void Poll()
{
 string body;int code=0;if(!Http("GET","/bridge/next","",body,code))return;
 if(Has(body,"\"command\":null"))return;
 long id=JLong(body,"id",0);if(id<=0)return;
 Process(body,id);
}
