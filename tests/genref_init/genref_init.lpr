program genref_init;
{ R-45 KALICI REGRESYON KAPISI - `.gen` paylasim defterinin kilidi
  KULLANIM ANINDA (tembel) kuruluyordu.

  OLCULEN GERCEK KUSUR: `GenRefEnsure` sunu yapiyordu:
      if not GGenRefInit then
      begin
        InitCriticalSection(GGenRefCs);
        GGenRefInit := True;
      end;
  Iki thread ayni anda ilk kez `GenRefAdd` cagirirsa ikisi de bayragi
  False gorup `InitCriticalSection`i IKI KEZ cagirabilir. Ikinci init
  kritik bolgenin ic durumunu sifirlar; `.gen` sayaci ve anahtar defteri
  yarisli guncellenir (acik oturum sayaci yanlis okunur -> `.gen` erken
  silinir ya da hic silinmez; "kimlik degisti" yolu tetiklenip yazimlar
  sessizce kaybolabilir).

  DUZELTME (R-45): kilit unit `initialization` bolumunde, tek thread'de ve
  herhangi bir depo acilmadan once kurulur; `finalization`da birakilir.
  Boylece tembel kurulum yarisi tanim geregi olusamaz.

  Bu kapi yarisi TAKLIT ETMEZ (yaris deterministik degildir); yarisi
  MUMKUN KILAN durumu olcer: program basinda, hicbir depo acilmadan kilit
  kurulu mu? Eski kodda False, duzeltmede True.

  NOT: `VdbDebugGenRefReady` yalniz teshis icindir; urun davranisini
  degistirmez. Kirmizi kanit, eski kaynaga YALNIZ bu erisimci eklenerek
  alindi (aksi halde eski kaynak testi derlemezdi). }

{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, VDbPageStore;

var
  GPass, GFail: Integer;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string = '');
begin
  if AOk then
  begin
    Inc(GPass);
    WriteLn('PASS ', AName, ' ', ADetail);
  end
  else
  begin
    Inc(GFail);
    WriteLn('FAIL ', AName, ' ', ADetail);
  end;
  Flush(Output);
end;

begin
  GPass := 0;
  GFail := 0;
  WriteLn('--- R-45: .gen paylasim defteri kilidi unit acilisinda kurulur ---');
  { Depo ACILMADAN sorulur: tembel kurulum bu noktada henuz calismamis olur. }
  Chk('R451 kilit unit acilisinda kuruldu (tembel kurulum yok)',
    VdbDebugGenRefReady, 'ready=' + BoolToStr(VdbDebugGenRefReady, True));
  { Ikinci okuma degismemeli: kurulum tek yerde. }
  Chk('R452 durum kalici (ikinci sorgu da True)',
    VdbDebugGenRefReady, 'ready=' + BoolToStr(VdbDebugGenRefReady, True));
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
