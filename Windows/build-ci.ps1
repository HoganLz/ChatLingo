$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    swift build -c release --product ChatLingoSharedCommand
    if ($LASTEXITCODE -ne 0) { throw '共享翻译核心构建失败。' }
    swift run --package-path SharedTests -c release ChatLingoSharedTests
    if ($LASTEXITCODE -ne 0) { throw '共享翻译模块检查失败。' }
    $swiftBin = (swift build -c release --show-bin-path | Select-Object -Last 1).Trim()
    if ($LASTEXITCODE -ne 0) { throw '无法确定 Swift 输出目录。' }
    $output = Join-Path $root 'dist\windows'
    dotnet publish (Join-Path $PSScriptRoot 'ChatLingo\ChatLingo.csproj') -c Release -r win-x64 --self-contained true -o $output
    if ($LASTEXITCODE -ne 0) { throw 'Windows 客户端构建失败。' }
    Copy-Item (Join-Path $swiftBin 'ChatLingoSharedCommand.exe') $output -Force
    Copy-Item (Join-Path $root 'scripts\argos_bridge.py') $output -Force

    # 将 Swift 运行时与客户端一起交付；隔离运行时路径后再次执行模拟翻译。
    $targetInfo = swiftc -print-target-info | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw '无法确定 Swift 运行时目录。' }
    $swiftCommandDir = Split-Path (Get-Command swift).Source -Parent
    $runtimeDirs = @($targetInfo.paths.runtimeLibraryPaths) + @($swiftCommandDir)
    foreach ($dir in $runtimeDirs | Select-Object -Unique) {
        if (Test-Path $dir) {
            Get-ChildItem -Path $dir -Filter '*.dll' -File | Copy-Item -Destination $output -Force
        }
    }
    $python = (Get-Command python).Source
    $originalPath = $env:PATH
    try {
        $env:PATH = "$env:SystemRoot\System32;$env:SystemRoot"
        & $python SharedTests/provider_integration.py (Join-Path $output 'ChatLingoSharedCommand.exe')
        if ($LASTEXITCODE -ne 0) { throw '共享命令集成检查失败。' }
    } finally { $env:PATH = $originalPath }

    $artifacts = Join-Path $root 'dist\windows-artifacts'
    New-Item -ItemType Directory -Force -Path $artifacts | Out-Null
    Compress-Archive -Path (Join-Path $output '*') -DestinationPath (Join-Path $artifacts 'ChatLingo-Windows-x64.zip') -Force
    $compiler = Get-Command ISCC.exe -ErrorAction SilentlyContinue
    if (-not $compiler) { throw '构建环境缺少 Inno Setup 编译器。' }
    & $compiler.Source (Join-Path $PSScriptRoot 'installer.iss')
    if ($LASTEXITCODE -ne 0) { throw '安装包构建失败。' }
} finally {
    Pop-Location
}
