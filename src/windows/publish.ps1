[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$project = Join-Path $PSScriptRoot 'KRDesk/KRDesk.csproj'
$output = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../dist'))
$buildId = [Guid]::NewGuid().ToString('N')
$stage = Join-Path $PSScriptRoot ".build/publish-$buildId"
$zip = Join-Path $output ".krdesk-windows-$buildId.zip"
$package = Join-Path $output 'krdesk-windows-x64.zip'

try {
    New-Item -ItemType Directory -Force -Path $output, $stage | Out-Null
    dotnet publish $project -c Release -r win-x64 --self-contained true -p:EnableWindowsTargeting=true -p:RestoreLockedMode=true -o $stage
    if ($LASTEXITCODE -ne 0) { throw "dotnet publish exited with $LASTEXITCODE." }
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'README.md') -Destination $stage
    [System.IO.Compression.ZipFile]::CreateFromDirectory($stage, $zip, [System.IO.Compression.CompressionLevel]::Optimal, $false)
    [System.IO.File]::Move($zip, $package, $true)
    Write-Output $package
} finally {
    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip }
    if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
}
