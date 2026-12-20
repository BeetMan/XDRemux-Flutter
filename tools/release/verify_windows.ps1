# Read the final Windows Runner PE architecture/version resource and the Inno
# Setup installer's product version before either file is uploaded.
param(
    [Parameter(Mandatory = $true)][string]$RunnerExe,
    [Parameter(Mandatory = $true)][string]$SetupExe,
    [Parameter(Mandatory = $true)][string]$ExpectedVersion,
    [Parameter(Mandatory = $true)][string]$ExpectedBuildNumber,
    [Parameter(Mandatory = $true)][string]$ExpectedInstallerName
)

$ErrorActionPreference = 'Stop'

function Get-PEMachine([string]$Path) {
    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $reader = [System.IO.BinaryReader]::new($stream)
        if ($reader.ReadUInt16() -ne 0x5A4D) {
            throw "$Path is not a PE file (missing MZ header)"
        }
        $stream.Position = 0x3C
        $peOffset = $reader.ReadInt32()
        $stream.Position = $peOffset
        if ($reader.ReadUInt32() -ne 0x00004550) {
            throw "$Path is not a PE file (missing PE signature)"
        }
        return $reader.ReadUInt16()
    }
    finally {
        $stream.Dispose()
    }
}

function Assert-ThreePartVersion([string]$Label, [int[]]$Parts, [int[]]$Expected) {
    if ($Parts.Count -lt 3) {
        throw "$Label does not contain a three-part version"
    }
    for ($index = 0; $index -lt 3; $index++) {
        if ($Parts[$index] -ne $Expected[$index]) {
            $actual = ($Parts[0..2] -join '.')
            throw "$Label version mismatch: expected $ExpectedVersion, got $actual"
        }
    }
}

if (-not (Test-Path -LiteralPath $RunnerExe -PathType Leaf)) {
    throw "Runner executable not found: $RunnerExe"
}
if (-not (Test-Path -LiteralPath $SetupExe -PathType Leaf)) {
    throw "Installer not found: $SetupExe"
}
if ($ExpectedVersion -notmatch '^(\d+)\.(\d+)\.(\d+)$') {
    throw "Expected version must have three numeric components, got '$ExpectedVersion'"
}
$expectedParts = @([int]$Matches[1], [int]$Matches[2], [int]$Matches[3])
if ($ExpectedBuildNumber -notmatch '^[1-9][0-9]*$') {
    throw "Expected build number must be a positive integer, got '$ExpectedBuildNumber'"
}
$expectedBuild = [int]$ExpectedBuildNumber

$runnerPath = (Resolve-Path -LiteralPath $RunnerExe).Path
$setupPath = (Resolve-Path -LiteralPath $SetupExe).Path
$setupName = Split-Path -Leaf $setupPath
if ($setupName -cne $ExpectedInstallerName) {
    throw "Installer filename mismatch: expected $ExpectedInstallerName, got $setupName"
}

$machine = Get-PEMachine $runnerPath
if ($machine -ne 0x8664) {
    throw ("Runner executable is not x86-64: expected PE machine 0x8664, got 0x{0:X4}" -f $machine)
}

$runnerInfo = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($runnerPath)
$fileParts = @($runnerInfo.FileMajorPart, $runnerInfo.FileMinorPart, $runnerInfo.FileBuildPart)
$productParts = @($runnerInfo.ProductMajorPart, $runnerInfo.ProductMinorPart, $runnerInfo.ProductBuildPart)
Assert-ThreePartVersion 'Runner FileVersion' $fileParts $expectedParts
Assert-ThreePartVersion 'Runner ProductVersion' $productParts $expectedParts
if ($runnerInfo.FilePrivatePart -ne $expectedBuild) {
    throw "Runner FileVersion build mismatch: expected $expectedBuild, got $($runnerInfo.FilePrivatePart)"
}
if ($runnerInfo.ProductPrivatePart -ne $expectedBuild) {
    throw "Runner ProductVersion build mismatch: expected $expectedBuild, got $($runnerInfo.ProductPrivatePart)"
}

$setupInfo = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($setupPath)
$installerText = $setupInfo.ProductVersion.Trim()
# Inno Setup writes AppVersion to the installer's ProductVersion resource.
# Accept an optional zeroed fourth revision (the Win32 fixed version form),
# but compare the three product-version segments written by [Setup].
if ($installerText -notmatch '^(\d+)\.(\d+)\.(\d+)(?:\.0)?$') {
    throw "Inno Setup ProductVersion is not a three-part product version: '$installerText'"
}
$installerParts = @([int]$Matches[1], [int]$Matches[2], [int]$Matches[3])
Assert-ThreePartVersion 'Installer ProductVersion' $installerParts $expectedParts

Write-Host "Verified Windows package:"
Write-Host ("  Runner PE machine: 0x{0:X4} (x86-64)" -f $machine)
Write-Host "  Runner FileVersion: $($fileParts -join '.').$($runnerInfo.FilePrivatePart) ($($runnerInfo.FileVersion))"
Write-Host "  Runner ProductVersion: $($productParts -join '.').$($runnerInfo.ProductPrivatePart) ($($runnerInfo.ProductVersion))"
Write-Host "  Installer ProductVersion: $installerText"
Write-Host "  Installer asset filename: $setupName"
