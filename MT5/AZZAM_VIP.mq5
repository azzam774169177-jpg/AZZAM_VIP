//+------------------------------------------------------------------+
//| AZZAM_VIP.mq5 - Secure Telegram/Render bridge receiver           |
//| Initial connectivity build: STATUS / ACCOUNT / PAUSE / RESUME    |
//| Trading commands remain disabled until the receiver is verified. |
//+------------------------------------------------------------------+
#property strict
#property version   "1.00"
#property description "AZZAM_VIP MT5 bridge receiver"

input string BridgeBaseURL = "https://azzam-vip.onrender.com";
input string BridgeToken = ""; // Paste the SAME BRIDGE_TOKEN from Render here. Never send it to anyone.
input long   AllowedLogin = 28913565;
input string AllowedServer = "Weltrade-Real";
input string TradeSymbol = "XAUUSD";
input int    PollSeconds = 1;
input int    RequestTimeoutMs = 7000;

bool g_paused = false;
bool g_busy = false;

//+------------------------------------------------------------------+
int OnInit()
{
   if(StringLen(BridgeToken) < 16)
   {
      Print("AZZAM_VIP: BridgeToken is missing or too short. Set it in EA Inputs.");
      return INIT_PARAMETERS_INCORRECT;
   }
   if(AccountInfoInteger(ACCOUNT_LOGIN) != AllowedLogin ||
      AccountInfoString(ACCOUNT_SERVER) != AllowedServer)
   {
      Print("AZZAM_VIP: Account/server mismatch. EA will not start.");
      return INIT_FAILED;
   }
   if(_Symbol != TradeSymbol || _Period != PERIOD_M1)
   {
      Print("AZZAM_VIP: Attach to XAUUSD M1 only.");
      return INIT_FAILED;
   }
   if(!EventSetTimer(MathMax(1, PollSeconds)))
      return INIT_FAILED;

   Print("AZZAM_VIP: Receiver started. Trading actions are disabled in this connectivity build.");
   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   EventKillTimer();
}

//+------------------------------------------------------------------+
void OnTimer()
{
   if(g_busy) return;
   g_busy = true;
   PollBridge();
   g_busy = false;
}

//+------------------------------------------------------------------+
string AuthHeaders()
{
   return "Authorization: Bearer " + BridgeToken + "\r\n";
}

//+------------------------------------------------------------------+
bool HttpGet(string path, string &body, int &httpCode)
{
   char data[];
   char result[];
   string responseHeaders;
   ArrayResize(data, 0);
   ResetLastError();
   httpCode = WebRequest("GET", BridgeBaseURL + path, AuthHeaders(),
                         RequestTimeoutMs, data, result, responseHeaders);
   if(httpCode == -1)
   {
      Print("AZZAM_VIP WebRequest GET failed. Error=", GetLastError(),
            ". Add https://azzam-vip.onrender.com to MT5 WebRequest allowed URLs.");
      return false;
   }
   body = CharArrayToString(result, 0, -1, CP_UTF8);
   return (httpCode >= 200 && httpCode < 300);
}

//+------------------------------------------------------------------+
bool HttpPost(string path, string jsonBody, string &responseBody, int &httpCode)
{
   char data[];
   char result[];
   string responseHeaders;
   string headers = AuthHeaders() + "Content-Type: application/json\r\n";
   int n = StringToCharArray(jsonBody, data, 0, WHOLE_ARRAY, CP_UTF8);
   if(n > 0) ArrayResize(data, n - 1);
   ResetLastError();
   httpCode = WebRequest("POST", BridgeBaseURL + path, headers,
                         RequestTimeoutMs, data, result, responseHeaders);
   if(httpCode == -1)
   {
      Print("AZZAM_VIP WebRequest POST failed. Error=", GetLastError());
      return false;
   }
   responseBody = CharArrayToString(result, 0, -1, CP_UTF8);
   return (httpCode >= 200 && httpCode < 300);
}

//+------------------------------------------------------------------+
string JsonStringValue(string json, string key)
{
   string marker = "\"" + key + "\":";
   int p = StringFind(json, marker);
   if(p < 0) return "";
   p += StringLen(marker);
   while(p < StringLen(json) && (StringGetCharacter(json,p)==' ')) p++;
   if(p >= StringLen(json) || StringGetCharacter(json,p)!='"') return "";
   p++;
   int e = StringFind(json, "\"", p);
   if(e < 0) return "";
   return StringSubstr(json, p, e-p);
}

//+------------------------------------------------------------------+
long JsonLongValue(string json, string key)
{
   string marker = "\"" + key + "\":";
   int p = StringFind(json, marker);
   if(p < 0) return -1;
   p += StringLen(marker);
   while(p < StringLen(json) && StringGetCharacter(json,p)==' ') p++;
   int e = p;
   while(e < StringLen(json))
   {
      ushort c = StringGetCharacter(json,e);
      if((c<'0' || c>'9') && c!='-') break;
      e++;
   }
   if(e == p) return -1;
   return (long)StringToInteger(StringSubstr(json,p,e-p));
}

//+------------------------------------------------------------------+
int OpenPositionsCount()
{
   int count = 0;
   for(int i=PositionsTotal()-1; i>=0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket > 0) count++;
   }
   return count;
}

//+------------------------------------------------------------------+
string AccountReport()
{
   return "AZZAM_VIP MT5 connected\n"
          "Login: " + IntegerToString((long)AccountInfoInteger(ACCOUNT_LOGIN)) + "\n"
          "Server: " + AccountInfoString(ACCOUNT_SERVER) + "\n"
          "Symbol/chart: " + _Symbol + " M1\n"
          "Balance: " + DoubleToString(AccountInfoDouble(ACCOUNT_BALANCE),2) + "\n"
          "Equity: " + DoubleToString(AccountInfoDouble(ACCOUNT_EQUITY),2) + "\n"
          "Open positions: " + IntegerToString(OpenPositionsCount()) + "\n"
          "Receiver: ONLINE\n"
          "Trading execution: DISABLED pending connection test";
}

//+------------------------------------------------------------------+
void SendResult(long commandId, string message)
{
   // The current messages contain no JSON-special characters.
   string safeMessage = message;
   StringReplace(safeMessage, "\\", "/");
   StringReplace(safeMessage, "\"", "'");
   StringReplace(safeMessage, "\r", "");
   StringReplace(safeMessage, "\n", "\\n");
   string body = "{\"id\":" + IntegerToString(commandId) +
                 ",\"result\":{\"message\":\"" + safeMessage + "\"}}";
   string response;
   int code = 0;
   if(!HttpPost("/bridge/result", body, response, code))
      Print("AZZAM_VIP: result post failed. HTTP=", code, " body=", response);
}

//+------------------------------------------------------------------+
void PollBridge()
{
   string body;
   int code = 0;
   if(!HttpGet("/bridge/next", body, code))
   {
      if(code != 0) Print("AZZAM_VIP: bridge poll HTTP=", code, " body=", body);
      return;
   }
   if(StringFind(body, "\"command\":null") >= 0) return;
   long commandId = JsonLongValue(body, "id");
   string action = JsonStringValue(body, "action");
   if(commandId <= 0 || action == "")
   {
      Print("AZZAM_VIP: unreadable command response: ", body);
      return;
   }

   if(action == "STATUS" || action == "ACCOUNT")
      SendResult(commandId, AccountReport());
   else if(action == "PAUSE")
   {
      g_paused = true;
      SendResult(commandId, "تم إيقاف استقبال أوامر التنفيذ مؤقتاً. اتصال MT5 يعمل.");
   }
   else if(action == "RESUME")
   {
      g_paused = false;
      SendResult(commandId, "تم استئناف استقبال الأوامر. تنبيه: تنفيذ الصفقات ما زال معطلاً في إصدار فحص الاتصال.");
   }
   else
      SendResult(commandId, "وصل الأمر إلى خبير AZZAM_VIP، لكن نوع التنفيذ غير مفعّل في إصدار فحص الاتصال. لم يتم فتح أو تعديل أي صفقة.");
}
//+------------------------------------------------------------------+
