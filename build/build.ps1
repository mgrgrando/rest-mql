<#
  build.ps1 - Compila restmql como DLL nativa com unmanaged exports SEM Visual Studio.

  Fluxo:  csc (compila C#) -> ildasm (desmonta p/ IL) -> injeta .vtentry/.export
          em cada funcao marcada com [DllExport] -> ilasm (remonta DLL nativa).

  Os nomes exportados sao lidos automaticamente dos atributos [DllExport("...")]
  no codigo-fonte original; os atributos sao removidos antes de compilar porque
  os exports sao injetados diretamente no IL.

  Uso:  powershell -ExecutionPolicy Bypass -File build.ps1 [-Platform x64|x86]
#>
[CmdletBinding()]
param([ValidateSet('x64','x86')][string]$Platform = 'x64')
$ErrorActionPreference = 'Stop'

$root    = Split-Path -Parent $MyInvocation.MyCommand.Path   # ...\rest-mql\build
$repo    = Split-Path -Parent $root                           # ...\rest-mql
$srcOrig = Join-Path $repo 'net-dll\restmql\restmql'
$coreclr = Join-Path $repo 'net-dll\restmql\packages\DllExport.1.6.2\tools\coreclr'
$fw      = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319'
$csc     = Join-Path $fw 'csc.exe'
$ildasm  = Join-Path $coreclr 'ildasm.exe'
$ilasm   = Join-Path $fw 'ilasm.exe'        # ilasm do .NET Framework: gera o stub mscoree

$work = Join-Path $root 'obj'
$src  = Join-Path $work 'src'
$null = New-Item -ItemType Directory -Force -Path $src
Get-ChildItem $src -Filter *.cs -ErrorAction SilentlyContinue | Remove-Item -Force

# 1) Copiar fontes removendo [DllExport(...)] e coletando os nomes a exportar
$exportNames = New-Object System.Collections.Generic.List[string]
foreach ($name in @('RestMQL.cs','RestMQLTest.cs')) {
  $f = Join-Path $srcOrig $name
  foreach ($m in [regex]::Matches((Get-Content $f -Raw), 'DllExport\("([^"]+)"')) {
    [void]$exportNames.Add($m.Groups[1].Value)
  }
  $clean = (Get-Content $f) | Where-Object { $_ -notmatch '\[DllExport\(' }
  Set-Content -Path (Join-Path $src $name) -Value $clean -Encoding UTF8
}
Write-Host "Exports a injetar: $($exportNames -join ', ')"

# 2) Compilar -> DLL gerenciada
$managed = Join-Path $work 'restmql.dll'
$refs = @('System.dll','System.Core.dll','System.Net.Http.dll') | ForEach-Object { "/reference:$fw\$_" }
$cscArgs = @('/nologo','/target:library',"/platform:$Platform","/out:$managed") + $refs +
           (Get-ChildItem $src -Filter *.cs | ForEach-Object { $_.FullName })
& $csc @cscArgs
if ($LASTEXITCODE -ne 0) { throw "csc falhou ($LASTEXITCODE)" }

# 3) Desmontar -> IL
$il = Join-Path $work 'restmql.il'
& $ildasm "$managed" "/out=$il" | Out-Null
if (-not (Test-Path $il)) { throw 'ildasm nao gerou o IL' }

# 4) Injetar exports + remover ILONLY do corflags
$targets = @{}; foreach ($n in $exportNames) { $targets[$n] = $true }
$rxDecl   = '^\s+([A-Za-z_]\w*)\s*\('              # nome em linha propria da assinatura
$rxInline = '(?<![\w:])([A-Za-z_]\w*)\s*\('        # nome na mesma linha do .method
$lines = Get-Content $il
$out = New-Object System.Collections.Generic.List[string]
$ordinal = 0
$i = 0
while ($i -lt $lines.Count) {
  $line = $lines[$i]
  if ($line -match '^\s*\.corflags') { $out.Add('.corflags 0x00000000'); $i++; continue }
  if ($line -match '^\s*\.method\b') {
    $methodName = $null
    foreach ($mm in [regex]::Matches($line, $rxInline)) {
      if ($targets.ContainsKey($mm.Groups[1].Value)) { $methodName = $mm.Groups[1].Value; break }
    }
    $out.Add($line)
    $j = $i + 1
    while ($j -lt $lines.Count -and $lines[$j].Trim() -ne '{') {
      if (-not $methodName -and $lines[$j] -match $rxDecl -and $targets.ContainsKey($Matches[1])) {
        $methodName = $Matches[1]
      }
      $out.Add($lines[$j]); $j++
    }
    if ($j -lt $lines.Count) {
      $out.Add($lines[$j])   # '{'
      if ($methodName) {
        $ordinal++
        $out.Add("    .vtentry 1 : $ordinal")
        $out.Add("    .export [$ordinal] as $methodName")
      }
      $i = $j + 1; continue
    }
  }
  $out.Add($line); $i++
}
Set-Content -Path $il -Value $out -Encoding UTF8
Write-Host "Funcoes exportadas: $ordinal"

# 5) Remontar -> DLL nativa
$bin = Join-Path $root 'bin'
$null = New-Item -ItemType Directory -Force -Path $bin
$dll = Join-Path $bin ("restmql_{0}.dll" -f $Platform)
$ilArgs = @("$il", '/DLL', "/OUTPUT=$dll", '/QUIET')
if ($Platform -eq 'x64') { $ilArgs += @('/PE64','/X64') }
& $ilasm @ilArgs
if ($LASTEXITCODE -ne 0) { throw "ilasm falhou ($LASTEXITCODE)" }

Write-Host ""
Write-Host "==> Gerado: $dll" -ForegroundColor Green
$peviewer = Join-Path $repo 'net-dll\restmql\packages\DllExport.1.6.2\tools\PeViewer.exe'
if (Test-Path $peviewer) {
  Write-Host "Exports nativos na DLL:"
  & $peviewer -list -pemodule "$dll"
}
