[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
$project = Join-Path $PSScriptRoot 'KRDesk/KRDesk.csproj'
$output = Join-Path $root 'dist'
$stage = Join-Path $PSScriptRoot ('.build/publish-' + [Guid]::NewGuid().ToString('N'))
$package = Join-Path $output 'krdesk-windows-x64.zip'
New-Item -ItemType Directory -Force -Path $output, $stage | Out-Null

try {
    dotnet publish $project -c Release -r win-x64 --self-contained true -p:RestoreLockedMode=true -o $stage
    if ($LASTEXITCODE -ne 0) { throw "dotnet publish exited with $LASTEXITCODE." }
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'README.md') -Destination $stage
    $zip = Join-Path $PSScriptRoot ('.build/krdesk-windows-' + [Guid]::NewGuid().ToString('N') + '.zip')
    try {
        [System.IO.Compression.ZipFile]::CreateFromDirectory($stage, $zip, [System.IO.Compression.CompressionLevel]::Optimal, $false)
        [System.IO.File]::Move($zip, $package, $true)
    } finally {
        if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip }
    }
    Write-Output $package
} finally {
    $base = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '.build')).ProviderPath.TrimEnd('\') + '\'
    $resolved = (Resolve-Path -LiteralPath $stage).ProviderPath
    if ($resolved.StartsWith($base, [StringComparison]::OrdinalIgnoreCase)) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
