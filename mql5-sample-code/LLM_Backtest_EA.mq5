//+------------------------------------------------------------------+
//|                                              LLM_Backtest_EA.mq5  |
//|  Exemplo de uso da restmql_x64.dll para consultar uma LLM /       |
//|  "Hermes agent" via REST DURANTE O BACKTEST (Strategy Tester).    |
//|                                                                   |
//|  Pre-requisitos:                                                  |
//|   1) Copie restmql_x64.dll para MQL5\Libraries\                   |
//|   2) Tools > Options > Expert Advisors: "Allow DLL imports"       |
//|      (no Strategy Tester, marque "Allow DLL imports" tambem)      |
//+------------------------------------------------------------------+
#property copyright "Exemplo"
#property version   "1.00"

// As funcoes exportadas pela DLL. O Content-Type ja vai como
// application/json automaticamente em Post/PostJson.
#import "restmql_x64.dll"
   string Get(string url);
   string Post(string url, string data);
   string PostJson(string url, string jsonBody, string headers, int timeoutSeconds);
   string GetEx(string url, string headers, int timeoutSeconds);
#import

//--- Parametros de entrada
input string InpUrl     = "http://127.0.0.1:8090/decide"; // endpoint do agente/LLM
input string InpApiKey  = "";                              // opcional (x-api-key)
input int    InpTimeout = 60;                              // timeout por chamada (s)
input int    InpBars    = 50;                              // candles enviados como contexto

datetime g_lastBar = 0;

//+------------------------------------------------------------------+
int OnInit()
  {
   Print("LLM_Backtest_EA iniciado. Endpoint = ", InpUrl);
   return(INIT_SUCCEEDED);
  }
//+------------------------------------------------------------------+
void OnTick()
  {
   // Consulta a LLM apenas UMA VEZ por barra fechada.
   // (Chamar por tick deixaria o backtest inviavel em custo/tempo.)
   datetime t = iTime(_Symbol, _Period, 0);
   if(t == g_lastBar)
      return;
   g_lastBar = t;

   // 1) Monta o contexto de mercado como JSON usando SO barras ja fechadas
   //    (indices 1..InpBars) -> evita look-ahead bias.
   string candles = "";
   for(int i = InpBars; i >= 1; i--)
     {
      if(candles != "")
         candles += ",";
      candles += "{\"t\":"  + IntegerToString((long)iTime(_Symbol,_Period,i)) +
                 ",\"o\":"  + DoubleToString(iOpen (_Symbol,_Period,i), _Digits) +
                 ",\"h\":"  + DoubleToString(iHigh (_Symbol,_Period,i), _Digits) +
                 ",\"l\":"  + DoubleToString(iLow  (_Symbol,_Period,i), _Digits) +
                 ",\"c\":"  + DoubleToString(iClose(_Symbol,_Period,i), _Digits) + "}";
     }
   string body = "{\"symbol\":\"" + _Symbol + "\",\"timeframe\":\"" +
                 EnumToString((ENUM_TIMEFRAMES)_Period) + "\",\"candles\":[" + candles + "]}";

   // 2) Headers opcionais (ex.: autenticacao). Um por linha, "Nome: valor".
   string headers = "";
   if(InpApiKey != "")
      headers = "x-api-key: " + InpApiKey;

   // 3) Chamada SINCRONA: o EA espera a resposta do agente antes de seguir.
   //    Funciona no Strategy Tester porque a DLL e' nativa.
   string resp = PostJson(InpUrl, body, headers, InpTimeout);

   // 4) Tratamento de erro: a DLL retorna "ERROR: ..." em vez de travar.
   if(StringFind(resp, "ERROR:") == 0)
     {
      Print("Falha na chamada LLM: ", resp);
      return;
     }

   // 5) Interpreta a decisao. Ex.: agente responde {"action":"BUY"|"SELL"|"HOLD"}
   string action = ParseAction(resp);
   PrintFormat("Barra %s -> %s | raw: %s", TimeToString(t), action, resp);

   // 6) (Opcional) Executar a ordem conforme a decisao:
   //    #include <Trade\Trade.mqh>  +  CTrade trade;
   //    if(action=="BUY")  trade.Buy(0.10);
   //    if(action=="SELL") trade.Sell(0.10);
  }
//+------------------------------------------------------------------+
//| Parser minimo de JSON: extrai o valor textual de "action".       |
//| Para respostas complexas, use uma lib de JSON (ex.: JAson.mqh).  |
//+------------------------------------------------------------------+
string ParseAction(const string json)
  {
   int k = StringFind(json, "\"action\"");
   if(k < 0) return "HOLD";
   int c = StringFind(json, ":", k);
   if(c < 0) return "HOLD";
   int q1 = StringFind(json, "\"", c + 1);
   int q2 = (q1 < 0) ? -1 : StringFind(json, "\"", q1 + 1);
   if(q1 < 0 || q2 < 0) return "HOLD";
   return StringSubstr(json, q1 + 1, q2 - q1 - 1);
  }
//+------------------------------------------------------------------+
