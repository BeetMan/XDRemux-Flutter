#requires -Version 7.3
# Build an unsigned x64 MSIX from the Flutter Release directory.
[CmdletBinding(DefaultParameterSetName='Preview')]
param(
    [Parameter(Mandatory)][version]$Version,
    [Parameter(Mandatory, ParameterSetName='Store')][string]$IdentityName,
    [Parameter(Mandatory, ParameterSetName='Store')][string]$Publisher,
    [Parameter(Mandatory, ParameterSetName='Store')][string]$PublisherDisplayName,
    [Parameter(Mandatory, ParameterSetName='Store')][string]$DisplayName
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot/../..").Path
$flutter = "$root/apps/flutter"
$bundle = "$flutter/build/windows/x64/runner/Release"
$info = (Get-Item "$bundle/xdremux.exe").VersionInfo
if ($Version.Major -eq 0 -or $Version.ToString() -ne "$($info.FileMajorPart).$($info.FileMinorPart).$($info.FileBuildPart)") {
    throw "Expected a three-part Store version matching xdremux.exe ($($info.FileVersion)), got $Version"
}
$kits = Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Windows Kits/10/bin'
$sdk = Get-ChildItem "$kits/10.*/x64/makeappx.exe" |
    Sort-Object { [version]$_.Directory.Parent.Name } -Descending | Select-Object -First 1
if (!$sdk) { throw 'Windows SDK MakeAppx.exe not found' }

[xml]$manifest = Get-Content -LiteralPath "$flutter/windows/store/AppxManifest.xml" -Raw
$package = $manifest.Package
$package.Identity.SetAttribute('Version', "$Version.0")
if ($PSCmdlet.ParameterSetName -eq 'Store') {
    $package.Identity.SetAttribute('Name', $IdentityName)
    $package.Identity.SetAttribute('Publisher', $Publisher)
    $package.Properties.PublisherDisplayName = $PublisherDisplayName
    $package.Properties.DisplayName = $DisplayName
    $package.Applications.Application.VisualElements.SetAttribute('DisplayName', $DisplayName)
}

$dest = [IO.Directory]::CreateDirectory("$root/dist/microsoft-store").FullName
$stage = [IO.Directory]::CreateTempSubdirectory('XDRemux-').FullName
try {
    $manifest.Save("$stage/AppxManifest.xml")
    Copy-Item "$bundle/*.dll", "$bundle/xdremux.exe", "$bundle/data" -Destination $stage -Recurse
    Copy-Item "$root/LICENSE" "$stage/LICENSE.txt"
    Copy-Item "$root/LICENSING.md" $stage
    foreach ($file in 'xdremux_core.dll','xdremux_transfer.dll','flutter_windows.dll','data/app.so','data/icudtl.dat','data/flutter_assets','data/licenses/LocalSend-Apache-2.0.txt') {
        if (!(Test-Path "$stage/$file")) { throw "Missing Release component: $file" }
    }

    Add-Type -AssemblyName System.Drawing
    $assets = [IO.Directory]::CreateDirectory("$stage/Assets").FullName
    $icon = [Drawing.Image]::FromFile("$flutter/macos/Runner/Assets.xcassets/AppIcon.appiconset/icon_512x512@2x.png")
    try {
        $logos = @{ 'StoreLogo'=50; 'Square44x44Logo'=44; 'Square150x150Logo'=150; 'Store-300'=300 }
        foreach ($name in $logos.Keys) {
            $size = $logos[$name]
            $bitmap = [Drawing.Bitmap]::new($size, $size)
            $graphics = [Drawing.Graphics]::FromImage($bitmap)
            try {
                $graphics.InterpolationMode = 'HighQualityBicubic'
                $graphics.PixelOffsetMode = 'HighQuality'
                $graphics.DrawImage($icon, 0, 0, $size, $size)
                $dir = if ($name -eq 'Store-300') { $dest } else { $assets }
                $bitmap.Save("$dir/$name.png", [Drawing.Imaging.ImageFormat]::Png)
            } finally {
                $graphics.Dispose()
                $bitmap.Dispose()
            }
        }
    } finally { $icon.Dispose() }

    $suffix = $PSCmdlet.ParameterSetName.ToLowerInvariant()
    $out = "$dest/XDRemux-Windows-$Version-x64-$suffix.msix"
    & $sdk.FullName pack /d $stage /p $out /o
    if ($LASTEXITCODE) { throw 'MakeAppx pack failed' }
    Get-Item $out
} finally {
    Remove-Item -LiteralPath $stage -Recurse -Force
}
