unit VDbCpuProf;

{ v3.30 SPRINT B/5: gecici commit CPU profili.
  Yalnizca -dCPUPROF ile derlenen araclar kullanir; normal surum bu birimi
  hicbir zaman kullanmaz. Amacli: cpubench'in 152 us/commit'ini bilesenlere
  bolmek (fsync CPU'su dâhil, GetProcessTimes). }

{$mode delphi}{$H+}

interface

{$IFDEF CPUPROF}
function CpuProfNow: Int64;
var
  CP: array[0..31] of Int64;
  CPN: Int64 = 0;

procedure CpuProfDump;
{$ENDIF}

implementation

{$IFDEF CPUPROF}
uses
  Windows, SysUtils;

function CpuProfNow: Int64;
var
  c, f: Int64;
begin
  QueryPerformanceCounter(c);
  QueryPerformanceFrequency(f);
  Result := (c div f) * 1000000 + ((c mod f) * 1000000) div f;
end;

procedure CpuProfDump;
var
  i: Integer;
const
  NM: array[0..32] of string = ('hazirlik+kilit+uygulama', 'wal', 'gunluk',
    'checkpoint', 'fsync', 'birakis', 'motor:frame', 'motor:wal',
    'motor:end', 'motor:atla',
    'cm:hold', 'cm:engcs', 'cm:datawrite', 'cm:pre-apply', 'cm:apply',
    'cm:post-apply', 'cm:release', 'bb:toplam', 'cm:toplam', 'cm:diger',
    'adw:unlock', 'adw:lockex', 'adw:identity', 'adw:refresh', 'adw:cs',
    'bb:hold', 'bb:refreshforeign', 'bb:engcs', 'bb:set', 'bb:gen',
    'd29', 'd30', 'd31');
begin
  WriteLn('--- CPUPROF (us/commit, N=', CPN, ') ---');
  if CPN = 0 then Exit;
  for i := 0 to 32 do
    if (i <= High(CP)) and (CP[i] <> 0) then
      WriteLn(Format('%-26s: %8.2f', [NM[i], CP[i] / CPN]));
end;
{$ENDIF}

end.