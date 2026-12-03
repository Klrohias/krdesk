$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../..')).Path
$dist = Join-Path $repo 'dist'
$archive = Join-Path $dist 'krdesk-windows-rust-x64.zip'
$targetDir = Join-Path $PSScriptRoot 'target'
$exe = Join-Path $targetDir 'release/krdesk.exe'

Push-Location -LiteralPath $PSScriptRoot
try {
    $hostLine = rustc -vV | Where-Object { $_ -eq 'host: x86_64-pc-windows-msvc' }
    if (-not $hostLine) { throw 'This package requires the x86_64-pc-windows-msvc Rust toolchain.' }
    cargo build --release --locked --target-dir $targetDir
    if ($LASTEXITCODE -ne 0) { throw "Cargo build exited with code $LASTEXITCODE." }
    New-Item -ItemType Directory -Path $dist -Force | Out-Null
    Compress-Archive -LiteralPath $exe -DestinationPath $archive -Force
    Write-Output $archive
} finally {
    Pop-Location
}
