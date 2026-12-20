$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$bin = Join-Path $root 'bin'
New-Item -ItemType Directory -Force -Path $bin | Out-Null

# 1) copy the web assets into src/ so @embedFile can pick them up
$src = Join-Path $root 'src'
Copy-Item (Join-Path $root 'web\report.html') (Join-Path $src 'report.html') -Force
Copy-Item (Join-Path $root 'web\index.html') (Join-Path $src 'index.html') -Force
Copy-Item (Join-Path $root 'web\compare.html') (Join-Path $src 'compare.html') -Force
Copy-Item (Join-Path $root 'web\games.html') (Join-Path $src 'games.html') -Force
Copy-Item (Join-Path $root 'web\library.html') (Join-Path $src 'library.html') -Force

# 2) locate Zig (0.14.x)
$zig = $env:ZIG
if (-not $zig) {
  $cmd = Get-Command zig -ErrorAction SilentlyContinue
  if ($cmd) { $zig = $cmd.Source }
}
if (-not $zig -or -not (Test-Path $zig)) {
  throw 'Zig 0.14.1 not found. Put zig on PATH or set ZIG=C:\path\to\zig.exe'
}

# 3) build the single statically-linked binary
$outTmp = Join-Path $bin 'pols.build.exe'
$outFinal = Join-Path $bin 'pols.exe'
Push-Location $root
try {
  & $zig build-exe (Join-Path $src 'main.zig') -O ReleaseSmall -fstrip "-femit-bin=$outTmp" -lwinhttp -lwinmm -luser32 -lpowrprof -lshell32 -ladvapi32
  if ($LASTEXITCODE -ne 0) { throw 'zig build failed' }
} finally {
  Pop-Location
  Remove-Item (Join-Path $bin 'pols.build.exe.obj') -ErrorAction SilentlyContinue
}

try {
  Move-Item -Force $outTmp $outFinal -ErrorAction Stop
  Write-Host "built: $outFinal"
} catch {
  # bin\pols.exe is locked (pols is still running). Keep the fresh build next to
  # it so it can be used right away or swapped in after stopping the process.
  $fallback = Join-Path $bin 'pols.new.exe'
  Move-Item -Force $outTmp $fallback
  Write-Warning ('bin\pols.exe is in use (is pols still running?). New build written to ' + $fallback + '. Stop the process and either rename it to pols.exe or re-run build.ps1.')
}

Get-ChildItem $bin -Filter 'pols*.exe' | Select-Object Name, @{n='KB';e={[math]::Round($_.Length/1KB,1)}} | Format-Table -AutoSize
