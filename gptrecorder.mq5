





#property copyright "Copyright 2024, Antigravity"
#property link      "https://www.mql5.com"
#property version "1.803"
#property strict

#include <Trade\Trade.mqh> 
CTrade trade;

// [REGIME GATING] RESACA=ULTRA (WinScore gating by regime)
// 2026-02-06 - Integración desde regime_mapping_output.json
// RegimeScore = -ChopSmooth (Chop invertido); hysteresis on q1/q2
// WinScore = PC posterior (0..1). Fallback=0.50 si PC no disponible.
// ============================

input string Inp_RegimeGate = "--- Regime Gate (RESACA ULTRA) ---";
input bool   Inp_RegimeGate_Enable = true;

// RESACA mode: 1=OFF (no trade), 2=ULTRA (solo A+)
input int    Inp_RESACA_Mode = 2;

// Percentiles de gating por régimen (WinScore >= PCTL)
input double Inp_PCTL_RESACA = 0.95; // ULTRA
input double Inp_PCTL_NORMAL = 0.75;
input double Inp_PCTL_LIMPIO = 0.60;

// Regime update
input int    Inp_Regime_UpdateEveryMs = 1000;

// Regime thresholds (score = -ChopSmooth)
input double Inp_Regime_Q1 = -3.3275;
input double Inp_Regime_Q2 = -3.25;
input double Inp_Regime_HysUp   = 0.04869939006940597;
input double Inp_Regime_HysDown = 0.04869939006940597;

// Smoothing (simple IIR) para Chop. Si quieres exacto rolling, lo hacemos luego con buffer.
input double Inp_Regime_ChopAlpha = 0.20;

// debug
input bool   Inp_Regime_Log = true;

enum TMRegime { REGIME_RESACA=0, REGIME_NORMAL=1, REGIME_LIMPIO=2 };

struct RegimeState
{
  TMRegime regime;
  double   chopSmooth;
  long     lastUpdateMs;
  bool     inited;
};
RegimeState gReg = { REGIME_NORMAL, 0.0, 0, false };
// ============================
// [PATCH] 2026-02-01: Fix TT_TouchNow forward declaration to match implementation (prevents TT from never triggering).
// ============================


// ============================
// OpportunityMaster helpers: evita límite de argumentos en FileWrite() usando FileWriteString()
// ============================
string OM_S(string s)
{
   StringReplace(s,"\r"," ");
   StringReplace(s,"\n"," ");
   StringReplace(s,";",",");
   return s;
}
void OM_Add(string &line,const string v){ line += v; line += ";"; }
void OM_AddEmpty(string &line,const int n){ for(int i=0;i<n;i++) OM_Add(line,""); }
void OM_WriteLine(const string line)
{
   if(H_OppMaster==INVALID_HANDLE) return;
   FileWriteString(H_OppMaster, line+"\n");
}

// ----------------------------
// Utils
// ----------------------------
double Clamp01(double x){ if(x<0.0) return 0.0; if(x>1.0) return 1.0; return x; }



// ============================
// [VIRT_TT2_TOOLKIT] 2026-02-11
// - Captura DetectSnapshot intrabar (TT2_TOUCH) y calcula label WIN/LOSS (T100 antes que STOP)
// - 1 TT virtual activo: ignora OVERLAP
// - Escribe virt_tt2_dataset_*.csv en FILE_COMMON
// ============================
string VLBL = "VIRT_TT2";
string VTXT = "";
static int VSEQ = 0;

string VTimeTenth(const long tms)
{
   datetime ts=(datetime)(tms/1000);
   MqlDateTime dt; TimeToStruct(ts, dt);
   int tenth=(int)((tms%1000)/100);
   return StringFormat("%02d:%02d:%02d.%d", dt.hour, dt.min, dt.sec, tenth);
}

void VUI_Create()
{
   ObjectDelete(0, VLBL);
   ObjectCreate(0, VLBL, OBJ_LABEL, 0, 0, 0);
   ObjectSetInteger(0, VLBL, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, VLBL, OBJPROP_XDISTANCE, 10);
   ObjectSetInteger(0, VLBL, OBJPROP_YDISTANCE, 140);
   ObjectSetInteger(0, VLBL, OBJPROP_COLOR, clrWhite);
   ObjectSetInteger(0, VLBL, OBJPROP_FONTSIZE, 9);
   ObjectSetString (0, VLBL, OBJPROP_FONT, "Consolas");
   ObjectSetString (0, VLBL, OBJPROP_TEXT, "");
}

void VUI_Push(const string msg)
{
   if(!Inp_Virt_LogUI) return;
   VSEQ++;
   string full=StringFormat("#%d\n%s\n", VSEQ, msg);
   VTXT = full + "\n" + VTXT;
   if(StringLen(VTXT)>24000) VTXT=StringSubstr(VTXT,0,24000);
   if(ObjectFind(0,VLBL)<0) VUI_Create();
   ObjectSetString(0, VLBL, OBJPROP_TEXT, VTXT);
   ChartRedraw();
}

bool VAfterFirstTime(datetime barNow)
{
   MqlDateTime dt; TimeToStruct(barNow, dt);
   if(dt.hour < Inp_Virt_FirstHour) return false;
   if(dt.hour==Inp_Virt_FirstHour && dt.min < Inp_Virt_FirstMin) return false;
   return true;
}

// ---- dataset file ----
int VH = INVALID_HANDLE;
string VFile;
void VOpen()
{
   if(!Inp_VirtTT2_Enable) return;
   if(VH!=INVALID_HANDLE) return;
   string date=TimeToString(TimeCurrent(), TIME_DATE); StringReplace(date,".","");
   VFile = "virt_tt2_dataset_"+Symbol()+"_"+date+".csv";
   VH = FileOpen(VFile, FILE_WRITE|FILE_TXT|FILE_ANSI|FILE_SHARE_READ|FILE_COMMON);
   if(VH==INVALID_HANDLE){ Print("[VIRT] open fail ",VFile," err=",GetLastError()); return; }
   FileWriteString(VH,
      "TouchMSC;BarTime;Dir;Cut;T100;Stop;EntryMid;Bid;Ask;Mid;SpreadPts;TickRate;NetMove;PathLen;Chop;Intensity;Speed;Eff;Thr;Acc;AccSc;Coh;VolSurge;MomQual;Fatigue;ExitPress;Op;PreCohDelta;Reward;Risk;RR;Label;ResolveMSC;DurMS;MFE;MAE;Note\n");
   FileFlush(VH);
}

void VWrite(const string line)
{
   if(!Inp_VirtTT2_Enable) return;
   VOpen();
   if(VH==INVALID_HANDLE) return;
   FileWriteString(VH, line+"\n");
   FileFlush(VH);
}

// ---- virtual TT2 state ----
struct VirtTT2State
{
   bool   active;
   long   touch_msc;
   datetime bar_time;
   int    dir;        // +1 buy, -1 sell
   double cut, t100, stop;
   double entry_mid;
   // snapshot features
   double tickrate, netmove, pathlen, chop, intensity, speed, eff, thr, acc, accsc, coh, vol, mom, fat, exitp, op, precoh;
   double reward, risk, rr;
   // tracking
   double mfe, mae;
};

VirtTT2State VTT; // [FIX] sin initializer (evita 'too many initializers')
static datetime VTT_LastArmBar = 0; // [VIRT] 1 armado por vela


void VTT_Reset()
{
   ZeroMemory(VTT);
   VTT.active=false;
}

void VTT_Arm(MqlTick &tick, int dir, double cut, double t100, double stop, double reward, double risk, double rr)
{
   datetime barNow = iTime(_Symbol, PERIOD_M1, 0);
   if(!VAfterFirstTime(barNow))
   {
      VUI_Push(StringFormat("%s | IGNORE_PRESTART | TT2_TOUCH", VTimeTenth((long)tick.time_msc)));
      return;
   }

   if(VTT.active)
   {
      VUI_Push(StringFormat("%s | OVERLAP_IGNORED | bar=%s", VTimeTenth((long)tick.time_msc), TimeToString(barNow,TIME_MINUTES)));
      return;
   }

   VTT.active=true;
   VTT.touch_msc = (long)tick.time_msc;
   VTT.bar_time = barNow;
   VTT.dir=dir;
   VTT.cut=cut; VTT.t100=t100; VTT.stop=stop;
   VTT.entry_mid = 0.5*(tick.bid+tick.ask);

   // snapshot
   VTT.tickrate=Cur_TickRate; VTT.netmove=Cur_NetMove; VTT.pathlen=Cur_PathLen; VTT.chop=Cur_Chop; VTT.intensity=Cur_Intensity;
   VTT.speed=Cur_Speed; VTT.eff=Cur_Efficiency; VTT.thr=CalcThrust(Cur_Speed,Cur_Efficiency); VTT.acc=Cur_Accel; VTT.accsc=Cur_AccelScore;
   VTT.coh=Cur_Coherence; VTT.vol=Cur_VolumeSurge; VTT.mom=Cur_MomentumQuality; VTT.fat=Cur_FatigueScore; VTT.exitp=Cur_ExitPressure; VTT.op=Cur_OperatorPresence;
   VTT.precoh=TT_PreCohDelta;
   VTT.reward=reward; VTT.risk=risk; VTT.rr=rr;
   VTT.mfe=0.0; VTT.mae=0.0;

   VUI_Push(StringFormat("%s | ARM TT2 | bar=%s dir=%d Spd=%.2f Eff=%.3f Chop=%.2f Op=%.1f", VTimeTenth((long)tick.time_msc), TimeToString(barNow,TIME_MINUTES), dir, VTT.speed, VTT.eff, VTT.chop, VTT.op));
}

void VTT_Update(MqlTick &tick)
{
   if(!Inp_VirtTT2_Enable) return;
   if(!VTT.active) return;

   long now = (long)tick.time_msc;
   long dur = now - VTT.touch_msc;
   if(dur > (long)Inp_Virt_TimeoutSec*1000)
   {
      string line = StringFormat(
         "%I64d;%s;%d;%.2f;%.2f;%.2f;%.2f;%.2f;%.2f;%.2f;%.2f;%.1f;%.2f;%.2f;%.2f;%.1f;%.2f;%.3f;%.2f;%.3f;%.1f;%.1f;%.2f;%.1f;%.1f;%.1f;%.1f;%.1f;%.3f;%.2f;%.2f;%.2f;0;%I64d;%I64d;%.2f;%.2f;%s",
         VTT.touch_msc, TimeToString(VTT.bar_time,TIME_MINUTES), VTT.dir, VTT.cut, VTT.t100, VTT.stop,
         VTT.entry_mid, tick.bid, tick.ask, 0.5*(tick.bid+tick.ask), (tick.ask-tick.bid)/_Point,
         VTT.tickrate, VTT.netmove, VTT.pathlen, VTT.chop, VTT.intensity,
         VTT.speed, VTT.eff, VTT.thr, VTT.acc, VTT.accsc, VTT.coh,
         VTT.vol, VTT.mom, VTT.fat, VTT.exitp, VTT.op,
         VTT.precoh,
         VTT.reward, VTT.risk, VTT.rr,
         now, dur, VTT.mfe, VTT.mae,
         "TIMEOUT"
      );
      VWrite(line);
      VTT_Reset();
      return;
   }

   double mid = 0.5*(tick.bid+tick.ask);
   double pnl = (VTT.dir>0 ? (mid - VTT.entry_mid) : (VTT.entry_mid - mid));
   if(pnl > VTT.mfe) VTT.mfe = pnl;
   if(pnl < -VTT.mae) VTT.mae = -pnl;

   bool hit_target=false, hit_stop=false;
   if(VTT.dir>0)
   {
      if(tick.bid >= VTT.t100) hit_target=true;
      if(tick.bid <= VTT.stop) hit_stop=true;
   }
   else
   {
      if(tick.ask <= VTT.t100) hit_target=true;
      if(tick.ask >= VTT.stop) hit_stop=true;
   }

   if(hit_target || hit_stop)
   {
      int label = (hit_target && !hit_stop) ? 1 : (hit_stop && !hit_target ? -1 : (hit_target?1:-1));
      string note = (label==1?"WIN_T100":"LOSS_STOP");
      string line = StringFormat(
         "%I64d;%s;%d;%.2f;%.2f;%.2f;%.2f;%.2f;%.2f;%.2f;%.2f;%.1f;%.2f;%.2f;%.2f;%.1f;%.2f;%.3f;%.2f;%.3f;%.1f;%.1f;%.2f;%.1f;%.1f;%.1f;%.1f;%.1f;%.3f;%.2f;%.2f;%.2f;%d;%I64d;%I64d;%.2f;%.2f;%s",
         VTT.touch_msc, TimeToString(VTT.bar_time,TIME_MINUTES), VTT.dir, VTT.cut, VTT.t100, VTT.stop,
         VTT.entry_mid, tick.bid, tick.ask, mid, (tick.ask-tick.bid)/_Point,
         VTT.tickrate, VTT.netmove, VTT.pathlen, VTT.chop, VTT.intensity,
         VTT.speed, VTT.eff, VTT.thr, VTT.acc, VTT.accsc, VTT.coh,
         VTT.vol, VTT.mom, VTT.fat, VTT.exitp, VTT.op,
         VTT.precoh,
         VTT.reward, VTT.risk, VTT.rr,
         label, now, dur, VTT.mfe, VTT.mae, note
      );
      VWrite(line);
      VUI_Push(StringFormat("%s | RESOLVE %s | dur=%dms", VTimeTenth(now), note, (int)dur));
      VTT_Reset();
   }
}

// ============================
// [VIRT_TT2_TOOLKIT] END
// ============================
// ----------------------------
// Regime helpers
// ----------------------------
double RegimeScore_FromChopSmooth()
{
  // invertRegime=true => score = -ChopSmooth (más alto => más limpio)
  return -gReg.chopSmooth;
}

double Regime_GetPctl(TMRegime r)
{
  if(r==REGIME_RESACA) return Inp_PCTL_RESACA;
  if(r==REGIME_NORMAL) return Inp_PCTL_NORMAL;
  return Inp_PCTL_LIMPIO;
}

void Regime_UpdateIfNeeded(const MqlTick &tick)
{
  if(!Inp_RegimeGate_Enable) return;

  long now = (long)tick.time_msc;
  if(gReg.lastUpdateMs>0 && (now - gReg.lastUpdateMs) < Inp_Regime_UpdateEveryMs)
    return;

  // Smooth Chop
  double chopNow = Cur_Chop; // ya calculado en CalculateMetrics()
  if(!gReg.inited)
  {
    gReg.chopSmooth = chopNow;
    gReg.inited = true;
  }
  else
  {
    double a = Clamp01(Inp_Regime_ChopAlpha);
    gReg.chopSmooth = a*chopNow + (1.0-a)*gReg.chopSmooth;
  }

  double s = RegimeScore_FromChopSmooth();

  // State machine con histéresis
  if(gReg.regime == REGIME_RESACA)
  {
    if(s > (Inp_Regime_Q1 + Inp_Regime_HysUp))
      gReg.regime = REGIME_NORMAL;
  }
  else if(gReg.regime == REGIME_NORMAL)
  {
    if(s < (Inp_Regime_Q1 - Inp_Regime_HysDown))
      gReg.regime = REGIME_RESACA;
    else if(s > (Inp_Regime_Q2 + Inp_Regime_HysUp))
      gReg.regime = REGIME_LIMPIO;
  }
  else // LIMPIO
  {
    if(s < (Inp_Regime_Q2 - Inp_Regime_HysDown))
      gReg.regime = REGIME_NORMAL;
  }

  gReg.lastUpdateMs = now;

  if(Inp_Regime_Log)
  {
    static long lastLog=0;
    if(now-lastLog>3000)
    {
      lastLog=now;
      string r = (gReg.regime==REGIME_RESACA?"RESACA":(gReg.regime==REGIME_NORMAL?"NORMAL":"LIMPIO"));
      Print(StringFormat("[REGIME] r=%s Chop=%.2f ChopSm=%.2f Score=%.3f", r, Cur_Chop, gReg.chopSmooth, s));
    }
  }
}

// ----------------------------
// WinScore (0..1) desde PC posterior
// ----------------------------
double WinScore_TT2()
{
  // TT2: SpeedDir, PreCohDelta, OpPresence
  if(Inp_PC_Enable && PC_TT2_Loaded)
  {
    double prior = Inp_PC_Prior;
    double speedDir = Cur_Speed * (double)TT2_PrevDir;
    double preCoh = TT_PreCohDelta;
    double op = Cur_OperatorPresence;
    return Clamp01( PC_Posterior_TT2(prior, speedDir, preCoh, op) );
  }
  return 0.50;
}

double WinScore_FOT(const bool flip, const double brakeDrop)
{
  // FOT: Flip, Brake, OpPresence
  if(Inp_PC_Enable && PC_FOT_Loaded)
  {
    double prior = Inp_PC_Prior;
    double post = PC_Posterior_FOT(prior, (flip?1.0:0.0), brakeDrop, Cur_OperatorPresence);
    return Clamp01(post);
  }
  return 0.50;
}

bool PassRegimeGate(const double winScore)
{
  if(!Inp_RegimeGate_Enable) return true;

  // RESACA OFF => nunca trade
  if(gReg.regime==REGIME_RESACA && Inp_RESACA_Mode==1)
    return false;

  double pctl = Regime_GetPctl(gReg.regime);
  bool ok = (winScore >= pctl);

  if(Inp_Regime_Log && !ok)
  {
    string r = (gReg.regime==REGIME_RESACA?"RESACA":(gReg.regime==REGIME_NORMAL?"NORMAL":"LIMPIO"));
    Print(StringFormat("[REGIME GATE] BLOCK r=%s win=%.3f < pctl=%.2f", r, winScore, pctl));
  }
  return ok;
}
// ============================
// [PATCH] 2026-02-03: Helpers TT2 Runner Trail (rounding + safe modify)
// ============================
double RoundToTradeTick(double price)
{
   double ts = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(ts <= 0) ts = _Point;
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   return NormalizeDouble(MathRound(price/ts)*ts, digits);
}

bool TT2_ModifySL(const double sl)
{
   if(!Pos_Active) return false;
   if(sl <= 0.0) return false;
   ResetLastError();
   bool ok = trade.PositionModify(Pos_Ticket, sl, 0);
   if(!ok)
   {
      int e1 = GetLastError();
      ResetLastError();
      bool ok2 = trade.PositionModify(_Symbol, sl, 0);
      if(!ok2 && Inp_TT_Runner_Log)
         Print(StringFormat("[TT2 Runner] PositionModify failed ticket=%I64u sl=%.2f err1=%d err2=%d", (long)Pos_Ticket, sl, e1, GetLastError()));
      return ok2;
   }
   return ok;
}

// ============================
// [DECISION_FINAL] 2026-02-04: Decision_Final.csv (determinista por cierre de vela M1)
// - FILE_COMMON
// - 1 fila por EventKey
// - WIN = TradeProfitPts > 0 (se evalúa fuera, en análisis)
// ============================
input bool   Inp_DecisionFinal_Enable = true;
input string Inp_RunID = "AUTO";      // opcional: si vacío/AUTO, se autogenera
input string Inp_SetName = "";         // opcional: nombre del set

int    H_DecFinal = INVALID_HANDLE;
string FileDecFinalName;
long   DF_LastTickMSC = 0;

string DF_S(string s)
{
   StringReplace(s, "\r", " ");
   StringReplace(s, "\n", " ");
   StringReplace(s, ";", ",");
   return s;
}

// hash simple FNV-1a 32-bit
uint DF_FNV1a(const string s)
{
   uint h = 2166136261;
   for(int i=0;i<StringLen(s); i++)
   {
      uchar c = (uchar)StringGetCharacter(s, i);
      h ^= c;
      h *= 16777619;
   }
   return h;
}

string DF_AutoRunID()
{
   string symbol = Symbol();
   string date = TimeToString(TimeCurrent(), TIME_DATE);
   StringReplace(date, ".", "");
   // modelo/spread no accesibles de forma portable => vacío
   return symbol + "_" + date + "_1430-1600";
}

string DF_SetHash()
{
   // [HOTFIX] Hash desactivado para evitar errores de compilación en StringFormat/escapes.
   // No afecta al trading ni al determinismo de Decision_Final.
   return "NOHASH";
}


string DF_FileName()
{
   string symbol = Symbol();
   string date = TimeToString(TimeCurrent(), TIME_DATE);
   StringReplace(date, ".", "");
   return "decision_final_" + symbol + "_" + date + ".csv";
}

void DF_OpenIfNeeded()
{
   if(!Inp_DecisionFinal_Enable) return;
   if(H_DecFinal != INVALID_HANDLE) return;
   FileDecFinalName = DF_FileName();
   H_DecFinal = FileOpen(FileDecFinalName,
                         FILE_WRITE|FILE_CSV|FILE_ANSI|FILE_SHARE_READ|FILE_COMMON,
                         ';');
   if(H_DecFinal == INVALID_HANDLE)
   {
      Print("[DecisionFinal] ERROR: No se pudo abrir ", FileDecFinalName, " err=", GetLastError());
      return;
   }

   // header
   string h = "RunID;CodeVersion;CodeHash;SetName;SetHash;Symbol;Timeframe;DataRange;Model;SpreadModel;";
   h += "EventType;EventKey;EventID;ParentKey;ParentID;";
   h += "DetectTimeMSC;DecisionTimeMSC;BarTime;";
   h += "Dir;Cut;T100;Stop;EntryPrice;SL_Price;TP_Price;Lots;";
   h += "FinalDecision;FinalBlockReason;";
   h += "Gate_SessionOK;Gate_OneTradePerM1_OK;Gate_SniperCooldownOK;Gate_SpreadOK;Gate_RR_OK;Gate_Fire_OK;Gate_PC_OK;Gate_TrendOK;Gate_FatigueOK;Gate_PostTT_CooldownOK;";
   h += "RiskPts;RewardPts;RR;Spd;Eff;Thr;Acc;Coh;Chop;Op;PC_Prior;PC_Post;PC_Gain;";
   h += "Ticket;TradeRetcode;TradeError";

   FileWriteString(H_DecFinal, h + "\n");
   FileFlush(H_DecFinal);
   Print(">>> Decision_Final CSV ON: ", FileDecFinalName);
}

void DF_Close()
{
   if(H_DecFinal != INVALID_HANDLE) FileClose(H_DecFinal);
   H_DecFinal = INVALID_HANDLE;
}

// --- estructura de evento final ---
struct DF_Event
{
   bool   active;
   string eventType;
   string eventKey;
   long   eventID;
   string parentKey;
   long   parentID;
   long   detectMSC;
   long   decisionMSC;
   datetime barTime;
   int    dir;
   double cut, t100, stop;
   double entryPrice, slPrice, tpPrice;
   double lots;
   string finalDecision;   // "OPEN" / "BLOCK"
   string blockReason;

   // gates
   int gateSessionOK;
   int gateOneTradePerM1_OK;
   int gateSniperCooldownOK;
   int gateSpreadOK;
   int gateRR_OK;
   int gateFire_OK;
   int gatePC_OK;
   int gateTrendOK;
   int gateFatigueOK;
   int gatePostTT_CooldownOK;

   // values
   double riskPts, rewardPts, rr;
   double spd, eff, thr, acc, coh, chop, op;
   double pcPrior, pcPost, pcGain;

   // trade
   long ticket;
   int  retcode;
   int  err;
};

DF_Event DF_Ev[256];
string   DF_TT2_CurrentKey = "";   // contexto TT2 dentro de la vela
string DF_FOT_CurrentKey = ""; // contexto FOT dentro de la vela
string   DF_OpenContextKey = "";   // clave asociada al OpenPosition
string   DF_OpenContextType = "";  // "TT2"/"FOT"/"FOT256"

int DF_FindSlotByKey(const string key)
{
   for(int i=0;i<256;i++) if(DF_Ev[i].active && DF_Ev[i].eventKey==key) return i;
   return -1;
}

int DF_FindFreeSlot()
{
   for(int i=0;i<256;i++) if(!DF_Ev[i].active) return i;
   return -1;
}

string DF_BarTimeStr(datetime bt)
{
   return TimeToString(bt, TIME_MINUTES);
}

string DF_BuildKey_TT2(datetime bt,int dir,double cut,double t100,double stop)
{
   string date = TimeToString(bt, TIME_DATE);
   StringReplace(date, ".", "");
   return StringFormat("%s|%s|%s|TT2|%d|%.2f|%.2f|%.2f", Symbol(), date, DF_BarTimeStr(bt), dir, cut, t100, stop);
}

string DF_BuildKey_FOT(datetime bt,int dir,double anchor,double entry)
{
   string date = TimeToString(bt, TIME_DATE);
   StringReplace(date, ".", "");
   return StringFormat("%s|%s|%s|FOT|%d|%.2f|%.2f", Symbol(), date, DF_BarTimeStr(bt), dir, anchor, entry);
}


void DF_StartFOT(const long detectMSC, datetime bt, int dir, double anchor, double entry)
{
   if(!Inp_DecisionFinal_Enable) return;
   DF_OpenIfNeeded();
   if(H_DecFinal==INVALID_HANDLE) return;

   string key = DF_BuildKey_FOT(bt, dir, anchor, entry);
   int idx = DF_FindSlotByKey(key);
   if(idx < 0)
   {
      int s = DF_FindFreeSlot();
      if(s < 0) return;
      DF_Ev[s].active=true;
      DF_Ev[s].eventType="FOT";
      DF_Ev[s].eventKey=key;
      DF_Ev[s].eventID=0;
      DF_Ev[s].parentKey="";
      DF_Ev[s].parentID=0;
      DF_Ev[s].detectMSC=detectMSC;
      DF_Ev[s].decisionMSC=0;
      DF_Ev[s].barTime=bt;
      DF_Ev[s].dir=dir;
      DF_Ev[s].cut=anchor;
      DF_Ev[s].t100=0.0;
      DF_Ev[s].stop=0.0;
      DF_Ev[s].entryPrice=entry;
      DF_Ev[s].slPrice=0.0;
      DF_Ev[s].tpPrice=0.0;
      DF_Ev[s].lots=Inp_Lots;
      DF_Ev[s].finalDecision="";
      DF_Ev[s].blockReason="";

      DF_Ev[s].gateSessionOK=(int)IsSession;
      DF_Ev[s].gateOneTradePerM1_OK=1;
      DF_Ev[s].gateSniperCooldownOK=1;
      DF_Ev[s].gateSpreadOK=1;
      DF_Ev[s].gateRR_OK=0;
      DF_Ev[s].gateFire_OK=0;
      DF_Ev[s].gatePC_OK=0;
      DF_Ev[s].gateTrendOK=1;
      DF_Ev[s].gateFatigueOK=1;
      DF_Ev[s].gatePostTT_CooldownOK=1;

      DF_Ev[s].riskPts=0; DF_Ev[s].rewardPts=0; DF_Ev[s].rr=0;
      DF_Ev[s].spd=Cur_Speed; DF_Ev[s].eff=Cur_Efficiency; DF_Ev[s].thr=CalcThrust(Cur_Speed,Cur_Efficiency);
      DF_Ev[s].acc=Cur_Accel; DF_Ev[s].coh=Cur_Coherence; DF_Ev[s].chop=Cur_Chop; DF_Ev[s].op=Cur_OperatorPresence;
      DF_Ev[s].pcPrior=0; DF_Ev[s].pcPost=0; DF_Ev[s].pcGain=0;

      DF_Ev[s].ticket=0; DF_Ev[s].retcode=0; DF_Ev[s].err=0;
   }
   DF_FOT_CurrentKey = key;
}
void DF_StartTT2(const long detectMSC, datetime bt, int dir, double cut)
{
   if(!Inp_DecisionFinal_Enable) return;
   DF_OpenIfNeeded();
   if(H_DecFinal==INVALID_HANDLE) return;

   // t100/stop aún pueden estar en 0; se rellenan con DF_UpdateTT2Geom
   double t100 = 0.0;
   double stop = 0.0;
   string key = DF_BuildKey_TT2(bt, dir, cut, t100, stop);

   int idx = DF_FindSlotByKey(key);
   if(idx<0)
   {
      int s = DF_FindFreeSlot();
      if(s<0) return;
      DF_Ev[s].active=true;
      DF_Ev[s].eventType="TT2";
      DF_Ev[s].eventKey=key;
      DF_Ev[s].eventID=0;
      DF_Ev[s].parentKey="";
      DF_Ev[s].parentID=0;
      DF_Ev[s].detectMSC=detectMSC;
      DF_Ev[s].decisionMSC=0;
      DF_Ev[s].barTime=bt;
      DF_Ev[s].dir=dir;
      DF_Ev[s].cut=cut;
      DF_Ev[s].t100=t100;
      DF_Ev[s].stop=stop;
      DF_Ev[s].entryPrice=0;
      DF_Ev[s].slPrice=0;
      DF_Ev[s].tpPrice=0;
      DF_Ev[s].lots=Inp_Lots;
      DF_Ev[s].finalDecision="";
      DF_Ev[s].blockReason="";
      DF_Ev[s].gateSessionOK= (int)IsSession;
      DF_Ev[s].gateOneTradePerM1_OK=1;
      DF_Ev[s].gateSniperCooldownOK=1;
      DF_Ev[s].gateSpreadOK=1;
      DF_Ev[s].gateRR_OK=0;
      DF_Ev[s].gateFire_OK=0;
      DF_Ev[s].gatePC_OK=0;
      DF_Ev[s].gateTrendOK=1;
      DF_Ev[s].gateFatigueOK=1;
      DF_Ev[s].gatePostTT_CooldownOK=1;
      DF_Ev[s].riskPts=0; DF_Ev[s].rewardPts=0; DF_Ev[s].rr=0;
      DF_Ev[s].spd=Cur_Speed; DF_Ev[s].eff=Cur_Efficiency; DF_Ev[s].thr=CalcThrust(Cur_Speed,Cur_Efficiency);
      DF_Ev[s].acc=Cur_Accel; DF_Ev[s].coh=Cur_Coherence; DF_Ev[s].chop=Cur_Chop; DF_Ev[s].op=Cur_OperatorPresence;
      DF_Ev[s].pcPrior=0; DF_Ev[s].pcPost=0; DF_Ev[s].pcGain=0;
      DF_Ev[s].ticket=0; DF_Ev[s].retcode=0; DF_Ev[s].err=0;
   }

   DF_TT2_CurrentKey = key;
}

void DF_UpdateTT2Geom(datetime bt,int dir,double cut,double t100,double stop)
{
   // actualizar key: si antes era t100/stop=0, necesitamos migrar al key final
   if(!Inp_DecisionFinal_Enable) return;

   string key0 = DF_TT2_CurrentKey;
   if(key0=="") return;

   int idx = DF_FindSlotByKey(key0);
   if(idx<0) return;

   string key = DF_BuildKey_TT2(bt, dir, cut, t100, stop);
   if(key != key0)
   {
      // migrar
      DF_Ev[idx].eventKey = key;
      DF_TT2_CurrentKey = key;
   }
   DF_Ev[idx].cut=cut;
   DF_Ev[idx].t100=t100;
   DF_Ev[idx].stop=stop;
}

void DF_UpdateTT2Gates(const string key,
                       int gateFire,int gateRR,int gatePC,int gateTrend,
                       double reward,double risk,double rr,
                       double pcPrior,double pcPost,double pcGain)
{
   if(!Inp_DecisionFinal_Enable) return;
   int idx = DF_FindSlotByKey(key);
   if(idx<0) return;
   DF_Ev[idx].gateFire_OK = gateFire;
   DF_Ev[idx].gateRR_OK   = gateRR;
   DF_Ev[idx].gatePC_OK   = gatePC;
   DF_Ev[idx].gateTrendOK = gateTrend;
   DF_Ev[idx].rewardPts = reward;
   DF_Ev[idx].riskPts = risk;
   DF_Ev[idx].rr = rr;
   DF_Ev[idx].spd=Cur_Speed; DF_Ev[idx].eff=Cur_Efficiency; DF_Ev[idx].thr=CalcThrust(Cur_Speed,Cur_Efficiency);
   DF_Ev[idx].acc=Cur_Accel; DF_Ev[idx].coh=Cur_Coherence; DF_Ev[idx].chop=Cur_Chop; DF_Ev[idx].op=Cur_OperatorPresence;
   DF_Ev[idx].pcPrior=pcPrior; DF_Ev[idx].pcPost=pcPost; DF_Ev[idx].pcGain=pcGain;
}

void DF_MarkBlock(const string key,const string reason)
{
   if(!Inp_DecisionFinal_Enable) return;
   int idx = DF_FindSlotByKey(key);
   if(idx<0) return;
   if(DF_Ev[idx].finalDecision=="OPEN") return; // no sobreescribir
   DF_Ev[idx].finalDecision = "BLOCK";
   DF_Ev[idx].blockReason = DF_S(reason);
   DF_Ev[idx].decisionMSC = DF_LastTickMSC;
}

void DF_MarkOpenSuccess(const string key,long ticket,int retcode,int err,double entry,double sl,double tp)
{
   if(!Inp_DecisionFinal_Enable) return;

   int idx = DF_FindSlotByKey(key);
   if(idx < 0)
   {
      int s = DF_FindFreeSlot();
      if(s < 0) return;
      DF_Ev[s].active=true;
      DF_Ev[s].eventType=(DF_OpenContextType!=""?DF_OpenContextType:"UNKNOWN");
      DF_Ev[s].eventKey=key;
      DF_Ev[s].eventID=0;
      DF_Ev[s].parentKey="";
      DF_Ev[s].parentID=0;
      DF_Ev[s].detectMSC=DF_LastTickMSC;
      DF_Ev[s].decisionMSC=DF_LastTickMSC;
      DF_Ev[s].barTime=iTime(_Symbol, PERIOD_M1, 0);
      DF_Ev[s].dir=0;
      DF_Ev[s].cut=0; DF_Ev[s].t100=0; DF_Ev[s].stop=0;
      DF_Ev[s].entryPrice=0; DF_Ev[s].slPrice=0; DF_Ev[s].tpPrice=0;
      DF_Ev[s].lots=Inp_Lots;
      DF_Ev[s].finalDecision="";
      DF_Ev[s].blockReason="";
      DF_Ev[s].gateSessionOK=(int)IsSession;
      DF_Ev[s].gateOneTradePerM1_OK=1;
      DF_Ev[s].gateSniperCooldownOK=1;
      DF_Ev[s].gateSpreadOK=1;
      DF_Ev[s].gateRR_OK=0;
      DF_Ev[s].gateFire_OK=0;
      DF_Ev[s].gatePC_OK=0;
      DF_Ev[s].gateTrendOK=1;
      DF_Ev[s].gateFatigueOK=1;
      DF_Ev[s].gatePostTT_CooldownOK=1;
      DF_Ev[s].riskPts=0; DF_Ev[s].rewardPts=0; DF_Ev[s].rr=0;
      DF_Ev[s].spd=Cur_Speed; DF_Ev[s].eff=Cur_Efficiency; DF_Ev[s].thr=CalcThrust(Cur_Speed, Cur_Efficiency);
      DF_Ev[s].acc=Cur_Accel; DF_Ev[s].coh=Cur_Coherence; DF_Ev[s].chop=Cur_Chop; DF_Ev[s].op=Cur_OperatorPresence;
      DF_Ev[s].pcPrior=0; DF_Ev[s].pcPost=0; DF_Ev[s].pcGain=0;
      DF_Ev[s].ticket=0; DF_Ev[s].retcode=0; DF_Ev[s].err=0;
      idx=s;
   }

   DF_Ev[idx].blockReason = "";
   DF_Ev[idx].finalDecision = "OPEN";
   DF_Ev[idx].ticket = ticket;
   DF_Ev[idx].retcode = retcode;
   DF_Ev[idx].err = err;
   DF_Ev[idx].entryPrice = entry;
   DF_Ev[idx].slPrice = sl;
   DF_Ev[idx].tpPrice = tp;
   DF_Ev[idx].decisionMSC = DF_LastTickMSC;
}


void DF_WriteRow(const DF_Event &e)
{
   if(!Inp_DecisionFinal_Enable) return;
   DF_OpenIfNeeded();
   if(H_DecFinal==INVALID_HANDLE) return;

   string runID = Inp_RunID;
   if(runID=="" || runID=="AUTO") runID = DF_AutoRunID();

   string line="";
   // run
   OM_Add(line, DF_S(runID));
   OM_Add(line, "1.803");
   OM_Add(line, "");
   OM_Add(line, DF_S(Inp_SetName));
   OM_Add(line, DF_SetHash());
   OM_Add(line, Symbol());
   OM_Add(line, "M1");
   OM_Add(line, ""); // DataRange
   OM_Add(line, ""); // Model
   OM_Add(line, ""); // SpreadModel

   // event identity
   OM_Add(line, e.eventType);
   OM_Add(line, DF_S(e.eventKey));
   OM_Add(line, IntegerToString((long)e.eventID));
   OM_Add(line, DF_S(e.parentKey));
   OM_Add(line, IntegerToString((long)e.parentID));

   // timing
   OM_Add(line, IntegerToString((long)e.detectMSC));
   OM_Add(line, IntegerToString((long)e.decisionMSC));
   OM_Add(line, DF_BarTimeStr(e.barTime));

   // geometry
   OM_Add(line, IntegerToString(e.dir));
   OM_Add(line, DoubleToString(e.cut,2));
   OM_Add(line, DoubleToString(e.t100,2));
   OM_Add(line, DoubleToString(e.stop,2));
   OM_Add(line, DoubleToString(e.entryPrice,2));
   OM_Add(line, DoubleToString(e.slPrice,2));
   OM_Add(line, DoubleToString(e.tpPrice,2));
   OM_Add(line, DoubleToString(e.lots,2));

   // final
   OM_Add(line, e.finalDecision);
   OM_Add(line, DF_S(e.blockReason));

   // gates
   OM_Add(line, IntegerToString(e.gateSessionOK));
   OM_Add(line, IntegerToString(e.gateOneTradePerM1_OK));
   OM_Add(line, IntegerToString(e.gateSniperCooldownOK));
   OM_Add(line, IntegerToString(e.gateSpreadOK));
   OM_Add(line, IntegerToString(e.gateRR_OK));
   OM_Add(line, IntegerToString(e.gateFire_OK));
   OM_Add(line, IntegerToString(e.gatePC_OK));
   OM_Add(line, IntegerToString(e.gateTrendOK));
   OM_Add(line, IntegerToString(e.gateFatigueOK));
   OM_Add(line, IntegerToString(e.gatePostTT_CooldownOK));

   // values
   OM_Add(line, DoubleToString(e.riskPts,2));
   OM_Add(line, DoubleToString(e.rewardPts,2));
   OM_Add(line, DoubleToString(e.rr,2));
   OM_Add(line, DoubleToString(e.spd,2));
   OM_Add(line, DoubleToString(e.eff,3));
   OM_Add(line, DoubleToString(e.thr,2));
   OM_Add(line, DoubleToString(e.acc,3));
   OM_Add(line, DoubleToString(e.coh,1));
   OM_Add(line, DoubleToString(e.chop,2));
   OM_Add(line, DoubleToString(e.op,1));
   OM_Add(line, DoubleToString(e.pcPrior,2));
   OM_Add(line, DoubleToString(e.pcPost,2));
   OM_Add(line, DoubleToString(e.pcGain,2));

   // trade
   OM_Add(line, IntegerToString((long)e.ticket));
   OM_Add(line, IntegerToString(e.retcode));
   line += IntegerToString(e.err);

   FileWriteString(H_DecFinal, line + "\n");
}

void DF_FlushBar(datetime prevBar)
{
   if(!Inp_DecisionFinal_Enable) return;
   for(int i=0;i<256;i++)
   {
      if(!DF_Ev[i].active) continue;
      if(DF_Ev[i].barTime != prevBar) continue;

      // si no se decidió, bloquear por defecto
      if(DF_Ev[i].finalDecision=="")
      {
         DF_Ev[i].finalDecision = "BLOCK";
         if(DF_Ev[i].blockReason=="") DF_Ev[i].blockReason = "NO_OPEN_BY_BAR_CLOSE";
         DF_Ev[i].decisionMSC = DF_LastTickMSC;
      }

      DF_WriteRow(DF_Ev[i]);
      DF_Ev[i].active=false;
   }
   if(H_DecFinal!=INVALID_HANDLE) FileFlush(H_DecFinal);
}

void DF_OnNewBar(datetime bar0)
{
   // se llama al detectar nueva vela M1; bar0 es la nueva vela => flush de la anterior
   datetime prevBar = iTime(_Symbol, PERIOD_M1, 1);
   if(prevBar==0) return;
   DF_FlushBar(prevBar);
}

// ============================
// [DECISION_FINAL] END
// ============================


input string   Inp_Session   = "--- Configuraci  n Sesi  n ---";
input int      Inp_StartHour_Broker = 14;      
input int      Inp_StartMin_Broker  = 29;      
input int      Inp_EndHour_Broker   = 16;      

input int Inp_EndMin_Broker = 0;
input string Inp_SessionTrace = "--- Session Trace (14:30-16:00) ---";
input bool Inp_SessionTrace_Enable = false;
input int  Inp_SessionTrace_StartHour = 14;
input int  Inp_SessionTrace_StartMin  = 30;
input int  Inp_SessionTrace_EndHour   = 16;
input int  Inp_SessionTrace_EndMin    = 0;
input int  Inp_SessionTrace_MinEveryMs = 50; // throttle: min 50ms
input double Inp_SessionTrace_EpsPrice = 0.25; // 1 tick MNQ
input double Inp_SessionTrace_EpsMetric = 0.05; // eps métricas
input bool     Inp_AutoTrade_ON     = true;
input bool Inp_VirtTT2_Enable = true;
input bool Inp_VirtTT2_NoTrade = true;
input int  Inp_Virt_FirstHour = 14;
input int  Inp_Virt_FirstMin  = 30;
input int  Inp_Virt_TimeoutSec = 180;
input bool Inp_Virt_LogUI = true;

// [PATCH] REAL-ONLY: SimOnly eliminado. Este EA SIEMPRE opera en backtest/real cuando Inp_AutoTrade_ON=true.
const bool Inp_SimOnly = false;
    
input double   Inp_Lots             = 1.0;     

input string   Inp_Params    = "--- Par  metros Burbujeo ---";
input int      Inp_WindowMs  = 800;     
input int      Inp_TicksBuf  = 2000;    
    





input string Inp_SpreadRefine = "--- Spread Refinement (Energy Smooth) ---";
input int    Inp_EnergySmoothMode = 1; 
input double Inp_EnergyEMA_AlphaBase = 0.18; 
input double Inp_EnergySpreadK = 0.35; 
input double Inp_EnergyAlphaMin = 0.03; 
input double Inp_EnergyAlphaMax = 0.45; 
input int    Inp_EnergyKAMA_Fast = 2;   
input int    Inp_EnergyKAMA_Slow = 30;  



input string Inp_Burst = "--- BurstGate (Operator/Burst) ---";
input bool   Inp_Burst_Enable = true;
input int    Inp_Burst_MinTicks = 80;      
input double Inp_Burst_ScoreMin = 0.66;    
input double Inp_Burst_EffRelief = 0.10;   
input double Inp_Burst_EffFloor  = 0.11;   
input double Inp_Burst_MinCoh    = 40.0;   
input double Inp_Burst_MinSpeed  = 3.0;    
input double Inp_Burst_MaxChop   = 12.0;   
input bool   Inp_Burst_Log       = true;   



input string Inp_TTRunner = "--- TT Runner (Condicionado) ---";
input bool   Inp_TT_Runner_Enable = true;
input double Inp_TT_Runner_MinOp   = 70.0;   
input double Inp_TT_Runner_MinCoh  = 40.0;   
input double Inp_TT_Runner_MaxChop = 7.5;    
input int    Inp_TT_Runner_ConfirmMs = 800;  
input double Inp_TT_Runner_ExitOp   = 55.0;  
input double Inp_TT_Runner_ExitCoh  = 35.0;  
input double Inp_TT_Runner_ExitChop = 10.0;  
input int    Inp_TT_Runner_ExitHoldMs = 1200; 
input bool   Inp_TT_Runner_Log      = true;


input bool Inp_TT_Giveback_Enable = true; 
input double Inp_TT_Giveback_MinMFE        = 15.0;
input double Inp_TT_Giveback_DDFraction    = 0.55;
input double Inp_TT_Giveback_MinDDPts      = 8.0;
input double Inp_TT_Giveback_MinOppSpeed   = 6.0;
input int    Inp_TT_Giveback_PersistMs     = 650;
input double Inp_TT_Giveback_LockOffsetPts = 5.0;   
input bool   Inp_TT_Giveback_Log           = true;



input bool   Inp_TT_SpikeLock_Enable        = false;
input double Inp_TT_SpikeLock_MinMFE        = 15.0;
input double Inp_TT_SpikeLock_MinFavSpeed   = 12.0;
input int    Inp_TT_SpikeLock_PersistMs     = 150;
input double Inp_TT_SpikeLock_OffsetPts     = 6.0;   
input bool   Inp_TT_SpikeLock_Log           = true;


input string Inp_Doctrina = "--- DOCTRINA (PatternOnly + TT/FOT) ---";
input bool   Inp_PatternOnly = true;


input string Inp_TT = "--- PATR  N TT (M1 ESTRICTO) ---";
input bool   Inp_TT_Enable = true;
input bool   Inp_TT_BlockOtherEntries = true;
input bool Inp_TTClassic_Enable = false; // [PATCH] Desactiva TT clásico (usar solo TT2)

input int    Inp_TT_LookbackBars = 30;
input double Inp_TT_ImpulseRangeQ = 0.70;
input double Inp_TT_BodyFracMin = 0.55;
input double Inp_TT_RetraceMinFrac = 0.10;
input double Inp_TT_RetraceMaxFrac = 0.70;
input double Inp_TT_PullbackRangeMax = 1.00;
input int    Inp_TT_MaxWaitBars = 3;
input double Inp_TT_TouchTolPts = 0.25;
input bool   Inp_TT_MidAware    = true;    


input double Inp_TT_MinRRRatio = 1.0;      
input double Inp_TT_MinRewardPts = 6.0;    
input double Inp_TT_MinRiskPts   = 3.0;    
input double Inp_TT_HighSpeed_Override = 8.0; 

input string Inp_TT2 = "--- TT2 (2 velas) AutoCorte Simplificado ---";
input bool   Inp_TT2_Enable = true;            
input double Inp_TT2_TouchTolTicks = 1.0;      
input bool   Inp_TT2_SpreadAware = true;       
input bool   Inp_TT2_ResetOnOpposite = true;   
input double Inp_TT2_RetraceFlip = 0.75;       
input double Inp_TT2_StopExtraTicks = 1.0;     
input bool   Inp_TT2_ResetOnStopTouch = true;  
input bool   Inp_TT2_Draw = true;              
input bool   Inp_TT2_Log = true;               

input string Inp_TTopp = "--- TT Oportunidades (Concepto) ---";
input bool Inp_TT_OppCSV_Enable = false;        // CSV TT: registrar solo TT reales (START = toque autocorte)
input bool Inp_TT_OppCSV_LogAborts = true;     // CSV TT: registrar ABORT cuando el motor invalida el TT2
input string Inp_OppMaster = "--- Opportunity Master (TT+FOT) ---";
input bool   Inp_OppMaster_Enable = true;      // CSV único con TT (pre 3s) + ventana FOT (2 velas desde tick 100%)
input bool   Inp_OppMaster_LogTicks = false;    // Log tick-a-tick dentro de ventanas (TT_PRE y FOT_WIN)
input int    Inp_OppMaster_PreMs = 3000;       // FIJO: ventana previa TT en ms (0-3000ms antes de autocorte)
input int    Inp_OppMaster_TTPre_MinEveryMs = 50; // throttle TT_PRE ticks (ms) to control file size
input int    Inp_OppMaster_FOT_Bars = 2;       // FIJO: vela actual (desde tick 100%) + vela siguiente
input bool   Inp_OppMaster_UseTTMaster = true; // FIX A: registrar TODOS los TT por flanco TT2_Touched (sin perder múltiples en la misma vela)
input bool   Inp_OppMaster_LogTrades   = true; // FIX B: log TRADE OPEN/CLOSE (profit) dentro del master
input bool   Inp_OppMaster_LogFOT256   = true; // FIX C: log columnas + ventanas FOT256

// ============================
// MASTER COMPACT (un solo CSV: OpportunityMaster)
// ============================
input bool   Inp_MasterCompact_Enable = true;
input bool   Inp_OnlyMasterCSV = true; // si true, NO crea otros CSV (stream/events/trace/ttopp)
input int    Inp_Master_PreWindowMs = 2000; // 2s antes del autocorte
input double Inp_Master_SpeedBaseTauSec = 45.0; // baseline EWMA
input int    Inp_Master_FOTWindowBars = 2; // ventana: vela de cierre + siguiente
input bool   Inp_Master_FOT_Log1Hz = false; // OFF por defecto (evitar muchas filas)
input double Inp_Master_FOT_ExhThreshold = 0.72; // umbral ExhaustionScore
input int    Inp_Master_FlipMinTicks = 3; // evidencia mínima flip
input double Inp_FOT_TargetPts = 10.0; // FOT hipotético target
input double Inp_FOT_StopPts   = 10.0; // FOT hipotético stop




input double Inp_TT2_MinCoherence = 40.0;      
input double Inp_TT2_MinIntensity = 55.0;





// ============================
// [PATCH] TT2 Edge Filters (data-driven, pre-autocorte)
// Usa TT_PreCohDelta (ventana pre) y SpeedDir = Cur_Speed * TT2_PrevDir
// ============================
input bool   Inp_TT2_EdgeFilters_Enable = true;
input double Inp_TT2_MinPreCohDelta = 0.0;   // recomendado inicial: 0.0
input double Inp_TT2_MinSpeedDir    = 0.0;   // recomendado inicial: 0.0 (Speed alineada con dir)
input double Inp_TT2_MaxOpPresence  = 70.0;  
// ============================
// [PATCH] 2026-02-04: TT2 Max Abs Speed Gate (Einstein v22)
// 0.0 = disable
// ============================
input double Inp_TT2_MaxAbsSpeedAtEntry = 0; // |Cur_Speed| cap at TT2 entry
// ============================
// [MAXOPP] Gate (in-sample 2025-12-22) - TOP 18
// ============================
input bool   Inp_MAXOPP_Enable = true;
input double Inp_MAXOPP_Threshold = 0.340457771398;  // top-18 day22 [3](blob:https://m365.cloud.microsoft/fa64630f-7906-46c2-bd6f-eca5ef925674)

// Z-score params (mu, sd) day22 [3](blob:https://m365.cloud.microsoft/fa64630f-7906-46c2-bd6f-eca5ef925674)
double MAX_mu_PreN        = 382.618181818182, MAX_sd_PreN        = 192.177805066898;
double MAX_mu_PreOpFrac65 = 0.527163636364,   MAX_sd_PreOpFrac65 = 0.197250902856;
double MAX_mu_PreNetMean  = 1.134018181818,   MAX_sd_PreNetMean  = 0.521115045435;
double MAX_mu_PreVolMean  = 21.193672727273,  MAX_sd_PreVolMean  = 10.993308551618;
double MAX_mu_PreIntSlope = 1.626581818182,   MAX_sd_PreIntSlope = 4.582638512278;
double MAX_mu_PreCohDelta = 0.727272727273,   MAX_sd_PreCohDelta = 16.164444197013;
double MAX_mu_PreAccMin   = -1.159218181818,  MAX_sd_PreAccMin   = 0.452596938523;

// Logistic params (on z-scored features) day22 [3](blob:https://m365.cloud.microsoft/fa64630f-7906-46c2-bd6f-eca5ef925674)
double MAX_intercept = -1.109287440320;
double MAX_b_PreN        =  0.090734272177;
double MAX_b_PreOpFrac65 = -0.283502753506;
double MAX_b_PreNetMean  =  0.686412357298;
double MAX_b_PreVolMean  = -0.425551329529;
double MAX_b_PreIntSlope = -0.398995407994;
double MAX_b_PreCohDelta = -0.341451220785;
double MAX_b_PreAccMin   = -0.429316055038;

double Sigmoid(double x){ return 1.0/(1.0+MathExp(-x)); }
double Z(double x,double mu,double sd){ if(sd<=1e-9) return 0.0; return (x-mu)/sd; }

// Score MAXOPP usando PRE agregados (TT_Pre*) ya existentes en el EA
double MAXOPP_Score()
{
   double zPreN        = Z((double)TT_PreN,        MAX_mu_PreN,        MAX_sd_PreN);
   double zOpFrac65    = Z(TT_PreOpFrac65,         MAX_mu_PreOpFrac65, MAX_sd_PreOpFrac65);
   double zNetMean     = Z(TT_PreNetMean,          MAX_mu_PreNetMean,  MAX_sd_PreNetMean);
   double zVolMean     = Z(TT_PreVolMean,          MAX_mu_PreVolMean,  MAX_sd_PreVolMean);
   double zIntSlope    = Z(TT_PreIntSlope,         MAX_mu_PreIntSlope, MAX_sd_PreIntSlope);
   double zPreCohDelta = Z(TT_PreCohDelta,         MAX_mu_PreCohDelta, MAX_sd_PreCohDelta);
   double zAccMin      = Z(TT_PreAccMin,           MAX_mu_PreAccMin,   MAX_sd_PreAccMin);

   double lin = MAX_intercept
      + MAX_b_PreN        * zPreN
      + MAX_b_PreOpFrac65 * zOpFrac65
      + MAX_b_PreNetMean  * zNetMean
      + MAX_b_PreVolMean  * zVolMean
      + MAX_b_PreIntSlope * zIntSlope
      + MAX_b_PreCohDelta * zPreCohDelta
      + MAX_b_PreAccMin   * zAccMin;

   return Sigmoid(lin);
}


// ============================
// [PATCH] 2026-02-04: Einstein Quality Gates (datos reales)
// ============================
input bool   Inp_TT2_QualityGates_Enable = true;   // activa gates combinados TT2
input double Inp_TT2_MinEfficiency       = 0.30;   // Eff >=
input double Inp_TT2_MaxCoherence        = 50.0;   // Coh <= (max, no min)
input double Inp_TT2_MinRiskPts          = 2.0;    // RiskPts >=
input double Inp_TT2_MaxRiskPts          = 4.0;    // RiskPts <=
input double Inp_TT2_MaxAbsSpeed         = 1.75;   // abs(Speed) <= (0 desactiva)
input double Inp_TT2_MinRewardPts        = 12.0;   // RewardPts >=
input double Inp_TT2_MinRR               = 3.0;    // RR >=
input bool   Inp_FOT_UseTT2QualityGates  = false;  // (opcional) aplicar gates TT2 a FOT

// opcional: cap para evitar operador demasiado presente
input bool   Inp_TT2_EdgeFilters_Log = true;



// ============================
// [BH_SIMPLE3] Modo Simple: 3 variables (SpeedDir, PreCohDelta, OpPresence) + PC bootstrap
// Mantiene UI/leyenda/líneas/timers/giros/TT/FOT/FOT256 y el OpportunityMaster completo.
// ============================
input bool   Inp_SimpleMode = true;               // activa entradas simplificadas
input double Inp_Simple_OpGoneMax = 60.0;         // operador "se ha ido" (OpPresence <=)

// ============================
// [BH_PC] Probabilidad condicionada (bootstrap desde CSV precomputado)
// - Lee tt2_events_pre.csv / fot_events_pre.csv desde Files/Common
// - Modelo Naive Bayes por bins usando SOLO 3 variables
// ============================
input string Inp_PC = "--- Probabilidad Condicionada (PC) ---";
input bool   Inp_PC_Enable = true;
input bool   Inp_PC_BootstrapFromCSV = true;
input string Inp_PC_TT2_CSV = "tt2_events_pre.csv";
input string Inp_PC_FOT_CSV = "fot_events_pre.csv";
input double Inp_PC_Prior = 0.50;
input double Inp_PC_MinPosterior = 0.62;          // arranque suave
input double Inp_PC_MinGain = 0.03;
input bool   Inp_PC_Log = true;




// ============================
// ============================
// [BH_PC] MODELOS (TT2 y FOT) - bins 4x4x4
// ============================
#define PC_B 4

// TT2: SpeedDir, PreCohDelta, OpPresence
long PC_TT2_Win[PC_B][PC_B][PC_B];
long PC_TT2_Loss[PC_B][PC_B][PC_B];

// FOT: Flip(0/1), Brake(0..1), OpPresence
long PC_FOT_Win[PC_B][PC_B][PC_B];
long PC_FOT_Loss[PC_B][PC_B][PC_B];

bool PC_TT2_Loaded=false;
bool PC_FOT_Loaded=false;

int PC_Bin_SpeedDir(double x){ if(x<=0.0) return 0; if(x<=1.0) return 1; if(x<=2.0) return 2; return 3; }
int PC_Bin_PreCoh(double x){ if(x<=0.0) return 0; if(x<=10.0) return 1; if(x<=20.0) return 2; return 3; }
int PC_Bin_Op(double x){ if(x<=55.0) return 0; if(x<=65.0) return 1; if(x<=75.0) return 2; return 3; }
int PC_Bin_Flip(double x){ return (x>0.5 ? 3 : 0); }
int PC_Bin_Brake(double x){ if(x<=0.25) return 0; if(x<=0.50) return 1; if(x<=0.65) return 2; return 3; }

double PC_ClampProb(double p){ if(p<0.001) return 0.001; if(p>0.999) return 0.999; return p; }

void PC_ResetAll()
{
   ArrayInitialize(PC_TT2_Win,0); ArrayInitialize(PC_TT2_Loss,0);
   ArrayInitialize(PC_FOT_Win,0); ArrayInitialize(PC_FOT_Loss,0);
   PC_TT2_Loaded=false; PC_FOT_Loaded=false;
}

void PC_AddTT2(double speedDir,double preCoh,double op,bool win)
{
   int a=PC_Bin_SpeedDir(speedDir);
   int b=PC_Bin_PreCoh(preCoh);
   int c=PC_Bin_Op(op);
   if(win) PC_TT2_Win[a][b][c]++; else PC_TT2_Loss[a][b][c]++;
}

void PC_AddFOT(double flip,double brake,double op,bool win)
{
   int a=PC_Bin_Flip(flip);
   int b=PC_Bin_Brake(brake);
   int c=PC_Bin_Op(op);
   if(win) PC_FOT_Win[a][b][c]++; else PC_FOT_Loss[a][b][c]++;
}

double PC_Posterior_TT2(double prior,double speedDir,double preCoh,double op)
{
   int a=PC_Bin_SpeedDir(speedDir);
   int b=PC_Bin_PreCoh(preCoh);
   int c=PC_Bin_Op(op);
   double alpha=1.0;
   long w=PC_TT2_Win[a][b][c], l=PC_TT2_Loss[a][b][c];
   long sw=0, sl=0;
   for(int i=0;i<PC_B;i++) for(int j=0;j<PC_B;j++) for(int k=0;k<PC_B;k++){ sw+=PC_TT2_Win[i][j][k]; sl+=PC_TT2_Loss[i][j][k]; }
   if(sw+sl==0) return prior;
   double pW=(w+alpha)/((double)sw+alpha*PC_B*PC_B*PC_B);
   double pL=(l+alpha)/((double)sl+alpha*PC_B*PC_B*PC_B);
   double odds=prior/(1.0-prior);
   if(pL>0) odds*= (pW/pL);
   return PC_ClampProb(odds/(1.0+odds));
}

double PC_Posterior_FOT(double prior,double flip,double brake,double op)
{
   int a=PC_Bin_Flip(flip);
   int b=PC_Bin_Brake(brake);
   int c=PC_Bin_Op(op);
   double alpha=1.0;
   long w=PC_FOT_Win[a][b][c], l=PC_FOT_Loss[a][b][c];
   long sw=0, sl=0;
   for(int i=0;i<PC_B;i++) for(int j=0;j<PC_B;j++) for(int k=0;k<PC_B;k++){ sw+=PC_FOT_Win[i][j][k]; sl+=PC_FOT_Loss[i][j][k]; }
   if(sw+sl==0) return prior;
   double pW=(w+alpha)/((double)sw+alpha*PC_B*PC_B*PC_B);
   double pL=(l+alpha)/((double)sl+alpha*PC_B*PC_B*PC_B);
   double odds=prior/(1.0-prior);
   if(pL>0) odds*= (pW/pL);
   return PC_ClampProb(odds/(1.0+odds));
}

bool PC_LoadTT2_FromCSV()
{
   int h=FileOpen(Inp_PC_TT2_CSV, FILE_READ|FILE_CSV|FILE_ANSI|FILE_COMMON, ';');
   if(h==INVALID_HANDLE){ Print("[PC] No se pudo abrir ",Inp_PC_TT2_CSV," err=",GetLastError()); return false; }

   string cols[128]; int N=0;
   cols[N++]=FileReadString(h);
   while(!FileIsLineEnding(h) && N<128) cols[N++]=FileReadString(h);

   int iSp=-1,iC=-1,iOp=-1,iDir=-1,iWin=-1;
   for(int i=0;i<N;i++){
      if(cols[i]=="Speed") iSp=i;
      else if(cols[i]=="PreCohDelta") iC=i;
      else if(cols[i]=="OpPresence") iOp=i;
      else if(cols[i]=="TT_Dir") iDir=i;
      else if(cols[i]=="Win") iWin=i;
   }
   if(iSp<0||iC<0||iOp<0||iDir<0||iWin<0){ Print("[PC] TT2 CSV sin columnas esperadas"); FileClose(h); return false; }

   int rows=0;
   while(!FileIsEnding(h))
   {
      string r[128]; int j=0;
      for(; j<N && !FileIsEnding(h); j++) r[j]=FileReadString(h);
      while(!FileIsLineEnding(h) && !FileIsEnding(h)) FileReadString(h);
      if(j<N) continue;
      double sp=StringToDouble(r[iSp]);
      double coh=StringToDouble(r[iC]);
      double op=StringToDouble(r[iOp]);
      int dir=(int)StringToInteger(r[iDir]);
      string wtxt=r[iWin];
      StringToLower(wtxt);
      bool win=(StringFind(wtxt,"true")>=0 || StringToInteger(wtxt)==1);
      PC_AddTT2(sp*(double)dir, coh, op, win);
      rows++;
   }
   FileClose(h);
   PC_TT2_Loaded = (rows>0);
   Print("[PC] TT2 bootstrap rows=",rows," loaded=",(int)PC_TT2_Loaded);
   return PC_TT2_Loaded;
}

bool PC_LoadFOT_FromCSV()
{
   int h=FileOpen(Inp_PC_FOT_CSV, FILE_READ|FILE_CSV|FILE_ANSI|FILE_COMMON, ';');
   if(h==INVALID_HANDLE){ Print("[PC] No se pudo abrir ",Inp_PC_FOT_CSV," err=",GetLastError()); return false; }

   string cols[128]; int N=0;
   cols[N++]=FileReadString(h);
   while(!FileIsLineEnding(h) && N<128) cols[N++]=FileReadString(h);

   int iFlip=-1,iBrake=-1,iOp=-1,iWin=-1;
   for(int i=0;i<N;i++){
      if(cols[i]=="Flip") iFlip=i;
      else if(cols[i]=="Brake") iBrake=i; // si existe
      else if(cols[i]=="OpPresence") iOp=i;
      else if(cols[i]=="Win") iWin=i;
   }
   // si no existe Brake en CSV, lo aproximamos con abs(dSpd)
   int iDSpd=-1;
   if(iBrake<0){ for(int i=0;i<N;i++) if(cols[i]=="dSpd") iDSpd=i; }

   if(iFlip<0||iOp<0||iWin<0){ Print("[PC] FOT CSV sin columnas esperadas (Flip,OpPresence,Win)"); FileClose(h); return false; }

   int rows=0;
   while(!FileIsEnding(h))
   {
      string r[128]; int j=0;
      for(; j<N && !FileIsEnding(h); j++) r[j]=FileReadString(h);
      while(!FileIsLineEnding(h) && !FileIsEnding(h)) FileReadString(h);
      if(j<N) continue;
      double flip=StringToDouble(r[iFlip]);
      double op=StringToDouble(r[iOp]);
      string wtxt=r[iWin];
      StringToLower(wtxt);
      bool win=(StringFind(wtxt,"true")>=0 || StringToInteger(wtxt)==1);
      double brake=0.0;
      if(iBrake>=0) brake=StringToDouble(r[iBrake]);
      else if(iDSpd>=0) brake = MathMin(1.0, MathAbs(StringToDouble(r[iDSpd]))/5.0); // proxy
      PC_AddFOT(flip, brake, op, win);
      rows++;
   }
   FileClose(h);
   PC_FOT_Loaded = (rows>0);
   Print("[PC] FOT bootstrap rows=",rows," loaded=",(int)PC_FOT_Loaded);
   return PC_FOT_Loaded;
}

// [BH_PC] END

input int    Inp_BurstPre_Mode              = 1;
input int    Inp_BurstPre_WindowMs          = 3000;
input int    Inp_BurstPre_MinSamples        = 120;


input double Inp_BurstPre_MinRet            = 0.45;
input double Inp_BurstPre_MinOpFrac         = 0.65;
input double Inp_BurstPre_MinNetMoveMean    = 1.60;
input double Inp_BurstPre_MinVolSurgeMean   = 27.0;
input double Inp_BurstPre_MaxIntensitySlope = 2.31;
input double Inp_BurstPre_MaxAbsCohDelta    = 17.5;
input double Inp_BurstPre_MaxAccMin         = -1.50;
input bool   Inp_BurstPre_Log               = true;





input int    Inp_TT2_StopMode               = 2;


input int    Inp_TT2_FilterMode      = 1;    
input double Inp_TT2_TickRateQ       = 0.0;  
input double Inp_TT2_ChopQ           = 0.0;  
input double Inp_TT2_MinOpPresence   = 0.0;  
input double Inp_TT2_RetraceMinFrac  = 0.0;  
input double Inp_TT2_RetraceMaxFrac  = 1.0;  

input bool   Inp_TT2_UseDirAccel     = true; 
input bool   Inp_TT2_UseWickFlip     = false; 


input string Inp_TrendF = "--- FILTRO TENDENCIA MACRO ---";
input bool   Inp_Trend_BlockContra   = false; 
input double Inp_Trend_MinDistPts    = 25.0;  


input string Inp_FOT = "--- PATR  N FOT (Fin de Tendencia) ---";
input bool   Inp_FOT_Enable = true;
input int Inp_FOT_MaxBars = 1; 
input double Inp_FOT_MinEvidencePts = 6.0;           
input bool Inp_FOT_RequireOperatorGone = false; 
input double Inp_FOT_OpPresenceMax = 80.0; 



int Inp_FOT_ExecMode = 2;
input bool Inp_FOT_PostCloseCooldown = true; 
 


input int    Inp_FOT_TransWindowMs = 5000; 
input double Inp_FOT_MinIntensity  = 50.0; 
input double Inp_FOT_MinAbsSpeed   = 0.8;  

input double Inp_FOT_MinEffAbs  = 0.11; 
input double Inp_FOT_MaxChopAbs = 10.5; 

input double Inp_FOT_Exh_DeltaCoh  = -15.0;
input double Inp_FOT_Exh_DeltaEff  = -0.03; 
input double Inp_FOT_Exh_DeltaChop =  3.5;  

input double Inp_FOT_Inj_DeltaCoh  =  12.0;
input double Inp_FOT_Inj_DeltaEff  =  0.04;
input double Inp_FOT_Inj_DeltaChop = -1.0;


input bool   Inp_FOT_ArmWithoutTrade = true;  
input double Inp_FOT_VirtualMinPts   = 10.0;  

input bool   Inp_FOT_Trail_Enable   = true;  
input double Inp_FOT_Trail_StartPts = 10.0;  
input double Inp_FOT_Trail_DistPts  = 10.0;  


input string   Inp_Exits     = "--- Estrategia de Salida ---";
input double   Inp_SL_Pts    = 10.0;    
input double   Inp_BE_Pts    = 10.0;    
input double   Inp_BE_Offset = 1.0;     

input string   Inp_Phase1    = "--- FASE 1: DETECCI  N OPERADOR (DESACTIVADO) ---";
input double   Inp_AccelScore_Min       = 0.0;     
input double   Inp_Coherence_Min        = 0.0;     
input double   Inp_VolumeSurge_Min      = 0.0;     
input double   Inp_MomentumQuality_Min  = 0.0;     

input string   Inp_Filters   = "--- FILTROS DE ENTRADA (Baseline v1.6) ---";
input double   Inp_Intensity_Threshold  = 65.0;    
input double   Inp_Momentum_Threshold   = 50.0;    
input int      Inp_Momentum_Ticks       = 2;       
input double   Inp_IntGrowth_Min       = 4.0;   
input string Inp_ArmFire = "--- ENTRY v1.6.14: Arm/Fire (Burbujeo -> Inyeccion) ---";
input bool   Inp_Use_ArmFire = true;          
input int    Inp_Arm_MaxMs = 4500;            
input double Inp_Arm_MinIntensity = 52.0;     
input double Inp_Arm_TickRateQ = 0.70;        
input double Inp_Arm_MinCoherence = 50.0;     
input double Inp_AccelScore_Max = 8.0;        
input double Inp_Fire_ThrustQ = 0.65;         
input int    Inp_Fire_ThrustTicks = 2;        
input double Inp_Fire_MinSpeed = 2.2;         
input double Inp_Fire_MinEff = 0.15;          
input double Inp_Fire_MinAccel = -0.20;       
input bool   Inp_OneTradePerM1 = true;        

input bool     Inp_HighSpeedOverride   = false; 
input double   Inp_HighSpeed_Threshold = 7.0;   
input double   Inp_HighSpeed_MinInt    = 65.0;  
input bool     Inp_CondReentry         = true;  
input double   Inp_Reentry_Quantile_Boost = 0.10; 
input double   Inp_Reentry_IntGrowth_Boost = 2.0; 
input double   Inp_Eff_Max_Threshold    = 1.0;     
input double   Inp_Accel_Min_Threshold  = -0.2;    
input double   Inp_Decel_Threshold      = -1.0;    
input double   Inp_Decel_Eff_Override   = 0.4;     

input string   Inp_Sniper = "--- SNIPER MODE (Probabilidad Condicionada) ---";
input bool     Inp_SniperMode = true;                
input double   Inp_Sniper_Quantile = 0.80;           
input int      Inp_Sniper_MinBetweenEntriesSec = 60; 

input string   Inp_Cooling = "--- GLOBAL COOLING & FATIGUE ---";
input int      Inp_PostTT_CooldownSec = 60;          
input bool     Inp_Fatigue_BlockPostTT = true;       
input double   Inp_Fatigue_GiantCandlePts = 40.0;    
input int      Inp_Fatigue_CooldownBars = 5;         

input bool     Inp_Use_OPP_Exit = true;              
input double   Inp_OPP_ThrustLowQ = 0.30;            
input double   Inp_OPP_ChopHighQ  = 0.70;            
input double   Inp_OPP_RetracePct = 0.30;            
input double   Inp_OPP_MinMFE     = 15.0;            


input string   Inp_Phase3    = "--- FASE 3: SALIDAS (DESACTIVADAS - Solo Cooling) ---";
input double   Inp_Fatigue_Exit_Threshold = 999.0;  
input double   Inp_ExitPressure_Threshold = 999.0;  
input double   Inp_OperatorPresence_Min   = 0.0;    
input bool     Inp_Use_Speed_Trailing     = true;   
input double   Inp_Speed_Drop_Pct         = 60.0;   
input int    Inp_Crash_MinHoldMs = 2500;      
input double Inp_Crash_EarlyMFE   = 8.0;       
input double Inp_Crash_NoiseSpeed = 9.0;       
input double Inp_Crash_KeepIntensity = 55.0;   
input double Inp_Drift_Confirmed_Coherence = 45.0; 
input bool   Inp_Enable_FlashStop = false;     



input bool   Inp_Enable_ProbBoost256 = true;   
input double Inp_FibMultiplier       = 2.56;   


input bool   Inp_Enable_GiroCount    = true;   
input int    Inp_GiroCount_StartHour = 14;     
input int    Inp_GiroCount_StartMin  = 30;


input double Inp_Fatigue_PushThresh    = 15.0;  
input int    Inp_Fatigue_MacroLookback = 30;    
input double Inp_Fatigue_MaxTrendRange = 100.0; 
struct TickNode
{
   long     time_msc;
   double   bid;
   double   ask;
   double   last;
   double   smid; 
   long     vol;        
   long     vol_real;
   int      flags;
};





struct FOTSample { long tms; double coh; double eff; double chop; double spd; };
#define FOT_MAX_SAMPLES 4000

const double FOT256_BRAKE_DROP_PCT = 0.65; // +5%: exige frenazo un poco mas fuerte
const int FOT256_BRAKE_MIN_MS = 500; // esperar un poco mas a que el operador deje de tirar
const double FOT256_FLIP_MIN_SPD = 1.25; // flip un poco mas claro
input string Inp_FOT256 = "--- FOT256 (Anti-Repush + Flip) ---";
input bool   Inp_FOT256_RequireSecondShot = true;
input double Inp_FOT256_PushDeadSpeedMax  = 0.45;
input int    Inp_FOT256_PushDeadHoldMs    = 450;
input int    Inp_FOT256_MinMsAfterBrake   = 700;
input int Inp_FOT256_RepushPersistMs = 350;
input double Inp_FOT256_RepushSpeedMin = 0.90;
input int Inp_FOT256_PostRepushWaitMs = 250;
input double Inp_FOT256_FlipMinEff = 0.08;
input double Inp_FOT256_FlipMaxChop = 10.0;

const int FOT256_FLIP_MIN_TICKS = 3; // 3 ticks contrarios antes de entrar


FOTSample FOTBuf[FOT_MAX_SAMPLES];
int FOTHead = 0;
int FOTCount = 0;




void FOT_AddSample(const long now_ms)
{
  FOTBuf[FOTHead].tms  = now_ms;
  FOTBuf[FOTHead].coh  = Cur_Coherence;
  FOTBuf[FOTHead].eff  = Cur_Efficiency;
  FOTBuf[FOTHead].chop = Cur_Chop;
  FOTBuf[FOTHead].spd  = Cur_Speed;
  FOTHead++;
  if(FOTHead >= FOT_MAX_SAMPLES) FOTHead = 0;
  if(FOTCount < FOT_MAX_SAMPLES) FOTCount++;
}

bool FOT_GetSampleAtOrBefore(const long t0, FOTSample &out)
{
  if(FOTCount <= 0) return false;
  int idx = FOTHead - 1;
  if(idx < 0) idx = FOT_MAX_SAMPLES - 1;
  for(int k=0; k < FOTCount; k++)
  {
    FOTSample s = FOTBuf[idx];
    if(s.tms <= t0) { out = s; return true; }
    idx--;
    if(idx < 0) idx = FOT_MAX_SAMPLES - 1;
  }
  return false;
}




bool   BurstComputeH(int horizon_ms, int dirSign, int &ticksCount, double &speed, double &eff, double &chop);
bool   BurstDetectAdaptive(int dirSign, double &score, int &sel_hms, int &ticksCount);
double GetMinEffEffectiveBy(int dirSign);

double CalculateMomentumQuality(int lookback);
bool DetectOperatorFatigue(int ticks_threshold);
bool CheckSustainedMomentum(double threshold, int ticks);

void CreateUI();
void UpdateUI();
void CalculateMetrics(long now_msc, int window_ms);
void ManageTrading(MqlTick &tick);
void OpenPosition(int type, MqlTick &tick, string reason);
void ClosePosition(MqlTick &tick, string reason, double profitPts);


double RangeQuantileM1(int lookback, double q);
void UpdateTTState();
// [PATCH] Helpers para desactivar TT clásico sin romper dependencias
bool TTClassicEnabled(){ return (Inp_TTClassic_Enable && Inp_TT_Enable); }
void UpdateTTState_Gated(){ if(TTClassicEnabled()) UpdateTTState(); else TT_State = 0; }

bool TT_TouchNow(const MqlTick &tick); // [PATCH] signature fixed (was double priceMid)
void TT_TryEnter(MqlTick &tick);


void TT2_CalculateFOT256();
void FOT256_DetectBrake(const MqlTick &tick);
void FOT256_ArmFOTContra(const MqlTick &tick);
bool TT2_IsSessionStart();
void TT2_GetRelaxedThresholds(double &eff_threshold, double &speed_threshold);
bool TT2_CheckMinRisk(double rewardPts, double riskPts, double rrRatio);
bool TT2_CheckRejectionCooldown(const MqlTick &tick);
void TT2_RegisterRejection(const MqlTick &tick, string reason);



void TT2_UpdateBar();
void TT2_ClearDraw();
void TT2_Try(MqlTick &tick);
void TT2_Log(MqlTick &tick, string msg);
// OPPORTUNITY MASTER
string OppMaster_FileName();
void   OppMaster_OpenIfNeeded();
void   OppMaster_Close();
void   OppTick_Add(const MqlTick &tick);
void OppMaster_WriteTick(const string rowType,const string eventType,ulong eventID,ulong parentID,const MqlTick &tick,
 int fotType=0,int fotEnter=0,double dCoh=0,double dEff=0,double dChop=0,double dSpd=0,int flip=0)
{
   if(!Inp_OppMaster_Enable || !Inp_OppMaster_LogTicks) return;
   OppMaster_OpenIfNeeded();
   if(H_OppMaster==INVALID_HANDLE) return;

   datetime barNow = iTime(_Symbol, PERIOD_M1, 0);
   double mid = 0.5*(tick.bid+tick.ask);
   double spreadPts = (tick.ask-tick.bid)/_Point;

   double posProfit=0.0;
   if(Pos_Active)
   {
      double curPx = (Pos_Type==ORDER_TYPE_BUY ? tick.bid : tick.ask);
      posProfit = (Pos_Type==ORDER_TYPE_BUY ? (curPx-Pos_OpenPrice) : (Pos_OpenPrice-curPx));
   }

   string line="";
   OM_Add(line,rowType);
   OM_Add(line,eventType);
   OM_Add(line,IntegerToString((long)eventID));
   OM_Add(line,IntegerToString((long)parentID));
   OM_Add(line,IntegerToString((long)tick.time_msc));
   OM_Add(line,TimeToString(barNow,TIME_MINUTES));
   OM_Add(line,DoubleToString(tick.bid,2));
   OM_Add(line,DoubleToString(tick.ask,2));
   OM_Add(line,DoubleToString(mid,2));
   OM_Add(line,DoubleToString(spreadPts,2));
   OM_Add(line,DoubleToString(Cur_TickRate,1));
   OM_Add(line,DoubleToString(Cur_NetMove,2));
   OM_Add(line,DoubleToString(Cur_PathLen,2));
   OM_Add(line,DoubleToString(Cur_Chop,2));
   OM_Add(line,DoubleToString(Cur_Intensity,1));
   OM_Add(line,DoubleToString(Cur_Speed,2));
   OM_Add(line,DoubleToString(Cur_Efficiency,3));
   OM_Add(line,DoubleToString(Cur_Accel,3));
   OM_Add(line,DoubleToString(Cur_AccelScore,1));
   OM_Add(line,DoubleToString(Cur_Coherence,1));
   OM_Add(line,DoubleToString(Cur_VolumeSurge,2));
   OM_Add(line,DoubleToString(Cur_MomentumQuality,1));
   OM_Add(line,DoubleToString(Cur_ExitPressure,1));
   OM_Add(line,DoubleToString(Cur_OperatorPresence,1));
   OM_Add(line,IntegerToString((int)Pos_Active));
   OM_Add(line,IntegerToString((int)Pos_Type));
   OM_Add(line,DoubleToString(Pos_OpenPrice,2));
   OM_Add(line,DoubleToString(posProfit,2));
   OM_Add(line,IntegerToString((int)TT2_Touched));
   OM_Add(line,IntegerToString((int)TT2_Invalid));
   OM_Add(line,DoubleToString(TT2_CutPrice,2));
   OM_Add(line,DoubleToString(TT2_Target100,2));
   OM_Add(line,DoubleToString(TT2_StopPrice,2));
   OM_Add(line,IntegerToString(TT_DirInit));
   OM_Add(line,DoubleToString(TT_CutInit,2));
   OM_Add(line,DoubleToString(TT_T100Init,2));
   OM_Add(line,DoubleToString(TT_StopInit,2));
   OM_AddEmpty(line,4);
   OM_Add(line,IntegerToString(TT_PreN));
   OM_Add(line,DoubleToString(TT_PreOpFrac65,3));
   OM_Add(line,DoubleToString(TT_PreNetMean,3));
   OM_Add(line,DoubleToString(TT_PreVolMean,3));
   OM_Add(line,DoubleToString(TT_PreIntSlope,3));
   OM_Add(line,DoubleToString(TT_PreCohDelta,3));
   OM_Add(line,DoubleToString(TT_PreAccMin,3));
   OM_Add(line,IntegerToString(FOTWin_Dir));
   OM_Add(line,IntegerToString((int)FOT_Armed));
   OM_Add(line,IntegerToString(fotType));
   OM_Add(line,IntegerToString(fotEnter));
   OM_Add(line,DoubleToString(dCoh,2));
   OM_Add(line,DoubleToString(dEff,3));
   OM_Add(line,DoubleToString(dChop,2));
   OM_Add(line,DoubleToString(dSpd,2));
   OM_Add(line,IntegerToString(flip));
   OM_AddEmpty(line,6);
   OM_Add(line,DoubleToString(FOT256_PeakSpeed,2));
   OM_Add(line,IntegerToString((int)FOT256_BrakeDetected));
   OM_Add(line,IntegerToString((long)FOT256_BrakeStartMSC));
   OM_Add(line,IntegerToString((long)FOT256_BrakeConfirmMSC));
   line += IntegerToString((int)FOT256_MicroTicks);
   OM_WriteLine(line);
}

// MASTER COMPACT: escribe una fila OPP en el mismo OpportunityMaster
void OppMaster_WriteOppCompact(const string stage,const ulong oppID,const MqlTick &tick,const int dir,const int label,
                               const double speedNow,const double speedBase,const double speedZ,
                               const int preN,const double preCohDelta,
                               const double cut,const double t100,const double stop,
                               const double exhScore,const int flipTicks)
{
   if(!Inp_OppMaster_Enable || !Inp_MasterCompact_Enable) return;
   OppMaster_OpenIfNeeded();
   if(H_OppMaster==INVALID_HANDLE) return;

   datetime barNow = iTime(_Symbol, PERIOD_M1, 0);
   double mid = 0.5*(tick.bid+tick.ask);
   double spreadPts = (tick.ask-tick.bid)/_Point;

   string line="";
   OM_Add(line,"OPP");
   OM_Add(line,stage);
   OM_Add(line,IntegerToString((long)oppID));
   OM_Add(line,"0");
   OM_Add(line,IntegerToString((long)tick.time_msc));
   OM_Add(line,TimeToString(barNow,TIME_MINUTES));
   OM_Add(line,DoubleToString(tick.bid,2));
   OM_Add(line,DoubleToString(tick.ask,2));
   OM_Add(line,DoubleToString(mid,2));
   OM_Add(line,DoubleToString(spreadPts,2));

   OM_Add(line,DoubleToString(Cur_TickRate,1));
   OM_Add(line,DoubleToString(Cur_NetMove,2));
   OM_Add(line,DoubleToString(Cur_PathLen,2));
   OM_Add(line,DoubleToString(Cur_Chop,2));
   OM_Add(line,DoubleToString(Cur_Intensity,1));
   OM_Add(line,DoubleToString(Cur_Speed,2));
   OM_Add(line,DoubleToString(Cur_Efficiency,3));
   OM_Add(line,DoubleToString(Cur_Accel,3));
   OM_Add(line,DoubleToString(Cur_AccelScore,1));
   OM_Add(line,DoubleToString(Cur_Coherence,1));
   OM_Add(line,DoubleToString(Cur_VolumeSurge,2));
   OM_Add(line,DoubleToString(Cur_MomentumQuality,1));
   OM_Add(line,DoubleToString(Cur_ExitPressure,1));
   OM_Add(line,DoubleToString(Cur_OperatorPresence,1));

   // placeholders pos
   OM_Add(line,"0"); OM_Add(line,"-1"); OM_Add(line,"0"); OM_Add(line,"0");

   // TT2 fields
   OM_Add(line,"1"); OM_Add(line,"0");
   OM_Add(line,DoubleToString(TT2_CutPrice,2));
   OM_Add(line,DoubleToString(TT2_Target100,2));
   OM_Add(line,DoubleToString(TT2_StopPrice,2));

   // TT legacy
   OM_Add(line,IntegerToString(dir));
   OM_Add(line,DoubleToString(Pos_Structural_Stop,2));
   OM_Add(line,DoubleToString(Pos_Structural_Target,2));
   OM_Add(line,DoubleToString(Pos_Structural_Stop,2));

   if(label>0) OM_Add(line,"WIN");
   else if(label<0) OM_Add(line,"LOSS");
   else OM_Add(line,"");
   OM_Add(line,"");

   OM_AddEmpty(line, 2); // MFE/MAE
   OM_Add(line,IntegerToString(preN));
   OM_AddEmpty(line, 6); // pre fields remainder
   OM_Add(line,DoubleToString(preCohDelta,3));
   OM_AddEmpty(line, 1);

   // FOT placeholders + trade placeholders + FOT256 placeholders
   OM_AddEmpty(line, 9+6+5);

   // new compact features
   line += ";" + DoubleToString(speedNow,3);
   line += ";" + DoubleToString(speedBase,3);
   line += ";" + DoubleToString(speedZ,3);
   line += ";" + DoubleToString(exhScore,3);
   line += ";" + IntegerToString(flipTicks);

   OM_WriteLine(line);
}


// [MAXQ] Write tick row using a stored OppTickSnap (historical snapshot) instead of current Cur_* globals.






double GetQuantile10(const double &arr[], double q)
{
   double tmp[];
   ArrayResize(tmp,10);
   for(int i=0;i<10;i++) tmp[i]=arr[i];
   ArraySort(tmp);
   q = Clamp01(q);
   double pos = q * 9.0;
   int lo = (int)MathFloor(pos);
   int hi = (int)MathCeil(pos);
   if(hi<0) hi=0; if(hi>9) hi=9;
   if(lo<0) lo=0; if(lo>9) lo=9;
   if(hi==lo) return tmp[lo];
   double w = pos - lo;
   return tmp[lo]*(1.0-w) + tmp[hi]*w;
}


double CalcThrust(double speed, double eff)
{
   return MathAbs(speed) * MathMax(0.0, eff);
}




double PostMegaTT_Penalty()
{
   if(!PostMegaTT_Active) return 1.0;
   
   
   
   
   
   if(PostMegaTT_Severity <= 1) return 1.10;
   if(PostMegaTT_Severity == 2) return 1.35;
   if(PostMegaTT_Severity == 3) return 1.55;
   return 1.75;
}

bool PostMegaTT_Applies(int dirSign)
{
   return (PostMegaTT_Active && dirSign != 0 && dirSign == PostMegaTT_Dir);
}
void PostMegaTT_OnNewBar(datetime barNow)
{
   
   if(PostMegaTT_Active && barNow != PostMegaTT_ActiveBar)
   {
      PostMegaTT_Active = false;
      PostMegaTT_Severity = 0;
      PostMegaTT_Dir = 0;
      PostMegaTT_LogOnce = false;
   }

   
   if(MissedTT2_Active)
   {
      double extRatio = 0.0;
      if(MissedTT2_Range > 0.0) extRatio = MissedTT2_MFE / MissedTT2_Range;
      int sev = 1;
      if(extRatio >= 6.0) sev = 4;
      else if(extRatio >= 4.0) sev = 3;
      else if(extRatio >= 2.56) sev = 2;

      PostMegaTT_Active = true;
      PostMegaTT_ActiveBar = barNow;
      PostMegaTT_Severity = sev;
      PostMegaTT_Dir = MissedTT2_Dir;
      PostMegaTT_LogOnce = false;

      Print(StringFormat(">>> POST-MEGA TT CAUTION ON (1 vela) | sev=%d ext=%.2fx dir=%s",
                         sev, extRatio, (PostMegaTT_Dir>0?"BUY":"SELL")));

      
      MissedTT2_Active = false;
      MissedTT2_Bar = 0;
      MissedTT2_Dir = 0;
      MissedTT2_Cut = 0.0;
      MissedTT2_Range = 0.0;
      MissedTT2_MFE = 0.0;
   }
}
void PostMegaTT_Update(const MqlTick &tick)
{
   datetime barNow = iTime(_Symbol, PERIOD_M1, 0);
   if(barNow != PostMegaTT_LastBar)
   {
      PostMegaTT_LastBar = barNow;
      PostMegaTT_OnNewBar(barNow);
   }

   if(MissedTT2_Active && MissedTT2_Range > 0.0)
   {
      double move = 0.0;
      if(MissedTT2_Dir > 0) move = tick.bid - MissedTT2_Cut;
      else if(MissedTT2_Dir < 0) move = MissedTT2_Cut - tick.ask;
      if(move > MissedTT2_MFE) MissedTT2_MFE = move;
   }
}



string FormatMMSS(int secs)
{
   if(secs < 0) secs = 0;
   int mm = secs / 60;
   int ss = secs % 60;
   return StringFormat("%02d:%02d", mm, ss);
}






TickNode TickBuffer[];     





struct BurstSample
{
   long   tms;
   double NetMove;
   double Intensity;
   double Coherence;
   double VolSurge;
   double Eff;
   double Acc;
   double ExitPressure;
   double OpPresence;
};

#define BURST_MAX 12000
BurstSample BurstBuf[BURST_MAX];
int BurstHead = 0;
int BurstCount = 0;

void Burst_AddSample(const long now_ms)
{
   BurstBuf[BurstHead].tms          = now_ms;
   BurstBuf[BurstHead].NetMove      = Cur_NetMove;
   BurstBuf[BurstHead].Intensity    = Cur_Intensity;
   BurstBuf[BurstHead].Coherence    = Cur_Coherence;
   BurstBuf[BurstHead].VolSurge     = Cur_VolumeSurge;
   BurstBuf[BurstHead].Eff          = Cur_Efficiency;
   BurstBuf[BurstHead].Acc          = Cur_Accel;
   BurstBuf[BurstHead].ExitPressure = Cur_ExitPressure;
   BurstBuf[BurstHead].OpPresence   = Cur_OperatorPresence;

   BurstHead++;
   if(BurstHead >= BURST_MAX) BurstHead = 0;
   if(BurstCount < BURST_MAX) BurstCount++;
}

bool Burst_ComputePre(const long now_ms, const int window_ms,
                      double &opFrac65, double &netMoveMean, double &volMean,
                      double &intensitySlope, double &cohDelta, double &accMin,
                      int &n)
{
   n = 0;
   if(BurstCount <= 0) return false;

   const long t0 = now_ms - window_ms;

   double sumNet=0, sumVol=0;
   double sumT=0, sumTT=0, sumI=0, sumTI=0;
   int    cntOp=0;

   bool hasLast=false;
   double coh_first=0, coh_last=0;
   accMin = 1e9;

   int idx = BurstHead - 1;
   if(idx < 0) idx = BURST_MAX - 1;

   for(int k=0; k < BurstCount; k++)
   {
      BurstSample s = BurstBuf[idx];
      if(s.tms < t0) break;

      double t = (double)(s.tms - t0) / 1000.0;

      sumNet += s.NetMove;
      sumVol += s.VolSurge;

      sumT  += t;
      sumTT += t*t;
      sumI  += s.Intensity;
      sumTI += t*s.Intensity;

      if(s.OpPresence >= 65.0) cntOp++;

      if(!hasLast)
      {
         coh_last = s.Coherence;
         hasLast = true;
      }
      coh_first = s.Coherence;

      if(s.Acc < accMin) accMin = s.Acc;

      n++;
      idx--;
      if(idx < 0) idx = BURST_MAX - 1;
   }

   if(n <= 0) return false;

   opFrac65    = (double)cntOp / (double)n;
   netMoveMean = sumNet / (double)n;
   volMean     = sumVol / (double)n;

   double denom = (n*sumTT - sumT*sumT);
   intensitySlope = (denom != 0.0 ? (n*sumTI - sumT*sumI) / denom : 0.0);

   cohDelta = coh_last - coh_first;

   return true;
}

// ============================
// MASTER COMPACT: SpeedZ + oportunidades hipotéticas TT2 y FOT
// ============================
double Master_SpeedBase = 0.0;
double Master_SpeedVar  = 0.0;
long   Master_LastMSC   = 0;

void Master_UpdateSpeedBaseline(const long now_msc)
{
   double x = MathAbs(Cur_Speed);
   if(Master_LastMSC<=0){ Master_LastMSC=now_msc; Master_SpeedBase=x; Master_SpeedVar=0.0; return; }
   double dt = (double)(now_msc - Master_LastMSC)/1000.0;
   if(dt<=0) dt=0.001;
   double tau = MathMax(1.0, Inp_Master_SpeedBaseTauSec);
   double a = dt/(tau+dt);
   double err = x - Master_SpeedBase;
   Master_SpeedBase = Master_SpeedBase + a*err;
   Master_SpeedVar  = Master_SpeedVar  + a*(err*err - Master_SpeedVar);
   Master_LastMSC = now_msc;
}

double Master_SpeedZ(const double speedNow)
{
   double sd = MathSqrt(MathMax(1e-6, Master_SpeedVar));
   return (speedNow - Master_SpeedBase)/sd;
}

double Master_MeanAbsNetMoveWindowMs(const long now_msc, const int window_ms)
{
   if(BurstCount<=0) return MathAbs(Cur_Speed);
   const long t0 = now_msc - window_ms;
   double sum=0.0; int n=0;
   int idx = BurstHead - 1; if(idx<0) idx = BURST_MAX-1;
   for(int k=0; k<BurstCount; k++)
   {
      BurstSample s = BurstBuf[idx];
      if(s.tms < t0) break;
      sum += MathAbs(s.NetMove);
      n++;
      idx--; if(idx<0) idx = BURST_MAX-1;
   }
   if(n<=0) return MathAbs(Cur_Speed);
   return sum/(double)n;
}

int      HeadIndex = 0;    
int      CountTicks = 0;   

double SmoothMid = 0.0;
bool   SmoothInit = false;

// --- [JAVI FIX] Bloqueo de operativa por vela cuando NO hay patrón (SL antes 100%)
static datetime NoPatternBarTime = 0;
// --- [JAVI FIX] Bloqueo de Fib 14:30 recálculo/armado en la misma vela
static datetime Fib1430_DisabledBar = 0;

// --- [JAVI FIX] Tracker OHLC de la vela M1 basado en tick.time (evita lecturas de vela anterior en el boundary)
static datetime TickBarTime = 0;
static double   TickBarOpen = 0.0;
static double   TickBarHigh = 0.0;
static double   TickBarLow  = 0.0;

void UpdateTickBarOHLC(const MqlTick &tick)
{
   datetime bt = (datetime)(tick.time - (tick.time % 60));
   if(bt != TickBarTime)
   {
      TickBarTime = bt;
      TickBarOpen = tick.bid;
      TickBarHigh = tick.bid;
      TickBarLow  = tick.bid;
   }
   else
   {
      if(tick.bid > TickBarHigh) TickBarHigh = tick.bid;
      if(tick.bid < TickBarLow)  TickBarLow  = tick.bid;
   }
}
double KAMA_ER = 0.0;
double KAMA_SC = 0.0;
bool     IsSession = false;


double   Cur_TickRate   = 0; 
double   Cur_NetMove    = 0; 
double   Cur_PathLen    = 0; 
double   Cur_Chop       = 0; 
double   Cur_Intensity  = 0; 
double   Cur_Speed      = 0; 
double   Cur_Efficiency = 0; 
double   Cur_Accel      = 0; 
double   Prev_Speed     = 0;


double   Cur_AccelScore = 0;         
double   Cur_Coherence = 0;          
double   Cur_VolumeSurge = 1.0;      
double   Cur_MomentumQuality = 0;    
double   Cur_FatigueScore = 0;       
double   Cur_ExitPressure = 0;       
double   Cur_OperatorPresence = 50;  


string Pos_EntryReason = "";

const ENUM_TIMEFRAMES TT_TF = PERIOD_M1;
int      TT_State = 0;
int      TT_Dir = -1;
int      TT_WaitBars = 0;
datetime TT_LastBarTime = 0;
double   TT_ImpulseHigh = 0;
double   TT_ImpulseLow  = 0;
double   TT_ImpulseRange = 0;
double   TT_TriggerPrice = 0;
double   TT_PullbackExtreme = 0;


datetime TT2_LastBar = 0;
double   TT2_PrevO=0, TT2_PrevH=0, TT2_PrevL=0, TT2_PrevC=0;
int      TT2_PrevDir = 0;      
bool     TT2_Touched = false;
bool     TT2_Invalid = false;
double   TT2_StopPrice = 0.0;
double   TT2_Target100 = 0.0;
double   TT2_CutPrice  = 0.0;
// --- [TRACE FIX] shadow TT2 params for SessionTrace (telemetry only; does NOT affect trading)
double TT2_TraceCutPrice = 0.0;
double TT2_TraceTarget100 = 0.0;
double TT2_TraceStopPrice = 0.0;

bool TT2_VirtualFOTArmed = false; 

bool TT2_VirtualActive = false;
datetime TT2_VirtualStartBarTime = 0;
int TT2_VirtualDir = 0; 
double TT2_VirtualCut = 0.0;
double TT2_VirtualTarget100 = 0.0;

bool     PostMegaTT_Active = false;      
datetime PostMegaTT_ActiveBar = 0;       
int      PostMegaTT_Severity = 0;        
int      PostMegaTT_Dir = 0;             
datetime PostMegaTT_LastBar = 0;         
bool     MissedTT2_Active = false;       
datetime MissedTT2_Bar = 0;              
int      MissedTT2_Dir = 0;              
double   MissedTT2_Cut = 0.0;            
double   MissedTT2_Range = 0.0;          
double   MissedTT2_MFE = 0.0;            
bool     PostMegaTT_LogOnce = false;     

bool     FOT_Armed = false;

datetime FOT_LastCloseBarTime = 0;
int      FOT_Dir = -1;
datetime FOT_ArmBarTime = 0;
int      FOT_Bars = 0;
double   FOT_AnchorPrice = 0;

double   FOT_Prev_Coh = 0;
double   FOT_Prev_Eff = 0;
double   FOT_Prev_Chop = 0;
double   FOT_Prev_Speed = 0;
long     FOT_Prev_UpdateTime = 0;

bool     FOT_LogFired = false;
datetime FOT_LastLogBarTime = 0;


datetime FOT_LastEntryBarTime = 0;
double   FOT_Prev_Intensity = 0.0;  


bool     TT_LastDetected = false;
int      TT_LastDir = 0;              
double   TT_LastCut = 0.0;
double   TT_LastTarget100 = 0.0;
double   TT_LastExtensionPct = 0.0;
bool     TT_LastOperated = false;
double   TT_LastBarRange = 0.0;


long     Last_Pattern_EntryTime = 0;  
int      Last_Pattern_Dir = 0;        


double   Intensity_History[10]; 
int      Intensity_Hist_Index = 0;


double   Speed_History[10];
double   Eff_History[10];
double   TickRate_History[10];
double   Chop_History[10];
double   Thrust_History[10];
double   Coherence_History[10];
double   MomQual_History[10];
int      Adv_Hist_Index = 0;


bool     Pos_Active     = false;
ulong    Pos_Ticket     = 0;
ulong    Pos_PositionID = 0;   // POSITION_IDENTIFIER for matching History deals
bool     Pos_CloseLogged = false; // prevents duplicate close logging
int      Pos_Type       = -1; 
double   Pos_OpenPrice  = 0;
double   Pos_PeakSpeed  = 0;  
double   Pos_PeakThrust = 0;
double   Pos_MaxProfit  = 0; 
long     Pos_OpenTime   = 0;
long     Last_Exit_Time = 0;  
datetime Last_Entry_Bar = 0; 
long     Last_Entry_TimeMSC = 0; 

double   Pos_Structural_Target = 0;
double   Pos_Structural_Stop   = 0;

int    TT_RunState = 0;
long   TT_RunAt100MSC = 0;
long   TT_RunDegradeStartMSC = 0;
double TT_RunnerPhase1_Target = 0.0;  
double TT_RunnerBestTrailStop = 0.0;


// [PATCH] 2026-02-03: Removed illegal global TT2 runner assignment line (caused 'unexpected token' & duplicates).
// [PATCH] TT2 Runner: tras 100% (Pos_Structural_Target) + 10pts => trailing 10pts dinámico
int    TT2_RunState = 0; // 0=off, 1=espera +10 desde 100, 2=trailing activo
long   TT2_RunAt100MSC = 0;
double TT2_RunnerPhase1_Target = 0.0;
double TT2_RunnerBestTrailStop = 0.0;
long   TT_GivebackStartMSC = 0;
bool TT_GivebackLocked   = false;

long TT_SpikeStartMSC = 0;
bool TT_SpikeLocked   = false;

bool   TT_RunLogged = false;

bool   Arm_Active = false;
int    Arm_Dir = 0;              
long   Arm_StartMSC = 0;
int    Arm_FireTicks = 0;        

bool     Pos_BE_Done    = false; 
bool     Pos_Step1_Done = false; 
bool     Pos_Step2_Done = false; 


double   Pos_Entry_Intensity = 0;
int      Pos_Cold_Ticks = 0;      
int      Pos_Drift_Ticks = 0;      
int Pos_Crash_Ticks = 0; 


string   BtnName = "Btn_MarkBubble";
string   LblInt  = "Lbl_Intensity";
string   LblSpd  = "Lbl_Speed";
string   BarInt  = "Bar_Intensity_Bg";
string   BarIntF = "Bar_Intensity_Fill";
string   BarSpd  = "Bar_Speed_Bg";
string   BarSpdF = "Bar_Speed_Fill";
string   LblState= "Lbl_State"; 
string   LblRunner= "Lbl_Runner"; 
string LblTimer1= "Lbl_Timer1"; 
string LblTimer3= "Lbl_Timer3"; 


int      H_Stream = INVALID_HANDLE;
int H_Trace = INVALID_HANDLE;
string FileTraceName;
long Trace_LastWriteMSC = 0;
double Trace_LastMid = 0.0;
double Trace_LastSpd = 0.0;
double Trace_LastEff = 0.0;
double Trace_LastChop = 0.0;
double Trace_LastOp = 0.0;
double Trace_LastInt = 0.0;

int      H_Events = INVALID_HANDLE;

int      H_TTopp = INVALID_HANDLE;
// ============================
// OPPORTUNITY MASTER CSV (TT + FOT ventanas)
// - TT real: SIEMPRE que toca autocorte (TT2_Touched flanco)
// - TT_PRE: ticks de los 3000ms previos al toque (burbujeo pre-autocorte)
// - FOT_WIN: ticks desde el tick exacto de TT 100% durante esa vela y la siguiente
// ============================
int   H_OppMaster = INVALID_HANDLE;
string FileOppMasterName;
long  OppMaster_EventID = 0;
ulong Pos_AssocEventID = 0; // EventID asociado a la posición abierta (TT o FOT ventana)
ulong Pos_AssocParentID = 0; // ParentID asociado (TT padre para FOT, 0 para TT)

#define OPP_TICKBUF_MAX 20000
struct OppTickSnap {
   long   tms;
   double bid, ask, mid, spreadPts;
   double tickRate, netMove, pathLen, chop, intensity, speed, eff, acc, accScore, coh, vol, mom, exitPress, op;
   int    inTrade, posType;
   double posOpen, posProfit;
   int    tt2_touched, tt2_invalid;
   double tt2_cut, tt2_t100, tt2_stop;
   int    fot_armed, fot_dir;
};
OppTickSnap OppTickBuf[OPP_TICKBUF_MAX];
int OppTickHead = 0;
int OppTickCount = 0;

// Estado TT (concepto) para Master
ulong TT_EventID = 0;
bool  TT_Active = false;
long  TT_StartMSC = 0;
datetime TT_StartBar = 0;
int   TT_DirInit = 0;
double TT_CutInit = 0.0, TT_T100Init = 0.0, TT_StopInit = 0.0;
bool  TT_EngineInvalidSeen = false;
// PreBurst agregados (3000ms)
int   TT_PreN = 0;
double TT_PreOpFrac65 = 0.0, TT_PreNetMean = 0.0, TT_PreVolMean = 0.0, TT_PreIntSlope = 0.0, TT_PreCohDelta = 0.0, TT_PreAccMin = 0.0;

// Estado Ventana FOT (post TT 100%)
bool    FOTWin_Active = false;
ulong   FOTWin_EventID = 0;
ulong   FOTWin_ParentTT = 0;
int     FOTWin_Dir = 0; // +1 BUY, -1 SELL
datetime FOTWin_StartBar = 0;
datetime FOTWin_EndTime = 0;
double  FOTWin_Anchor = 0.0;
int     FOTWin_SignalCount = 0;
long    FOTWin_FirstSignalMSC = 0;

// ============================
// FIX A/B/C: TTMaster + Multi FOT windows + FOT256 window (Opportunity Master)
// ============================
#define TTMASTER_MAX 64
struct TTMasterEv {
   bool    active;
   ulong   id;
   long    startMSC;
   datetime startBar;
   int     dir;
   double  cut, t100, stop;
   double  mfe, mae;
   bool    engineInvalidSeen;
   int     preN;
   double  preOpFrac65, preNetMean, preVolMean, preIntSlope, preCohDelta, preAccMin;
};
TTMasterEv TTMaster[TTMASTER_MAX];
bool TTMaster_LastTouched = false;

#define FOTWIN_MAX 8
struct FOTWinEv {
   bool     active;
   ulong    id;
   ulong    parentTT;
   int      dir;
   datetime startBar;
   datetime endTime;
   int      signalCount;
   long     firstSignalMSC;
};
FOTWinEv FOTWinList[FOTWIN_MAX];

bool     FOT256Win_Active = false;
ulong    FOT256Win_ID = 0;
ulong    FOT256Win_ParentTT = 0;
datetime FOT256Win_StartBar = 0;
datetime FOT256Win_EndTime = 0;
long     FOT256Win_LastBrakeConfirm = 0;


string   FileTToppName;

// ---- TT Concept tracking: TT solo empieza al tocar AUTOCORTE (TT2_Touched) ----
long     TTopp_ID = 0;
bool     TTopp_Active = false;
datetime TTopp_StartBar = 0;
long     TTopp_StartMSC = 0;
int      TTopp_Dir = 0;            // +1 up, -1 down (según TT2_PrevDir)
double   TTopp_Cut = 0.0;
double   TTopp_T100 = 0.0;
double   TTopp_Stop = 0.0;
// métricas al inicio
double   TTopp_Int0=0, TTopp_Spd0=0, TTopp_Eff0=0, TTopp_Coh0=0, TTopp_Chop0=0, TTopp_Op0=0, TTopp_TR0=0, TTopp_Mom0=0, TTopp_Vol0=0, TTopp_Acc0=0, TTopp_AccSc0=0;
// tracking MFE/MAE
double   TTopp_MFE=0.0;
double   TTopp_MAE=0.0;
// métricas al final
long     TTopp_EndMSC = 0;
double   TTopp_Int1=0, TTopp_Spd1=0, TTopp_Eff1=0, TTopp_Coh1=0, TTopp_Chop1=0, TTopp_Op1=0, TTopp_TR1=0, TTopp_Mom1=0, TTopp_Vol1=0, TTopp_Acc1=0, TTopp_AccSc1=0;
string   TTopp_Outcome = "";       // "SL" | "100" | "ABORT"
string   TTopp_OutcomeReason = "";

// last touched state (para detectar flanco)
bool     TTopp_LastTouched = false;

string   FileStreamName;
string   FileEventsName;


double ProbBoostLevel_Up   = 0.0;   
double ProbBoostLevel_Down = 0.0;   
bool   ProbBoostFlag_Up    = false; 
bool   ProbBoostFlag_Down  = false; 
int    GiroCount = 0;               
int    Last_Giro_Dir = 0;           
int    Fatigue_Dir = 0;             
datetime Last_TT_Close_Time = 0;    

datetime Giro_LastBarTime = 0;      
datetime Giro_SessionStartBar = 0; 
bool     Giro_FirstSet = false;    
double   Giro_RefLevel = 0.0;      
long     Giro_LastFlipMSC = 0;     

double FOT256_Level = 0.0;          
bool   FOT256_Active = false;       
int    FOT256_Dir = 0;              
double FOT256_PeakSpeed = 0.0;      
int    FOT256_MicroTicks = 0;       
bool   FOT256_BrakeDetected = false; 
long FOT256_BrakeStartMSC = 0;
long FOT256_BrakeConfirmMSC = 0; // timestamp al confirmar frenazo
long FOT256_RepushStartMSC = 0;
long FOT256_LastRepushMSC = 0;
bool FOT256_SecondShotSeen = false;
long FOT256_PushDeadStartMSC = 0;
double FOT256_PrevOpPresence = 0.0;  
datetime FOT256_BarStartTime = 0;    


datetime TT2_LastRejectTime = 0;     
double   TT2_LastRejectPrice = 0.0;  





double RangeQuantileM1(int lookback, double q)
{
   if(lookback < 5) lookback = 5;
   int need = lookback + 2;
   double highs[], lows[];
   if(CopyHigh(_Symbol, TT_TF, 1, need, highs) <= 0) return 0;
   if(CopyLow (_Symbol, TT_TF, 1, need, lows ) <= 0) return 0;
   int n = MathMin(ArraySize(highs), ArraySize(lows));
   if(n <= 0) return 0;
   double ranges[]; ArrayResize(ranges, n);
   for(int i=0;i<n;i++) ranges[i] = MathMax(0.0, highs[i]-lows[i]);
   ArraySort(ranges);
   q = Clamp01(q);
   double pos = q * (n-1);
   int lo = (int)MathFloor(pos);
   int hi = (int)MathCeil(pos);
   if(lo<0) lo=0; if(lo>n-1) lo=n-1;
   if(hi<0) hi=0; if(hi>n-1) hi=n-1;
   if(hi==lo) return ranges[lo];
   double w = pos - lo;
   return ranges[lo]*(1.0-w) + ranges[hi]*w;
}







double GetGiroProbabilityBoost(int ttDir)
{
   if(!Inp_Enable_GiroCount) return 1.0;
   
   
   int dirSign = (ttDir == ORDER_TYPE_BUY ? 1 : -1);
   
   
   if(dirSign != Last_Giro_Dir) return 1.0;
   
   
   
   
   
   
   
   
   
   double boost = 1.0;
   
   switch(GiroCount)
   {
      case 2:  boost = 1.15; break;
      case 3:  boost = 1.25; break;
      case 4:  boost = 1.35; break;
      case 5:  boost = 1.30; break;
      default: boost = 1.0;  break;  
   }
   
   if(boost > 1.0)
   {
      Print(StringFormat(">>> GIRO BOOST ACTIVO | Giros=%d | Dir=%s | Boost=%.2f",
            GiroCount, (dirSign > 0 ? "BUY" : "SELL"), boost));
   }
   else if(GiroCount >= 6)
   {
      Print(StringFormat(">>> LATERALIDAD DETECTADA | Giros=%d | Sin boost (mercado lateral)",
            GiroCount));
   }
   
   return boost;
}

void UpdateTTState()
{
   if(!TTClassicEnabled()) { TT_State = 0; return; }

   datetime bar0 = iTime(_Symbol, TT_TF, 0);
   if(bar0 == TT_LastBarTime) return;
   TT_LastBarTime = bar0;

   
   double o1 = iOpen(_Symbol, TT_TF, 1);
   double h1 = iHigh(_Symbol, TT_TF, 1);
   double l1 = iLow (_Symbol, TT_TF, 1);
   double c1 = iClose(_Symbol, TT_TF, 1);
   double r1 = h1 - l1;
   if(r1 <= 0) return;

   int dir = (c1 > o1 ? 1 : (c1 < o1 ? -1 : 0));
   double body = MathAbs(c1 - o1);

   
   if(TT_State == 2)
   {
      if(TT_Dir == ORDER_TYPE_BUY && l1 < TT_PullbackExtreme) TT_PullbackExtreme = l1;
      if(TT_Dir == ORDER_TYPE_SELL && h1 > TT_PullbackExtreme) TT_PullbackExtreme = h1;

      TT_WaitBars++;
      if(TT_WaitBars > Inp_TT_MaxWaitBars) TT_State = 0;
      return;
   }

   
   if(TT_State == 0)
   {
      double rq = RangeQuantileM1(Inp_TT_LookbackBars, Inp_TT_ImpulseRangeQ);
      double bodyFrac = (r1 > 0 ? body/r1 : 0);

      if(dir != 0 && r1 >= rq && bodyFrac >= Inp_TT_BodyFracMin)
      {
         TT_State = 1;
         TT_Dir = (dir > 0 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL);
         TT_ImpulseHigh = h1;
         TT_ImpulseLow  = l1;
         TT_ImpulseRange = r1;
      }
      return;
   }

   
   if(TT_State == 1)
   {
      if(TT_ImpulseRange <= 0) { TT_State = 0; return; }

      
      if(h1 > TT_ImpulseHigh || l1 < TT_ImpulseLow) { TT_State = 0; return; }

      
      if(r1 > TT_ImpulseRange * Inp_TT_PullbackRangeMax) { TT_State = 0; return; }

      if(TT_Dir == ORDER_TYPE_BUY)
      {
         double retr = TT_ImpulseHigh - l1;
         double frac = retr / TT_ImpulseRange;
         if(frac < Inp_TT_RetraceMinFrac || frac > Inp_TT_RetraceMaxFrac) { TT_State = 0; return; }

         TT_State = 2;
         TT_TriggerPrice = TT_ImpulseHigh; 
         TT_PullbackExtreme = l1;
         TT_WaitBars = 0;
         return;
      }

      if(TT_Dir == ORDER_TYPE_SELL)
      {
         double retr = h1 - TT_ImpulseLow;
         double frac = retr / TT_ImpulseRange;
         if(frac < Inp_TT_RetraceMinFrac || frac > Inp_TT_RetraceMaxFrac) { TT_State = 0; return; }

         TT_State = 2;
         TT_TriggerPrice = TT_ImpulseLow; 
         TT_PullbackExtreme = h1;
         TT_WaitBars = 0;
         return;
      }

      TT_State = 0;
      return;
   }
}

bool TT_TouchNow(const MqlTick &tick)
{
   if(!TTClassicEnabled() || TT_State!=2) return false;
   
   double checkPrice = (Inp_TT_MidAware) ? (tick.bid + tick.ask) / 2.0 : tick.bid;

   if(TT_Dir == ORDER_TYPE_BUY)  return (checkPrice >= TT_TriggerPrice);
   if(TT_Dir == ORDER_TYPE_SELL) return (checkPrice <= TT_TriggerPrice);
   return false;
}

void TT_TryEnter(MqlTick &tick)
{
   if(!TTClassicEnabled()) return;
   if(Pos_Active) return;
   
   
   if(Inp_SniperMode && (TimeCurrent() - Last_TT_Close_Time < Inp_Sniper_MinBetweenEntriesSec)) return;

   
   if(!TT_TouchNow(tick)) return;

   
   double thrustNow = CalcThrust(Cur_Speed, Cur_Efficiency);
   double qThrust   = GetQuantile10(Thrust_History, Clamp01(Inp_Fire_ThrustQ));

   
   double giroBoost = GetGiroProbabilityBoost(TT_Dir);
   
   
   double effThreshold_TT = Inp_Fire_MinEff;
   double speedThreshold_TT = Inp_Fire_MinSpeed;
   double thrustThreshold_TT = qThrust;

   
   int dirSign_PM = (TT_Dir == ORDER_TYPE_BUY ? 1 : -1);
   if(PostMegaTT_Applies(dirSign_PM))
   {
      double pen = PostMegaTT_Penalty();
      effThreshold_TT   *= pen;
      speedThreshold_TT *= pen;
      thrustThreshold_TT*= pen;
      if(PostMegaTT_Severity >= 3 && Cur_OperatorPresence < 80.0)
         return;
      if(!PostMegaTT_LogOnce)
      {
         PostMegaTT_LogOnce = true;
         Print(StringFormat(">>> POST-MEGA TT APPLY | pen=%.2f | Eff>=%.3f Speed>=%.2f Thrust>=%.2f",
                            pen, effThreshold_TT, speedThreshold_TT, thrustThreshold_TT));
      }
   }

   
   if(giroBoost > 1.0)
   {
      
      effThreshold_TT = effThreshold_TT / giroBoost;      
      speedThreshold_TT = speedThreshold_TT / giroBoost;  
      thrustThreshold_TT = thrustThreshold_TT / giroBoost; 
      
      Print(StringFormat(">>> TT FILTROS RELAJADOS | Eff>=%.3f | Speed>=%.2f | Thrust>=%.2f", 
            effThreshold_TT, speedThreshold_TT, thrustThreshold_TT));
   }

   bool dir_ok = ((TT_Dir==ORDER_TYPE_BUY && Cur_Speed>0) || (TT_Dir==ORDER_TYPE_SELL && Cur_Speed<0));
   bool fire_ok = dir_ok && (thrustNow >= thrustThreshold_TT) && (MathAbs(Cur_Speed) >= speedThreshold_TT) && (Cur_Efficiency >= effThreshold_TT) && (Cur_Accel >= Inp_Fire_MinAccel);
   bool ctx_ok  = (Cur_Coherence >= Inp_Arm_MinCoherence) && (Cur_Intensity >= Inp_Arm_MinIntensity);
   if(!(fire_ok && ctx_ok)) return;

   
   double entry_price = (TT_Dir == ORDER_TYPE_BUY) ? tick.ask : tick.bid;
   double target_price = 0.0;
   double stop_price = 0.0;
   
   if(TT_Dir == ORDER_TYPE_BUY)
   {
      target_price = tick.ask + TT_ImpulseRange;
      stop_price   = TT_PullbackExtreme;
   }
   else
   {
      target_price = tick.bid - TT_ImpulseRange;
      stop_price   = TT_PullbackExtreme;
   }

   
   
   
   
   
   if(Inp_Fatigue_BlockPostTT && Fatigue_Dir != 0) {
      if(Fatigue_Dir == 1 && TT_Dir == ORDER_TYPE_BUY) {
         Print("    TT BLOCKED: Fatigue/Exhaustion (PrevBar Push in Buy Dir) - Profit Taking Risk");
         TT_State = 0;
         return;
      }
      if(Fatigue_Dir == -1 && TT_Dir == ORDER_TYPE_SELL) {
         Print("    TT BLOCKED: Fatigue/Exhaustion (PrevBar Push in Sell Dir) - Profit Taking Risk");
         TT_State = 0;
         return;
      }
   }

   
   int highestIdx = iHighest(_Symbol, PERIOD_M1, MODE_HIGH, Inp_Fatigue_MacroLookback, 0);
   int lowestIdx  = iLowest (_Symbol, PERIOD_M1, MODE_LOW,  Inp_Fatigue_MacroLookback, 0);
   if(highestIdx >= 0 && lowestIdx >= 0)
   {
      double macroHigh = iHigh(_Symbol, PERIOD_M1, highestIdx);
      double macroLow  = iLow (_Symbol, PERIOD_M1, lowestIdx);
      double macroRange = macroHigh - macroLow;
      
      if(macroRange >= Inp_Fatigue_MaxTrendRange)
      {
         double exhaustionZone = macroRange * 0.20;
         
         if(TT_Dir == ORDER_TYPE_BUY && tick.bid >= (macroHigh - exhaustionZone)) {
            Print(StringFormat("    TT BLOCKED: Macro Trend Exhaustion (Range=%.2f) - Buying in Top 20%% zone", macroRange));
            TT_State = 0;
            return;
         }
         if(TT_Dir == ORDER_TYPE_SELL && tick.bid <= (macroLow + exhaustionZone)) {
            Print(StringFormat("    TT BLOCKED: Macro Trend Exhaustion (Range=%.2f) - Selling in Bottom 20%% zone", macroRange));
            TT_State = 0;
            return;
         }
      }
   }
   
   
   double reward = MathAbs(target_price - entry_price);
   double risk = MathAbs(entry_price - stop_price);
   
   
   Print(StringFormat("=== TT PATTERN DETECTED === Entry=%.2f | Target=%.2f | Stop=%.2f", 
                      entry_price, target_price, stop_price));
   Print(StringFormat(">>> CALCULATING R:R: Reward=%.2f Risk=%.2f | Speed=%.2f", 
                      reward, risk, MathAbs(Cur_Speed)));
   
   
   if(risk <= 0.0)
   {
       Print("    TT REJECTED: Riesgo = 0 (SL = Entry Price)");
       TT_State = 0;
       return;
   }
   
   double rr_ratio = reward / risk;
   
   
   bool reward_acceptable = (reward >= Inp_TT_MinRewardPts);
   
   
   bool rr_acceptable = (rr_ratio >= Inp_TT_MinRRRatio);
   
   
   bool high_speed_override = (MathAbs(Cur_Speed) >= Inp_TT_HighSpeed_Override);
   
   
   bool accept_entry = (reward_acceptable && rr_acceptable) || high_speed_override;
   
   if(!accept_entry)
   {
       
       string reject_reason = "";
       if(!reward_acceptable)
          reject_reason = StringFormat("Reward=%.2f < Min=%.2f", reward, Inp_TT_MinRewardPts);
       if(!rr_acceptable)
       {
          if(reject_reason != "") reject_reason += " AND ";
          reject_reason += StringFormat("R:R=%.2f < Min=%.2f", rr_ratio, Inp_TT_MinRRRatio);
       }
       
       Print(StringFormat("    TT REJECTED: %s | Speed=%.2f (override=%.2f)", 
                         reject_reason, MathAbs(Cur_Speed), Inp_TT_HighSpeed_Override));
       Print(StringFormat("   Entry=%.2f Target=%.2f Stop=%.2f", entry_price, target_price, stop_price));
       TT_State = 0;
       return;
   }
   
   
   if(!reward_acceptable || !rr_acceptable)
   {
       
       Print(StringFormat("    TT ACCEPTED (HIGH SPEED OVERRIDE %.2f >= %.2f)", 
                         MathAbs(Cur_Speed), Inp_TT_HighSpeed_Override));
       Print(StringFormat("   R:R=%.2f (min=%.2f) Reward=%.2f (min=%.2f) | Risk=%.2f", 
                         rr_ratio, Inp_TT_MinRRRatio, reward, Inp_TT_MinRewardPts, risk));
   }
   else
   {
       
       Print(StringFormat("    TT ACCEPTED: R:R=%.2f (min=%.2f) | Reward=%.2f Risk=%.2f", 
                         rr_ratio, Inp_TT_MinRRRatio, reward, risk));
   }
   
   
   Pos_Structural_Target = target_price;
   Pos_Structural_Stop   = stop_price;
   
   
   
   DrawTTStructuralLines();

   OpenPosition(TT_Dir, tick, "TT_TT");
   TT_State = 0;
}


void DrawTTStructuralLines()
{
   
   ObjectDelete(0, "TT_Structural_SL");
   ObjectCreate(0, "TT_Structural_SL", OBJ_HLINE, 0, 0, Pos_Structural_Stop);
   ObjectSetInteger(0, "TT_Structural_SL", OBJPROP_COLOR, clrOrange);
   ObjectSetInteger(0, "TT_Structural_SL", OBJPROP_WIDTH, 2);
   ObjectSetInteger(0, "TT_Structural_SL", OBJPROP_STYLE, STYLE_SOLID);
   ObjectSetInteger(0, "TT_Structural_SL", OBJPROP_BACK, false);
   ObjectSetString(0, "TT_Structural_SL", OBJPROP_TEXT, "SL Estructural");
   
   
   ObjectDelete(0, "TT_Structural_Target");
   ObjectCreate(0, "TT_Structural_Target", OBJ_HLINE, 0, 0, Pos_Structural_Target);
   ObjectSetInteger(0, "TT_Structural_Target", OBJPROP_COLOR, clrRed);
   ObjectSetInteger(0, "TT_Structural_Target", OBJPROP_WIDTH, 2);
   ObjectSetInteger(0, "TT_Structural_Target", OBJPROP_STYLE, STYLE_DOT);
   ObjectSetInteger(0, "TT_Structural_Target", OBJPROP_BACK, false);
   ObjectSetString(0, "TT_Structural_Target", OBJPROP_TEXT, "TT 100% Target");
   
   ChartRedraw();
}


void DeleteTTStructuralLines()
{
   ObjectDelete(0, "TT_Structural_SL");
   ObjectDelete(0, "TT_Structural_Target");
   ChartRedraw();
}

void FOT_OnTTClose(double profitPts, string exitReason, double exitPrice, long tick_time_msc)
{
   
   if(!Inp_FOT_Enable) return;
   if(profitPts < Inp_FOT_MinEvidencePts) return;
   if(Inp_FOT_RequireOperatorGone && Cur_OperatorPresence > Inp_FOT_OpPresenceMax) return;

   FOT_Armed = true;
   FOT_LogFired = false;
   FOT_LastLogBarTime = 0;
   FOT_Dir = (Pos_Type == ORDER_TYPE_BUY ? ORDER_TYPE_SELL : ORDER_TYPE_BUY);
   FOT_ArmBarTime = iTime(_Symbol, TT_TF, 0);
   FOT_Bars = 0;
   FOT_AnchorPrice = exitPrice;
   
   
   FOT_Prev_Coh = Cur_Coherence;
   FOT_Prev_Eff = Cur_Efficiency;
   FOT_Prev_Chop = Cur_Chop;
   FOT_Prev_Speed = Cur_Speed;
   FOT_Prev_UpdateTime = tick_time_msc;

   Print(">>> FOT ARMED | dir=", (FOT_Dir==ORDER_TYPE_BUY?"BUY":"SELL"), " | TTexit=", exitReason, " | profit=", DoubleToString(profitPts, 2));
   
   if(H_Events != INVALID_HANDLE)
   {
      FileWrite(H_Events, tick_time_msc, "INFO", exitPrice, Cur_Intensity, Cur_Speed,
                StringFormat("FOT ARMED (100%% Fib) | dir=%s | profit=%.2f", (FOT_Dir==ORDER_TYPE_BUY?"BUY":"SELL"), profitPts),
                0, Cur_Efficiency, Cur_Accel, Cur_AccelScore, Cur_Coherence, Cur_VolumeSurge, Cur_MomentumQuality,
                Cur_FatigueScore, Cur_ExitPressure, Cur_OperatorPresence);
      FileFlush(H_Events);
   }
}



void FOT_ArmVirtual(int prevDirSign, double anchorPrice, double evidencePts, string srcTag, long tick_time_msc)
{
  if(!Inp_FOT_Enable) return;
  if(evidencePts < Inp_FOT_VirtualMinPts) return;
  if(Inp_FOT_RequireOperatorGone && Cur_OperatorPresence > Inp_FOT_OpPresenceMax) return;
  FOT_Armed = true;
  FOT_LogFired = false;
  FOT_LastLogBarTime = 0;
  FOT_Dir = (prevDirSign > 0 ? ORDER_TYPE_SELL : ORDER_TYPE_BUY);
  FOT_ArmBarTime = iTime(_Symbol, TT_TF, 0);
  FOT_Bars = 0;
  FOT_AnchorPrice = anchorPrice;
  Print(StringFormat(">>> FOT ARMED (VIRTUAL)\n src=%s\n dir=%s\n evidence=%.2f", srcTag, (FOT_Dir==ORDER_TYPE_BUY?"BUY":"SELL"), evidencePts));
  if(H_Events != INVALID_HANDLE)
  {
    FileWrite(H_Events, tick_time_msc, "INFO", anchorPrice, Cur_Intensity, Cur_Speed,
      StringFormat("FOT ARMED (VIRTUAL)\n src=%s\n dir=%s\n evidence=%.2f", srcTag, (FOT_Dir==ORDER_TYPE_BUY?"BUY":"SELL"), evidencePts),
      0, Cur_Efficiency, Cur_Accel, Cur_AccelScore, Cur_Coherence, Cur_VolumeSurge, Cur_MomentumQuality,
      Cur_FatigueScore, Cur_ExitPressure, Cur_OperatorPresence);
    FileFlush(H_Events);
  }
}
void FOT_Update()

{
   if(!Inp_FOT_Enable) { FOT_Armed=false; return; }
   if(!FOT_Armed) return;

   datetime bar0 = iTime(_Symbol, TT_TF, 0);
   if(bar0 != FOT_ArmBarTime)
   {
      FOT_ArmBarTime = bar0;
      FOT_Bars++;
      if(FOT_Bars > Inp_FOT_MaxBars) FOT_Armed = false;
   }
}

void FOT_TryEnter(MqlTick &tick)
{
  if(!Inp_FOT_Enable || !FOT_Armed) return;
  if(Inp_FOT_ExecMode <= 0) return;
  if(Pos_Active) return;
  
  if(TTClassicEnabled() && TT_State != 0) return;
  
  
  datetime barNow = iTime(_Symbol, PERIOD_M1, 0);
  if(FOT_LastEntryBarTime == barNow) {
     
     if(H_Events != INVALID_HANDLE) {
        FileWrite(H_Events, tick.time_msc, "INFO", tick.last, Cur_Intensity, Cur_Speed,
                  StringFormat(">>> FOT SKIP: Already entered this candle @ %s", TimeToString(barNow, TIME_MINUTES)),
                  0, Cur_Efficiency, Cur_Accel, Cur_AccelScore, Cur_Coherence, Cur_VolumeSurge, Cur_MomentumQuality,
                  Cur_FatigueScore, Cur_ExitPressure, Cur_OperatorPresence);
        FileFlush(H_Events);
     }
     return;
  }

  const long now_ms = tick.time_msc;
  const long t0 = now_ms - (long)Inp_FOT_TransWindowMs;
  FOTSample s0;
  if(!FOT_GetSampleAtOrBefore(t0, s0)) return;

  const double dCoh  = Cur_Coherence   - s0.coh;
  const double dEff  = Cur_Efficiency - s0.eff;
  const double dChop = Cur_Chop       - s0.chop;
  const double dSpd  = Cur_Speed      - s0.spd;

  bool speed_flipped = false;
  if(FOT_Dir == ORDER_TYPE_BUY)  speed_flipped = (s0.spd <= 0.0 && Cur_Speed > 0.0);
  

// [BH_SIMPLE3 FOT] Override: SOLO 3 vars = Flip + BrakeDrop + OpPresence
// Flip: speed_flipped
// BrakeDrop: caída de |speed| respecto a la muestra de hace TransWindow
// OpGone: Cur_OperatorPresence <= Inp_Simple_OpGoneMax
double brakeDrop = 0.0;
double baseAbs = MathAbs(s0.spd);
if(baseAbs > 1e-6) brakeDrop = (baseAbs - MathAbs(Cur_Speed)) / baseAbs;
brakeDrop = Clamp01(brakeDrop);



// --- Regime update + gate (RESACA=ULTRA)
Regime_UpdateIfNeeded(tick);
double __wsF = WinScore_FOT(speed_flipped, brakeDrop);
if(!PassRegimeGate(__wsF))
{
  if(Inp_PC_Log) Print(StringFormat("[FOT] Blocked by RegimeGate WinScore=%.3f", __wsF));
  return;
}
if(Inp_SimpleMode)
{
   bool opGone = (Cur_OperatorPresence <= Inp_Simple_OpGoneMax);
   bool enter_simple = (speed_flipped && brakeDrop >= 0.65 && opGone);
   // PC opcional para FOT (si hay modelo)
   if(Inp_PC_Enable && PC_FOT_Loaded)
   {
      double prior = Inp_PC_Prior;
      double post = PC_Posterior_FOT(prior, (speed_flipped?1.0:0.0), brakeDrop, Cur_OperatorPresence);
      double gain = post - prior;
      if(Inp_PC_Log)
         Print(StringFormat("FOT PC: prior=%.2f post=%.2f gain=%.2f | flip=%d brake=%.2f op=%.1f", prior, post, gain, (int)speed_flipped, brakeDrop, Cur_OperatorPresence));
      enter_simple = enter_simple && (post >= Inp_PC_MinPosterior && gain >= Inp_PC_MinGain);
   }
   if(!enter_simple) return;
   // si llega aquí, forzamos entrada como FOT (sin triggers complejos)
}

if(FOT_Dir == ORDER_TYPE_SELL) speed_flipped = (s0.spd >= 0.0 && Cur_Speed < 0.0);

  bool trigger_exh = (dCoh <= Inp_FOT_Exh_DeltaCoh && dEff <= Inp_FOT_Exh_DeltaEff && dChop >= Inp_FOT_Exh_DeltaChop);
  bool trigger_inj = (dCoh >= Inp_FOT_Inj_DeltaCoh && dEff >= Inp_FOT_Inj_DeltaEff && dChop <= Inp_FOT_Inj_DeltaChop && speed_flipped);

  bool min_activity = (Cur_Intensity >= Inp_FOT_MinIntensity);
  bool dir_ok = ((FOT_Dir==ORDER_TYPE_BUY && Cur_Speed > 0.0) || (FOT_Dir==ORDER_TYPE_SELL && Cur_Speed < 0.0));

  
  if(Inp_Fatigue_BlockPostTT && Fatigue_Dir != 0) {
     
     
     
     if(Fatigue_Dir == 1 && FOT_Dir == ORDER_TYPE_SELL) {
        Print("    FOT BLOCKED: Fatigue (Giant UP trend detected) - Avoid entering SELL reversal");
        FOT_Armed = false; 
        return;
     }
     if(Fatigue_Dir == -1 && FOT_Dir == ORDER_TYPE_BUY) {
        Print("    FOT BLOCKED: Fatigue (Giant DOWN trend detected) - Avoid entering BUY reversal");
        FOT_Armed = false; 
        return;
     }
  }

  
  
  
  bool isBoosted = false;
  
  if(ProbBoostFlag_Up && FOT_Dir == ORDER_TYPE_SELL) isBoosted = true;
  if(ProbBoostFlag_Down && FOT_Dir == ORDER_TYPE_BUY) isBoosted = true;
  
  if(Fatigue_Dir == 1 && FOT_Dir == ORDER_TYPE_SELL) isBoosted = true;
  if(Fatigue_Dir == -1 && FOT_Dir == ORDER_TYPE_BUY) isBoosted = true;

  double reqSpeed = Inp_FOT_MinAbsSpeed;
  double reqEff   = Inp_FOT_MinEffAbs;
  double reqChop  = Inp_FOT_MaxChopAbs;
  
  if(isBoosted)
  {
     reqSpeed *= 0.6; 
     reqEff   *= 0.6; 
     reqChop  *= 1.4; 
     Print(">>> FOT BOOSTED: Gates Relaxed (Fib256 or Fatigue) for Reversal Opportunity");
  }
  
  
  
  if(Pos_MaxProfit <= 0) 
  {
     double retracePts = 0;
     
     
     if(MathAbs(Cur_Speed) > 6.0 && Cur_Intensity > 60.0 && speed_flipped) {
        reqEff = 0.0; 
        reqChop = 100.0; 
        Print(">>> FOT GIANT REACTION OVERRIDE: Violent Reversal Detected");
     }
  }

  bool min_speed = (MathAbs(Cur_Speed) >= reqSpeed);
  bool quality_ok = (Cur_Efficiency >= reqEff && Cur_Chop <= reqChop);
  bool should_enter = (min_activity && dir_ok && min_speed && quality_ok && (trigger_exh || trigger_inj));

  if(H_Events != INVALID_HANDLE)
  {
    string ttype = trigger_exh ? "EXHAUSTION" : (trigger_inj ? "INJECTION" : "NONE");
    FileWrite(H_Events, now_ms, "INFO", tick.last, Cur_Intensity, Cur_Speed,
      StringFormat("FOT_Transition | dir=%s type=%s enter=%d | dCoh=%.1f dEff=%.3f dChop=%.2f dSpd=%.2f flip=%d",
        (FOT_Dir==ORDER_TYPE_BUY?"BUY":"SELL"), ttype, (int)should_enter, dCoh, dEff, dChop, dSpd, (int)speed_flipped),
      0, Cur_Efficiency, Cur_Accel, Cur_AccelScore, Cur_Coherence, Cur_VolumeSurge, Cur_MomentumQuality,
      Cur_FatigueScore, Cur_ExitPressure, Cur_OperatorPresence);
    FileFlush(H_Events);
  }

  if(!should_enter) return;

  if(Inp_FOT_ExecMode == 1)
  {
    datetime bar0 = iTime(_Symbol, TT_TF, 0);
    if(!FOT_LogFired || bar0 != FOT_LastLogBarTime)
    {
      FOT_LastLogBarTime = bar0;
      FOT_LogFired = true;
      if(H_Events != INVALID_HANDLE)
      {
        FileWrite(H_Events, now_ms, "INFO", tick.last, Cur_Intensity, Cur_Speed,
          StringFormat("FOT WOULD_FIRE (%s)", (trigger_exh?"EXHAUSTION":"INJECTION")),
          0, Cur_Efficiency, Cur_Accel, Cur_AccelScore, Cur_Coherence, Cur_VolumeSurge, Cur_MomentumQuality,
          Cur_FatigueScore, Cur_ExitPressure, Cur_OperatorPresence);
        FileFlush(H_Events);
      }
    }
    return;
  }

  if(Inp_FOT_ExecMode == 2)
  {
    
    datetime barNow = iTime(_Symbol, PERIOD_M1, 0);
    FOT_LastEntryBarTime = barNow;
    
    Print(StringFormat(">>> FOT ENTRY (%s) dir=%s Entry=%.2f | Candle=%s | dCoh=%.1f dEff=%.3f dChop=%.2f",
      (trigger_exh?"EXHAUSTION":"INJECTION"), 
      (FOT_Dir==ORDER_TYPE_BUY?"BUY":"SELL"), 
      (FOT_Dir==ORDER_TYPE_BUY?tick.ask:tick.bid),
      TimeToString(barNow, TIME_MINUTES),
      dCoh, dEff, dChop));
    // [DECISION_FINAL] contexto FOT (se finaliza al cierre de vela)
{
   datetime bt = iTime(_Symbol, PERIOD_M1, 0);
   int d = (FOT_Dir==ORDER_TYPE_BUY?1:-1);
   double entry = (FOT_Dir==ORDER_TYPE_BUY?tick.ask:tick.bid);
   DF_OpenContextKey = DF_BuildKey_FOT(bt, d, FOT_AnchorPrice, entry);
   DF_OpenContextType = "FOT";
}
OpenPosition(FOT_Dir, tick, "FOT");
    FOT_Armed = false;
    return;
  }
}












bool BurstComputeH(int horizon_ms, int dirSign, int &ticksCount, double &speed, double &eff, double &chop)
{
   ticksCount = 0;
   speed = 0.0;
   eff   = 0.0;
   chop  = 999.0;

   if(CountTicks < 3) return false;

   int idx = HeadIndex;
   long t_now = TickBuffer[idx].time_msc;
   long t_min = t_now - horizon_ms;

   int steps = MathMin(CountTicks-1, Inp_TicksBuf-1);
   int j = idx;
   double path = 0.0;
   double p_last = TickBuffer[j].smid;

   long t_start = t_now;
   double p_start = p_last;

   for(int k=0; k<steps; k++)
   {
      int prev = (j - 1 + Inp_TicksBuf) % Inp_TicksBuf;
      if(TickBuffer[prev].time_msc <= 0) break;

      double p_prev = TickBuffer[prev].smid;
      path += MathAbs(p_last - p_prev);
      p_last = p_prev;
      j = prev;
      ticksCount++;

      long tt = TickBuffer[j].time_msc;
      if(tt <= t_min)
      {
         t_start = tt;
         p_start = p_last;
         break;
      }
   }

   if(ticksCount < 2) return false;

   double dt = (double)(t_now - t_start) / 1000.0;
   if(dt <= 0.0) return false;

   double net = TickBuffer[idx].smid - p_start;
   speed = net / dt;

   eff = (path > 0.0 ? MathAbs(net) / path : 0.0);
   chop = (eff > 1e-6 ? 1.0/eff : 999.0);

   
   if(dirSign > 0 && speed <= 0.0) return false;
   if(dirSign < 0 && speed >= 0.0) return false;

   return true;
}

bool BurstDetectAdaptive(int dirSign, double &score, int &sel_hms, int &ticksCount)
{
   score = 0.0;
   sel_hms = 0;
   ticksCount = 0;

   if(!Inp_Burst_Enable) return false;
   if(Cur_Coherence < Inp_Burst_MinCoh) return false;

   int horizons[4] = {800, 1600, 3000, 5000};

   for(int i=0;i<4;i++)
   {
      int H = horizons[i];
      int H2 = MathMin(H*2, 5000);

      int n1=0,n2=0;
      double sp1=0,ef1=0,ch1=0;
      double sp2=0,ef2=0,ch2=0;

      bool ok1 = BurstComputeH(H,  dirSign, n1, sp1, ef1, ch1);
      bool ok2 = BurstComputeH(H2, dirSign, n2, sp2, ef2, ch2);
      if(!ok1) continue;
      if(n1 < Inp_Burst_MinTicks) continue;

      bool speed_good = (MathAbs(sp1) >= Inp_Burst_MinSpeed);
      bool accel_good = (ok2 ? (MathAbs(sp1) > MathAbs(sp2)) : true);
      bool chop_good  = (ch1 <= Inp_Burst_MaxChop);
      bool chop_improving = (ok2 ? (ch1 < ch2) : true);

      double sc = 0.0;
      sc += speed_good ? 0.35 : 0.0;
      sc += accel_good ? 0.35 : 0.0;
      sc += (chop_good && chop_improving) ? 0.30 : 0.0;

      if(sc >= Inp_Burst_ScoreMin)
      {
         score = sc;
         sel_hms = H;
         ticksCount = n1;
         return true;
      }
   }

   return false;
}

double GetMinEffEffectiveBy(int dirSign)
{
   double minEff = Inp_Fire_MinEff;
   
   
   
   
   
   
   
   bool good_context = (Cur_Coherence >= Inp_Arm_MinCoherence);  
   bool good_operator = (Cur_OperatorPresence >= 65.0);
   bool good_intensity = (Cur_Intensity >= 56.0);
   bool good_speed = (MathAbs(Cur_Speed) >= 2.0);
   
   
   if(good_context && good_operator && good_intensity && good_speed)
   {
      minEff = 0.12;  
      Print(StringFormat("    PROPUESTA 1 ACTIVA | MinEff=%.2f | Ctx=%d Op=%.1f Int=%.1f Spd=%.2f", 
                        minEff, (int)good_context, Cur_OperatorPresence, Cur_Intensity, MathAbs(Cur_Speed)));
      return minEff;
   }
   
   
   if(!Inp_Burst_Enable) return minEff;

   double sc=0.0; int h=0; int n=0;
   bool ok = BurstDetectAdaptive(dirSign, sc, h, n);
   if(ok)
   {
      minEff = MathMax(Inp_Burst_EffFloor, Inp_Fire_MinEff - Inp_Burst_EffRelief);
      if(Inp_Burst_Log)
      {
         static long lastLog=0;
         long now = TickBuffer[HeadIndex].time_msc;
         if(now - lastLog >= 500)
         {
            lastLog = now;
            Print(StringFormat("BurstGate ON | H=%dms ticks=%d score=%.2f | MinEff=%.2f CurEff=%.3f", h, n, sc, minEff, Cur_Efficiency));
         }
      }
   }
   return minEff;
}

// ============================
// SESSION TRACE (14:30-16:00)
// ============================
bool Trace_InWindow(datetime t)
{
   if(!Inp_SessionTrace_Enable) return false;
   MqlDateTime dt; TimeToStruct(t, dt);
   int cur = dt.hour*60 + dt.min;
   int a = Inp_SessionTrace_StartHour*60 + Inp_SessionTrace_StartMin;
   int b = Inp_SessionTrace_EndHour*60 + Inp_SessionTrace_EndMin;
   return (cur >= a && cur < b);
}

string Trace_FileName()
{
   string symbol = Symbol();
   string date = TimeToString(TimeCurrent(), TIME_DATE);
   StringReplace(date, ".", "");
   return "session_trace_" + symbol + "_" + date + ".csv";
}

void Trace_OpenIfNeeded()
{
   if(!Inp_SessionTrace_Enable) return;
   if(H_Trace != INVALID_HANDLE) return;

   FileTraceName = Trace_FileName();
   H_Trace = FileOpen(FileTraceName, FILE_WRITE|FILE_CSV|FILE_ANSI|FILE_SHARE_READ|FILE_COMMON, ";");
   if(H_Trace == INVALID_HANDLE)
   {
      Print("ERROR: No se pudo abrir SessionTrace: ", FileTraceName, " err=", GetLastError());
      return;
   }

   FileWrite(H_Trace,
      "TimeMSC","Time",
      "Bid","Ask","Mid","SpreadPts",
      "TickRate","NetMove","PathLen","Chop","Intensity","Speed","Eff","Acc","AccelScore","Coherence","VolSurge","MomQual","Fatigue","ExitPress","OpPresence",
      "IsSession","InTrade","PosType","PosOpen","PosProfit","PosMFE","EntryReason",
      "TT_State","TT_Dir","TT_Trig","TT_PBExt",
      "TT2_PrevDir","TT2_Touched","TT2_Invalid","TT2_Cut","TT2_T100","TT2_Stop",
      "FOT_Armed","FOT_Dir","FOT_Bars","FOT_Anchor",
      "PB_UpLvl","PB_DnLvl","PB_Up","PB_Dn",
      "FOT256_Peak","FOT256_Brake","FOT256_BrakeStart","FOT256_BrakeConfirm","FOT256_Micro"
   );
   FileFlush(H_Trace);
   Print(">>> SessionTrace ON: ", FileTraceName);
}

void Trace_Close()
{
   if(H_Trace != INVALID_HANDLE) FileClose(H_Trace);
   H_Trace = INVALID_HANDLE;
}

void Trace_LogTick(const MqlTick &tick)
{
   if(!Inp_SessionTrace_Enable) return;
   if(!Trace_InWindow(tick.time)) return;
   Trace_OpenIfNeeded();
   if(H_Trace == INVALID_HANDLE) return;

   double mid = 0.5*(tick.bid + tick.ask);

   // throttle
   if(Trace_LastWriteMSC > 0 && (tick.time_msc - Trace_LastWriteMSC) < Inp_SessionTrace_MinEveryMs)
   {
      if(MathAbs(mid - Trace_LastMid) < Inp_SessionTrace_EpsPrice) return;
   }

   double spreadPts = (tick.ask - tick.bid)/_Point;

   bool metricsChanged = (MathAbs(Cur_Speed - Trace_LastSpd) >= Inp_SessionTrace_EpsMetric) ||
                         (MathAbs(Cur_Efficiency - Trace_LastEff) >= 0.01) ||
                         (MathAbs(Cur_Chop - Trace_LastChop) >= 0.20) ||
                         (MathAbs(Cur_OperatorPresence - Trace_LastOp) >= 1.0) ||
                         (MathAbs(Cur_Intensity - Trace_LastInt) >= 1.0);

   if(!metricsChanged && MathAbs(mid - Trace_LastMid) < Inp_SessionTrace_EpsPrice && Trace_LastWriteMSC > 0)
   {
      if((tick.time_msc - Trace_LastWriteMSC) < (Inp_SessionTrace_MinEveryMs*4)) return;
   }

   double posProfit = 0.0;
   if(Pos_Active)
   {
      double curPx = (Pos_Type==ORDER_TYPE_BUY ? tick.bid : tick.ask);
      posProfit = (Pos_Type==ORDER_TYPE_BUY ? (curPx-Pos_OpenPrice) : (Pos_OpenPrice-curPx));
   }

   FileWrite(H_Trace,
      tick.time_msc,
      TimeToString(tick.time, TIME_SECONDS),
      DoubleToString(tick.bid,2), DoubleToString(tick.ask,2), DoubleToString(mid,2), DoubleToString(spreadPts,2),
      DoubleToString(Cur_TickRate,1), DoubleToString(Cur_NetMove,2), DoubleToString(Cur_PathLen,2), DoubleToString(Cur_Chop,2),
      DoubleToString(Cur_Intensity,1), DoubleToString(Cur_Speed,2), DoubleToString(Cur_Efficiency,3), DoubleToString(Cur_Accel,3),
      DoubleToString(Cur_AccelScore,1), DoubleToString(Cur_Coherence,1), DoubleToString(Cur_VolumeSurge,2), DoubleToString(Cur_MomentumQuality,1),
      DoubleToString(Cur_FatigueScore,1), DoubleToString(Cur_ExitPressure,1), DoubleToString(Cur_OperatorPresence,1),
      (int)IsSession, (int)Pos_Active, (int)Pos_Type, DoubleToString(Pos_OpenPrice,2), DoubleToString(posProfit,2), DoubleToString(Pos_MaxProfit,2), Pos_EntryReason,
      TT_State, TT_Dir, DoubleToString(TT_TriggerPrice,2), DoubleToString(TT_PullbackExtreme,2),
      TT2_PrevDir, (int)TT2_Touched, (int)TT2_Invalid, DoubleToString(TT2_TraceCutPrice,2), DoubleToString(TT2_TraceTarget100,2), DoubleToString(TT2_TraceStopPrice,2),
      (int)FOT_Armed, FOT_Dir, FOT_Bars, DoubleToString(FOT_AnchorPrice,2),
      DoubleToString(ProbBoostLevel_Up,2), DoubleToString(ProbBoostLevel_Down,2), (int)ProbBoostFlag_Up, (int)ProbBoostFlag_Down,
      DoubleToString(FOT256_PeakSpeed,2), (int)FOT256_BrakeDetected, (long)FOT256_BrakeStartMSC, (long)FOT256_BrakeConfirmMSC, (int)FOT256_MicroTicks
   );
   FileFlush(H_Trace);

   Trace_LastWriteMSC = tick.time_msc;
   Trace_LastMid = mid;
   Trace_LastSpd = Cur_Speed;
   Trace_LastEff = Cur_Efficiency;
   Trace_LastChop = Cur_Chop;
   Trace_LastOp = Cur_OperatorPresence;
   Trace_LastInt = Cur_Intensity;
}



// ============================
// TT Opportunity CSV (Concepto)
// - Un TT "existe" solo si toca autocorte (TT2_Touched pasa a true)
// - Outcome solo SL o 100; si el motor invalida por otra causa => ABORT (opcional)
// ============================
string TTopp_FileName()
{
   string symbol = Symbol();
   string date = TimeToString(TimeCurrent(), TIME_DATE);
   StringReplace(date, ".", "");
   return "tt_opportunities_" + symbol + "_" + date + ".csv";
}

void TTopp_OpenIfNeeded()
{
   if(!Inp_TT_OppCSV_Enable) return;
   if(H_TTopp != INVALID_HANDLE) return;
   FileTToppName = TTopp_FileName();
   H_TTopp = FileOpen(FileTToppName, FILE_WRITE|FILE_CSV|FILE_ANSI|FILE_SHARE_READ|FILE_COMMON, ";");
   if(H_TTopp == INVALID_HANDLE)
   {
      Print("ERROR: No se pudo abrir TTopp CSV: ", FileTToppName, " err=", GetLastError());
      return;
   }
   FileWrite(H_TTopp,
      "TT_ID","StartMSC","EndMSC","Dir","Cut","T100","StopLast","Outcome","OutcomeReason","MFE","MAE",
      "Int0","Spd0","Eff0","Coh0","Chop0","Op0","TR0","Mom0","Vol0","Acc0","AccSc0",
      "Int1","Spd1","Eff1","Coh1","Chop1","Op1","TR1","Mom1","Vol1","Acc1","AccSc1",
      "StartBar","EndBar"
   );
   FileFlush(H_TTopp);
   Print(">>> TTopp CSV ON: ", FileTToppName);
}

void TTopp_Close()
{
   if(H_TTopp != INVALID_HANDLE) FileClose(H_TTopp);
   H_TTopp = INVALID_HANDLE;
}

void TTopp_WriteRow()
{
   if(H_TTopp == INVALID_HANDLE) return;
   FileWrite(H_TTopp,
      TTopp_ID, TTopp_StartMSC, TTopp_EndMSC, TTopp_Dir,
      DoubleToString(TTopp_Cut,2), DoubleToString(TTopp_T100,2), DoubleToString(TTopp_Stop,2),
      TTopp_Outcome, TTopp_OutcomeReason,
      DoubleToString(TTopp_MFE,2), DoubleToString(TTopp_MAE,2),
      DoubleToString(TTopp_Int0,1), DoubleToString(TTopp_Spd0,2), DoubleToString(TTopp_Eff0,3), DoubleToString(TTopp_Coh0,1), DoubleToString(TTopp_Chop0,2), DoubleToString(TTopp_Op0,1),
      DoubleToString(TTopp_TR0,1), DoubleToString(TTopp_Mom0,1), DoubleToString(TTopp_Vol0,2), DoubleToString(TTopp_Acc0,3), DoubleToString(TTopp_AccSc0,1),
      DoubleToString(TTopp_Int1,1), DoubleToString(TTopp_Spd1,2), DoubleToString(TTopp_Eff1,3), DoubleToString(TTopp_Coh1,1), DoubleToString(TTopp_Chop1,2), DoubleToString(TTopp_Op1,1),
      DoubleToString(TTopp_TR1,1), DoubleToString(TTopp_Mom1,1), DoubleToString(TTopp_Vol1,2), DoubleToString(TTopp_Acc1,3), DoubleToString(TTopp_AccSc1,1),
      TimeToString(TTopp_StartBar, TIME_MINUTES), TimeToString(iTime(_Symbol, PERIOD_M1, 0), TIME_MINUTES)
   );
   FileFlush(H_TTopp);
}

void TTopp_Start(const MqlTick &tick)
{
   TTopp_OpenIfNeeded();
   if(H_TTopp == INVALID_HANDLE) return;

   TTopp_ID++;
   if(!Inp_OppMaster_UseTTMaster)
   {
   // --- Master TT Event START (TT real = toca autocorte) ---
   TT_EventID = (ulong)(++OppMaster_EventID);
   TT_Active = true;
   TT_StartMSC = tick.time_msc;
   TT_StartBar = iTime(_Symbol, PERIOD_M1, 0);
   TT_DirInit = TT2_PrevDir;
   TT_CutInit = TT2_CutPrice;
   TT_T100Init = TT2_Target100;
   TT_StopInit = TT2_StopPrice;
   TT_EngineInvalidSeen = false;
   // PreBurst agregados (3000ms fijo)
   TT_PreN = 0; TT_PreOpFrac65=0; TT_PreNetMean=0; TT_PreVolMean=0; TT_PreIntSlope=0; TT_PreCohDelta=0; TT_PreAccMin=0;
   Burst_ComputePre(tick.time_msc, Inp_OppMaster_PreMs, TT_PreOpFrac65, TT_PreNetMean, TT_PreVolMean, TT_PreIntSlope, TT_PreCohDelta, TT_PreAccMin, TT_PreN);
   // Volcar ticks pre 3s (burbujeo) al master
   OppMaster_DumpTTPreTicks(tick);
   }

   TTopp_Active = true;
   TTopp_StartBar = iTime(_Symbol, PERIOD_M1, 0);
   TTopp_StartMSC = tick.time_msc;
   TTopp_Dir = TT2_PrevDir;
   TTopp_Cut = TT2_CutPrice;
   TTopp_T100 = TT2_Target100;
   TTopp_Stop = TT2_StopPrice;

   TTopp_Int0 = Cur_Intensity;
   TTopp_Spd0 = Cur_Speed;
   TTopp_Eff0 = Cur_Efficiency;
   TTopp_Coh0 = Cur_Coherence;
   TTopp_Chop0 = Cur_Chop;
   TTopp_Op0 = Cur_OperatorPresence;
   TTopp_TR0 = Cur_TickRate;
   TTopp_Mom0 = Cur_MomentumQuality;
   TTopp_Vol0 = Cur_VolumeSurge;
   TTopp_Acc0 = Cur_Accel;
   TTopp_AccSc0 = Cur_AccelScore;

   TTopp_MFE = 0.0;
   TTopp_MAE = 0.0;
   TTopp_EndMSC = 0;
   TTopp_Outcome = "";
   TTopp_OutcomeReason = "";

   // log debug
   if(Inp_TT2_Log)
      Print(StringFormat(">>> TT_STARTED (CSV) id=%I64d dir=%d cut=%.2f t100=%.2f stop=%.2f", TTopp_ID, TTopp_Dir, TTopp_Cut, TTopp_T100, TTopp_Stop));
}

void TTopp_End(const MqlTick &tick, const string outcome, const string reason)
{
   if(!TTopp_Active) return;

   TTopp_EndMSC = tick.time_msc;
   TTopp_Outcome = outcome;
   TTopp_OutcomeReason = reason;

   TTopp_Int1 = Cur_Intensity;
   TTopp_Spd1 = Cur_Speed;
   TTopp_Eff1 = Cur_Efficiency;
   TTopp_Coh1 = Cur_Coherence;
   TTopp_Chop1 = Cur_Chop;
   TTopp_Op1 = Cur_OperatorPresence;
   TTopp_TR1 = Cur_TickRate;
   TTopp_Mom1 = Cur_MomentumQuality;
   TTopp_Vol1 = Cur_VolumeSurge;
   TTopp_Acc1 = Cur_Accel;
   TTopp_AccSc1 = Cur_AccelScore;

   TTopp_WriteRow();
   TTopp_Active = false;
   // cerrar estado TT master (pero mantener EventID para trade updates posteriores)
   TT_Active = false;

}

void TTopp_OnTick(const MqlTick &tick)
{
   // Detectar START = flanco TT2_Touched
   bool touchedNow = TT2_Touched && (TT2_CutPrice != 0.0);
   if(touchedNow && !TTopp_LastTouched)
   {
      // Evitar doble start en la misma vela
      datetime barNow = iTime(_Symbol, PERIOD_M1, 0);
      if(!TTopp_Active && true)
         TTopp_Start(tick);
   }
   TTopp_LastTouched = touchedNow;

   if(!TTopp_Active) return;

   // MFE/MAE tracking relativo a Cut
   double fav=0.0, adv=0.0;
   if(TTopp_Dir > 0)
   {
      fav = tick.bid - TTopp_Cut;
      adv = TTopp_Cut - tick.bid;
   }
   else if(TTopp_Dir < 0)
   {
      fav = TTopp_Cut - tick.ask;
      adv = tick.ask - TTopp_Cut;
   }
   if(fav > TTopp_MFE) TTopp_MFE = fav;
   if(adv > TTopp_MAE) TTopp_MAE = adv;

   double tol = Inp_TT2_TouchTolTicks * TT2_TickSize();

   // Outcome: 100% o SL
   bool hit100 = false;
   if(TTopp_Dir > 0) hit100 = (tick.bid >= (TTopp_T100 - tol));
   else if(TTopp_Dir < 0) hit100 = (tick.ask <= (TTopp_T100 + tol));

   bool hitSL = false;
   if(TTopp_Dir > 0) hitSL = (tick.bid <= (TTopp_Stop + tol));
   else if(TTopp_Dir < 0) hitSL = (tick.ask >= (TTopp_Stop - tol));

   if(hit100)
   {
      TTopp_End(tick, "100", "HIT_100");
      // Master SUMMARY TT (Outcome=100) y apertura ventana FOT desde ESTE tick
      if(!Inp_OppMaster_UseTTMaster) OppMaster_WriteSummaryTT(tick, "100", "HIT_100", TTopp_MFE, TTopp_MAE);
      if(!Inp_OppMaster_UseTTMaster) FOTWin_StartFromTT100(tick);

      return;
   }
   if(hitSL)
   {
      TTopp_End(tick, "SL", "HIT_SL_BEFORE_100");
      // Master SUMMARY TT (Outcome=SL)
      if(!Inp_OppMaster_UseTTMaster) OppMaster_WriteSummaryTT(tick, "SL", "HIT_SL_BEFORE_100", TTopp_MFE, TTopp_MAE);

      return;
   }

   // Si el motor invalida el TT2 por otra razón sin tocar SL/100
   // Nota: TT real NO se aborta por invalidaciones del motor. Solo outcome por precio (100 o SL).
   if(TT2_Invalid) TT_EngineInvalidSeen = true;

}

// ============================
// OPPORTUNITY MASTER: file + tick buffer + writers
// ============================
string OppMaster_FileName()
{
   string symbol = Symbol();
   string date = TimeToString(TimeCurrent(), TIME_DATE);
   StringReplace(date, ".", "");
   return "opportunity_master_" + symbol + "_" + date + ".csv";
}

void OppMaster_OpenIfNeeded()
{
   if(!Inp_OppMaster_Enable) return;
   if(H_OppMaster != INVALID_HANDLE) return;

   FileOppMasterName = OppMaster_FileName();
   H_OppMaster = FileOpen(FileOppMasterName, FILE_WRITE|FILE_CSV|FILE_ANSI|FILE_SHARE_READ|FILE_COMMON, ";");
   if(H_OppMaster == INVALID_HANDLE)
   {
      Print("ERROR: No se pudo abrir OpportunityMaster CSV: ", FileOppMasterName, " err=", GetLastError());
      return;
   }

   string header = "RowType;EventType;EventID;ParentID;TimeMSC;BarTime;Bid;Ask;Mid;SpreadPts;"
                   "TickRate;NetMove;PathLen;Chop;Intensity;Speed;Eff;Acc;AccelScore;Coherence;VolSurge;MomQual;ExitPress;OpPresence;"
                   "InTrade;PosType;PosOpen;PosProfit;"
                   "TT2_Touched;TT2_Invalid;TT2_Cut;TT2_T100;TT2_Stop;"
                   "TT_Dir;TT_Cut;TT_T100;TT_Stop;"
                   "Outcome;OutcomeReason;MFE;MAE;"
                   "PreN;PreOpFrac65;PreNetMean;PreVolMean;PreIntSlope;PreCohDelta;PreAccMin;"
                   "FOTWin_Dir;FOT_Armed;FOT_Type;FOT_Enter;dCoh;dEff;dChop;dSpd;Flip;"
                   "TradeAction;TradeTicket;TradePrice;TradeProfitPts;TradeReason;TradeExitReason;"
                   "FOT256_Peak;FOT256_Brake;FOT256_BrakeStart;FOT256_BrakeConfirm;FOT256_Micro;SpeedNow2s;SpeedBase;SpeedZ;ExhScore;FlipTicks";

   OM_WriteLine(header);
   Print(">>> OpportunityMaster CSV ON: ", FileOppMasterName);
}


void OppMaster_Close()
{
   if(H_OppMaster != INVALID_HANDLE) FileClose(H_OppMaster);
   H_OppMaster = INVALID_HANDLE;
}

void OppTick_Add(const MqlTick &tick)
{
   // buffer de snapshots por tick (para poder volcar ventana pre-3s al tocar autocorte)
   OppTickSnap s;
   s.tms = tick.time_msc;
   s.bid = tick.bid;
   s.ask = tick.ask;
   s.mid = 0.5*(tick.bid + tick.ask);
   s.spreadPts = (tick.ask - tick.bid)/_Point;
   s.tickRate = Cur_TickRate;
   s.netMove  = Cur_NetMove;
   s.pathLen  = Cur_PathLen;
   s.chop     = Cur_Chop;
   s.intensity= Cur_Intensity;
   s.speed    = Cur_Speed;
   s.eff      = Cur_Efficiency;
   s.acc      = Cur_Accel;
   s.accScore = Cur_AccelScore;
   s.coh      = Cur_Coherence;
   s.vol      = Cur_VolumeSurge;
   s.mom      = Cur_MomentumQuality;
   s.exitPress= Cur_ExitPressure;
   s.op       = Cur_OperatorPresence;
   s.inTrade  = (int)Pos_Active;
   s.posType  = (int)Pos_Type;
   s.posOpen  = Pos_OpenPrice;
   double posProfit=0.0;
   if(Pos_Active)
   {
      double curPx = (Pos_Type==ORDER_TYPE_BUY ? tick.bid : tick.ask);
      posProfit = (Pos_Type==ORDER_TYPE_BUY ? (curPx-Pos_OpenPrice) : (Pos_OpenPrice-curPx));
   }
   s.posProfit = posProfit;
   s.tt2_touched = (int)TT2_Touched;
   s.tt2_invalid = (int)TT2_Invalid;
   s.tt2_cut = TT2_CutPrice;
   s.tt2_t100 = TT2_Target100;
   s.tt2_stop = TT2_StopPrice;
   s.fot_armed = (int)FOT_Armed;
   s.fot_dir   = (int)FOT_Dir;
   OppTickBuf[OppTickHead] = s;
   OppTickHead++; if(OppTickHead>=OPP_TICKBUF_MAX) OppTickHead=0;
   if(OppTickCount<OPP_TICKBUF_MAX) OppTickCount++;
}



void OppMaster_WriteSummaryTT(const MqlTick &tick,const string outcome,const string reason,double mfe,double mae)
{
   if(!Inp_OppMaster_Enable) return;
   OppMaster_OpenIfNeeded();
   if(H_OppMaster==INVALID_HANDLE) return;
   string line="";
   OM_Add(line,"SUMMARY"); OM_Add(line,"TT"); OM_Add(line,IntegerToString((long)TT_EventID)); OM_Add(line,"0");
   OM_Add(line,IntegerToString((long)TT_StartMSC)); OM_Add(line,TimeToString(TT_StartBar,TIME_MINUTES));
   OM_AddEmpty(line,4+14+4);
   OM_Add(line,"1"); OM_Add(line,IntegerToString((int)TT_EngineInvalidSeen));
   OM_Add(line,DoubleToString(TT_CutInit,2)); OM_Add(line,DoubleToString(TT_T100Init,2)); OM_Add(line,DoubleToString(TT_StopInit,2));
   OM_Add(line,IntegerToString(TT_DirInit)); OM_Add(line,DoubleToString(TT_CutInit,2)); OM_Add(line,DoubleToString(TT_T100Init,2)); OM_Add(line,DoubleToString(TT_StopInit,2));
   OM_Add(line,OM_S(outcome)); OM_Add(line,OM_S(reason)); OM_Add(line,DoubleToString(mfe,2)); OM_Add(line,DoubleToString(mae,2));
   OM_Add(line,IntegerToString(TT_PreN)); OM_Add(line,DoubleToString(TT_PreOpFrac65,3)); OM_Add(line,DoubleToString(TT_PreNetMean,3));
   OM_Add(line,DoubleToString(TT_PreVolMean,3)); OM_Add(line,DoubleToString(TT_PreIntSlope,3)); OM_Add(line,DoubleToString(TT_PreCohDelta,3));
   OM_Add(line,DoubleToString(TT_PreAccMin,3));
   OM_AddEmpty(line,9+6);
   OM_Add(line,DoubleToString(FOT256_PeakSpeed,2)); OM_Add(line,IntegerToString((int)FOT256_BrakeDetected));
   OM_Add(line,IntegerToString((long)FOT256_BrakeStartMSC)); OM_Add(line,IntegerToString((long)FOT256_BrakeConfirmMSC));
   line += IntegerToString((int)FOT256_MicroTicks);
   OM_WriteLine(line);
   FileFlush(H_OppMaster);
}





// [MAXQ] Write tick row using a stored OppTickSnap (historical snapshot) instead of current Cur_* globals.
void OppMaster_WriteTickSnap(const string rowType,const string eventType,ulong eventID,ulong parentID,const OppTickSnap &s,
                             int fotType=0,int fotEnter=0,double dCoh=0,double dEff=0,double dChop=0,double dSpd=0,int flip=0)
{
   if(!Inp_OppMaster_Enable || !Inp_OppMaster_LogTicks) return;
   OppMaster_OpenIfNeeded();
   if(H_OppMaster==INVALID_HANDLE) return;

   datetime barNow = iTime(_Symbol, PERIOD_M1, 0);
   string line="";
   OM_Add(line,rowType);
   OM_Add(line,eventType);
   OM_Add(line,IntegerToString((long)eventID));
   OM_Add(line,IntegerToString((long)parentID));
   OM_Add(line,IntegerToString((long)s.tms));
   OM_Add(line,TimeToString(barNow,TIME_MINUTES));
   OM_Add(line,DoubleToString(s.bid,2));
   OM_Add(line,DoubleToString(s.ask,2));
   OM_Add(line,DoubleToString(s.mid,2));
   OM_Add(line,DoubleToString(s.spreadPts,2));
   OM_Add(line,DoubleToString(s.tickRate,1));
   OM_Add(line,DoubleToString(s.netMove,2));
   OM_Add(line,DoubleToString(s.pathLen,2));
   OM_Add(line,DoubleToString(s.chop,2));
   OM_Add(line,DoubleToString(s.intensity,1));
   OM_Add(line,DoubleToString(s.speed,2));
   OM_Add(line,DoubleToString(s.eff,3));
   OM_Add(line,DoubleToString(s.acc,3));
   OM_Add(line,DoubleToString(s.accScore,1));
   OM_Add(line,DoubleToString(s.coh,1));
   OM_Add(line,DoubleToString(s.vol,2));
   OM_Add(line,DoubleToString(s.mom,1));
   OM_Add(line,DoubleToString(s.exitPress,1));
   OM_Add(line,DoubleToString(s.op,1));

   OM_Add(line,IntegerToString(s.inTrade));
   OM_Add(line,IntegerToString(s.posType));
   OM_Add(line,DoubleToString(s.posOpen,2));
   OM_Add(line,DoubleToString(s.posProfit,2));

   OM_Add(line,IntegerToString(s.tt2_touched));
   OM_Add(line,IntegerToString(s.tt2_invalid));
   OM_Add(line,DoubleToString(s.tt2_cut,2));
   OM_Add(line,DoubleToString(s.tt2_t100,2));
   OM_Add(line,DoubleToString(s.tt2_stop,2));

   // TT init (from current TT master globals)
   OM_Add(line,IntegerToString(TT_DirInit));
   OM_Add(line,DoubleToString(TT_CutInit,2));
   OM_Add(line,DoubleToString(TT_T100Init,2));
   OM_Add(line,DoubleToString(TT_StopInit,2));

   // Outcome/MFE/MAE columns empty for ticks
   OM_AddEmpty(line,4);

   // PreBurst aggregates (computed at TT start)
   OM_Add(line,IntegerToString(TT_PreN));
   OM_Add(line,DoubleToString(TT_PreOpFrac65,3));
   OM_Add(line,DoubleToString(TT_PreNetMean,3));
   OM_Add(line,DoubleToString(TT_PreVolMean,3));
   OM_Add(line,DoubleToString(TT_PreIntSlope,3));
   OM_Add(line,DoubleToString(TT_PreCohDelta,3));
   OM_Add(line,DoubleToString(TT_PreAccMin,3));

   // FOT window fields (unused for TT_PRE)
   OM_Add(line,IntegerToString(FOTWin_Dir));
   OM_Add(line,IntegerToString((int)FOT_Armed));
   OM_Add(line,IntegerToString(fotType));
   OM_Add(line,IntegerToString(fotEnter));
   OM_Add(line,DoubleToString(dCoh,2));
   OM_Add(line,DoubleToString(dEff,3));
   OM_Add(line,DoubleToString(dChop,2));
   OM_Add(line,DoubleToString(dSpd,2));
   OM_Add(line,IntegerToString(flip));

   // Trade columns empty
   OM_AddEmpty(line,6);

   // FOT256 columns (optional)
   OM_Add(line,DoubleToString(FOT256_PeakSpeed,2));
   OM_Add(line,IntegerToString((int)FOT256_BrakeDetected));
   OM_Add(line,IntegerToString((long)FOT256_BrakeStartMSC));
   OM_Add(line,IntegerToString((long)FOT256_BrakeConfirmMSC));
   line += IntegerToString((int)FOT256_MicroTicks);

   OM_WriteLine(line);
}

void OppMaster_DumpTTPreTicks(const MqlTick &tick)
{
   if(!Inp_OppMaster_Enable || !Inp_OppMaster_LogTicks) return;
   // Dump TT_PRE only once per TT EventID
   static ulong lastDumpedTT = 0;
   if(TT_EventID == 0) return;
   if(TT_EventID == lastDumpedTT) return;
   lastDumpedTT = TT_EventID;

   const long now_ms = tick.time_msc;
   const long t0 = now_ms - (long)Inp_OppMaster_PreMs;

   long lastWritten = 0;
   // Iterate buffer from oldest -> newest
   int start = OppTickHead - OppTickCount;
   if(start < 0) start += OPP_TICKBUF_MAX;

   for(int k=0; k<OppTickCount; k++)
   {
      int idx = start + k;
      if(idx >= OPP_TICKBUF_MAX) idx -= OPP_TICKBUF_MAX;
      OppTickSnap s = OppTickBuf[idx];
      if(s.tms <= 0) continue;
      if(s.tms < t0 || s.tms > now_ms) continue;

      // Downsample to control file size
      if(lastWritten > 0 && (s.tms - lastWritten) < Inp_OppMaster_TTPre_MinEveryMs) continue;
      lastWritten = s.tms;

      OppMaster_WriteTickSnap("TICK","TT_PRE", TT_EventID, 0, s);
   }
}




// ============================
// FOT WINDOW: desde tick del 100% durante esa vela y la siguiente
// ============================
void FOTWin_StartFromTT100(const MqlTick &tick)
{
   if(!Inp_OppMaster_Enable) return;
   if(FOTWin_Active) return;

   FOTWin_Active = true;
   FOTWin_ParentTT = TT_EventID;
   FOTWin_EventID  = (ulong)(++OppMaster_EventID);
   FOTWin_Dir = (TT_DirInit>0 ? -1 : 1);
   FOTWin_Anchor = (TT_DirInit>0 ? tick.bid : tick.ask);
   FOTWin_StartBar = iTime(_Symbol, PERIOD_M1, 0);
   FOTWin_EndTime  = FOTWin_StartBar + (60*Inp_OppMaster_FOT_Bars);
   FOTWin_SignalCount = 0;
   FOTWin_FirstSignalMSC = 0;

   OppMaster_OpenIfNeeded();
   if(H_OppMaster==INVALID_HANDLE) return;

   // [OM] FileWrite(H_OppMaster, ...) eliminado (límite de argumentos)

   FileFlush(H_OppMaster);
}


bool FOTWin_ComputeSignal(const MqlTick &tick,int &ftype,int &enter,double &dCoh,double &dEff,double &dChop,double &dSpd,int &flip)
{
   ftype=0; enter=0; dCoh=0; dEff=0; dChop=0; dSpd=0; flip=0;
   if(!FOTWin_Active) return false;
   const long now_ms = tick.time_msc;
   const long t0 = now_ms - (long)Inp_FOT_TransWindowMs;
   FOTSample s0;
   if(!FOT_GetSampleAtOrBefore(t0, s0)) return false;
   dCoh = Cur_Coherence - s0.coh;
   dEff = Cur_Efficiency - s0.eff;
   dChop = Cur_Chop - s0.chop;
   dSpd = Cur_Speed - s0.spd;
   bool speed_flipped=false;
   if(FOTWin_Dir>0) speed_flipped = (s0.spd <= 0.0 && Cur_Speed > 0.0);
   if(FOTWin_Dir<0) speed_flipped = (s0.spd >= 0.0 && Cur_Speed < 0.0);
   flip = (int)speed_flipped;
   bool trigger_exh = (dCoh <= Inp_FOT_Exh_DeltaCoh && dEff <= Inp_FOT_Exh_DeltaEff && dChop >= Inp_FOT_Exh_DeltaChop);
   bool trigger_inj = (dCoh >= Inp_FOT_Inj_DeltaCoh && dEff >= Inp_FOT_Inj_DeltaEff && dChop <= Inp_FOT_Inj_DeltaChop && speed_flipped);
   bool min_activity = (Cur_Intensity >= Inp_FOT_MinIntensity);
   bool dir_ok = ((FOTWin_Dir>0 && Cur_Speed > 0.0) || (FOTWin_Dir<0 && Cur_Speed < 0.0));
   bool min_speed = (MathAbs(Cur_Speed) >= Inp_FOT_MinAbsSpeed);
   bool quality_ok = (Cur_Efficiency >= Inp_FOT_MinEffAbs && Cur_Chop <= Inp_FOT_MaxChopAbs);
   enter = (int)(min_activity && dir_ok && min_speed && quality_ok && (trigger_exh || trigger_inj));
   if(trigger_exh) ftype=1; else if(trigger_inj) ftype=2; else ftype=0;
   return true;
}

void FOTWin_OnTick(const MqlTick &tick)
{
   if(!FOTWin_Active) return;
   if(tick.time >= FOTWin_EndTime)
   {
      FOTWin_End(tick, "END_2_BARS");
      return;
   }
   int ftype=0, enter=0, flip=0;
   double dCoh=0,dEff=0,dChop=0,dSpd=0;
   FOTWin_ComputeSignal(tick, ftype, enter, dCoh, dEff, dChop, dSpd, flip);
   if(enter)
   {
      FOTWin_SignalCount++;
      if(FOTWin_FirstSignalMSC==0) FOTWin_FirstSignalMSC = tick.time_msc;
   }
   OppMaster_WriteTick("TICK","FOT_WIN", FOTWin_EventID, FOTWin_ParentTT, tick, ftype, enter, dCoh, dEff, dChop, dSpd, flip);
}

void FOTWin_End(const MqlTick &tick,const string reason)
{
   if(!FOTWin_Active) return;

   OppMaster_OpenIfNeeded();
   if(H_OppMaster!=INVALID_HANDLE)
   {
      // [OM] FileWrite(H_OppMaster, ...) eliminado (límite de argumentos)

      FileFlush(H_OppMaster);
   }

   FOTWin_Active=false;
   FOTWin_EventID=0;
   FOTWin_ParentTT=0;
}




// ============================
// FIX A/B/C IMPLEMENTATION BLOCK
// - A) TTMaster: registra TODOS los TT reales (flanco TT2_Touched) incluso múltiples en la misma vela
// - B) Trades: filas TRADE OPEN/CLOSE en opportunity_master con profit y asociación a EventID
// - C) FOT256: columnas + ventana FOT256 (BrakeConfirm -> 2 velas)
// ============================

int TTMaster_FindSlot()
{
   for(int i=0;i<TTMASTER_MAX;i++) if(!TTMaster[i].active) return i;
   return -1;
}

int TTMaster_FindForTrade(const MqlTick &tick)
{
   double tol = TT2_TickSize()*2.0;
   int best=-1; long bestdt=999999999;
   for(int i=0;i<TTMASTER_MAX;i++)
   {
      if(!TTMaster[i].active) continue;
      bool match = (MathAbs(TTMaster[i].cut - TT2_CutPrice) <= tol &&
                    MathAbs(TTMaster[i].t100 - TT2_Target100) <= tol &&
                    MathAbs(TTMaster[i].stop - TT2_StopPrice) <= tol);
      long dt = (long)MathAbs((double)(tick.time_msc - TTMaster[i].startMSC));
      if(match && dt<bestdt){ best=i; bestdt=dt; }
   }
   if(best>=0) return best;
   long bestStart=0; int best2=-1;
   for(int i=0;i<TTMASTER_MAX;i++)
      if(TTMaster[i].active && TTMaster[i].startMSC>bestStart){ bestStart=TTMaster[i].startMSC; best2=i; }
   return best2;
}

void TTMaster_Start(const MqlTick &tick)
{
   int slot = TTMaster_FindSlot();
   if(slot<0) return;
   TTMaster[slot].active = true;
   TTMaster[slot].id = (ulong)(++OppMaster_EventID);
   TTMaster[slot].startMSC = tick.time_msc;
   TTMaster[slot].startBar = iTime(_Symbol, PERIOD_M1, 0);
   TTMaster[slot].dir  = TT2_PrevDir;
   TTMaster[slot].cut  = TT2_CutPrice;
   TTMaster[slot].t100 = TT2_Target100;
   TTMaster[slot].stop = TT2_StopPrice;
   TTMaster[slot].mfe = 0.0;
   TTMaster[slot].mae = 0.0;
   TTMaster[slot].engineInvalidSeen = false;

   TTMaster[slot].preN=0;
   TTMaster[slot].preOpFrac65=0; TTMaster[slot].preNetMean=0; TTMaster[slot].preVolMean=0;
   TTMaster[slot].preIntSlope=0; TTMaster[slot].preCohDelta=0; TTMaster[slot].preAccMin=0;
   Burst_ComputePre(tick.time_msc, Inp_OppMaster_PreMs,
                    TTMaster[slot].preOpFrac65, TTMaster[slot].preNetMean, TTMaster[slot].preVolMean,
                    TTMaster[slot].preIntSlope, TTMaster[slot].preCohDelta, TTMaster[slot].preAccMin, TTMaster[slot].preN);

   // Reutilizamos globals existentes para volcar TT_PRE y summary TT
   TT_EventID = TTMaster[slot].id;
   TT_Active = true;
   TT_StartMSC = tick.time_msc;
   TT_StartBar = TTMaster[slot].startBar;
   TT_DirInit  = TTMaster[slot].dir;
   TT_CutInit  = TTMaster[slot].cut;
   TT_T100Init = TTMaster[slot].t100;
   TT_StopInit = TTMaster[slot].stop;
   TT_EngineInvalidSeen = false;

   TT_PreN = TTMaster[slot].preN;
   TT_PreOpFrac65 = TTMaster[slot].preOpFrac65;
   TT_PreNetMean  = TTMaster[slot].preNetMean;
   TT_PreVolMean  = TTMaster[slot].preVolMean;
   TT_PreIntSlope = TTMaster[slot].preIntSlope;
   TT_PreCohDelta = TTMaster[slot].preCohDelta;
   TT_PreAccMin   = TTMaster[slot].preAccMin;

   OppMaster_DumpTTPreTicks(tick);
}

void TTMaster_Update(const MqlTick &tick)
{
   double tol = Inp_TT2_TouchTolTicks * TT2_TickSize();
   for(int i=0;i<TTMASTER_MAX;i++)
   {
      if(!TTMaster[i].active) continue;

      double fav=0.0, adv=0.0;
      if(TTMaster[i].dir>0){ fav = tick.bid - TTMaster[i].cut; adv = TTMaster[i].cut - tick.bid; }
      else if(TTMaster[i].dir<0){ fav = TTMaster[i].cut - tick.ask; adv = tick.ask - TTMaster[i].cut; }
      if(fav > TTMaster[i].mfe) TTMaster[i].mfe = fav;
      if(adv > TTMaster[i].mae) TTMaster[i].mae = adv;
      if(TT2_Invalid) TTMaster[i].engineInvalidSeen = true;

      bool hit100=false, hitSL=false;
      if(TTMaster[i].dir>0){ hit100 = (tick.bid >= (TTMaster[i].t100 - tol)); hitSL = (tick.bid <= (TTMaster[i].stop + tol)); }
      else if(TTMaster[i].dir<0){ hit100 = (tick.ask <= (TTMaster[i].t100 + tol)); hitSL = (tick.ask >= (TTMaster[i].stop - tol)); }

      if(hit100 || hitSL)
      {
         // refrescar globals para summary writer
         TT_EventID = TTMaster[i].id;
         TT_StartMSC = TTMaster[i].startMSC;
         TT_StartBar = TTMaster[i].startBar;
         TT_DirInit  = TTMaster[i].dir;
         TT_CutInit  = TTMaster[i].cut;
         TT_T100Init = TTMaster[i].t100;
         TT_StopInit = TTMaster[i].stop;
         TT_PreN = TTMaster[i].preN;
         TT_PreOpFrac65 = TTMaster[i].preOpFrac65;
         TT_PreNetMean  = TTMaster[i].preNetMean;
         TT_PreVolMean  = TTMaster[i].preVolMean;
         TT_PreIntSlope = TTMaster[i].preIntSlope;
         TT_PreCohDelta = TTMaster[i].preCohDelta;
         TT_PreAccMin   = TTMaster[i].preAccMin;
         TT_EngineInvalidSeen = TTMaster[i].engineInvalidSeen;

         if(hit100)
         {
            OppMaster_WriteSummaryTT(tick, "100", "HIT_100", TTMaster[i].mfe, TTMaster[i].mae);
            FOTWin_StartFromTT100Ex(tick, TTMaster[i].id, TTMaster[i].dir);
         }
         else
         {
            OppMaster_WriteSummaryTT(tick, "SL", "HIT_SL_BEFORE_100", TTMaster[i].mfe, TTMaster[i].mae);
         }

         TTMaster[i].active = false;
      }
   }
}

void TTMaster_OnTick(const MqlTick &tick)
{
   if(!Inp_OppMaster_UseTTMaster) return;
   bool touchedNow = (TT2_Touched && (TT2_CutPrice!=0.0));
   if(touchedNow && !TTMaster_LastTouched)
      TTMaster_Start(tick);
   TTMaster_LastTouched = touchedNow;
   TTMaster_Update(tick);
}

// ---- Multi FOT windows ----
int FOTWin_FindSlot()
{
   for(int i=0;i<FOTWIN_MAX;i++) if(!FOTWinList[i].active) return i;
   return -1;
}

int FOTWin_FindForTrade(const MqlTick &tick)
{
   int best=-1; datetime bestStart=0;
   for(int i=0;i<FOTWIN_MAX;i++)
   {
      if(!FOTWinList[i].active) continue;
      if(tick.time < FOTWinList[i].startBar || tick.time >= FOTWinList[i].endTime) continue;
      if(FOTWinList[i].startBar >= bestStart){ bestStart=FOTWinList[i].startBar; best=i; }
   }
   return best;
}

void FOTWin_StartFromTT100Ex(const MqlTick &tick, ulong parentTT, int ttDir)
{
   if(!Inp_OppMaster_Enable) return;
   int slot = FOTWin_FindSlot();
   if(slot<0) return;
   FOTWinList[slot].active = true;
   FOTWinList[slot].parentTT = parentTT;
   FOTWinList[slot].id = (ulong)(++OppMaster_EventID);
   FOTWinList[slot].dir = (ttDir>0 ? -1 : 1);
   FOTWinList[slot].startBar = iTime(_Symbol, PERIOD_M1, 0);
   FOTWinList[slot].endTime  = FOTWinList[slot].startBar + (60*Inp_OppMaster_FOT_Bars);
   FOTWinList[slot].signalCount = 0;
   FOTWinList[slot].firstSignalMSC = 0;

   OppMaster_OpenIfNeeded();
   if(H_OppMaster==INVALID_HANDLE) return;
   // [OM] FileWrite(H_OppMaster, ...) eliminado (límite de argumentos)

   FileFlush(H_OppMaster);
}

void FOTWin_OnTickAll(const MqlTick &tick)
{
   if(!Inp_OppMaster_UseTTMaster) return;
   for(int i=0;i<FOTWIN_MAX;i++)
   {
      if(!FOTWinList[i].active) continue;
      if(tick.time >= FOTWinList[i].endTime)
      {
         OppMaster_OpenIfNeeded();
         if(H_OppMaster!=INVALID_HANDLE)
         {
            // [OM] FileWrite(H_OppMaster, ...) eliminado (límite de argumentos)

            FileFlush(H_OppMaster);
         }
         FOTWinList[i].active=false;
         continue;
      }

      int ftype=0, enter=0, flip=0;
      double dCoh=0,dEff=0,dChop=0,dSpd=0;
      FOTWin_Dir = FOTWinList[i].dir;
      FOTWin_ComputeSignal(tick, ftype, enter, dCoh, dEff, dChop, dSpd, flip);
      if(enter){ FOTWinList[i].signalCount++; if(FOTWinList[i].firstSignalMSC==0) FOTWinList[i].firstSignalMSC=tick.time_msc; }
      OppMaster_WriteTick("TICK","FOT_WIN", FOTWinList[i].id, FOTWinList[i].parentTT, tick, ftype, enter, dCoh, dEff, dChop, dSpd, flip);
   }
}

// ---- Trade rows ----
void OppMaster_WriteTradeOpen(const MqlTick &tick, ulong eventID, ulong parentID, long ticket, double price, string reason)
{
   if(!Inp_OppMaster_Enable || !Inp_OppMaster_LogTrades) return;
   OppMaster_OpenIfNeeded();
   if(H_OppMaster==INVALID_HANDLE) return;
   string line="";
   OM_Add(line,"TRADE"); OM_Add(line,"OPEN"); OM_Add(line,IntegerToString((long)eventID)); OM_Add(line,IntegerToString((long)parentID));
   OM_Add(line,IntegerToString((long)tick.time_msc)); OM_Add(line,TimeToString(iTime(_Symbol,PERIOD_M1,0),TIME_MINUTES));
   OM_AddEmpty(line,4+14+4+5+4+4+7+9);
   OM_Add(line,"OPEN"); OM_Add(line,IntegerToString(ticket)); OM_Add(line,DoubleToString(price,2)); OM_Add(line,"0"); OM_Add(line,OM_S(reason)); OM_Add(line,"");
   OM_Add(line,DoubleToString(FOT256_PeakSpeed,2)); OM_Add(line,IntegerToString((int)FOT256_BrakeDetected));
   OM_Add(line,IntegerToString((long)FOT256_BrakeStartMSC)); OM_Add(line,IntegerToString((long)FOT256_BrakeConfirmMSC));
   line += IntegerToString((int)FOT256_MicroTicks);
   OM_WriteLine(line);
   FileFlush(H_OppMaster);
}


void OppMaster_WriteTradeClose(const MqlTick &tick, ulong eventID, ulong parentID, long ticket, double price, double profitPts, string entryReason, string exitReason)
{
   if(!Inp_OppMaster_Enable || !Inp_OppMaster_LogTrades) return;
   OppMaster_OpenIfNeeded();
   if(H_OppMaster==INVALID_HANDLE) return;
   string line="";
   OM_Add(line,"TRADE"); OM_Add(line,"CLOSE"); OM_Add(line,IntegerToString((long)eventID)); OM_Add(line,IntegerToString((long)parentID));
   OM_Add(line,IntegerToString((long)tick.time_msc)); OM_Add(line,TimeToString(iTime(_Symbol,PERIOD_M1,0),TIME_MINUTES));
   OM_AddEmpty(line,4+14+4+5+4+4+7+9);
   OM_Add(line,"CLOSE"); OM_Add(line,IntegerToString(ticket)); OM_Add(line,DoubleToString(price,2)); OM_Add(line,DoubleToString(profitPts,2)); OM_Add(line,OM_S(entryReason)); OM_Add(line,OM_S(exitReason));
   OM_Add(line,DoubleToString(FOT256_PeakSpeed,2)); OM_Add(line,IntegerToString((int)FOT256_BrakeDetected));
   OM_Add(line,IntegerToString((long)FOT256_BrakeStartMSC)); OM_Add(line,IntegerToString((long)FOT256_BrakeConfirmMSC));
   line += IntegerToString((int)FOT256_MicroTicks);
   OM_WriteLine(line);
   FileFlush(H_OppMaster);
}


// ---- FOT256 window ----
void FOT256Win_Start(const MqlTick &tick, ulong parentTT)
{
   if(!Inp_OppMaster_Enable || !Inp_OppMaster_LogFOT256) return;
   FOT256Win_Active = true;
   FOT256Win_ID = (ulong)(++OppMaster_EventID);
   FOT256Win_ParentTT = parentTT;
   FOT256Win_StartBar = iTime(_Symbol, PERIOD_M1, 0);
   FOT256Win_EndTime  = FOT256Win_StartBar + (60*Inp_OppMaster_FOT_Bars);

   OppMaster_OpenIfNeeded();
   if(H_OppMaster==INVALID_HANDLE) return;
   // [OM] FileWrite(H_OppMaster, ...) eliminado (límite de argumentos)

   FileFlush(H_OppMaster);
}

void FOT256Win_End(const MqlTick &tick, string reason)
{
   if(!FOT256Win_Active) return;
   OppMaster_OpenIfNeeded();
   if(H_OppMaster!=INVALID_HANDLE)
   {
      // [OM] FileWrite(H_OppMaster, ...) eliminado (límite de argumentos)

      FileFlush(H_OppMaster);
   }
   FOT256Win_Active=false;
   FOT256Win_ID=0;
   FOT256Win_ParentTT=0;
}

void FOT256Win_OnTick(const MqlTick &tick)
{
   if(!Inp_OppMaster_UseTTMaster || !Inp_OppMaster_LogFOT256) return;
   long bc = (long)FOT256_BrakeConfirmMSC;
   if(bc>0 && FOT256Win_LastBrakeConfirm==0)
   {
      ulong parent=0;
      long bestStart=0; int best=-1;
      for(int i=0;i<TTMASTER_MAX;i++)
         if(TTMaster[i].active && TTMaster[i].startMSC>bestStart){ bestStart=TTMaster[i].startMSC; best=i; }
      if(best>=0) parent = TTMaster[best].id;
      FOT256Win_Start(tick, parent);
   }
   FOT256Win_LastBrakeConfirm = bc;

   if(!FOT256Win_Active) return;
   if(tick.time >= FOT256Win_EndTime)
   {
      FOT256Win_End(tick, "END_2_BARS");
      return;
   }

   OppMaster_WriteTick("TICK","FOT256_WIN", FOT256Win_ID, FOT256Win_ParentTT, tick, 0, 0, 0,0,0,0,0);
}
int OnInit()
{
   Print(">>> [JAVI] FOT ExecMode FORZADO a 2 (TRADE REAL)");

 // --- INPUTS DUMP (debug) ---
 Print("[INPUTS] TT_Enable=", (int)Inp_TT_Enable,
       " TT2_Enable=", (int)Inp_TT2_Enable,
       " SniperMode=", (int)Inp_SniperMode,
       " OneTradePerM1=", (int)Inp_OneTradePerM1);
 Print(StringFormat("[INPUTS] BurstPre: Mode=%d WinMs=%d MinSamples=%d MinOpFrac=%.2f MinNet=%.2f MinVol=%.2f MaxSlope=%.2f MaxAbsCohDelta=%.2f MaxAccMin=%.2f",
       Inp_BurstPre_Mode, Inp_BurstPre_WindowMs, Inp_BurstPre_MinSamples, Inp_BurstPre_MinOpFrac, Inp_BurstPre_MinNetMoveMean, Inp_BurstPre_MinVolSurgeMean,
       Inp_BurstPre_MaxIntensitySlope, Inp_BurstPre_MaxAbsCohDelta, Inp_BurstPre_MaxAccMin));
 Print(StringFormat("[INPUTS] TT2 gates: MinCoh=%.1f MinInt=%.1f MinOpPresence=%.1f MinRR=%.2f MinReward=%.2f HighSpeedOverride=%.2f",
       Inp_TT2_MinCoherence, Inp_TT2_MinIntensity, Inp_TT2_MinOpPresence, Inp_TT_MinRRRatio, Inp_TT_MinRewardPts, Inp_TT_HighSpeed_Override));


  SmoothMid = 0.0;
  SmoothInit = false;
  KAMA_ER = 0.0;
  KAMA_SC = 0.0;
  TT_RunState = 0;
  TT_RunAt100MSC = 0;
  TT_RunDegradeStartMSC = 0;
  TT_RunLogged = false;

   ArrayResize(TickBuffer, Inp_TicksBuf);
   ArrayInitialize(Intensity_History, 0);
 ArrayInitialize(Speed_History, 0);
 ArrayInitialize(Eff_History, 0);
 ArrayInitialize(TickRate_History, 0);
 ArrayInitialize(Chop_History, 0);
 ArrayInitialize(Thrust_History, 0);
 ArrayInitialize(Coherence_History, 0);
 ArrayInitialize(MomQual_History, 0);
   HeadIndex = 0;
   CountTicks = 0;
   Last_Exit_Time = 0; 
   Pos_BE_Done = false; 
   Pos_Step1_Done = false;
   Pos_Step2_Done = false;
   Intensity_Hist_Index = 0;
   
   CreateUI();
   VUI_Create();
   VTT_Reset();

   
   string symbol = Symbol();
   string date = TimeToString(TimeCurrent(), TIME_DATE);
   StringReplace(date, ".", "");
   
   FileStreamName = "bubble_stream_" + symbol + "_" + date + ".csv";
   FileEventsName = "bubble_events_" + symbol + "_" + date + ".csv";
   
   H_Stream = FileOpen(FileStreamName, FILE_WRITE|FILE_CSV|FILE_ANSI|FILE_SHARE_READ|FILE_COMMON, ";");
   if(H_Stream != INVALID_HANDLE)
      FileWrite(H_Stream, "TimeMSC", "Price", "TickRate", "NetMove", "Chop", "Intensity", "Speed", "Eff", "Acc", "AccelScore", "Coherence", "VolSurge", "MomQual", "Fatigue", "ExitPress", "OpPresence", "InTrade", "Bid", "Ask", "SpreadPts");
      
   H_Events = FileOpen(FileEventsName, FILE_WRITE|FILE_CSV|FILE_ANSI|FILE_SHARE_READ|FILE_COMMON, ";");
   if(H_Events != INVALID_HANDLE)
      FileWrite(H_Events, "TimeMSC", "Type", "Price", "Intensity", "Speed", "Reason", "ProfitPts", "Eff", "Acc", "AccelScore", "Coherence", "VolSurge", "MomQual", "Fatigue", "ExitPress", "OpPresence");

   Print("Bubble Hunter v1.6.4 SAFE MODE (v2.0 features OFF) - Baseline Config Restored");
   // OpportunityMaster init
 // TTMaster/FOTWin/FOT256Win init (FIX A/B/C)
 for(int i=0;i<TTMASTER_MAX;i++) TTMaster[i].active=false;
 TTMaster_LastTouched = false;
 for(int i=0;i<FOTWIN_MAX;i++){ FOTWinList[i].active=false; FOTWinList[i].id=0; FOTWinList[i].parentTT=0; }
 FOT256Win_Active=false; FOT256Win_ID=0; FOT256Win_ParentTT=0; FOT256Win_LastBrakeConfirm=0;

   H_OppMaster = INVALID_HANDLE;
   FileOppMasterName = "";
   OppMaster_EventID = 0;
   OppTickHead = 0; OppTickCount = 0;
   TT_EventID = 0; TT_Active=false;
   FOTWin_Active=false; FOTWin_EventID=0; FOTWin_ParentTT=0;

// [BH_PC] bootstrap modelos desde CSV
if(Inp_PC_Enable && Inp_PC_BootstrapFromCSV){ PC_LoadTT2_FromCSV(); PC_LoadFOT_FromCSV(); }
   return(INIT_SUCCEEDED);
}




void OnDeinit(const int reason)
{
   ObjectDelete(0, BtnName);
   ObjectDelete(0, LblInt);
   ObjectDelete(0, LblSpd);
   ObjectDelete(0, BarInt);
   ObjectDelete(0, BarIntF);
   ObjectDelete(0, BarSpd);
   ObjectDelete(0, BarSpdF);
   ObjectDelete(0, LblState);
 ObjectDelete(0, LblTimer1);
 ObjectDelete(0, LblTimer3);
   
   if(H_Stream != INVALID_HANDLE) FileClose(H_Stream);
   if(H_Events != INVALID_HANDLE) FileClose(H_Events);
 if(H_Trace != INVALID_HANDLE) FileClose(H_Trace);

   TTopp_Close();
   OppMaster_Close();
}




void OnTick()
{
   static bool __MasterPrevTT2Touched = false;

   MqlTick tick;
   if(!SymbolInfoTick(Symbol(), tick)) return;

   // [DECISION_FINAL] track last tick time (ms)
   DF_LastTickMSC = tick.time_msc;

   // [VIRT] update virtual TT2 outcome
   VTT_Update(tick);

   
   
   // [JAVI FIX] actualizar OHLC M1 por tick
   UpdateTickBarOHLC(tick);
int idx = HeadIndex;
   TickBuffer[idx].time_msc = tick.time_msc;
   TickBuffer[idx].bid      = tick.bid;
   TickBuffer[idx].ask      = tick.ask;
   
   double priceA = (tick.bid + tick.ask) / 2.0; 
   TickBuffer[idx].last     = priceA;

   
   HeadIndex++;
   if(HeadIndex >= Inp_TicksBuf) HeadIndex = 0;
   CountTicks++;
   
   if(CountTicks < 20) return;
   
   CalculateMetrics(tick.time_msc, MathMax(100, Inp_WindowMs));
   Burst_AddSample(tick.time_msc); 
 PostMegaTT_Update(tick); 

   
   
   Intensity_History[Intensity_Hist_Index] = Cur_Intensity;
   Intensity_Hist_Index++;
   if(Intensity_Hist_Index >= 10) Intensity_Hist_Index = 0;
   
 
 Speed_History[Adv_Hist_Index] = Cur_Speed;
 Eff_History[Adv_Hist_Index] = Cur_Efficiency;
 TickRate_History[Adv_Hist_Index] = Cur_TickRate;
 Chop_History[Adv_Hist_Index] = Cur_Chop;
 Thrust_History[Adv_Hist_Index] = CalcThrust(Cur_Speed, Cur_Efficiency);
 Coherence_History[Adv_Hist_Index] = Cur_Coherence;
 MomQual_History[Adv_Hist_Index] = Cur_MomentumQuality;
 Adv_Hist_Index++;
 if(Adv_Hist_Index >= 10) Adv_Hist_Index = 0;
   
   
   Cur_AccelScore = CalculateAccelerationScore();
   Cur_Coherence = CalculateCoherenceIndex();
   Cur_VolumeSurge = CalculateVolumeSurge();
   Cur_MomentumQuality = CalculateMomentumQuality(5);
   Cur_FatigueScore = CalculateFatigueScore();
   Cur_ExitPressure = CalculateExitPressure();
   Cur_OperatorPresence = CalculateOperatorPresence();
   // OpportunityMaster: snapshot por tick (para ventana TT_PRE 3000ms)
   OppTick_Add(tick);


 // SessionTrace (14:30-16:00)
 Trace_LogTick(tick);
   
   
   UpdateTTState_Gated();
   
   
   if(Inp_TT2_Enable) TT2_UpdateBar();
   // TT Concept CSV: start/end por autocorte (NO contaminar con TT2 pre-eventos)
   FOT_Update();
   
   if(TT2_IsSessionStart()) {
      FOT256_DetectBrake(tick); 
   }

   
   
   
   
   
   
   if(Inp_Enable_ProbBoost256)
   {
      MqlDateTime dt; TimeToStruct(tick.time, dt);
      if(dt.hour == Inp_GiroCount_StartHour && dt.min == Inp_GiroCount_StartMin)
      {
         datetime __bar0pb = iTime(_Symbol, PERIOD_M1, 0);
         if(Fib1430_DisabledBar == __bar0pb) { /* bloqueado por NO-PATRÓN */ }
         else

         if(dt.sec < 59)
         {
            static bool Fib1430_LinesDrawn = false;  
            static double Fib1430_Target100_Up = 0.0;
            static double Fib1430_Target100_Down = 0.0;
            
            if(ProbBoostLevel_Up == 0.0)
            {
               double h1 = iHigh(_Symbol, PERIOD_M1, 1);
               double l1 = iLow (_Symbol, PERIOD_M1, 1);
               double rng = h1 - l1;
               if(rng > 0)
               {
                  
                  Fib1430_Target100_Up   = h1;                        
                  Fib1430_Target100_Down = l1;                        
                  ProbBoostLevel_Up   = l1 + (rng * Inp_FibMultiplier);  
                  ProbBoostLevel_Down = h1 - (rng * Inp_FibMultiplier);  
                  Print(StringFormat(">>> FIB 14:30 CALC: Range=%.2f | 100%%=[%.2f, %.2f] | 256%%=[%.2f, %.2f]", 
                        rng, Fib1430_Target100_Down, Fib1430_Target100_Up, ProbBoostLevel_Down, ProbBoostLevel_Up));
                  
                  
                  if(!Fib1430_LinesDrawn)
                  {
                     
                     ObjectDelete(0, "FIB_14:30_100_UP");
                     ObjectCreate(0, "FIB_14:30_100_UP", OBJ_HLINE, 0, 0, Fib1430_Target100_Up);
                     ObjectSetInteger(0, "FIB_14:30_100_UP", OBJPROP_COLOR, clrDodgerBlue);
                     ObjectSetInteger(0, "FIB_14:30_100_UP", OBJPROP_WIDTH, 2);
                     ObjectSetInteger(0, "FIB_14:30_100_UP", OBJPROP_STYLE, STYLE_SOLID);
                     ObjectSetString(0, "FIB_14:30_100_UP", OBJPROP_TEXT, "FIB 100% UP (Autocorte)");
                     
                     ObjectDelete(0, "FIB_14:30_100_DOWN");
                     ObjectCreate(0, "FIB_14:30_100_DOWN", OBJ_HLINE, 0, 0, Fib1430_Target100_Down);
                     ObjectSetInteger(0, "FIB_14:30_100_DOWN", OBJPROP_COLOR, clrDodgerBlue);
                     ObjectSetInteger(0, "FIB_14:30_100_DOWN", OBJPROP_WIDTH, 2);
                     ObjectSetInteger(0, "FIB_14:30_100_DOWN", OBJPROP_STYLE, STYLE_SOLID);
                     ObjectSetString(0, "FIB_14:30_100_DOWN", OBJPROP_TEXT, "FIB 100% DOWN (Autocorte)");
                     
                     
                     ObjectDelete(0, "FIB_14:30_256_UP");
                     ObjectCreate(0, "FIB_14:30_256_UP", OBJ_HLINE, 0, 0, ProbBoostLevel_Up);
                     ObjectSetInteger(0, "FIB_14:30_256_UP", OBJPROP_COLOR, clrMagenta);
                     ObjectSetInteger(0, "FIB_14:30_256_UP", OBJPROP_WIDTH, 2);
                     ObjectSetInteger(0, "FIB_14:30_256_UP", OBJPROP_STYLE, STYLE_DASH);
                     ObjectSetString(0, "FIB_14:30_256_UP", OBJPROP_TEXT, "FIB 256% UP (Fin Tendencia)");
                     
                     ObjectDelete(0, "FIB_14:30_256_DOWN");
                     ObjectCreate(0, "FIB_14:30_256_DOWN", OBJ_HLINE, 0, 0, ProbBoostLevel_Down);
                     ObjectSetInteger(0, "FIB_14:30_256_DOWN", OBJPROP_COLOR, clrMagenta);
                     ObjectSetInteger(0, "FIB_14:30_256_DOWN", OBJPROP_WIDTH, 2);
                     ObjectSetInteger(0, "FIB_14:30_256_DOWN", OBJPROP_STYLE, STYLE_DASH);
                     ObjectSetString(0, "FIB_14:30_256_DOWN", OBJPROP_TEXT, "FIB 256% DOWN (Fin Tendencia)");
                     
                     ChartRedraw();
                     Fib1430_LinesDrawn = true;
                     Print(">>> L  NEAS FIB 14:30 DIBUJADAS: 100% (Azul) y 256% (Magenta)");
                  }
               }
            }
            if(ProbBoostLevel_Up > 0)
            {
               if(tick.bid >= ProbBoostLevel_Up && !ProbBoostFlag_Up) {
                  Print(">>> PROB BOOST ACTIVATED: HIT 256% UP - Tracking for FOT SELL (Fin de Tendencia)");
                  ProbBoostFlag_Up = true;
                  FOT256_PeakSpeed = MathAbs(Cur_Speed); 
                  FOT256_BrakeDetected = false;
                  FOT256_MicroTicks = 0;
                        FOT256_BrakeStartMSC = 0;
 FOT256_SecondShotSeen = false;
 FOT256_PushDeadStartMSC = 0;
 FOT256_BrakeConfirmMSC = 0;
 FOT256_RepushStartMSC = 0;
 FOT256_LastRepushMSC = 0;
 FOT256_MicroTicks = 0;
 FOT256_PrevOpPresence = Cur_OperatorPresence;
               }
               if(tick.bid <= ProbBoostLevel_Down && !ProbBoostFlag_Down) {
                  Print(">>> PROB BOOST ACTIVATED: HIT 256% DOWN - Tracking for FOT BUY (Fin de Tendencia)");
                  ProbBoostFlag_Down = true;
                  FOT256_PeakSpeed = MathAbs(Cur_Speed); 
                  FOT256_BrakeDetected = false;
                  FOT256_MicroTicks = 0;
                        FOT256_BrakeStartMSC = 0;
 FOT256_SecondShotSeen = false;
 FOT256_PushDeadStartMSC = 0;
 FOT256_BrakeConfirmMSC = 0;
 FOT256_RepushStartMSC = 0;
 FOT256_LastRepushMSC = 0;
 FOT256_MicroTicks = 0;
 FOT256_PrevOpPresence = Cur_OperatorPresence;
               }
               
                
                
                static datetime FOT256_ArmCandleTime = 0;
                datetime curCandle = iTime(_Symbol, PERIOD_M1, 0);
                
                if((ProbBoostFlag_Up || ProbBoostFlag_Down) && !FOT_Armed && !Pos_Active)
                {
                   
                   if(FOT256_ArmCandleTime == curCandle) {
                      
                   }
                   else {
                   int expectedDir = ProbBoostFlag_Up ? ORDER_TYPE_SELL : ORDER_TYPE_BUY;
                   double pushDir = ProbBoostFlag_Up ? 1.0 : -1.0; 
                   
                   
                   if(Cur_Speed * pushDir > 0) 
                   {
                      if(MathAbs(Cur_Speed) > FOT256_PeakSpeed) 
                         FOT256_PeakSpeed = MathAbs(Cur_Speed);
                   }
                   
                   
                   
                   bool operatorStopped = (Cur_OperatorPresence < 60.0); 
                   bool speedLow = (MathAbs(Cur_Speed) < 2.0); 
                   
                   
                   
                   
                   
                   

                   
                   if(!FOT256_BrakeDetected && FOT256_PeakSpeed >= 4.0)
                   {
                      double curAbs = MathAbs(Cur_Speed);
                      double drop = (FOT256_PeakSpeed - curAbs) / FOT256_PeakSpeed;
                      bool brakeNow = (drop >= FOT256_BRAKE_DROP_PCT);
                      if(brakeNow)
                      {
                         if(FOT256_BrakeStartMSC == 0) FOT256_BrakeStartMSC = tick.time_msc;
                         if((tick.time_msc - FOT256_BrakeStartMSC) >= FOT256_BRAKE_MIN_MS && (Cur_Speed * pushDir) <= 0.0)
                         {
                            FOT256_BrakeDetected = true;
 FOT256_BrakeConfirmMSC = tick.time_msc;
                            Print(StringFormat(">>> FOT256 BRAKE CONFIRMED | Peak=%.2f Cur=%.2f drop=%.0f%% hold=%dms Spd=%.2f",
                                  FOT256_PeakSpeed, curAbs, drop*100.0, (int)(tick.time_msc - FOT256_BrakeStartMSC), Cur_Speed));
                         }
                      }
                      else
                      {
                         FOT256_BrakeStartMSC = 0;
                      }
                   }

                   
                   if(FOT256_BrakeDetected)
                   {
                      
                      if(Inp_FOT_RequireOperatorGone && Cur_OperatorPresence > Inp_FOT_OpPresenceMax)
                      {
                         
                      }
                      else
                      {
                         // [FOT256 v1.758] SecondShot + PushDead gate (evita entrar en el 1er amago)
// Nota MNQ: NO usamos TickRate como gate. Lo clave es: repush (2º tiro) + pushDead sostenido.

double pushNow = Cur_Speed * pushDir; // >0 => aún empuja en dirección original

// 1) Detectar 2º tiro (repush persistente)
if(pushNow > Inp_FOT256_RepushSpeedMin)
{
   if(FOT256_RepushStartMSC==0) FOT256_RepushStartMSC = tick.time_msc;
   if((tick.time_msc - FOT256_RepushStartMSC) >= Inp_FOT256_RepushPersistMs)
   {
      FOT256_SecondShotSeen = true;
      FOT256_LastRepushMSC  = tick.time_msc;
      FOT256_MicroTicks = 0;
   }
}
else
{
   FOT256_RepushStartMSC = 0;
}

// 2) Detectar "push dead" (presión original muerta) y mantenerlo
bool pushDeadNow = (pushNow <= Inp_FOT256_PushDeadSpeedMax);
if(pushDeadNow)
{
   if(FOT256_PushDeadStartMSC==0) FOT256_PushDeadStartMSC = tick.time_msc;
}
else
{
   FOT256_PushDeadStartMSC = 0;
}

bool pushDeadHeld = (FOT256_PushDeadStartMSC>0) && ((tick.time_msc - FOT256_PushDeadStartMSC) >= Inp_FOT256_PushDeadHoldMs);
bool afterBrake = (FOT256_BrakeConfirmMSC>0) && ((tick.time_msc - FOT256_BrakeConfirmMSC) >= Inp_FOT256_MinMsAfterBrake);
bool afterRepushWait = (FOT256_LastRepushMSC==0) || ((tick.time_msc - FOT256_LastRepushMSC) >= Inp_FOT256_PostRepushWaitMs);
bool okSecondShot = (!Inp_FOT256_RequireSecondShot) || FOT256_SecondShotSeen;

// 3) Contar flip solo cuando ya pasó: brake + (2º tiro opcional) + pushDead sostenido + espera post-repush
bool canCountFlip = afterBrake && okSecondShot && pushDeadHeld && afterRepushWait;
if(canCountFlip)
{
   bool flipActive = (Cur_Speed * (-pushDir) > 0.0) && (MathAbs(Cur_Speed) >= FOT256_FLIP_MIN_SPD) &&
                     (Cur_Efficiency >= Inp_FOT256_FlipMinEff) && (Cur_Chop <= Inp_FOT256_FlipMaxChop);

   if(flipActive) FOT256_MicroTicks++;
   else FOT256_MicroTicks = 0;
}
else
{
   FOT256_MicroTicks = 0;
}

FOT256_PrevOpPresence = Cur_OperatorPresence;

                         static datetime FOT256_EntryCandleTime = 0;
                         datetime barNow = iTime(_Symbol, PERIOD_M1, 0);
                         if(NoPatternBarTime != barNow && FOT256_MicroTicks >= FOT256_FLIP_MIN_TICKS && FOT256_EntryCandleTime != barNow && Inp_FOT_ExecMode==2 && Inp_AutoTrade_ON && !Pos_Active && FOT256_BrakeConfirmMSC>0 && (tick.time_msc - FOT256_BrakeConfirmMSC) >= 0)
                         {
                            MqlTick t2 = tick; 
                            FOT256_EntryCandleTime = barNow;
                            FOT_LastEntryBarTime = barNow;
                            if(Inp_SimpleMode && Cur_OperatorPresence > Inp_Simple_OpGoneMax) { /* operador no se ha ido */ } else
Print(StringFormat(">>> FOT256 DIRECT ENTRY | %s | Op=%.1f Spd=%.2f micro=%d",
                                  (expectedDir==ORDER_TYPE_BUY?"BUY":"SELL"), Cur_OperatorPresence, Cur_Speed, FOT256_MicroTicks));
                            OpenPosition(expectedDir, t2, "FOT");
                            ProbBoostFlag_Up = false;
                            ProbBoostFlag_Down = false;
                            FOT256_Active = false;
                         }
                      }
                   }

                }
             }
          }
         else { ProbBoostFlag_Up = false; ProbBoostFlag_Down = false; }
      }
      else { 
         ProbBoostLevel_Up = 0.0; 
         ProbBoostFlag_Up = false; 
         ProbBoostFlag_Down = false;
         
         static bool reset_once = false;
         if(!reset_once) {
            
            ObjectDelete(0, "FIB_14:30_100_UP");
            ObjectDelete(0, "FIB_14:30_100_DOWN");
            ObjectDelete(0, "FIB_14:30_256_UP");
            ObjectDelete(0, "FIB_14:30_256_DOWN");
         }
      }
   }

   









if(Inp_Enable_GiroCount)
{
   MqlDateTime dt; TimeToStruct(tick.time, dt);
   int curMin   = dt.hour*60 + dt.min;
   int startMin = Inp_GiroCount_StartHour*60 + Inp_GiroCount_StartMin;

   
   if(curMin < startMin)
   {
      GiroCount = 0;
      Last_Giro_Dir = 0;
      Giro_LastBarTime = 0;
      Giro_SessionStartBar = 0;
      Giro_FirstSet = false;
      Giro_RefLevel = 0.0;
      Giro_LastFlipMSC = 0;
   }
   else
   {
      
      datetime barNow = iTime(_Symbol, PERIOD_M1, 0);

      
      if(Giro_SessionStartBar == 0)
      {
         
         if(curMin == startMin)
            Giro_SessionStartBar = barNow;
         else
         {
            
            
            Giro_SessionStartBar = iTime(_Symbol, PERIOD_M1, 1);
         }
      }

      
      if(barNow != Giro_LastBarTime)
      {
         Giro_LastBarTime = barNow;

         
         if(!Giro_FirstSet)
         {
            
            datetime closedBarTime = iTime(_Symbol, PERIOD_M1, 1);
            if(closedBarTime == Giro_SessionStartBar)
            {
               double o1 = iOpen (_Symbol, PERIOD_M1, 1);
               double c1 = iClose(_Symbol, PERIOD_M1, 1);
               double h1 = iHigh (_Symbol, PERIOD_M1, 1);
               double l1 = iLow  (_Symbol, PERIOD_M1, 1);

               int dir = (c1 > o1 ? 1 : (c1 < o1 ? -1 : 0));
               if(dir != 0)
               {
                  GiroCount = 1;
                  Last_Giro_Dir = dir;
                  Giro_FirstSet = true;
                  
                  Giro_RefLevel = (dir > 0 ? l1 : h1);
                  Print(StringFormat(">>> GIRO #1 INICIAL (EXTREME-TOUCH)\n Dir=%s\n Ref=%.2f (vela %s)",
                                     (dir > 0 ? "UP  " : "DOWN  "), Giro_RefLevel, TimeToString(closedBarTime, TIME_MINUTES)));
               }
            }
         }
      }

      
      if(Giro_FirstSet && Last_Giro_Dir != 0)
      {
         
         if(Giro_LastFlipMSC != tick.time_msc)
         {
            
            double tol = 0.0;

            
            bool flipToDown = (Last_Giro_Dir > 0) && (tick.bid <= (Giro_RefLevel + tol));
            bool flipToUp   = (Last_Giro_Dir < 0) && (tick.ask >= (Giro_RefLevel - tol));

            if(flipToDown)
            {
               GiroCount++;
               Last_Giro_Dir = -1;
               
               double curH = iHigh(_Symbol, PERIOD_M1, 0);
               Giro_RefLevel = curH;
               Giro_LastFlipMSC = tick.time_msc;
               Print(StringFormat(">>> GIRO #%d\n Dir=DOWN  \n Nuevo Ref(HIGH actual)=%.2f", GiroCount, Giro_RefLevel));
            }
            else if(flipToUp)
            {
               GiroCount++;
               Last_Giro_Dir = 1;
               
               double curL = iLow(_Symbol, PERIOD_M1, 0);
               Giro_RefLevel = curL;
               Giro_LastFlipMSC = tick.time_msc;
               Print(StringFormat(">>> GIRO #%d\n Dir=UP  \n Nuevo Ref(LOW actual)=%.2f", GiroCount, Giro_RefLevel));
            }
         }
      }
   }
}

   static datetime lastFatigueBar = 0;
   static int fatigueBarsLeft = 0; 
   
   datetime bar0 = iTime(_Symbol, PERIOD_M1, 0);
   if(bar0 != lastFatigueBar)
   {
      lastFatigueBar = bar0;
      if(fatigueBarsLeft > 0) fatigueBarsLeft--; 
      if(fatigueBarsLeft == 0) Fatigue_Dir = 0;  
      
      double h1 = iHigh(_Symbol, PERIOD_M1, 1);
      double l1 = iLow (_Symbol, PERIOD_M1, 1);
      double c1 = iClose(_Symbol, PERIOD_M1, 1);
      double o1 = iOpen(_Symbol, PERIOD_M1, 1);
      double range = h1 - l1;
      int pushDir = (c1 > o1 ? 1 : (c1 < o1 ? -1 : 0));
      
      
      double thresh = MathMax(Inp_Fatigue_PushThresh, Inp_Fatigue_GiantCandlePts);
      
      if(range >= thresh && pushDir != 0) {
         Fatigue_Dir = pushDir;
         fatigueBarsLeft = Inp_Fatigue_CooldownBars; 
         Print(StringFormat(">>> FATIGUE DETECTED (Sticky): Giant Range (%.2f pts) in prev bar. Blocking %s TT for %d bars", range, (pushDir > 0 ? "BUY" : "SELL"), fatigueBarsLeft));
      }
   }

ManageTrading(tick);
 // OpportunityMaster FIX A/B/C
 TTMaster_OnTick(tick);
 FOTWin_OnTickAll(tick);
 FOT256Win_OnTick(tick);

   // TT Concept CSV: start/end por autocorte (usar estado TT2 ya actualizado por TT2_Try dentro de ManageTrading)
   TTopp_OnTick(tick);
   // OpportunityMaster: ventana FOT activa (2 velas desde tick 100%)
 // [REPLACED] FOTWin_OnTickAll(tick) usado en FIX A/B/C
   UpdateUI();

   
   string legend = "BubbleHunter v2.2\n";
   legend += "------------------\n";
   legend += "Giros: " + IntegerToString(GiroCount) + " (Last: " + (Last_Giro_Dir > 0 ? "BULL" : (Last_Giro_Dir < 0 ? "BEAR" : "NONE")) + ")\n";
   legend += "Fatigue: " + (Fatigue_Dir != 0 ? (Fatigue_Dir > 0 ? "BUY BLOCKED" : "SELL BLOCKED") : "NONE") + "\n";
   legend += "FOT Boost: " + (ProbBoostFlag_Up ? "UP (SELL)" : (ProbBoostFlag_Down ? "DOWN (BUY)" : "OFF"));
   Comment(legend);   
   if(H_Stream != INVALID_HANDLE)
   {
      if(Cur_Intensity > 30 || Pos_Active)
      {
         FileWrite(H_Stream, tick.time_msc, DoubleToString(priceA, 2), DoubleToString(Cur_TickRate, 1), DoubleToString(Cur_NetMove, 2), DoubleToString(Cur_Chop, 2), DoubleToString(Cur_Intensity, 1), DoubleToString(Cur_Speed, 1), DoubleToString(Cur_Efficiency, 2), DoubleToString(Cur_Accel, 2), DoubleToString(Cur_AccelScore, 1), DoubleToString(Cur_Coherence, 1), DoubleToString(Cur_VolumeSurge, 2), DoubleToString(Cur_MomentumQuality, 1), DoubleToString(Cur_FatigueScore, 1), DoubleToString(Cur_ExitPressure, 1), DoubleToString(Cur_OperatorPresence, 1), Pos_Active ? 1 : 0, DoubleToString(tick.bid, 2), DoubleToString(tick.ask, 2), DoubleToString((tick.ask-tick.bid)/_Point, 2));
      }
   }
}




}
bool CheckSustainedMomentum(double threshold, int consecutive_ticks)
{
   
   int count = 0;
   for(int i = 0; i < consecutive_ticks; i++)
   {
      int hist_idx = Intensity_Hist_Index - 1 - i;
      if(hist_idx < 0) hist_idx += 10;
      
      if(Intensity_History[hist_idx] > threshold)
         count++;
      else
         break; 
   }
   
   return (count >= consecutive_ticks);
}





// ============================
// [MAXQ FIX] External broker SL/TP close logging into OpportunityMaster
// Ensures OPEN==CLOSE even when broker executes SL/TP (position disappears)
// ============================
bool OM_GetLastExitDealByPosID(const ulong pos_id,
                              ulong &deal_ticket,
                              double &exit_price,
                              double &profit_money,
                              long &deal_reason,
                              datetime &deal_time)
{
   deal_ticket = 0;
   exit_price = 0.0;
   profit_money = 0.0;
   deal_reason = 0;
   deal_time = 0;

   datetime to = TimeCurrent();
   datetime from = to - 7*24*3600; // wide window for tester
   if(!HistorySelect(from, to)) return false;

   int total = HistoryDealsTotal();
   for(int i = total - 1; i >= 0; --i)
   {
      ulong dt = HistoryDealGetTicket(i);
      if(dt == 0) continue;

      long d_pos = (long)HistoryDealGetInteger(dt, DEAL_POSITION_ID);
      if((ulong)d_pos != pos_id) continue;

      string sym = HistoryDealGetString(dt, DEAL_SYMBOL);
      if(sym != _Symbol) continue;

      long entry = (long)HistoryDealGetInteger(dt, DEAL_ENTRY);
      if(entry != DEAL_ENTRY_OUT && entry != DEAL_ENTRY_OUT_BY) continue;

      deal_ticket  = dt;
      exit_price   = HistoryDealGetDouble(dt, DEAL_PRICE);
      profit_money = HistoryDealGetDouble(dt, DEAL_PROFIT);
      deal_reason  = (long)HistoryDealGetInteger(dt, DEAL_REASON);
      deal_time    = (datetime)HistoryDealGetInteger(dt, DEAL_TIME);
      return true;
   }
   return false;
}

string OM_MapDealReasonToExitReason(long deal_reason)
{
   if(deal_reason == DEAL_REASON_SL) return "BROKER_SL";
   if(deal_reason == DEAL_REASON_TP) return "BROKER_TP";
   if(deal_reason == DEAL_REASON_SO) return "BROKER_SO";
   if(deal_reason == DEAL_REASON_CLIENT) return "BROKER_CLIENT";
   if(deal_reason == DEAL_REASON_EXPERT) return "BROKER_EXPERT";
   return "BROKER_OTHER";
}


void ManageTrading(MqlTick &tick)
{
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   int cur_minutes = dt.hour * 60 + dt.min;
   int start_minutes = Inp_StartHour_Broker * 60 + Inp_StartMin_Broker;
   int end_minutes = Inp_EndHour_Broker * 60 + Inp_EndMin_Broker;
   IsSession = (cur_minutes >= start_minutes && cur_minutes < end_minutes);

   
   if(Pos_Active)
   {
      
      
      bool position_exists = false;
      for(int i = PositionsTotal() - 1; i >= 0; i--)
      {
         if(PositionGetTicket(i) == Pos_Ticket && PositionGetString(POSITION_SYMBOL) == _Symbol)
         {
            position_exists = true;
            break;
         }
      }
      
      
      if(!position_exists)
      {
         Print(">>> POSICI  N CERRADA EXTERNAMENTE (por broker SL/TP) - Reseteando estado EA");

         // [MAXQ FIX] Log broker SL/TP close into OpportunityMaster BEFORE resetting state
         if(!Pos_CloseLogged && Pos_PositionID != 0)
         {
            ulong deal_ticket = 0;
            double exit_price = 0.0, profit_money = 0.0;
            long deal_reason = 0;
            datetime deal_time = 0;

            if(OM_GetLastExitDealByPosID(Pos_PositionID, deal_ticket, exit_price, profit_money, deal_reason, deal_time))
            {
               string exitReason = OM_MapDealReasonToExitReason(deal_reason);
               double profitPts = 0.0;
               if(Pos_Type == ORDER_TYPE_BUY)  profitPts = (exit_price - Pos_OpenPrice);
               if(Pos_Type == ORDER_TYPE_SELL) profitPts = (Pos_OpenPrice - exit_price);

               // Write CLOSE row associated to the original EventID/ParentID
               OppMaster_WriteTradeClose(tick, Pos_AssocEventID, Pos_AssocParentID, (long)Pos_Ticket,
                                         exit_price, profitPts, Pos_EntryReason, exitReason);

               // If TT exit had real evidence, arm FOT from the true broker exit
               if(Pos_EntryReason == "TT_TT")
                  FOT_OnTTClose(profitPts, exitReason, exit_price, tick.time_msc);

               Pos_CloseLogged = true;
            }
         }

         
         
         if(Pos_EntryReason == "TT_TT")
            DeleteTTStructuralLines();
         
         if(Pos_EntryReason == "FOT") FOT_LastCloseBarTime = iTime(_Symbol, PERIOD_M1, 0); 
 Pos_Active = false;
         Pos_Ticket = 0;
         Pos_PositionID = 0;
         Pos_CloseLogged = false;
   Pos_AssocEventID = 0;
   Pos_AssocParentID = 0;
         Last_Exit_Time = tick.time_msc;
         
         
         TT_RunState = 0; 
         TT_RunAt100MSC = 0; 
         TT_RunDegradeStartMSC = 0; 
         TT_RunLogged = false; 
         TT_RunnerPhase1_Target = 0.0; 
         TT_RunnerBestTrailStop = 0.0;
         
         return; 
      }
      
      double absSpeed = MathAbs(Cur_Speed);
      bool isFOT = (Pos_EntryReason == "FOT"); 
      if(absSpeed > Pos_PeakSpeed) Pos_PeakSpeed = absSpeed;
      
      double currentPrice = (Pos_Type == ORDER_TYPE_BUY) ? tick.bid : tick.ask;
      double profitPoints = (Pos_Type == ORDER_TYPE_BUY) ? (currentPrice - Pos_OpenPrice) : (Pos_OpenPrice - currentPrice);
      
      if(profitPoints > Pos_MaxProfit) Pos_MaxProfit = profitPoints;





if(isFOT && Inp_FOT_Trail_Enable)
{
   double mfe = Pos_MaxProfit;
   if(mfe >= Inp_FOT_Trail_StartPts)
   {
      double lockPts = MathMax(0.0, mfe - Inp_FOT_Trail_DistPts);
      double ts = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
      if(ts <= 0) ts = _Point;
      double newSL = 0.0;
      if(Pos_Type == ORDER_TYPE_BUY) newSL = Pos_OpenPrice + lockPts;
      else newSL = Pos_OpenPrice - lockPts;
      newSL = NormalizeDouble(newSL / ts, 0) * ts;

      
      int stopsLevel = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
      double minDist = stopsLevel * ts;
      double bid = tick.bid;
      double ask = tick.ask;
      bool slValid = true;
      if(Pos_Type == ORDER_TYPE_BUY)
      {
         if(newSL >= (bid - minDist)) slValid = false;
      }
      else
      {
         if(newSL <= (ask + minDist)) slValid = false;
      }

      if(slValid)
      {
         double curSL = 0.0;
         if(PositionSelectByTicket(Pos_Ticket)) curSL = PositionGetDouble(POSITION_SL);
         bool better = false;
         if(curSL <= 0.0) better = true;
         else if(Pos_Type == ORDER_TYPE_BUY) better = (newSL > curSL + 0.5*ts);
         else better = (newSL < curSL - 0.5*ts);

         if(better)
         {
            if(trade.PositionModify(Pos_Ticket, newSL, 0))
            {
               if(H_Events != INVALID_HANDLE)
               {
                  FileWrite(H_Events, tick.time_msc, "INFO", tick.last, 0, 0,
                            StringFormat("FOT_TRAIL10 lock=%.1f mfe=%.1f SL->%.2f", lockPts, mfe, newSL),
                            profitPoints, Cur_Efficiency, Cur_Accel, Cur_AccelScore, Cur_Coherence,
                            Cur_VolumeSurge, Cur_MomentumQuality, Cur_FatigueScore, Cur_ExitPressure, Cur_OperatorPresence);
                  FileFlush(H_Events);
               }
            }
         }
      }
   }
}

 
 
 
 if(isFOT)
    return;


      
      
      
      
      bool in_runner_phase2 = (Pos_EntryReason == "TT_TT" && TT_RunState == 3);
      bool in_runner_phase1 = (Pos_EntryReason == "TT_TT" && TT_RunState == 2);

      
   

      
      double adverse_speed = (Pos_Type == ORDER_TYPE_BUY) ? -Cur_Speed : Cur_Speed;

   long age_ms = tick.time_msc - Pos_OpenTime;
   double spread_price = (tick.ask - tick.bid);
   double dbPts = MathMax(0.25, spread_price);
   double holdBase = MathMax(600.0, (double)Inp_WindowMs * 1.20);
   double holdAdj  = holdBase * (8.0 / MathMax(4.0, Cur_TickRate));
   long   minHoldMs   = (long)MathMax(600.0, MathMin(2500.0, holdAdj));
   long   crashHoldMs = (long)MathMax(400.0, (double)minHoldMs * 0.75);
   bool allowNoisy = (age_ms >= minHoldMs) || (profitPoints >= dbPts) || (profitPoints <= -1.2*dbPts);

      long crashHoldMsEff = crashHoldMs;
      if(Pos_MaxProfit < Inp_Crash_EarlyMFE && profitPoints > -1.2*dbPts)
         crashHoldMsEff = (long)MathMax((double)crashHoldMs, (double)Inp_Crash_MinHoldMs);
      bool allowCrash = (age_ms >= crashHoldMsEff);
      
      
      
       
       
       if(!Pos_BE_Done && profitPoints >= Inp_BE_Pts && !in_runner_phase2 && !isFOT)
      {
         double sl_price = 0;
         double tick_size = SymbolInfoDouble(Symbol(), SYMBOL_TRADE_TICK_SIZE);
         if(Pos_Type == ORDER_TYPE_BUY) sl_price = Pos_OpenPrice + Inp_BE_Offset;
         else sl_price = Pos_OpenPrice - Inp_BE_Offset;
         sl_price = NormalizeDouble(sl_price / tick_size, 0) * tick_size;
         
         if(trade.PositionModify(Pos_Ticket, sl_price, 0))
         {
            Pos_BE_Done = true;
            Print(">>> BREAKEVEN @ ", sl_price);
            if(H_Events != INVALID_HANDLE) 
               FileWrite(H_Events, tick.time_msc, "INFO", tick.last, 0, 0, "BE_Moved", profitPoints, 0, 0);
         }
      }
       
       
       double tick_size = SymbolInfoDouble(Symbol(), SYMBOL_TRADE_TICK_SIZE);
       
       
       if(profitPoints >= 15.0 && !Pos_Step1_Done && !isFOT)
       {
          
          double sl_price = 0;
          if(Pos_Type == ORDER_TYPE_BUY) sl_price = Pos_OpenPrice + (5.0 * _Point * 10); 
          else sl_price = Pos_OpenPrice - (5.0 * _Point * 10);
          
          
          
          if(Pos_Type == ORDER_TYPE_BUY) sl_price = Pos_OpenPrice + 5.0;
          else sl_price = Pos_OpenPrice - 5.0;
          
          sl_price = NormalizeDouble(sl_price / tick_size, 0) * tick_size;
          
          if(trade.PositionModify(Pos_Ticket, sl_price, 0)) {
             Pos_Step1_Done = true;
             Print(">>> STEP TRAILING 1: Locked 5 pts");
             if(H_Events != INVALID_HANDLE) 
                FileWrite(H_Events, tick.time_msc, "INFO", tick.last, 0, 0, "Step1_Locked", profitPoints, 0, 0);
          }
       }
       
       
       if(profitPoints >= 30.0 && !Pos_Step2_Done && !isFOT)
       {
          double sl_price = 0;
          if(Pos_Type == ORDER_TYPE_BUY) sl_price = Pos_OpenPrice + 20.0;
          else sl_price = Pos_OpenPrice - 20.0;
          
          sl_price = NormalizeDouble(sl_price / tick_size, 0) * tick_size;
          
          if(trade.PositionModify(Pos_Ticket, sl_price, 0)) {
             Pos_Step2_Done = true;
             Print(">>> STEP TRAILING 2: Locked 20 pts");
             if(H_Events != INVALID_HANDLE) 
                FileWrite(H_Events, tick.time_msc, "INFO", tick.last, 0, 0, "Step2_Locked", profitPoints, 0, 0);
          }
       }
      
      
      bool exitSignal = false;
      string exitReason = "";

       // ============================
       // [PATCH] TT2 RUNNER dinámico: ancla A en 100% + 10pts, trailing 10pts por cada punto
       // ============================
       if(Pos_EntryReason == "TT2" && Pos_Structural_Target > 0.0)
       {
          const double trailDistPts = 10.0;
          bool hit100 = false;
          if(Pos_Type == ORDER_TYPE_BUY)  hit100 = (tick.bid >= Pos_Structural_Target);
          else                            hit100 = (tick.ask <= Pos_Structural_Target);

          // Al llegar a 100%: decidir si runner continúa
          if(TT2_RunState == 0 && hit100)
          {
             int dirSign = (Pos_Type == ORDER_TYPE_BUY ? 1 : -1);
             bool main_ok = (Cur_OperatorPresence >= Inp_TT_Runner_MinOp) && (Cur_Coherence >= Inp_TT_Runner_MinCoh) && (Cur_Chop <= Inp_TT_Runner_MaxChop);
             double bsc=0.0; int bh=0; int bn=0;
             bool burst_ok = BurstDetectAdaptive(dirSign, bsc, bh, bn);
             bool runner_ok = main_ok || burst_ok;

             if(runner_ok)
             {
                TT2_RunState = 1;
                TT2_RunAt100MSC = tick.time_msc;
                // Fase 1: esperar +10 pts desde 100%
                if(Pos_Type == ORDER_TYPE_BUY)  TT2_RunnerPhase1_Target = Pos_Structural_Target + trailDistPts;
                else                            TT2_RunnerPhase1_Target = Pos_Structural_Target - trailDistPts;
                if(Inp_TT_Runner_Log)
                   Print(StringFormat("[TT2 Runner] 100%% hit -> Phase1 wait target=%.2f", TT2_RunnerPhase1_Target));
             }
             else
             {
                // No hay continuación: cerrar en 100%
                exitSignal = true;
                exitReason = "TT2_100_NoRunner";
             }
          }

          // Fase 1: alcanzó +10 desde 100% => activar trailing
          if(TT2_RunState == 1)
          {
             bool hit_phase1 = false;
             if(Pos_Type == ORDER_TYPE_BUY)
                hit_phase1 = (tick.bid >= TT2_RunnerPhase1_Target);
             else
                // Usar BID para activar fase1 en SELL: evita quedarse congelado por spread (chart suele ir por bid)
                hit_phase1 = (tick.bid <= TT2_RunnerPhase1_Target);

             if(hit_phase1)
             {
                TT2_RunState = 2;
                double initStop = (Pos_Type == ORDER_TYPE_BUY ? (tick.bid - trailDistPts) : (tick.ask + trailDistPts));
                TT2_RunnerBestTrailStop = RoundToTradeTick(initStop);
                TT2_ModifySL(TT2_RunnerBestTrailStop);
                if(Inp_TT_Runner_Log)
                   Print(StringFormat("[TT2 Runner] Phase2 ON -> initSL=%.2f", TT2_RunnerBestTrailStop));
             }
          }

          // Fase 2: trailing dinámico (sigue el peak; no retrocede)
          if(TT2_RunState == 2)
          {
             double ts = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
             if(ts <= 0) ts = _Point;

             double rawCandidate = (Pos_Type == ORDER_TYPE_BUY ? (tick.bid - trailDistPts) : (tick.ask + trailDistPts));
             double cand = RoundToTradeTick(rawCandidate);
             double cur  = RoundToTradeTick(TT2_RunnerBestTrailStop);

             bool improve = false;
             if(Pos_Type == ORDER_TYPE_BUY)
             {
                if(cand > cur + ts*0.5) improve = true;
             }
             else
             {
                if(cand < cur - ts*0.5) improve = true;
             }

             if(improve)
             {
                TT2_RunnerBestTrailStop = cand;
                TT2_ModifySL(cand);
                if(Inp_TT_Runner_Log)
                   Print(StringFormat("[TT2 Runner] Trail update -> SL=%.2f", cand));
             }
          }
       }

      
      
      
      bool protectWinners = (profitPoints > 5.0);
      if(!protectWinners && Pos_Structural_Target > 0.0 && Pos_OpenPrice > 0.0)
      {
         double targetDist = MathAbs(Pos_Structural_Target - Pos_OpenPrice);
         if(targetDist > 0.0 && profitPoints >= 0.50 * targetDist)
            protectWinners = true;
      }
      
      if(!protectWinners && Inp_Fatigue_Exit_Threshold > 0 && Cur_FatigueScore >= Inp_Fatigue_Exit_Threshold && profitPoints >= Inp_BE_Pts)
      {
         exitSignal = true;
         exitReason = "Operator_Fatigue";
         Print(">>> EXIT: Fatigue Score=", Cur_FatigueScore, " (threshold=", Inp_Fatigue_Exit_Threshold, ")");
      }
      
      
      
      
      if(!protectWinners && Inp_ExitPressure_Threshold > 0 && Cur_ExitPressure >= Inp_ExitPressure_Threshold && profitPoints >= Inp_BE_Pts && Cur_VolumeSurge < 1.2)
      {
         exitSignal = true;
         exitReason = "Exit_Pressure";
         Print(">>> EXIT: Exit Pressure=", Cur_ExitPressure, " (threshold=", Inp_ExitPressure_Threshold, ")");
      }
      
      
      if(!protectWinners && Inp_OperatorPresence_Min > 0 && Cur_OperatorPresence < Inp_OperatorPresence_Min && profitPoints >= Inp_BE_Pts)
      {
         exitSignal = true;
         exitReason = "Operator_Gone";
         Print(">>> EXIT: Operator Presence=", Cur_OperatorPresence, " (min=", Inp_OperatorPresence_Min, ")");
      }
      
      
      if(!protectWinners && Inp_Use_Speed_Trailing && Pos_Active)
{
   double adverse_speed = (Pos_Type == ORDER_TYPE_BUY) ? -Cur_Speed : Cur_Speed;
   
   
   double thrustNow = CalcThrust(Cur_Speed, Cur_Efficiency);
   double thr_thrust_low = GetQuantile10(Thrust_History, Clamp01(Inp_OPP_ThrustLowQ));
   bool operator_here = (Cur_Intensity >= Inp_Crash_KeepIntensity) && (thrustNow > thr_thrust_low);
   
   double crashSpeedReq = (profitPoints > 0 ? 8.0 : Inp_Crash_NoiseSpeed);
   bool crashContextOK = (!operator_here) || (profitPoints <= -1.2*dbPts);
   



if(adverse_speed > crashSpeedReq && allowCrash && crashContextOK && !in_runner_phase2)
   {
      exitSignal = true;
      exitReason = "Speed_Crash";
      
      Pos_Drift_Ticks = 0;
   }
   
   
   else if(adverse_speed > 0.5 && age_ms >= Inp_Crash_MinHoldMs && !in_runner_phase2)
   {
      
      
      if(Cur_Intensity < 25.0 && Cur_Coherence < Inp_Drift_Confirmed_Coherence)
      {
         Pos_Drift_Ticks++;
         
         if(Pos_Drift_Ticks >= 5)
         {
            exitSignal = true;
            exitReason = "Speed_Drift_Void";
            Print(">>> EXIT Speed_Drift_Void (5 ticks + LowCoh) | Spd=", Cur_Speed, " Coh=", Cur_Coherence);
            Pos_Drift_Ticks = 0;
         }
      }
      else Pos_Drift_Ticks = 0;
   }
   else Pos_Drift_Ticks = 0;
}

      
      
      if(profitPoints > 15.0)
      {
         double new_sl_price = 0;
         double tick_size = SymbolInfoDouble(Symbol(), SYMBOL_TRADE_TICK_SIZE);
         double protect_pts = 0;
         
         if(profitPoints > 30.0) protect_pts = 20.0;     
         else if(profitPoints > 15.0) protect_pts = 5.0; 
         
         if(protect_pts > 0)
         {
             if(Pos_Type == ORDER_TYPE_BUY) new_sl_price = Pos_OpenPrice + (protect_pts * _Point); 
             else new_sl_price = Pos_OpenPrice - (protect_pts * _Point);
             
             
             
             
             
             double current_pl = profitPoints; 
             
             if(current_pl < protect_pts) 
             {
                 
                 
             }
         }
      }
      
      
      if(profitPoints > 15.0)
      {
          double target_sl_pts = 0;
          if(profitPoints > 30.0) target_sl_pts = 20.0;
          else target_sl_pts = 5.0;
          
          double current_sl_pts = 0; 
          
          
          double sl_price = 0;
          double tick_size = SymbolInfoDouble(Symbol(), SYMBOL_TRADE_TICK_SIZE);
          
          if(Pos_Type == ORDER_TYPE_BUY) sl_price = Pos_OpenPrice + target_sl_pts; 
          else sl_price = Pos_OpenPrice - target_sl_pts;
          
          
          
          
      }
      
      
      if(Pos_PeakSpeed > 0) 
      {
          double max_reach = 0; 
          
          
          
          if(!protectWinners && Cur_Intensity > 60.0 && Cur_Efficiency < 0.15 && profitPoints < 5.0 && GetTickCount() - Pos_OpenTime > 5000)
          {
             exitSignal = true;
             exitReason = "Hybrid_Eff_Drop";
             Print(">>> EXIT: Intensidad alta sin avance (Eff < 0.15)");
          }
      }
      
      
 
 if(!protectWinners && Inp_Use_OPP_Exit && !in_runner_phase2)
 {
    
    if(profitPoints > Pos_MaxProfit) Pos_MaxProfit = profitPoints;


    
    double thrustNow = CalcThrust(Cur_Speed, Cur_Efficiency);
    if(thrustNow > Pos_PeakThrust) Pos_PeakThrust = thrustNow;

    
    if(Pos_MaxProfit >= Inp_OPP_MinMFE)
    {
       
       double thr_thrust_low = GetQuantile10(Thrust_History, Clamp01(Inp_OPP_ThrustLowQ));
       double thr_chop_high  = GetQuantile10(Chop_History,  Clamp01(Inp_OPP_ChopHighQ));

       double adverse_speed = (Pos_Type == ORDER_TYPE_BUY) ? -Cur_Speed : Cur_Speed;
       bool drift_against = (adverse_speed > 0.5);
       bool messy = (Cur_Chop >= thr_chop_high);
       bool thrust_low = (thrustNow <= thr_thrust_low);

       
       double retrace = Pos_MaxProfit - profitPoints;
       double retrace_pct = (Pos_MaxProfit > 0) ? (retrace / Pos_MaxProfit) : 0;
       bool meaningful_retrace = (retrace_pct >= Clamp01(Inp_OPP_RetracePct));

       if(thrust_low && ( (messy && drift_against) || meaningful_retrace ))
       {
          exitSignal = true;
          exitReason = "OPP_Exit";
       }
    }
 }


      
      double cooling_threshold = Pos_Entry_Intensity * 0.30; 
      
      
      
      
      
      if(!protectWinners && Cur_Intensity < cooling_threshold && !in_runner_phase2)
      {
         Pos_Cold_Ticks++;
         
         
         if(Pos_Cold_Ticks >= 3)
         {
            exitSignal = true;
            exitReason = "Market_Cooling";
            Print(">>> Market Cooling Detected: Entry=", Pos_Entry_Intensity, " Current=", Cur_Intensity, " Threshold=", cooling_threshold, " ColdTicks=", Pos_Cold_Ticks);
            Pos_Cold_Ticks = 0; 
         }
      }
      else
      {
         
         Pos_Cold_Ticks = 0;
      }
            
        
        
        if(!protectWinners && Pos_PeakSpeed > 30.0 && !in_runner_phase2) 
        {
           double currentAbsSpeed = MathAbs(Cur_Speed);
           
           if(currentAbsSpeed < (Pos_PeakSpeed * 0.4) || currentAbsSpeed < 5.0) 
           {
              exitSignal = true;
              exitReason = "Flash_Stop";
              Print(">>> Flash Stop Triggered: MaxSpeed=", Pos_PeakSpeed, " CurSpeed=", currentAbsSpeed);
           }
        }

        
      
      if(profitPoints <= -Inp_SL_Pts && !in_runner_phase2 && !(Pos_EntryReason=="TT_TT" && Pos_Structural_Stop>0.0)) 
      {
         exitSignal = true;
         exitReason = "SL_Hit";
      }








bool isTT = (Pos_EntryReason == "TT_TT") && Inp_TT_Runner_Enable;
bool hit100 = false;
if(isTT && Pos_Structural_Target > 0)
{
   if(Pos_Type == ORDER_TYPE_BUY)  hit100 = (tick.bid >= Pos_Structural_Target);
   else                           hit100 = (tick.ask <= Pos_Structural_Target);
}


if(isTT && TT_RunState == 1 && !hit100 && exitSignal)
{
   if(exitReason == "Speed_Crash" || exitReason == "OPP_Exit" || exitReason == "Market_Cooling")
   {
      if(Inp_TT_Runner_Log && !TT_RunLogged)
         Print("[TT Runner] PRE100: bloqueo salida reactiva => ", exitReason);
      exitSignal = false;
      TT_RunLogged = true;
   }
}


if(isTT && TT_RunState == 1 && hit100)
{
   
   
   FOT_OnTTClose(profitPoints, "TT_100_Fib", currentPrice, tick.time_msc);
   
   int dirSign = (Pos_Type == ORDER_TYPE_BUY ? 1 : -1);
   bool main_ok = (Cur_OperatorPresence >= Inp_TT_Runner_MinOp) && (Cur_Coherence >= Inp_TT_Runner_MinCoh) && (Cur_Chop <= Inp_TT_Runner_MaxChop);
   double bsc=0.0; int bh=0; int bn=0;
   bool burst_ok = BurstDetectAdaptive(dirSign, bsc, bh, bn);
   bool runner_ok = main_ok || burst_ok;

   if(runner_ok)
   {
      TT_RunState = 2; 
      TT_RunAt100MSC = tick.time_msc;
      TT_RunDegradeStartMSC = 0;
      
      
      if(Pos_Type == ORDER_TYPE_BUY)
         TT_RunnerPhase1_Target = tick.bid + 10.0;
      else
         TT_RunnerPhase1_Target = tick.ask - 10.0;
      
      if(Inp_TT_Runner_Log)
         Print(StringFormat("[TT Runner] FASE 1 ACTIVADA @100%% | Target=%.2f (+10pts) | main=%d burst=%d Op=%.1f Coh=%.1f Chop=%.2f", 
               TT_RunnerPhase1_Target, (int)main_ok, (int)burst_ok, Cur_OperatorPresence, Cur_Coherence, Cur_Chop));
      
      exitSignal = false;
      TT_GivebackStartMSC = 0; 
 TT_GivebackLocked   = false;
   }
   else
   {
      
      exitSignal = true;
      exitReason = "TT_100_NoRunner";
   }
}



if(isTT && TT_RunState == 2) 
{
   bool hit_phase1_target = false;
   if(Pos_Type == ORDER_TYPE_BUY)  
      hit_phase1_target = (tick.bid >= TT_RunnerPhase1_Target);
   else 
      hit_phase1_target = (tick.ask <= TT_RunnerPhase1_Target);
   
   if(hit_phase1_target)
   {
      TT_RunState = 3; 
      TT_RunDegradeStartMSC = 0; 
      
      
      if(Pos_Type == ORDER_TYPE_BUY)
         TT_RunnerBestTrailStop = tick.bid - 10.0;
      else
         TT_RunnerBestTrailStop = tick.ask + 10.0;
      
      if(Inp_TT_Runner_Log)
         Print(StringFormat("[TT Runner] FASE 2 ACTIVADA | Trailing 10pts iniciado | Stop inicial=%.2f", 
               TT_RunnerBestTrailStop));
   }
}


if(isTT && (TT_RunState == 2 || TT_RunState == 3))
{
   
   if(TT_RunState == 3)
   {
      double new_trailing_stop = 0.0;
      
      
      if(Pos_Type == ORDER_TYPE_BUY)
         new_trailing_stop = tick.bid - 10.0; 
      else
         new_trailing_stop = tick.ask + 10.0;
      
      
      bool should_update = false;
      if(Pos_Type == ORDER_TYPE_BUY)
      {
         
         if(new_trailing_stop > TT_RunnerBestTrailStop)
         {
            TT_RunnerBestTrailStop = new_trailing_stop;
            should_update = true;
         }
      }
      else 
      {
         
         if(new_trailing_stop < TT_RunnerBestTrailStop)
         {
            TT_RunnerBestTrailStop = new_trailing_stop;
            should_update = true;
         }
      }
      
      
      if(should_update)
      {
         
         double ts = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
         if(ts <= 0) ts = _Point;
         double trailing_stop_price = NormalizeDouble(TT_RunnerBestTrailStop / ts, 0) * ts;
         
         
         trade.PositionModify(Pos_Ticket, trailing_stop_price, 0);
         
         if(Inp_TT_Runner_Log)
            Print(StringFormat("[TT Runner] Trailing actualizado a %.2f (precio actual: %.2f)", 
                  trailing_stop_price, (Pos_Type == ORDER_TYPE_BUY ? tick.bid : tick.ask)));
      }
   }
   
   
   int dirSign = (Pos_Type == ORDER_TYPE_BUY ? 1 : -1);
   bool degrade_now = (Cur_OperatorPresence < Inp_TT_Runner_ExitOp) || (Cur_Coherence < Inp_TT_Runner_ExitCoh) || (Cur_Chop > Inp_TT_Runner_ExitChop);

   
   double bsc=0.0; int bh=0; int bn=0;
   bool burst_ok = BurstDetectAdaptive(dirSign, bsc, bh, bn);
   if(burst_ok && Cur_Coherence >= Inp_TT_Runner_MinCoh)
      degrade_now = false;

   if(degrade_now)
   {
      if(TT_RunDegradeStartMSC == 0) TT_RunDegradeStartMSC = tick.time_msc;
      if((tick.time_msc - TT_RunDegradeStartMSC) >= Inp_TT_Runner_ExitHoldMs)
      {
         exitSignal = true;
         exitReason = (TT_RunState == 2 ? "TT_Runner_Fase1_Degrade" : "TT_Runner_Fase2_Degrade");
      }
      else
      {
         
         if(exitSignal && (exitReason == "Speed_Crash" || exitReason == "OPP_Exit" || exitReason == "Market_Cooling"))
            exitSignal = false;
      }
   }
   else
   {
      TT_RunDegradeStartMSC = 0;
      
      if(exitSignal && (exitReason == "Speed_Crash" || exitReason == "OPP_Exit" || exitReason == "Market_Cooling"))
         exitSignal = false;
   }
}

      



if(Inp_TT_Giveback_Enable && TT_RunState==2)
{
   double ddPts = (Pos_MaxProfit - profitPoints);
   double ddReq = MathMax(Inp_TT_Giveback_MinDDPts, Pos_MaxProfit * Inp_TT_Giveback_DDFraction);

   bool gb_cond = (Pos_MaxProfit >= Inp_TT_Giveback_MinMFE)
                  && (ddPts >= ddReq)
                  && (adverse_speed >= Inp_TT_Giveback_MinOppSpeed);

   if(gb_cond)
   {
      if(TT_GivebackStartMSC == 0) TT_GivebackStartMSC = tick.time_msc;
      if((tick.time_msc - TT_GivebackStartMSC) >= Inp_TT_Giveback_PersistMs)
      {
         if(!TT_GivebackLocked)
         {
            double ts = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
            if(ts <= 0) ts = _Point;

            double sl_price = 0.0;
            if(Pos_Type == ORDER_TYPE_BUY)
               sl_price = tick.bid - Inp_TT_Giveback_LockOffsetPts;   
            else if(Pos_Type == ORDER_TYPE_SELL)
               sl_price = tick.ask + Inp_TT_Giveback_LockOffsetPts;

            sl_price = NormalizeDouble(sl_price / ts, 0) * ts;

            if(sl_price > 0 && trade.PositionModify(Pos_Ticket, sl_price, 0))
            {
               TT_GivebackLocked = true;
               if(Inp_TT_Giveback_Log)
                  Print(StringFormat(">>> TT100 GIVEBACK LOCK | SL->%.2f max=%.2f cur=%.2f dd=%.2f req=%.2f advSpd=%.2f",
                     sl_price, Pos_MaxProfit, profitPoints, ddPts, ddReq, adverse_speed));
            }
         }
      }
   }
   else
   {
      TT_GivebackStartMSC = 0;
      TT_GivebackLocked = false;
   }
}


      if(exitSignal)
      {
         ClosePosition(tick, exitReason, profitPoints);
      }
      return; 
   }
   
   
   if(IsSession && Inp_AutoTrade_ON)
   {
      // [JAVI FIX] Vela marcada como NO-PATRÓN => prohibida toda operativa
      datetime __barEntry = iTime(_Symbol, PERIOD_M1, 0);
      if(NoPatternBarTime == __barEntry) return;

      
      
      if(Inp_PostTT_CooldownSec > 0 && Last_TT_Close_Time > 0)
      {
         if((TimeCurrent() - Last_TT_Close_Time) < Inp_PostTT_CooldownSec) return; 
      }
      
      
      
      if(Fatigue_Dir != 0)
      {
         
         
         
         
         
         
         
         
         
         
         
         
         
         
         
         
         
      }

      
      FOT_Update();
   FOT256_DetectBrake(tick); 
      
      if(Inp_FOT_ExecMode > 0) { 
if(Inp_FOT_PostCloseCooldown)
{
   datetime barNow = iTime(_Symbol, PERIOD_M1, 0);
   if(FOT_LastCloseBarTime != 0 && barNow == FOT_LastCloseBarTime) {  }
   else { FOT_TryEnter(tick); if(Pos_Active) return; }
}
else { FOT_TryEnter(tick); if(Pos_Active) return; } }
   
   if(Inp_TT2_Enable) { TT2_Try(tick); if(Pos_Active) return; }

      
      if(Inp_OneTradePerM1)
      {
         datetime barM1 = iTime(_Symbol, PERIOD_M1, 0);
         if(Last_Entry_Bar == barM1) return;
      }
   
      
      if(Cur_AccelScore > Inp_AccelScore_Max) return;
   
      
      if(Inp_Use_ArmFire)
      {
         double thrustNow = CalcThrust(Cur_Speed, Cur_Efficiency);
         double qTR = GetQuantile10(TickRate_History, Clamp01(Inp_Arm_TickRateQ));
         double qThrustFire = GetQuantile10(Thrust_History, Clamp01(Inp_Fire_ThrustQ));
   
         
         if(!Arm_Active)
         {
            if(Cur_Intensity >= Inp_Arm_MinIntensity && Cur_TickRate >= qTR && Cur_Coherence >= Inp_Arm_MinCoherence && MathAbs(Cur_Speed) >= 1.2)
            {
               Arm_Active = true;
               Arm_StartMSC = tick.time_msc;
               Arm_Dir = (Cur_Speed > 0 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL);
               Arm_FireTicks = 0;
            }
            else return;
         }
   
         
         if(tick.time_msc - Arm_StartMSC > Inp_Arm_MaxMs)
         {
            Arm_Active = false;
            Arm_FireTicks = 0;
            return;
         }
   
         
         bool dir_ok = ((Arm_Dir==ORDER_TYPE_BUY && Cur_Speed>0) || (Arm_Dir==ORDER_TYPE_SELL && Cur_Speed<0));
         bool fire_raw = dir_ok && (thrustNow >= qThrustFire) && (MathAbs(Cur_Speed) >= Inp_Fire_MinSpeed) && (Cur_Efficiency >= GetMinEffEffectiveBy((Cur_Speed>=0?1:-1))) && (Cur_Accel >= Inp_Fire_MinAccel);
         if(fire_raw) Arm_FireTicks++; else Arm_FireTicks = 0;
         if(Arm_FireTicks < MathMax(1, Inp_Fire_ThrustTicks)) return;
   
         OpenPosition(Arm_Dir, tick, "ARMFIRE");
         Last_Entry_Bar = iTime(_Symbol, PERIOD_M1, 0);
         Arm_Active = false;
         Arm_FireTicks = 0;
         return;
      }
   
      int dynCooldownMs = 5000;
 if(Inp_SniperMode) dynCooldownMs = MathMax(dynCooldownMs, Inp_Sniper_MinBetweenEntriesSec*1000);
 if(tick.time_msc - Last_Exit_Time < dynCooldownMs) return; 

      static int debug_tick = 0; debug_tick++;
      if(debug_tick % 100 == 0)
      {
         Print("STATUS: Int=", DoubleToString(Cur_Intensity,1), 
               " Spd=", DoubleToString(Cur_Speed,2), 
               " Eff=", DoubleToString(Cur_Efficiency,2));
      }

      
      bool hasSustainedMomentum = CheckSustainedMomentum(Inp_Momentum_Threshold, Inp_Momentum_Ticks);
      
      if(hasSustainedMomentum)
      {         
         double int_growth = CalculateIntensityGrowth(2);
         if(int_growth < Inp_IntGrowth_Min) return;
         
         double dynamic_threshold = Inp_Intensity_Threshold;
         if(Inp_HighSpeedOverride && MathAbs(Cur_Speed) > Inp_HighSpeed_Threshold)
            dynamic_threshold = MathMax(Inp_HighSpeed_MinInt, Inp_Intensity_Threshold - 5.0);
         
         if(Cur_Intensity >= dynamic_threshold)
         {
            
            if(Inp_SniperMode)
            {
               double q = Clamp01(Inp_Sniper_Quantile);
            
            datetime bar0 = iTime(Symbol(), PERIOD_CURRENT, 0);
            bool isReentrySameBar = (Last_Entry_Bar == bar0);
            if(Inp_CondReentry && isReentrySameBar)
            {
               q = Clamp01(q + Inp_Reentry_Quantile_Boost);
               if(int_growth < (Inp_IntGrowth_Min + Inp_Reentry_IntGrowth_Boost)) return;
            }
               double thr_int = GetQuantile10(Intensity_History, q);
               double thr_thrust = GetQuantile10(Thrust_History, q);
               double thr_coh = GetQuantile10(Coherence_History, q);
               double thr_momq = GetQuantile10(MomQual_History, q);

               double thrustNow = CalcThrust(Cur_Speed, Cur_Efficiency);
               if(Cur_Intensity < thr_int) return;
               if(thrustNow < thr_thrust) return;
               if(Cur_Coherence < thr_coh) return;
               if(Cur_MomentumQuality < thr_momq) return;
            }

            
         bool pass_accel_score = (Inp_AccelScore_Min <= 0 || Cur_AccelScore >= Inp_AccelScore_Min);
         bool pass_coherence = (Inp_Coherence_Min <= 0 || Cur_Coherence >= Inp_Coherence_Min);
         bool pass_volume_surge = (Inp_VolumeSurge_Min <= 0 || Cur_VolumeSurge >= Inp_VolumeSurge_Min);
         bool pass_momentum_qual = (Inp_MomentumQuality_Min <= 0 || Cur_MomentumQuality >= Inp_MomentumQuality_Min);
         
         if(!pass_accel_score)
         {
            if(debug_tick % 100 == 0) Print("...Filtrado: AccelScore bajo: ", Cur_AccelScore);
            return;
         }
         
         if(!pass_coherence)
         {
            if(debug_tick % 100 == 0) Print("...Filtrado: Coherence bajo: ", Cur_Coherence);
            return;
         }
         
         if(!pass_volume_surge)
         {
            if(debug_tick % 100 == 0) Print("...Filtrado: VolumeSurge bajo: ", Cur_VolumeSurge);
            return;
         }
         
         if(!pass_momentum_qual)
         {
            if(debug_tick % 100 == 0) Print("...Filtrado: MomentumQuality bajo: ", Cur_MomentumQuality);
            return;
         }
      
         int type = -1;
         if(Cur_Speed > 1.2) type = ORDER_TYPE_BUY;
         else if(Cur_Speed < -1.2) type = ORDER_TYPE_SELL;
         
         if(type != -1)
         {
            Print(">>> WHALE DETECTED [v2.0]: Int=", Cur_Intensity, 
                  " | AccelScore=", Cur_AccelScore,
                  " | Coherence=", Cur_Coherence,
                  " | VolSurge=", Cur_VolumeSurge,
                  " | MomQual=", Cur_MomentumQuality);
            
            
            if(Inp_Eff_Max_Threshold < 1.0 && Cur_Efficiency > Inp_Eff_Max_Threshold)
            {
               Print("...Filtrado: Efficiency muy alta: ", Cur_Efficiency, " > ", Inp_Eff_Max_Threshold);
               return;
            }
            
            if(Inp_Accel_Min_Threshold > -999.0 && Cur_Accel < Inp_Accel_Min_Threshold)
            {
               Print("...Filtrado: Aceleraci  n insuficiente: ", Cur_Accel, " < ", Inp_Accel_Min_Threshold);
               return;
            }
            
            
            bool bad_decel = false;
            if(type == ORDER_TYPE_BUY && Cur_Accel < Inp_Decel_Threshold) bad_decel = true;
            if(type == ORDER_TYPE_SELL && Cur_Accel > -Inp_Decel_Threshold) bad_decel = true;
            
            if(Cur_Efficiency > Inp_Decel_Eff_Override) bad_decel = false; 

            if(!bad_decel)
            {
               static long last_shot = 0;
               if(tick.time_msc - last_shot > 1000)
               {
                   OpenPosition(type, tick, "Whale_v2.0");
                   last_shot = tick.time_msc;
               }
            }
            else
            {
               Print("...Filtrado por Desaceleraci  n Fuerte");
            }
         }
      }
   }
   }
}




void OpenPosition(int type, MqlTick &tick, string reason)
{
   if(Inp_VirtTT2_Enable && Inp_VirtTT2_NoTrade) return; // [VIRT] no enviar orden

   // [PATCH][SIMONLY_BLOCK_OPEN] Simulación pura: no enviar órdenes al broker
   // [REAL-ONLY] SimOnly eliminado: este EA no tiene modo simulación.

   
   if(Inp_PatternOnly && reason != "TT_TT" && reason != "TT2" && reason != "FOT") return;
   Pos_EntryReason = reason;


   // [OPENPOS_EINSTEIN_TT2_GATES] Enforce TT2 quality gates BEFORE sending order
   if(reason == "TT2" && Inp_TT2_QualityGates_Enable)
   {
      if(DF_OpenContextKey=="") { return; }

      double reward = 0.0;
      double risk   = 0.0;
      if(type == ORDER_TYPE_BUY)
      {
         reward = MathAbs(TT2_Target100 - tick.ask);
         risk   = MathAbs(tick.ask - TT2_StopPrice);
      }
      else
      {
         reward = MathAbs(tick.bid - TT2_Target100);
         risk   = MathAbs(TT2_StopPrice - tick.bid);
      }
      double rr_ratio = (risk > 0.0 ? reward / risk : 0.0);

      if(Cur_Efficiency < Inp_TT2_MinEfficiency) { DF_MarkBlock(DF_OpenContextKey,"TT2_MIN_EFF"); return; }
      if(!(risk >= Inp_TT2_MinRiskPts && risk <= Inp_TT2_MaxRiskPts)) { DF_MarkBlock(DF_OpenContextKey,"TT2_RISK_RANGE"); return; }
      if(Inp_TT2_MaxAbsSpeed > 0.0 && MathAbs(Cur_Speed) > Inp_TT2_MaxAbsSpeed) { DF_MarkBlock(DF_OpenContextKey,"TT2_MAX_ABS_SPEED"); return; }
      if(Cur_Coherence > Inp_TT2_MaxCoherence) { DF_MarkBlock(DF_OpenContextKey,"TT2_MAX_COH"); return; }
      if(reward < Inp_TT2_MinRewardPts) { DF_MarkBlock(DF_OpenContextKey,"TT2_MIN_REWARD"); return; }
      if(rr_ratio < Inp_TT2_MinRR) { DF_MarkBlock(DF_OpenContextKey,"TT2_MIN_RR"); return; }
   }
   // [PATCH] reset TT2 runner state on new position
   TT2_RunState = 0;
   TT2_RunAt100MSC = 0;
   TT2_RunnerPhase1_Target = 0.0;
   TT2_RunnerBestTrailStop = 0.0;

   if(reason == "TT_TT" || reason == "TT2") { TT_RunState = 1; TT_RunAt100MSC = 0; TT_RunDegradeStartMSC = 0; TT_RunLogged = false; }
   else { TT_RunState = 0; TT_RunAt100MSC = 0; TT_RunDegradeStartMSC = 0; TT_RunLogged = false; }

   if(Pos_Active) return;
   
   
   // [JAVI FIX] Bloqueo universal de entradas en vela NO-PATRÓN
   datetime __barNP = iTime(_Symbol, PERIOD_M1, 0);
   if(NoPatternBarTime == __barNP)
   {
      Print(StringFormat(">>> ENTRY BLOCKED (NO-PATTERN BAR) | reason=%s | bar=%s", reason, TimeToString(__barNP, TIME_MINUTES)));
      return;
   }
MqlTradeRequest request; ZeroMemory(request);
   MqlTradeResult  result;  ZeroMemory(result);
   
   request.action = TRADE_ACTION_DEAL;
   request.symbol = Symbol();
   request.volume = Inp_Lots;
   request.type   = (ENUM_ORDER_TYPE)type;
   request.price  = (type == ORDER_TYPE_BUY) ? tick.ask : tick.bid;
   request.deviation = 10;
   request.comment = reason;
   
   
   double sl_price = 0.0;
   double tp_price = 0.0;
   double tick_size = SymbolInfoDouble(Symbol(), SYMBOL_TRADE_TICK_SIZE);
   
   if((reason == "TT_TT" || reason == "TT2") && Pos_Structural_Stop > 0.0)
   {
      
      sl_price = NormalizeDouble(Pos_Structural_Stop / tick_size, 0) * tick_size;
      tp_price = NormalizeDouble(Pos_Structural_Target / tick_size, 0) * tick_size;
      Print(">>> TT_TT SL/TP ESTRUCTURAL | SL=", sl_price, " TP=", tp_price);
   }
   else
   {
      
      if(type == ORDER_TYPE_BUY)
      {
         sl_price = NormalizeDouble((request.price - Inp_SL_Pts) / tick_size, 0) * tick_size;
      }
      else
      {
         sl_price = NormalizeDouble((request.price + Inp_SL_Pts) / tick_size, 0) * tick_size;
      }
      tp_price = 0.0; 
   }
   
   request.sl = sl_price;
   request.tp = tp_price;
   
   if(OrderSend(request, result))
   {
      if(result.retcode == TRADE_RETCODE_DONE)
      {
         Pos_Active = true;
            // [FIX B] Asociar TRADE a EventID (TT o FOT ventana) y registrar OPEN en OpportunityMaster
            if(Inp_OppMaster_Enable && Inp_OppMaster_LogTrades)
            {
               Pos_AssocEventID = 0;
               ulong parentID = 0;
               if(reason == "TT_TT")
               {
                  if(Inp_OppMaster_UseTTMaster)
                  {
                     int k0 = TTMaster_FindForTrade(tick);
                     if(k0 < 0 && TT2_Touched && (TT2_CutPrice!=0.0)) TTMaster_Start(tick);
                     int k = TTMaster_FindForTrade(tick);
                     if(k >= 0) Pos_AssocEventID = TTMaster[k].id;
                  }
                   else Pos_AssocEventID = TT_EventID;
               }
               else if(reason == "FOT")
               {
                  if(Inp_OppMaster_UseTTMaster)
                  {
                     int w = FOTWin_FindForTrade(tick);
                     if(w >= 0){ Pos_AssocEventID = FOTWinList[w].id; parentID = FOTWinList[w].parentTT; }
                  }
                  else { Pos_AssocEventID = FOTWin_EventID; parentID = FOTWin_ParentTT; }
               }
               // [FIX B] log OPEN siempre (fallback a ticket si no hay EventID)
               Pos_AssocParentID = parentID;
               if(Pos_AssocEventID==0) Pos_AssocEventID = (ulong)result.order;
               OppMaster_WriteTradeOpen(tick, Pos_AssocEventID, parentID, (long)result.order, result.price, reason);
            }

         Pos_Ticket = result.order;
         
         // [DECISION_FINAL] asociar ticket al evento
         if(DF_OpenContextKey!="" && DF_OpenContextType!="")
            DF_MarkOpenSuccess(DF_OpenContextKey, (long)result.order, (int)result.retcode, 0, result.price, sl_price, tp_price);
Pos_PositionID = 0;
         Pos_CloseLogged = false;
         Pos_Type   = type;
         Pos_OpenPrice = result.price; 
         Pos_OpenTime = tick.time_msc; 
         Pos_PeakSpeed = MathAbs(Cur_Speed);
 Pos_PeakThrust = CalcThrust(Cur_Speed, Cur_Efficiency);
 Pos_MaxProfit = 0; 
         Pos_BE_Done = false; 
         Pos_Step1_Done = false;
         Pos_Step2_Done = false; 
         Pos_Entry_Intensity = Cur_Intensity; 
   Pos_Drift_Ticks = 0; 
      Pos_Crash_Ticks = 0; 
   Last_Entry_Bar = iTime(Symbol(), PERIOD_CURRENT, 0);
   Last_Entry_TimeMSC = tick.time_msc;
         
         Print(">>> ENTRY ", (type==0?"BUY":"SELL"), " @ ", Pos_OpenPrice, 
               " | Int:", Pos_Entry_Intensity, 
               " Spd:", DoubleToString(Cur_Speed,2), 
               " Eff:", DoubleToString(Cur_Efficiency,2));
         
         
         if(PositionSelectByTicket(result.order))
         {
            Pos_PositionID = (ulong)PositionGetInteger(POSITION_IDENTIFIER);
            Pos_CloseLogged = false;

            double current_sl = PositionGetDouble(POSITION_SL);
            if(current_sl == 0.0 && sl_price > 0.0)
            {
               
               Print("       WARNING: SL no establecido en apertura. Intentando correcci  n mediante PositionModify...");
               if(!trade.PositionModify(result.order, sl_price, tp_price))
               {
                  Print("    ERROR CR  TICO: No se pudo establecer SL. Error: ", GetLastError());
               }
               else
               {
                  Print("    SL establecido exitosamente mediante PositionModify: ", sl_price);
               }
            }
            else
            {
               Print("    SL establecido correctamente en apertura: ", current_sl);
            }
         }
         
         if(H_Events != INVALID_HANDLE)
         {
            FileWrite(H_Events, tick.time_msc, (type==0?"BUY":"SELL"), Pos_OpenPrice, Cur_Intensity, Cur_Speed, reason, 0, Cur_Efficiency, Cur_Accel, Cur_AccelScore, Cur_Coherence, Cur_VolumeSurge, Cur_MomentumQuality, Cur_FatigueScore, Cur_ExitPressure, Cur_OperatorPresence);
            FileFlush(H_Events);
         }
      }
   }
   else
   {
      // [DECISION_FINAL] OrderSend falló
      int e = GetLastError();
      if(DF_OpenContextKey!="" && DF_OpenContextType!="")
         DF_MarkBlock(DF_OpenContextKey, StringFormat("ORDERSEND_FAIL_ERR_%d", e));
   }

}

void ClosePosition(MqlTick &tick, string reason, double profitPts)
{
   // [PATCH][SIMONLY_BLOCK_CLOSE] Simulación pura: no enviar cierres
   if(Inp_SimOnly)
   {
      if(H_Events!=INVALID_HANDLE)
      {
         double mid=0.5*(tick.bid+tick.ask);
         FileWrite(H_Events, tick.time_msc, "INFO", mid, Cur_Intensity, Cur_Speed,
                   StringFormat("SIMONLY WOULD_CLOSE reason=%s profitPts=%.2f", reason, profitPts),
                   profitPts, Cur_Efficiency, Cur_Accel, Cur_AccelScore, Cur_Coherence, Cur_VolumeSurge, Cur_MomentumQuality,
                   Cur_FatigueScore, Cur_ExitPressure, Cur_OperatorPresence);
         FileFlush(H_Events);
      }
      Print(">>> SIMONLY: WOULD CLOSE ", reason, " profitPts=", DoubleToString(profitPts,2));
      return;
   }

   if(!Pos_Active) return;
   
   if(StringFind(reason, "TT") >= 0) Last_TT_Close_Time = TimeCurrent(); 
   
   
   TT_RunState = 0; TT_RunAt100MSC = 0; TT_RunDegradeStartMSC = 0; TT_RunLogged = false; TT_RunnerPhase1_Target = 0.0; TT_RunnerBestTrailStop = 0.0;
   
   MqlTradeRequest request; ZeroMemory(request);
   MqlTradeResult  result;  ZeroMemory(result);
   
   request.action = TRADE_ACTION_DEAL;
   request.symbol = Symbol();
   request.volume = Inp_Lots;
   request.type   = (Pos_Type == ORDER_TYPE_BUY) ? ORDER_TYPE_SELL : ORDER_TYPE_BUY; 
   request.price  = (request.type == ORDER_TYPE_BUY) ? tick.ask : tick.bid;
   request.position = Pos_Ticket; 
   
   int total = PositionsTotal();
   for(int i=total-1; i>=0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(PositionGetString(POSITION_SYMBOL) == Symbol())
      {
         request.position = ticket;

         if(!OrderSend(request, result))
            Print("OrderSend error: ", GetLastError());
      }
   }
   
   Print(">>> EXIT ", reason, " | Profit: ", profitPts, " pts | EntryInt: ", Pos_Entry_Intensity, " ExitInt: ", Cur_Intensity);

   // [FIX B] Log TRADE CLOSE en OpportunityMaster (ground truth PnL por operación)
   if(Inp_OppMaster_Enable && Inp_OppMaster_LogTrades)
   {
      ulong evID = Pos_AssocEventID;
      ulong parentID = Pos_AssocParentID;
      if(evID==0) evID = (ulong)Pos_Ticket;
      double exit_price = request.price;
      OppMaster_WriteTradeClose(tick, evID, parentID, (long)Pos_Ticket, exit_price, profitPts, Pos_EntryReason, reason);
   }

   
   
   if(Pos_EntryReason == "TT_TT")
      DeleteTTStructuralLines();
   
   Pos_Active = false;
   // [PATCH] reset TT2 runner state on close
   TT2_RunState = 0;
   TT2_RunAt100MSC = 0;
   TT2_RunnerPhase1_Target = 0.0;
   TT2_RunnerBestTrailStop = 0.0;

   Pos_Ticket = 0;
   Last_Exit_Time = tick.time_msc;
   
   if(H_Events != INVALID_HANDLE)
   {
      FileWrite(H_Events, tick.time_msc, "CLOSE", tick.last, Cur_Intensity, Cur_Speed, reason, profitPts, Cur_Efficiency, Cur_Accel, Cur_AccelScore, Cur_Coherence, Cur_VolumeSurge, Cur_MomentumQuality, Cur_FatigueScore, Cur_ExitPressure, Cur_OperatorPresence);
      FileFlush(H_Events);
   }

   
   
   
   
   bool reached_100 = (StringFind(reason, "TT_100", 0) >= 0);  
   
   if(Inp_FOT_Enable && reached_100 && !FOT_Armed)
   {
      FOT_Armed = true;
      FOT_Dir = (Pos_Type == ORDER_TYPE_BUY ? ORDER_TYPE_SELL : ORDER_TYPE_BUY);
      FOT_ArmBarTime = iTime(_Symbol, TT_TF, 0);
      FOT_Bars = 0;
      
      Print(StringFormat(">>> FOT ARMED (100%% Fib Reached) | dir=%s | profit=%.2f pts", 
                         (FOT_Dir==ORDER_TYPE_BUY?"BUY":"SELL"), profitPts));
      
      if(H_Events != INVALID_HANDLE)
      {
         FileWrite(H_Events, tick.time_msc, "INFO", tick.last, Cur_Intensity, Cur_Speed,
                   StringFormat("FOT ARMED (100%% Fib) | dir=%s | profit=%.2f", 
                               (FOT_Dir==ORDER_TYPE_BUY?"BUY":"SELL"), profitPts),
                   0, Cur_Efficiency, Cur_Accel, Cur_AccelScore, Cur_Coherence, 
                   Cur_VolumeSurge, Cur_MomentumQuality, Cur_FatigueScore, 
                   Cur_ExitPressure, Cur_OperatorPresence);
         FileFlush(H_Events);
      }
   }
}




void CalculateMetrics(long now_msc, int window_ms)
{
   long time_limit = now_msc - window_ms;
   int count = 0; double sum_path = 0;
   double start_price=0, end_price=0;
   
   int curr = HeadIndex - 1; if(curr < 0) curr = Inp_TicksBuf - 1;
   end_price = TickBuffer[curr].last;
   
   for(int i=0; i<Inp_TicksBuf; i++)
   {
      if(TickBuffer[curr].time_msc < time_limit) break;
      
      double p = TickBuffer[curr].last;
      int prev = curr - 1; if(prev < 0) prev = Inp_TicksBuf - 1;
      
      if(TickBuffer[prev].time_msc >= time_limit)
      {
         sum_path += MathAbs(p - TickBuffer[prev].last);
      }
      start_price = p; count++;
      curr--; if(curr < 0) curr = Inp_TicksBuf - 1;
   }
   
   double seconds = window_ms / 1000.0;
   Cur_TickRate = (seconds > 0) ? count / seconds : 0;
   
   if(count < 2)
   {
      Cur_NetMove    = 0;
      Cur_PathLen    = 0;
      Cur_Speed      = 0;
      Cur_Accel      = 0;
      Cur_Efficiency = 0;
      Cur_Chop       = 1.0;
      double norm_rate = MathMin(Cur_TickRate / 80.0, 1.0) * 100.0;
      Cur_Intensity = 0.5 * norm_rate;
      if(Cur_Intensity > 100) Cur_Intensity = 100;
      return;
   }

   Cur_NetMove = MathAbs(end_price - start_price);
   Cur_PathLen = sum_path; 
   
   double NewSpeed = (seconds > 0) ? (end_price - start_price) / seconds : 0;
   Cur_Accel = NewSpeed - Prev_Speed; 
   Prev_Speed = NewSpeed;
   Cur_Speed = NewSpeed;
   
   Cur_Efficiency = (Cur_PathLen > 0) ? (Cur_NetMove / Cur_PathLen) : 0;
   Cur_Chop = (Cur_NetMove > 0) ? Cur_PathLen / Cur_NetMove : 1.0;

   double norm_rate = MathMin(Cur_TickRate / 80.0, 1.0) * 100.0;
   double norm_eff  = Cur_Efficiency * 100.0;
   
   Cur_Intensity = (0.5 * norm_rate) + (0.5 * norm_eff);
   if(Cur_Intensity > 100) Cur_Intensity = 100;

  
  if(Inp_FOT_Enable) FOT_AddSample(now_msc);
}




void CreateUI()
{
   ObjectCreate(0, BtnName, OBJ_BUTTON, 0, 0, 0);
   ObjectSetInteger(0, BtnName, OBJPROP_XDISTANCE, 20); ObjectSetInteger(0, BtnName, OBJPROP_YDISTANCE, 100);
   ObjectSetInteger(0, BtnName, OBJPROP_XSIZE, 150); ObjectSetInteger(0, BtnName, OBJPROP_YSIZE, 50);
   ObjectSetString(0, BtnName, OBJPROP_TEXT, "WHALE HUNTER v1.6");
   ObjectSetInteger(0, BtnName, OBJPROP_BGCOLOR, clrBlack); ObjectSetInteger(0, BtnName, OBJPROP_COLOR, clrWhite);

   ObjectCreate(0, BarInt, OBJ_RECTANGLE_LABEL, 0, 0, 0);
   ObjectSetInteger(0, BarInt, OBJPROP_XDISTANCE, 20); ObjectSetInteger(0, BarInt, OBJPROP_YDISTANCE, 200);
   ObjectSetInteger(0, BarInt, OBJPROP_XSIZE, 200); ObjectSetInteger(0, BarInt, OBJPROP_YSIZE, 20);
   ObjectSetInteger(0, BarInt, OBJPROP_BGCOLOR, clrGray);

   ObjectCreate(0, BarIntF, OBJ_RECTANGLE_LABEL, 0, 0, 0);
   ObjectSetInteger(0, BarIntF, OBJPROP_XDISTANCE, 20); ObjectSetInteger(0, BarIntF, OBJPROP_YDISTANCE, 200);
   ObjectSetInteger(0, BarIntF, OBJPROP_XSIZE, 0); ObjectSetInteger(0, BarIntF, OBJPROP_YSIZE, 20);
   ObjectSetInteger(0, BarIntF, OBJPROP_BGCOLOR, clrOrangeRed);
   
   ObjectCreate(0, LblInt, OBJ_LABEL, 0, 0, 0);
   ObjectSetInteger(0, LblInt, OBJPROP_XDISTANCE, 230); ObjectSetInteger(0, LblInt, OBJPROP_YDISTANCE, 200);
   ObjectSetString(0, LblInt, OBJPROP_TEXT, "Intensidad: 0%"); ObjectSetInteger(0, LblInt, OBJPROP_COLOR, clrWhite);

   ObjectCreate(0, BarSpd, OBJ_RECTANGLE_LABEL, 0, 0, 0);
   ObjectSetInteger(0, BarSpd, OBJPROP_XDISTANCE, 20); ObjectSetInteger(0, BarSpd, OBJPROP_YDISTANCE, 240);
   ObjectSetInteger(0, BarSpd, OBJPROP_XSIZE, 200); ObjectSetInteger(0, BarSpd, OBJPROP_YSIZE, 20);
   ObjectSetInteger(0, BarSpd, OBJPROP_BGCOLOR, clrGray);

   ObjectCreate(0, BarSpdF, OBJ_RECTANGLE_LABEL, 0, 0, 0);
   ObjectSetInteger(0, BarSpdF, OBJPROP_XDISTANCE, 20); ObjectSetInteger(0, BarSpdF, OBJPROP_YDISTANCE, 240);
   ObjectSetInteger(0, BarSpdF, OBJPROP_XSIZE, 0); ObjectSetInteger(0, BarSpdF, OBJPROP_YSIZE, 20);
   ObjectSetInteger(0, BarSpdF, OBJPROP_BGCOLOR, clrDeepSkyBlue);
   
   ObjectCreate(0, LblSpd, OBJ_LABEL, 0, 0, 0);
   ObjectSetInteger(0, LblSpd, OBJPROP_XDISTANCE, 230); ObjectSetInteger(0, LblSpd, OBJPROP_YDISTANCE, 240);
   ObjectSetString(0, LblSpd, OBJPROP_TEXT, "Velocidad: 0 p/s"); ObjectSetInteger(0, LblSpd, OBJPROP_COLOR, clrWhite);
   
   ObjectCreate(0, LblState, OBJ_LABEL, 0, 0, 0);
   ObjectSetInteger(0, LblState, OBJPROP_XDISTANCE, 20); ObjectSetInteger(0, LblState, OBJPROP_YDISTANCE, 160);
   ObjectSetString(0, LblState, OBJPROP_TEXT, "AUTO-TRADE: ACTIVO"); ObjectSetInteger(0, LblState, OBJPROP_COLOR, clrYellow);

   
   ObjectCreate(0, LblRunner, OBJ_LABEL, 0, 0, 0);
   ObjectSetInteger(0, LblRunner, OBJPROP_XDISTANCE, 20); ObjectSetInteger(0, LblRunner, OBJPROP_YDISTANCE, 280);
   ObjectSetString(0, LblRunner, OBJPROP_TEXT, ""); 
   ObjectSetInteger(0, LblRunner, OBJPROP_FONTSIZE, 10);
   ObjectSetInteger(0, LblRunner, OBJPROP_COLOR, clrGold);

   
   ObjectCreate(0, LblTimer1, OBJ_LABEL, 0, 0, 0);
   ObjectSetInteger(0, LblTimer1, OBJPROP_CORNER, CORNER_LEFT_LOWER);
   ObjectSetInteger(0, LblTimer1, OBJPROP_XDISTANCE, 20); ObjectSetInteger(0, LblTimer1, OBJPROP_YDISTANCE, 40);
   ObjectSetInteger(0, LblTimer1, OBJPROP_FONTSIZE, 10);
   ObjectSetInteger(0, LblTimer1, OBJPROP_COLOR, clrWhite);
   ObjectSetString(0, LblTimer1, OBJPROP_TEXT, "T1m: --:--");

   ObjectCreate(0, LblTimer3, OBJ_LABEL, 0, 0, 0);
   ObjectSetInteger(0, LblTimer3, OBJPROP_CORNER, CORNER_LEFT_LOWER);
   ObjectSetInteger(0, LblTimer3, OBJPROP_XDISTANCE, 20); ObjectSetInteger(0, LblTimer3, OBJPROP_YDISTANCE, 20);
   ObjectSetInteger(0, LblTimer3, OBJPROP_FONTSIZE, 10);
   ObjectSetInteger(0, LblTimer3, OBJPROP_COLOR, clrWhite);
   ObjectSetString(0, LblTimer3, OBJPROP_TEXT, "T3m: --:--");

}

void UpdateUI()
{
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   int cur_minutes = dt.hour * 60 + dt.min;
   int start_minutes = Inp_StartHour_Broker * 60 + Inp_StartMin_Broker;
   int end_minutes = Inp_EndHour_Broker * 60 + Inp_EndMin_Broker;
   IsSession = (cur_minutes >= start_minutes && cur_minutes < end_minutes);

   
   
   MqlDateTime dta = dt;
   dta.hour = Inp_GiroCount_StartHour;
   dta.min  = Inp_GiroCount_StartMin;
   dta.sec  = 0;
   datetime anchor = StructToTime(dta);

   if(TimeCurrent() < anchor)
   {
      ObjectSetString(0, LblTimer1, OBJPROP_TEXT, "T1m: --:--");
      ObjectSetString(0, LblTimer3, OBJPROP_TEXT, "T3m: --:--");
   }
   else
   {
      int diff = (int)(TimeCurrent() - anchor);
      int rem1 = 60  - (diff % 60);  if(rem1 == 60)  rem1 = 0;
      int rem3 = 180 - (diff % 180); if(rem3 == 180) rem3 = 0;
      ObjectSetString(0, LblTimer1, OBJPROP_TEXT, "T1m: " + FormatMMSS(rem1));
      ObjectSetString(0, LblTimer3, OBJPROP_TEXT, "T3m: " + FormatMMSS(rem3));
   }


   ObjectSetString(0, LblInt, OBJPROP_TEXT, "Int: " + DoubleToString(Cur_Intensity, 1) + "% Eff: " + DoubleToString(Cur_Efficiency,2));
   ObjectSetString(0, LblSpd, OBJPROP_TEXT, "Spd: " + DoubleToString(Cur_Speed, 2));
   
   int intW = (int)(Cur_Intensity * 2.0); if(intW > 200) intW = 200;
   ObjectSetInteger(0, BarIntF, OBJPROP_XSIZE, intW);
   
   double absSpd = MathAbs(Cur_Speed);
   int spdW = (int)(absSpd * 10.0); if(spdW > 200) spdW = 200;
   ObjectSetInteger(0, BarSpdF, OBJPROP_XSIZE, spdW);
   color col = (Cur_Speed >= 0) ? clrLime : clrMagenta;
   ObjectSetInteger(0, BarSpdF, OBJPROP_BGCOLOR, col);
   
   if(Pos_Active) 
      ObjectSetString(0, LblState, OBJPROP_TEXT, "RIDING: EntryInt=" + DoubleToString(Pos_Entry_Intensity,1) + " CurInt=" + DoubleToString(Cur_Intensity,1));
   else 
   {
      string timeStr = TimeToString(TimeCurrent(), TIME_MINUTES);
      string sessionStr = IsSession ? "HUNTING" : "SLEEPING";
      color stColor = IsSession ? clrLime : clrYellow;
      ObjectSetInteger(0, LblState, OBJPROP_COLOR, stColor);
      ObjectSetString(0, LblState, OBJPROP_TEXT, "[" + timeStr + "] " + sessionStr);
   }
   
   
   if(Pos_Active && Pos_EntryReason == "TT_TT" && TT_RunState > 0)
   {
      string runnerText = "";
      color runnerColor = clrGold;
      
      if(TT_RunState == 1)
      {
         runnerText = "PRE-100%";
         runnerColor = clrYellow;
      }
      else if(TT_RunState == 2)
      {
         runnerText = StringFormat("RUNNER FASE 1: +%.1f pts hacia target", 
                                   (Pos_Type == ORDER_TYPE_BUY ? 
                                    (TT_RunnerPhase1_Target - SymbolInfoDouble(_Symbol, SYMBOL_BID)) : 
                                    (SymbolInfoDouble(_Symbol, SYMBOL_ASK) - TT_RunnerPhase1_Target)));
         runnerColor = clrOrange;
      }
      else if(TT_RunState == 3)
      {
         runnerText = StringFormat("RUNNER FASE 2: TRAILING 10pts | Stop=%.2f", TT_RunnerBestTrailStop);
         runnerColor = clrLime;
      }
      
      ObjectSetString(0, LblRunner, OBJPROP_TEXT, runnerText);
      ObjectSetInteger(0, LblRunner, OBJPROP_COLOR, runnerColor);
   }
   else
   {
      
      ObjectSetString(0, LblRunner, OBJPROP_TEXT, "");
   }
   
   ChartRedraw();
}

void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
{
   if(id == CHARTEVENT_OBJECT_CLICK && sparam == BtnName)
   {
      ObjectSetInteger(0, BtnName, OBJPROP_STATE, false);
   }
}







double CalculateIntensityGrowth(int lookback)
{
   int idx_curr = Intensity_Hist_Index - 1; if(idx_curr < 0) idx_curr = 9;
   int idx_prev = idx_curr - lookback; if(idx_prev < 0) idx_prev += 10;
   return Intensity_History[idx_curr] - Intensity_History[idx_prev];
}

double CalculateAccelerationScore()
{
   
   double speed_accel = MathAbs(Cur_Accel);
   double intensity_growth = CalculateIntensityGrowth(2);
   
   
   double score = (speed_accel * 10.0) + (intensity_growth * 2.0);
   return MathMin(100.0, score);
}

double CalculateCoherenceIndex()
{
   
   int score = 0;
   
   
   if(Cur_TickRate > 7.5) score += 20;
   
   
   if(Cur_Efficiency > 0.25) score += 20;
   
   
   if((Cur_Speed > 0 && Cur_Accel > 0) || (Cur_Speed < 0 && Cur_Accel < 0)) score += 20;
   
   
   double int_growth = CalculateIntensityGrowth(2);
   if(int_growth > 5.0) score += 20;
   
   
   if(Cur_Chop < 1.5) score += 20;
   
   return score; 
}

double CalculateVolumeSurge()
{
   
   double sum_tickrate = 0;
   int count = 0;
   
   for(int i=1; i<=5; i++)
   {
      int idx = HeadIndex - i;
      if(idx < 0) idx += Inp_TicksBuf;
      
      
      if(TickBuffer[idx].time_msc > 0)
      {
         sum_tickrate += 6.0; 
         count++;
      }
   }
   
   if(count > 0)
   {
      double avg_tickrate = sum_tickrate / count;
      if(avg_tickrate > 0) 
         return Cur_TickRate / avg_tickrate;
   }
   
   return 1.0; 
}

double CalculateMomentumQuality(int lookback)
{
   
   double score = 0;
   
   
   int idx_curr = Intensity_Hist_Index - 1; if(idx_curr < 0) idx_curr = 9;
   int idx_prev = idx_curr - lookback; if(idx_prev < 0) idx_prev += 10;
   double int_growth = Intensity_History[idx_curr] - Intensity_History[idx_prev];
   
   if(int_growth > 10) score += 40;
   else if(int_growth > 5) score += 25;
   else if(int_growth > 0) score += 10;
   
   
   double avg_eff = 0;
   for(int i=0; i<lookback; i++) {
      int k = Adv_Hist_Index - 1 - i; if(k < 0) k += 10;
      avg_eff += Eff_History[k];
   }
   avg_eff /= lookback;
   
   if(avg_eff > 0.30) score += 30;
   else if(avg_eff > 0.20) score += 20;
   else if(avg_eff > 0.15) score += 10;
   
   
   double speed_trend = 0;
   for(int i=0; i<lookback-1; i++) {
      int k1 = Adv_Hist_Index - 1 - i; if(k1 < 0) k1 += 10;
      int k2 = k1 - 1; if(k2 < 0) k2 += 10;
      speed_trend += (MathAbs(Speed_History[k1]) - MathAbs(Speed_History[k2]));
   }
   
   if(speed_trend > 1.0) score += 30;
   else if(speed_trend > 0) score += 15;
   
   return MathMin(100.0, score);
}



double CalculateFatigueScore()
{
   if(!Pos_Active) return 0;
   
   double fatigue = 0;

   
   
   
   
   
   if(Inp_Enable_FlashStop && MathAbs(Pos_PeakSpeed) > 4.0 && Pos_MaxProfit >= Inp_OPP_MinMFE)
   {
      double current_speed_abs = MathAbs(Cur_Speed);
      
      
      
      if(current_speed_abs < MathAbs(Pos_PeakSpeed) * 0.85)
      {
         Print("FLASH STOP TRIGGER: Speed Drop 15%. Peak=", Pos_PeakSpeed, " Cur=", Cur_Speed);
         return 100.0; 
      }

      
      if(Pos_Type == ORDER_TYPE_BUY && Cur_Speed < -0.5) { Print("FLASH STOP: V-Turn BUY"); return 100.0; } 
      if(Pos_Type == ORDER_TYPE_SELL && Cur_Speed > 0.5) { Print("FLASH STOP: V-Turn SELL"); return 100.0; }

      
      
      if(Pos_Type == ORDER_TYPE_BUY && Cur_Accel < -0.5) { Print("FLASH STOP: Braking BUY"); return 100.0; }
      if(Pos_Type == ORDER_TYPE_SELL && Cur_Accel > 0.5) { Print("FLASH STOP: Braking SELL"); return 100.0; }
   }
   
   
   if(Pos_PeakSpeed > 0)
   {
      double speed_drop = ((Pos_PeakSpeed - MathAbs(Cur_Speed)) / Pos_PeakSpeed) * 100.0;
      if(speed_drop > 0) fatigue += MathMin(40.0, speed_drop * 0.4);
   }
   
   
   if(Pos_Entry_Intensity > 0)
   {
      double int_drop = ((Pos_Entry_Intensity - Cur_Intensity) / Pos_Entry_Intensity) * 100.0;
      if(int_drop > 0) fatigue += MathMin(30.0, int_drop * 0.3);
   }
   
   
   double avg_eff = 0;
   for(int i=0; i<3; i++) {
      int k = Adv_Hist_Index - 1 - i; if(k < 0) k += 10;
      avg_eff += Eff_History[k];
   }
   avg_eff /= 3;
   
   if(avg_eff < 0.15) fatigue += 20;
   else if(avg_eff < 0.20) fatigue += 10;
   
   
   if((Cur_Speed > 0 && Cur_Accel < -0.3) || (Cur_Speed < 0 && Cur_Accel > 0.3))
      fatigue += 10;
   
   return MathMin(100.0, fatigue);
}

double CalculateExitPressure()
{
   double pressure = 0;
   
   
   if(Cur_TickRate < 5.0) pressure += 25;
   
   
   if(Cur_Chop > 2.0) pressure += 25;
   
   
   if((Cur_Speed > 0 && Cur_Accel < 0) || (Cur_Speed < 0 && Cur_Accel > 0))
      pressure += 25;
   
   
   int declining_count = 0;
   for(int i=0; i<3; i++) {
      int k1 = Intensity_Hist_Index - 1 - i; if(k1 < 0) k1 += 10;
      int k2 = k1 - 1; if(k2 < 0) k2 += 10;
      if(Intensity_History[k1] < Intensity_History[k2]) declining_count++;
   }
   if(declining_count >= 2) pressure += 25;
   
   return pressure;
}

double CalculateOperatorPresence()
{
   
   double presence = 50; 
   
   
   if(Cur_TickRate > 8.0) presence += 15;
   else if(Cur_TickRate > 6.0) presence += 10;
   
   if(Cur_Intensity > 60.0) presence += 15;
   else if(Cur_Intensity > 50.0) presence += 10;
   
   if(Cur_Efficiency > 0.25) presence += 10;
   if(MathAbs(Cur_Accel) > 0.5) presence += 10;
   
   
   if(Cur_TickRate < 5.0) presence -= 15;
   if(Cur_Intensity < 40.0) presence -= 15;
   if(Cur_Chop > 2.0) presence -= 10;
   if(MathAbs(Cur_Speed) < 1.0) presence -= 10;
   
   return MathMax(0, MathMin(100, presence));
}

bool DetectOperatorFatigue(int ticks_threshold)
{
   
   int declining_speed = 0;
   int declining_eff = 0;
   
   for(int i=0; i<ticks_threshold; i++)
   {
      int k_curr = Adv_Hist_Index - 1 - i; if(k_curr < 0) k_curr += 10;
      int k_prev = k_curr - 1; if(k_prev < 0) k_prev += 10;
      
      if(MathAbs(Speed_History[k_curr]) < MathAbs(Speed_History[k_prev])) declining_speed++;
      if(Eff_History[k_curr] < Eff_History[k_prev]) declining_eff++;
   }
   
   return (declining_speed >= ticks_threshold || declining_eff >= ticks_threshold);
}


double TT2_TickSize()
{
   double ts = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(ts <= 0) ts = _Point;
   return ts;
}

double TT2_TolPrice(MqlTick &tick)
{
   double tol = Inp_TT2_TouchTolTicks * TT2_TickSize();
   
   
   return tol;
}

double TT2_StopExtraPrice()
{
   return Inp_TT2_StopExtraTicks * TT2_TickSize();
}

void TT2_ClearDraw()
{
   if(!Inp_TT2_Draw) return;
   ObjectDelete(0, "TT2_CUT");
   ObjectDelete(0, "TT2_T100");
   ObjectDelete(0, "TT2_STOP");

  TT2_VirtualFOTArmed = false;
}

// ============================
// [JAVI FIX] INVALIDACIÓN TOTAL EN LA VELA
// Si tras tocar autocorte el precio toca SL antes del 100% => NO hay patrón => NO hay operativa.
// Borra líneas TT/TT256, desarma ProbBoost/FOT/FOT256 y bloquea esta vela.
// ============================
void ResetFOT256State()
{
   FOT256_Active = false;
   FOT256_Dir = 0;
   FOT256_Level = 0.0;
   FOT256_PeakSpeed = 0.0;
   FOT256_MicroTicks = 0;
   FOT256_BrakeDetected = false;
   FOT256_BrakeStartMSC = 0;
   FOT256_BrakeConfirmMSC = 0;
   FOT256_RepushStartMSC = 0;
   FOT256_LastRepushMSC = 0;
   FOT256_SecondShotSeen = false;
   FOT256_PushDeadStartMSC = 0;
   FOT256_PrevOpPresence = 0.0;
   FOT256_BarStartTime = 0;
}

void InvalidateNoPatternBar(const MqlTick &tick, const string reason)
{
   datetime bar0 = iTime(_Symbol, PERIOD_M1, 0);
   NoPatternBarTime = bar0;

   // 1) Reset TT2 duro
   TT2_Touched = false;
   TT2_Invalid = true;
   TT2_CutPrice = 0.0;
   TT2_Target100 = 0.0;
   TT2_StopPrice = 0.0;

   TT2_VirtualActive = false;
   TT2_VirtualFOTArmed = false;
   TT2_VirtualDir = 0;
   TT2_VirtualCut = 0.0;
   TT2_VirtualTarget100 = 0.0;

   // 2) Borrar líneas TT2
   TT2_ClearDraw();

   // 3) Desarmar FOT
   FOT_Armed = false;

   // 4) Desarmar ProbBoost y borrar líneas Fib 14:30
   ProbBoostFlag_Up = false;
   ProbBoostFlag_Down = false;
   ProbBoostLevel_Up = 0.0;
   ProbBoostLevel_Down = 0.0;
   ObjectDelete(0, "FIB_14:30_100_UP");
   ObjectDelete(0, "FIB_14:30_100_DOWN");
   ObjectDelete(0, "FIB_14:30_256_UP");
   ObjectDelete(0, "FIB_14:30_256_DOWN");
   Fib1430_DisabledBar = bar0;

   // 5) Reset FOT256
   ResetFOT256State();

   ChartRedraw();
   Print(StringFormat(">>> [NO PATTERN] INVALIDADO (%s) | Bloqueo vela=%s", reason, TimeToString(bar0, TIME_MINUTES)));
}


void TT2_Log(MqlTick &tick, string msg)
{
   if(!Inp_TT2_Log) return;
   if(H_Events == INVALID_HANDLE) return;
   double mid = 0.5*(tick.bid + tick.ask);

   // --- [TRACE FIX] capture TT2 candidate params from log message (telemetry only)
   // Prevents PARAMS_MISSING when TT2 computes Stop/Target but rejects the trade.
   if(StringFind(msg, "TT2 TOUCH") == 0)
   {
      TT2_TraceCutPrice = mid;

      int pS = StringFind(msg, "Stop=");
      if(pS >= 0)
      {
         pS += 5;
         int eS = pS;
         while(eS < StringLen(msg))
         {
            int ch = (int)StringGetCharacter(msg, eS);
            bool ok = ((ch >= 48 && ch <= 57) || ch == 46 || ch == 45);
            if(!ok) break;
            eS++;
         }
         double vStop = StringToDouble(StringSubstr(msg, pS, eS - pS));
         if(vStop > 0.0) TT2_TraceStopPrice = vStop;
      }

      int pT = StringFind(msg, "Target=");
      if(pT >= 0)
      {
         pT += 7;
         int eT = pT;
         while(eT < StringLen(msg))
         {
            int ch = (int)StringGetCharacter(msg, eT);
            bool ok = ((ch >= 48 && ch <= 57) || ch == 46 || ch == 45);
            if(!ok) break;
            eT++;
         }
         double vTgt = StringToDouble(StringSubstr(msg, pT, eT - pT));
         if(vTgt > 0.0) TT2_TraceTarget100 = vTgt;
      }
   }

   FileWrite(H_Events, tick.time_msc, "INFO", mid, Cur_Intensity, Cur_Speed, msg, 0,
             Cur_Efficiency, Cur_Accel, Cur_AccelScore, Cur_Coherence, Cur_VolumeSurge, Cur_MomentumQuality,
             Cur_FatigueScore, Cur_ExitPressure, Cur_OperatorPresence);
   FileFlush(H_Events);
}

int TT2_ComputeDir()
{
   
   int dir = 0;
   if(TT2_PrevC > TT2_PrevO) dir = 1;
   else if(TT2_PrevC < TT2_PrevO) dir = -1;
   else return 0;

   double range = TT2_PrevH - TT2_PrevL;
   if(range <= 0) return dir;

   
   if(Inp_TT2_UseWickFlip)
   {
      if(dir == 1)
      {
         double retr = (TT2_PrevH - TT2_PrevC) / range; 
         if(retr >= Inp_TT2_RetraceFlip) dir = -1;
      }
      else if(dir == -1)
      {
         double retr = (TT2_PrevC - TT2_PrevL) / range; 
         if(retr >= Inp_TT2_RetraceFlip) dir = 1;
      }
   }
   return dir;
}

void TT2_UpdateBar()
{
   datetime bar0 = iTime(_Symbol, PERIOD_M1, 0);
   if(bar0 == 0) return;
   if(bar0 == TT2_LastBar) return;
   TT2_LastBar = bar0;

   

   // [DECISION_FINAL] flush decisions for previous bar (determinista)
   DF_OnNewBar(bar0);
// [TRACE FIX] reset shadow TT2 params at candle boundary
   TT2_TraceCutPrice = 0.0;
   TT2_TraceTarget100 = 0.0;
   TT2_TraceStopPrice = 0.0;


   TT2_Touched = false;
   TT2_Invalid = false;
   TT2_StopPrice = 0.0;
   TT2_Target100 = 0.0;
   TT2_CutPrice  = 0.0;

   
   TT2_PrevO = iOpen(_Symbol, PERIOD_M1, 1);
   TT2_PrevH = iHigh(_Symbol, PERIOD_M1, 1);
   TT2_PrevL = iLow (_Symbol, PERIOD_M1, 1);
   TT2_PrevC = iClose(_Symbol, PERIOD_M1, 1);

   TT2_PrevDir = TT2_ComputeDir();

   
   if(Inp_TT2_Draw)
   {
      TT2_ClearDraw();
      if(TT2_PrevDir != 0)
      {
         TT2_CutPrice = (TT2_PrevDir == 1 ? TT2_PrevH : TT2_PrevL);
   // [TRACE FIX] mirror TT2_CutPrice to trace
   TT2_TraceCutPrice = (TT2_PrevDir == 1 ? TT2_PrevH : TT2_PrevL);
         // [TRACE FIX] mirror cut level to trace
         TT2_TraceCutPrice = TT2_CutPrice;
         ObjectCreate(0, "TT2_CUT", OBJ_HLINE, 0, 0, TT2_CutPrice);
         ObjectSetInteger(0, "TT2_CUT", OBJPROP_STYLE, STYLE_DOT);
         ObjectSetInteger(0, "TT2_CUT", OBJPROP_WIDTH, 1);
         ObjectSetInteger(0, "TT2_CUT", OBJPROP_COLOR, clrDodgerBlue);
         ObjectSetString(0, "TT2_CUT", OBJPROP_TEXT, (TT2_PrevDir==1?"TT2 AutoCorte=PrevHigh":"TT2 AutoCorte=PrevLow"));
      }
   }
}

void TT2_Try(MqlTick &tick)
{
   if(!TT2_CheckRejectionCooldown(tick)) return; 
   if(!Inp_TT2_Enable) return;
   
   
   
   if(Fatigue_Dir != 0 && Fatigue_Dir == TT2_PrevDir) {
       
       
       return;
   }
   if(Pos_Active) return;
   

// --- Regime update + gate (RESACA=ULTRA)
Regime_UpdateIfNeeded(tick);
double __ws = WinScore_TT2();
if(!PassRegimeGate(__ws))
{
  if(Inp_TT2_Log) Print(StringFormat("[TT2] Blocked by RegimeGate WinScore=%.3f", __ws));
  return;
}
if(!IsSession) return; // [PATCH] Permite detectar/loggear aunque no se opere
   if(TT2_PrevDir == 0) return;
   
   
   double spreadPts = (tick.ask - tick.bid);
   if(spreadPts > 5.0) {
      
      return; 
   }

   double tol = TT2_TolPrice(tick);




if(Inp_FOT_Enable && Inp_FOT_ArmWithoutTrade && !Pos_Active && !FOT_Armed && TT2_VirtualActive && !TT2_VirtualFOTArmed)
{
   datetime barNow  = iTime(_Symbol, PERIOD_M1, 0);
   datetime barPrev = iTime(_Symbol, PERIOD_M1, 1);
   
   if(barNow!=TT2_VirtualStartBarTime && barPrev!=TT2_VirtualStartBarTime)
   {
      TT2_VirtualActive = false;
   }
   else
   {
      double mid = 0.5*(tick.bid + tick.ask);
      bool hit100 = (TT2_VirtualDir>0 ? (mid>=TT2_VirtualTarget100) : (mid<=TT2_VirtualTarget100));
      if(hit100)
      {
         double evidence = MathAbs(TT2_VirtualTarget100 - TT2_VirtualCut);
         FOT_ArmVirtual(TT2_VirtualDir, TT2_VirtualTarget100, evidence, "TT2_VIRTUAL_100", tick.time_msc);
         TT2_VirtualFOTArmed = true;
      }
   }
}

   double extra = TT2_StopExtraPrice();

   
   if(Inp_TT2_ResetOnStopTouch && TT2_Touched && TT2_StopPrice != 0.0)
   {
      bool stopHit = false;
      if(TT2_PrevDir == 1) stopHit = (tick.bid <= TT2_StopPrice);
      else                 stopHit = (tick.ask >= TT2_StopPrice);
      if(stopHit)
      {
         // [JAVI FIX] Si el SL se toca antes del 100% tras autocorte => patrón inválido (no hay operativa).
         bool hit100_now = false;
         double tol2 = TT2_TolPrice(tick);
         if(TT2_PrevDir == 1) hit100_now = (tick.bid >= (TT2_Target100 - tol2));
         else                 hit100_now = (tick.ask <= (TT2_Target100 + tol2));
         if(!hit100_now)
         {
            TT2_Log(tick, "TT2 STOP HIT: INVALIDATE NO-PATTERN");
            InvalidateNoPatternBar(tick, "TT2_STOP_BEFORE_100");
            return;
         }
         // si ya tocó 100%, no invalidamos por este motivo
      }
   }

   
   if(Inp_TT2_ResetOnOpposite && !TT2_Touched && !TT2_Invalid)
   {
      if(TT2_PrevDir == 1)
      {
         if(tick.bid <= (TT2_PrevL + tol))
         {
            TT2_Invalid = true;
            TT2_ClearDraw();
            TT2_Log(tick, "TT2 INVALID: touched PrevLow first");
            return;
         }
      }
      else if(TT2_PrevDir == -1)
      {
         if(tick.ask >= (TT2_PrevH - tol))
         {
            TT2_Invalid = true;
            TT2_ClearDraw();
            TT2_Log(tick, "TT2 INVALID: touched PrevHigh first");
            return;
         }
      }
   }
   if(TT2_Invalid) return;

   
   // [DEBUG FIX] Separar logica
   
   // --- SCOPE FIX: Declarar variables necesarias para toda la funcion ---
   double curHigh = TickBarHigh;
   double curLow  = TickBarLow;
   double rangePrev = TT2_PrevH - TT2_PrevL;

   if(!TT2_Touched)  
   {
      bool touch = false;
      
      if(TT2_PrevDir == 1) touch = (tick.bid >= (TT2_PrevH - tol));
      else                 touch = (tick.bid <= (TT2_PrevL + tol));

      if(!touch) return;
      
      double cutPriceLocal = (TT2_PrevDir == 1 ? TT2_PrevH : TT2_PrevL);
      double distFromCut = MathAbs(tick.bid - cutPriceLocal);
      
      if(distFromCut > 3.0) return;
      
      Print(">>> TT2 TOUCH VALIDATED | Dist=", distFromCut);

   // [DECISION_FINAL] registrar TT2 DETECT (se finaliza al cierre de vela)
   {
      datetime bt = TickBarTime;
      int d = TT2_PrevDir;
      double cut_local = cutPriceLocal;
      DF_StartTT2((long)tick.time_msc, bt, d, cut_local);
   }
   if(Inp_MAXOPP_Enable)
{
   double p = MAXOPP_Score();
   if(p < Inp_MAXOPP_Threshold)
   {
      DF_MarkBlock(DF_TT2_CurrentKey, StringFormat("MAXOPP_SCORE_LOW p=%.3f<th=%.3f", p, Inp_MAXOPP_Threshold));
      return; // bloquea TT2
   }
}
   
   TT2_Touched = true;
   // (Variables declaradas fuera del bloque if para visibilidad global en la funcion)
   
   TT2_Target100 = (TT2_PrevDir==1 ? curLow + rangePrev : curHigh - rangePrev);
   // [TRACE FIX] mirror TT2_Target100 to trace
   TT2_TraceTarget100 = (TT2_PrevDir==1 ? curLow + rangePrev : curHigh - rangePrev);
   TT2_CalculateFOT256(); 

   
   



double curOpen = TickBarOpen;
if(Inp_TT2_StopMode==2)
{
   TT2_StopPrice = (TT2_PrevDir==1 ? curLow : curHigh); 

   
   
   // [DECISION_FINAL] actualizar geometría TT2 (Cut/T100/Stop)
   DF_UpdateTT2Geom(TickBarTime, TT2_PrevDir, (TT2_CutPrice!=0.0?TT2_CutPrice:(TT2_PrevDir==1?TT2_PrevH:TT2_PrevL)), TT2_Target100, TT2_StopPrice);
// [TRACE FIX] mirror TT2_StopPrice to trace
   TT2_TraceStopPrice = (TT2_PrevDir==1 ? curLow : curHigh);
   TT2_VirtualActive = true;
   TT2_VirtualStartBarTime = TickBarTime;
   TT2_VirtualDir = TT2_PrevDir;
   TT2_VirtualCut = TT2_CutPrice;
   TT2_VirtualTarget100 = TT2_Target100;
   
   TT2_VirtualFOTArmed = false;
}
else if(Inp_TT2_StopMode==1)
{
   TT2_StopPrice = curOpen;
   // [TRACE FIX] mirror TT2_StopPrice to trace
   TT2_TraceStopPrice = curOpen;
}
else
{
   TT2_StopPrice = (TT2_PrevDir==1 ? TT2_PrevL : TT2_PrevH); 
   // [TRACE FIX] mirror TT2_StopPrice to trace
   TT2_TraceStopPrice = (TT2_PrevDir==1 ? TT2_PrevL : TT2_PrevH);
}


double entryPriceRef = (TT2_PrevDir==1 ? tick.ask : tick.bid); 
double distSL = MathAbs(entryPriceRef - TT2_StopPrice);
if(distSL < 5.0)
{
   if(TT2_PrevDir == 1) TT2_StopPrice = entryPriceRef - 5.0;
   else                 TT2_StopPrice = entryPriceRef + 5.0;
   Print(">>> TT2 MIN STOP ENFORCED | Original Dist=", distSL, " | New Stop=", TT2_StopPrice);
}

   if(Inp_TT2_Draw)
   {
      ObjectCreate(0, "TT2_T100", OBJ_HLINE, 0, 0, TT2_Target100);
      ObjectSetInteger(0, "TT2_T100", OBJPROP_STYLE, STYLE_DOT);
      ObjectSetInteger(0, "TT2_T100", OBJPROP_WIDTH, 1);
      ObjectSetInteger(0, "TT2_T100", OBJPROP_COLOR, clrRed);
      ObjectSetString(0, "TT2_T100", OBJPROP_TEXT, "TT2 Target 100%");

      ObjectCreate(0, "TT2_STOP", OBJ_HLINE, 0, 0, TT2_StopPrice);
      ObjectSetInteger(0, "TT2_STOP", OBJPROP_STYLE, STYLE_DOT);
      ObjectSetInteger(0, "TT2_STOP", OBJPROP_WIDTH, 1);
      ObjectSetInteger(0, "TT2_STOP", OBJPROP_COLOR, clrOrange);
      ObjectSetString(0, "TT2_STOP", OBJPROP_TEXT, "TT2 Stop (structural)");
   }
   } // End if(!TT2_Touched)

   

   
   double eff_dyn   = Inp_Fire_MinEff;
   double spd_dyn   = Inp_Fire_MinSpeed;
   
   
   if(Cur_Efficiency >= 0.25) spd_dyn = MathMax(1.5, spd_dyn * 0.70);
   
   
   if(MathAbs(Cur_Speed) >= 4.0) eff_dyn = MathMax(0.08, eff_dyn * 0.60);
   
   
   if(TT2_IsSessionStart()) {
       eff_dyn *= 0.85;
       spd_dyn *= 0.80;
   }

   
   
   bool trend_ok = true;
   if(Inp_Trend_BlockContra)
   {
      double openSes = iOpen(_Symbol, PERIOD_D1, 0); 
      
      
      
      
      double distOpen = (tick.bid + tick.ask)/2.0 - openSes;
      
      if(distOpen > Inp_Trend_MinDistPts && TT2_PrevDir == -1) 
      {
         trend_ok = false;
         TT2_Log(tick, "TT2 REJECT: Contra-Trend (Price far above Open)");
      }
      else if(distOpen < -Inp_Trend_MinDistPts && TT2_PrevDir == 1) 
      {
         trend_ok = false;
         TT2_Log(tick, "TT2 REJECT: Contra-Trend (Price far below Open)");
      }
   }

   
   double qTR   = 0.0;
   double qChop = 0.0;
   bool useTR   = (Inp_TT2_TickRateQ > 0.0);
   bool useChop = (Inp_TT2_ChopQ     > 0.0);

   if(useTR)   qTR   = GetQuantile10(TickRate_History, Clamp01(Inp_TT2_TickRateQ));
   if(useChop) qChop = GetQuantile10(Chop_History,     Clamp01(Inp_TT2_ChopQ));

   bool regime_ok = (!useTR)   || (Cur_TickRate >= qTR);
   bool clean_ok  = (!useChop) || (Cur_Chop     <= qChop);
   bool op_ok     = (Inp_TT2_MinOpPresence <= 0.0) || (Cur_OperatorPresence >= Inp_TT2_MinOpPresence);

   
   double retrace_pct = 0.0;
   if(rangePrev > 0.0)
   {
      if(TT2_PrevDir == 1) retrace_pct = (TT2_PrevH - curLow) / rangePrev;
      else                 retrace_pct = (curHigh - TT2_PrevL) / rangePrev;
   }
   retrace_pct = Clamp01(retrace_pct);

   bool retrace_ok = (retrace_pct >= Clamp01(Inp_TT2_RetraceMinFrac)) && (retrace_pct <= Clamp01(Inp_TT2_RetraceMaxFrac));
   bool inst_ok    = (regime_ok && clean_ok && op_ok && retrace_ok);

   double thrustNow = CalcThrust(Cur_Speed, Cur_Efficiency);
   double qThrust   = GetQuantile10(Thrust_History, Clamp01(Inp_Fire_ThrustQ));
   
   if(PostMegaTT_Applies(TT2_PrevDir))
   {






double setupRange = MathAbs(TT2_Target100 - TT2_CutPrice);
if(PostMegaTT_Severity >= 2)
{
   if(setupRange > 0.0 && setupRange <= 1.0)
   {
      TT2_Log(tick, StringFormat(">>> TT2 BLOCKED: PostMegaTT + SOLAPADO | sev=%d | setup=%.2f", PostMegaTT_Severity, setupRange));
      TT2_RegisterRejection(tick, "PostMegaTT_Solapado");
      return;
   }
   double opReq = (PostMegaTT_Severity >= 3 ? 80.0 : 75.0);
   if(Cur_OperatorPresence < opReq)
   {
      TT2_Log(tick, StringFormat(">>> TT2 BLOCKED: PostMegaTT + OpGone | sev=%d | Op=%.1f < %.1f", PostMegaTT_Severity, Cur_OperatorPresence, opReq));
      TT2_RegisterRejection(tick, "PostMegaTT_OpGone");
      return;
   }
}

      double pen = PostMegaTT_Penalty();
      eff_dyn *= pen;
      spd_dyn *= pen;
      qThrust *= pen;
      if(PostMegaTT_Severity >= 3 && Cur_OperatorPresence < 80.0)
         return;
      if(!PostMegaTT_LogOnce)
      {
         PostMegaTT_LogOnce = true;
         TT2_Log(tick, StringFormat(">>> POST-MEGA TT APPLY | pen=%.2f | EffMin=%.3f SpdMin=%.2f Thr=%.2f", pen, eff_dyn, spd_dyn, qThrust));
      }
   }


   bool dir_ok  = ((TT2_PrevDir==1 && Cur_Speed>0) || (TT2_PrevDir==-1 && Cur_Speed<0));
   bool ctx_ok  = (Cur_Coherence >= Inp_TT2_MinCoherence) && (Cur_Intensity >= Inp_TT2_MinIntensity);

// [BH_SIMPLE3] En modo simple, ignoramos gates complejos (Arm/Fire/Burst/Trend) y dejamos que decida PC(3 vars)
// [FIX] Flags para gates dentro de TT2_Try (antes del override SimpleMode)
bool fire_ok  = false;
bool speed_ok = false;
bool eff_ok   = false;
bool acc_ok   = true;

if(Inp_SimpleMode)
{
   ctx_ok = true;
   fire_ok = true;
   dir_ok = true;
   speed_ok = true;
   eff_ok = true;
   acc_ok = true;
   trend_ok = true;
}

   
   double accel_dir = (TT2_PrevDir==1 ? Cur_Accel : -Cur_Accel);
   if(!Inp_TT2_UseDirAccel) accel_dir = Cur_Accel;

      
   double eff_min=0.0, speed_min=0.0;
   TT2_GetRelaxedThresholds(eff_min, speed_min);
   double eff_check = GetMinEffEffectiveBy((Cur_Speed>=0?1:-1));
   if(TT2_IsSessionStart()) eff_check = eff_min;

   eff_ok = (Cur_Efficiency >= eff_dyn);
   speed_ok = (MathAbs(Cur_Speed) >= spd_dyn);
   acc_ok = (Inp_TT2_UseDirAccel ? (accel_dir >= -0.2) : true);

   fire_ok = dir_ok && (thrustNow>=qThrust)
                 && speed_ok
                 && eff_ok
                 && acc_ok
                 && trend_ok;


   TT2_Log(tick, StringFormat(
      "TT2 TOUCH | ctx=%d fire=%d | Thr=%.2f>=%.2f | TR=%.1f>=%.1f Chop=%.2f<=%.2f Op=%.1f>=%.1f Ret=%.2f inst=%d trend=%d | Spd=%.2f Eff=%.2f AccDir=%.2f>=%.2f | Stop=%.2f Target=%.2f Dir=%d",
      (int)ctx_ok,(int)fire_ok,thrustNow,qThrust,
      Cur_TickRate,qTR,Cur_Chop,qChop,Cur_OperatorPresence,Inp_TT2_MinOpPresence,retrace_pct,(int)inst_ok, (int)trend_ok,
      Cur_Speed,Cur_Efficiency,accel_dir,Inp_Fire_MinAccel,
      TT2_StopPrice,TT2_Target100,TT2_PrevDir));

   
   if(!Inp_SimpleMode && Inp_TT2_FilterMode == 2 && !inst_ok) return;

   
   if(fire_ok && !ctx_ok)
      TT2_Log(tick, StringFormat("TT2 REJECT: ctx_fail (Coh=%.1f<%.1f or Int=%.1f<%.1f)", Cur_Coherence, Inp_TT2_MinCoherence, Cur_Intensity, Inp_TT2_MinIntensity));
   if(ctx_ok && !fire_ok)
   {
      TT2_RegisterRejection(tick, "fire_fail");
      TT2_Log(tick, StringFormat("TT2 REJECT: fire_fail (dir_ok=%d thrust_ok=%d speed_ok=%d eff_ok=%d acc_ok=%d trend_ok=%d)",
                                 (int)dir_ok, (int)(thrustNow>=qThrust), (int)speed_ok, (int)eff_ok, (int)acc_ok, (int)trend_ok));
   }

   






if(!Inp_SimpleMode && Inp_BurstPre_Mode > 0 && fire_ok)
{
   double opFrac65=0, netMoveMean=0, volMean=0, intensitySlope=0, cohDelta=0, accMin=0;
   int nS=0;
   bool okData = Burst_ComputePre((long)tick.time_msc, Inp_BurstPre_WindowMs,
                                 opFrac65, netMoveMean, volMean,
                                 intensitySlope, cohDelta, accMin, nS);

   bool pass = okData && (nS >= Inp_BurstPre_MinSamples)
               && (retrace_pct >= Inp_BurstPre_MinRet)
               && (opFrac65    >= Inp_BurstPre_MinOpFrac)
               && (netMoveMean >= Inp_BurstPre_MinNetMoveMean)
               && (volMean     >= Inp_BurstPre_MinVolSurgeMean)
               && (intensitySlope <= Inp_BurstPre_MaxIntensitySlope)
               && (MathAbs(cohDelta) <= Inp_BurstPre_MaxAbsCohDelta)
               && (accMin <= Inp_BurstPre_MaxAccMin);

   if(!pass && Inp_BurstPre_Log)
   {
      TT2_Log(tick, StringFormat(
         "TT2 PREBURST %s | n=%d ret=%.2f opFrac=%.2f net=%.2f vol=%.2f intSlope=%.2f cohDelta=%.2f accMin=%.2f",
         (Inp_BurstPre_Mode==2?"BLOCK":"LOG"), nS, retrace_pct, opFrac65, netMoveMean, volMean, intensitySlope, cohDelta, accMin));
   }

   if(!pass && Inp_BurstPre_Mode==2)
      return;
}

if(!(ctx_ok && fire_ok))
{
   
   if(!MissedTT2_Active)
   {
      MissedTT2_Active = true;
      MissedTT2_Bar = iTime(_Symbol, PERIOD_M1, 0);
      MissedTT2_Dir = TT2_PrevDir;
      MissedTT2_Cut = TT2_CutPrice;
      MissedTT2_Range = MathAbs(TT2_Target100 - TT2_CutPrice);
      MissedTT2_MFE = 0.0;
   }
   return;
}


   
   
   
   int dir = (TT2_PrevDir==1 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL);
   
   
   double reward = 0.0;
   double risk = 0.0;
   
   if(dir == ORDER_TYPE_BUY)
   {
      reward = MathAbs(TT2_Target100 - tick.ask);
      risk   = MathAbs(tick.ask - TT2_StopPrice);
   }
   else 
   {
      reward = MathAbs(tick.bid - TT2_Target100);
      risk   = MathAbs(TT2_StopPrice - tick.bid);
   }
   
   double rr_ratio = (risk > 0) ? (reward / risk) : 0.0;

   // [VIRT] armar TT2 virtual DESPUÉS de calcular reward/risk/rr (snapshot intrabar)
   if(Inp_VirtTT2_Enable && TT2_Touched)
   {
      datetime __barNow = iTime(_Symbol, PERIOD_M1, 0);
      if(VTT_LastArmBar != __barNow)
      {
         VTT_LastArmBar = __barNow;
         int __dirSign = (TT2_PrevDir>0 ? 1 : -1);
         VTT_Arm(tick, __dirSign, TT2_CutPrice, TT2_Target100, TT2_StopPrice, reward, risk, rr_ratio);
      }
   }

   
   
   
   // [DECISION_FINAL] snapshot gates/valores (PC se completa más abajo si aplica)
   double __df_pc_prior=0.0, __df_pc_post=0.0, __df_pc_gain=0.0;
bool min_profit_ok = (reward >= 6.0);
   
   
   bool rr_ok = (reward > risk);
   
   
   bool min_risk_ok = TT2_CheckMinRisk(reward, risk, rr_ratio);
   
   
   bool speed_override = (MathAbs(Cur_Speed) >= 6.0);
   
   
   TT2_Log(tick, StringFormat(
      ">>> TT2 CALCULATING R:R: Reward=%.2f Risk=%.2f R:R=%.2f | MinProfit=%d R:R_OK=%d MinRisk=%d Speed_Override=%d",
      reward, risk, rr_ratio, (int)min_profit_ok, (int)rr_ok, (int)min_risk_ok, (int)speed_override));
   
   
   if(!speed_override && (!min_profit_ok || !rr_ok || !min_risk_ok))
   {
      TT2_Log(tick, StringFormat(
         "    TT2 REJECTED: Insufficient R:R or Risk | Reward=%.2f (min 6.0) Risk=%.2f (min 6.0) R:R=%.2f | Speed=%.2f (need 6.0 to override)",
         reward, risk, rr_ratio, MathAbs(Cur_Speed)));
      return;
   }
   
   if(speed_override &&(!min_profit_ok || !rr_ok || !min_risk_ok))
   {
      TT2_Log(tick, StringFormat(
         "    TT2 ACCEPTED (Speed Override): Reward=%.2f Risk=%.2f (min 6.0) R:R=%.2f | Speed=%.2f >= 6.0",
         reward, risk, rr_ratio, MathAbs(Cur_Speed)));
   }
   else
   {
      TT2_Log(tick, StringFormat(
         "    TT2 ACCEPTED: Reward=%.2f Risk=%.2f R:R=%.2f",
         reward, risk, rr_ratio));
   }
   
   
   Pos_Structural_Target = TT2_Target100;
   Pos_Structural_Stop   = TT2_StopPrice;
   
// ============================
// [PATCH] TT2 Edge Filters (pre-autocorte)
// Basado en tu análisis: winners tienden a Speed alineada (SpeedDir>0) y PreCohDelta>0
// ============================
if(!Inp_SimpleMode && Inp_TT2_EdgeFilters_Enable)
{
   double speedDir = Cur_Speed * (double)TT2_PrevDir;
   bool okSpeedDir = (speedDir >= Inp_TT2_MinSpeedDir);
   bool okPreCoh   = (TT_PreCohDelta >= Inp_TT2_MinPreCohDelta);
   bool okOp       = (Cur_OperatorPresence <= Inp_TT2_MaxOpPresence);
   if(!(okSpeedDir && okPreCoh && okOp))
   {
      if(Inp_TT2_EdgeFilters_Log)
      {
         string msg = StringFormat("TT2 EDGE REJECT: SpeedDir=%.2f(min %.2f) PreCohDelta=%.2f(min %.2f) Op=%.1f(max %.1f)",
                                   speedDir, Inp_TT2_MinSpeedDir, TT_PreCohDelta, Inp_TT2_MinPreCohDelta, Cur_OperatorPresence, Inp_TT2_MaxOpPresence);
         Print(msg);
         if(H_Events!=INVALID_HANDLE)
         {
            FileWrite(H_Events, tick.time_msc, "INFO", tick.last, Cur_Intensity, Cur_Speed,
                      msg,
                      0, Cur_Efficiency, Cur_Accel, Cur_AccelScore, Cur_Coherence, Cur_VolumeSurge, Cur_MomentumQuality,
                      Cur_FatigueScore, Cur_ExitPressure, Cur_OperatorPresence);
            FileFlush(H_Events);
         }
      }
      // registrar rechazo para cooldown si aplica
      TT2_RegisterRejection(tick, "EDGE_FILTER");
      return;
   }
}



// [BH_PC] TT2 GATE (3 vars) => SpeedDir + PreCohDelta + OpPresence
if(Inp_PC_Enable && PC_TT2_Loaded)
{
   double prior = Inp_PC_Prior;
   double speedDir = Cur_Speed * (double)TT2_PrevDir;
   double preCoh = TT_PreCohDelta;
   double op = Cur_OperatorPresence;
   double post = PC_Posterior_TT2(prior, speedDir, preCoh, op); __df_pc_post=post;
   double gain = post - prior;
   if(Inp_PC_Log)
      Print(StringFormat("TT2 PC: prior=%.2f post=%.2f gain=%.2f | speedDir=%.2f preCoh=%.1f op=%.1f", prior, post, gain, speedDir, preCoh, op));
   if(!(post >= Inp_PC_MinPosterior && gain >= Inp_PC_MinGain))
   {
      if(Inp_TT2_Log) Print(StringFormat("TT2 PC REJECT: post=%.2f(min %.2f) gain=%.2f(min %.2f)", post, Inp_PC_MinPosterior, gain, Inp_PC_MinGain));
      TT2_RegisterRejection(tick, "PC_REJECT");
      return;
   }
}

// [DECISION_FINAL] actualizar gates finales TT2 y asociar contexto de trade
{
   int gate_fire = (int)fire_ok;
   int gate_rr = (int)(speed_override || (min_profit_ok && rr_ok && min_risk_ok));
   int gate_pc = 1;
   if(Inp_PC_Enable && PC_TT2_Loaded) gate_pc = (int)(__df_pc_post >= Inp_PC_MinPosterior && __df_pc_gain >= Inp_PC_MinGain);
   DF_UpdateTT2Gates(DF_TT2_CurrentKey, gate_fire, gate_rr, gate_pc, (int)trend_ok, reward, risk, rr_ratio, __df_pc_prior, __df_pc_post, __df_pc_gain);
   DF_OpenContextKey = DF_TT2_CurrentKey;
   DF_OpenContextType = "TT2";
}


// ============================
// [PATCH] 2026-02-04: TT2 MaxAbsSpeedAtEntry gate (Einstein v22)
// TT2_MAXABS_SPEED_GATE_EINSTEIN_V22
// ============================
if(Inp_TT2_MaxAbsSpeedAtEntry > 0.0)
{
   if(MathAbs(Cur_Speed) > Inp_TT2_MaxAbsSpeedAtEntry)
   {
      if(Inp_TT2_Log)
         Print(StringFormat("[TT2] BLOCK: MaxAbsSpeedAtEntry |spd|=%.2f > %.2f", MathAbs(Cur_Speed), Inp_TT2_MaxAbsSpeedAtEntry));
      // Decision_Final trace (if enabled)
      if(Inp_DecisionFinal_Enable && DF_TT2_CurrentKey != "")
         DF_MarkBlock(DF_TT2_CurrentKey, "TT2_MAX_ABS_SPEED");
      return;
   }
}

OpenPosition(dir, tick, "TT2");

  

}









void TT2_CalculateFOT256()
{
   if(!Inp_Enable_ProbBoost256) return;
   
   
   
   if(!TT2_IsSessionStart()) return;
   
   
   
   
   double prevBarRange = MathAbs(TT2_PrevH - TT2_PrevL);
   double fib256_expansion = prevBarRange * Inp_FibMultiplier;  
   
   datetime curBarTime = TickBarTime;
   double curBarOpen = TickBarOpen;
   
   if(TT2_PrevDir == 1) {  
      
      FOT256_Level = curBarOpen + fib256_expansion;
      FOT256_Dir = 1;  
   }
   else if(TT2_PrevDir == -1) {  
      
      FOT256_Level = curBarOpen - fib256_expansion;
      FOT256_Dir = -1;  
   }
   
   if(TT2_PrevDir != 0) {
      FOT256_Active = true;
      FOT256_BrakeDetected = false;
      FOT256_PeakSpeed = 0.0;
      FOT256_MicroTicks = 0;
      FOT256_PrevOpPresence = Cur_OperatorPresence;
      FOT256_BarStartTime = curBarTime;
      
      string dirStr = (FOT256_Dir > 0 ? "BUY" : "SELL");
      Print(">>> FOT256_ARMED | Level=", FOT256_Level, " | TT_Dir=", dirStr, 
            " | PrevRange=", prevBarRange, " | Expansion=", fib256_expansion);
   }
}




void FOT256_DetectBrake(const MqlTick &tick)
{
   if(!FOT256_Active || FOT256_BrakeDetected) return;
   
   double midPrice = (tick.ask + tick.bid) / 2.0;
   
   
   bool hit256 = false;
   if(FOT256_Dir == 1 && tick.bid >= FOT256_Level) hit256 = true;      
   if(FOT256_Dir == -1 && tick.ask <= FOT256_Level) hit256 = true;     
   
   if(hit256 && FOT256_PeakSpeed == 0.0) {
      
      FOT256_PeakSpeed = MathAbs(Cur_Speed);
      Print(">>> FOT256_HIT | Level=", FOT256_Level, " | PeakSpeed=", FOT256_PeakSpeed);
   }
   
   
   if(FOT256_PeakSpeed > 0) {
      
      double speedDrop = 0.0;
      if(FOT256_PeakSpeed > 0) {
         speedDrop = (FOT256_PeakSpeed - MathAbs(Cur_Speed)) / FOT256_PeakSpeed;
      }
      
      
      bool contrarySpeed = false;
      if(FOT256_Dir == 1 && Cur_Speed < 0) contrarySpeed = true;  
      if(FOT256_Dir == -1 && Cur_Speed > 0) contrarySpeed = true;  
      
      if(contrarySpeed) FOT256_MicroTicks++;
      else FOT256_MicroTicks = MathMax(0, FOT256_MicroTicks - 1);  
      
      
      double opPresenceIncrease = Cur_OperatorPresence - FOT256_PrevOpPresence;
      FOT256_PrevOpPresence = Cur_OperatorPresence;
      
      
      bool highCoherence = (Cur_Coherence >= 40.0);
      
      
      datetime curBarTime = iTime(_Symbol, PERIOD_M1, 0);
      int secIntoBar = (int)(TimeCurrent() - curBarTime);
      bool lateInBar = (secIntoBar >= 45);  
      
      
      bool brakeDetected = false;
      
      
      
      if(speedDrop >= 0.50 && FOT256_MicroTicks >= 3 && highCoherence && secIntoBar >= 50) {
         brakeDetected = true;
         Print(">>> FOT256_BRAKE_A | SpeedDrop=", speedDrop*100, "% | MicroTicks=", FOT256_MicroTicks);
      }
      
      
      
      
      if(opPresenceIncrease >= 10.0 && secIntoBar >= 50 && FOT256_MicroTicks >= 2) {
         brakeDetected = true;
         Print(">>> FOT256_BRAKE_B | OpIncrease=", opPresenceIncrease, " | SecIntoBar=", secIntoBar);
      }
      
      
      if(speedDrop >= 0.80 && FOT256_MicroTicks >= 1 && secIntoBar >= 50) {
         brakeDetected = true;
         Print(">>> FOT256_BRAKE_C | SpeedDrop=", speedDrop*100, "%");
      }
      
      
      
      if(secIntoBar >= 50 && secIntoBar <= 55)
      {
         bool holdingLevel = false;
         if(FOT256_Dir == 1 && tick.bid >= FOT256_Level) holdingLevel = true;
         if(FOT256_Dir == -1 && tick.ask <= FOT256_Level) holdingLevel = true;
         
         if(holdingLevel) {
            brakeDetected = true;
            Print(">>> FOT256_BRAKE_D | TimeHold 50-55s | Price Holding above 256% Level");
         }
      }
      
      if(brakeDetected) {
         FOT256_BrakeDetected = true;
         FOT256_ArmFOTContra(tick);
      }
   }
}




void FOT256_ArmFOTContra(const MqlTick &tick)
{
   if(FOT_Armed) return;  
   
   
   int fotDir = (FOT256_Dir == 1) ? -1 : 1;  
   
   
   double midPrice = (tick.ask + tick.bid) / 2.0;
   double evidence = MathAbs(midPrice - FOT256_Level);
   
   
   
   
   
   
   
   
   
   
   FOT_Armed = true;
   FOT_Dir = fotDir;
   FOT_ArmBarTime = iTime(_Symbol, PERIOD_M1, 0);
   FOT_Bars = 0;
   FOT_AnchorPrice = FOT256_Level;  
   
   string dirStr = (fotDir > 0 ? "BUY" : "SELL");
   Print(">>> FOT256_ARMED_CONTRA | Dir=", dirStr, " | Evidence=", evidence, 
         " | Level=", FOT256_Level, " | Brake Price=", midPrice);
   
   
   string logMsg = StringFormat("FOT256 ARMED (CONTRA) | dir=%s | evidence=%.2f | level=%.2f | brake=%.2f",
                                dirStr, evidence, FOT256_Level, midPrice);
   if(Inp_TT2_Log && H_Events != INVALID_HANDLE) 
   {
       double mid = 0.5*(tick.bid + tick.ask);
       FileWrite(H_Events, tick.time_msc, "INFO", mid, Cur_Intensity, Cur_Speed, logMsg, 0,
                 Cur_Efficiency, Cur_Accel, Cur_AccelScore, Cur_Coherence, Cur_VolumeSurge, Cur_MomentumQuality,
                 Cur_FatigueScore, Cur_ExitPressure, Cur_OperatorPresence);
       FileFlush(H_Events);
   }
   
   
   

   
   
   if(Inp_FOT_Enable && Inp_FOT_ExecMode == 2 && Inp_AutoTrade_ON && !Pos_Active)
   {
      int ordType = (fotDir > 0 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL);
      MqlTick tick2 = tick; 
      if(Inp_SimpleMode && Cur_OperatorPresence > Inp_Simple_OpGoneMax) { /* operador no se ha ido */ } else
Print(StringFormat(">>> FOT256 DIRECT ENTRY | %s | lvl=%.2f mid=%.2f", (ordType==ORDER_TYPE_BUY?"BUY":"SELL"), FOT256_Level, midPrice));
      OpenPosition(ordType, tick2, "FOT");
   }
FOT256_Active = false;
}




bool TT2_IsSessionStart()
{
   datetime now_dt = TimeCurrent();
   MqlDateTime dt;
   TimeToStruct(now_dt, dt);
   
   bool isStart = (dt.hour == Inp_StartHour_Broker && 
                   dt.min == Inp_StartMin_Broker && 
                   dt.sec <= 60);
   return isStart;
}

void TT2_GetRelaxedThresholds(double &eff_threshold, double &speed_threshold)
{
   eff_threshold = Inp_Fire_MinEff;
   speed_threshold = Inp_Fire_MinSpeed;
   
   if(TT2_IsSessionStart()) {
      eff_threshold *= 0.85;    
      speed_threshold *= 0.80;   
      
      Print(">>> TT2_AUTOCORTE_RELAX | Eff_min=", eff_threshold, " Spd_min=", speed_threshold);
   }
   
   
   
   
   if(!TT2_IsSessionStart()) { 
      if(Cur_TickRate >= 120.0) { 
         
         eff_threshold = MathMin(eff_threshold, 0.12);
         speed_threshold = MathMin(speed_threshold, 1.9);
         
         
      }
   }
}




bool TT2_CheckMinRisk(double rewardPts, double riskPts, double rrRatio)
{
   bool minProfit_ok = (rewardPts >= Inp_TT_MinRewardPts);
   
   
   bool minRisk_ok = true;
   if(rrRatio < 5.0) {
      if(riskPts < Inp_TT_MinRewardPts) { 
         
         
         
         
         
         
         minRisk_ok = false; 
      }
   }
   
   if(!minRisk_ok && rrRatio >= 5.0) {
       Print(">>> TT2_RISK_CHECK | MinRisk EXEMPTED due to high R:R=", rrRatio);
       return true; 
   }
   
      string extra = (rrRatio >= 5.0 ? " (R:R>=5 EXEMPT MinRisk)" : "");
   string msg = StringFormat(">>> TT2_RISK_CHECK | Reward=%.2f Risk=%.2f R:R=%.2f | MinProfit=%d MinRisk=%d%s",
                             rewardPts, riskPts, rrRatio, minProfit_ok, minRisk_ok, extra);
Print(msg);
   
   return (minProfit_ok && minRisk_ok);
}




bool TT2_CheckRejectionCooldown(const MqlTick &tick)
{
   if(TT2_LastRejectTime == 0) return true;  
   
   double timeSinceReject = (double)(TimeCurrent() - TT2_LastRejectTime);
   double midPrice = (tick.ask + tick.bid) / 2.0;
   double priceMove = MathAbs(midPrice - TT2_LastRejectPrice);
   
   
   if(timeSinceReject < 30 && priceMove > 10.0) {
      string msg = StringFormat(">>> TT2_BLOCKED | Post-reject cooldown | TimeSince=%.0fs | PriceMove=%.2f pts | LOW PROBABILITY", 
                                timeSinceReject, priceMove);
      
      static int lastPrint = 0;

   
   double eff_dyn   = Inp_Fire_MinEff;   
   double spd_dyn   = Inp_Fire_MinSpeed; 
   
   
   if(Cur_Efficiency >= 0.25) spd_dyn = MathMax(1.5, spd_dyn * 0.70);
      return false;
   }
   
   
   if(timeSinceReject > 120) {
      Print(">>> TT2_COOLDOWN_RESET | After 2 minutes");
      TT2_LastRejectTime = 0;
      TT2_LastRejectPrice = 0.0;
   }
   
   return true;
}

void TT2_RegisterRejection(const MqlTick &tick, string reason)
{
   TT2_LastRejectTime = TimeCurrent();
   TT2_LastRejectPrice = (tick.ask + tick.bid) / 2.0;
   
   Print(">>> TT2_REJECT_COOLDOWN_START | Reason=", reason, " | Price=", TT2_LastRejectPrice);
}
