$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    swift build -c release --product ChatLingoSharedCommand
    if ($LASTEXITCODE -ne 0) { throw '共享翻译核心构建失败。' }
    $swiftBin = (swift build -c release --show-bin-path | Select-Object -Last 1).Trim()
    if ($LASTEXITCODE -ne 0) { throw '无法确定共享核心输出目录。' }
    $worker = Join-Path $swiftBin 'ChatLingoSharedCommand.exe'
    if (-not (Test-Path $worker)) { throw "未找到共享翻译核心：$worker" }
    $output = Join-Path $root 'dist\windows'
    dotnet publish (Join-Path $PSScriptRoot 'ChatLingo\ChatLingo.csproj') -c Release -r win-x64 --self-contained false -o $output
    if ($LASTEXITCODE -ne 0) { throw 'Windows 客户端构建失败。' }
    Copy-Item $worker (Join-Path $output 'ChatLingoSharedCommand.exe') -Force
    Copy-Item (Join-Path $root 'scripts\argos_bridge.py') (Join-Path $output 'argos_bridge.py') -Force
    Write-Host "输出目录：$output"
} finally {
    Pop-Location
}
