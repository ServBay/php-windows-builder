function Get-VsVersionHelper {
    <#
    .SYNOPSIS
        Helper to get the Visual Studio version and toolset.
    .PARAMETER VsConfig
        Visual Studio Configuration
    .PARAMETER VsVersion
        Visual Studio Version
    #>
    [OutputType()]
    param (
        [Parameter(Mandatory = $true, Position=0, HelpMessage='Visual Studio Version')]
        [ValidateNotNull()]
        [ValidateLength(1, [int]::MaxValue)]
        [string] $VsVersion,
        [Parameter(Mandatory = $true, Position=1, HelpMessage='Visual Studio Configuration')]
        [PSCustomObject] $VsConfig,
        [Parameter(Mandatory = $false, Position=2, HelpMessage='Target Architecture')]
        [string] $Arch = ''
    )
    begin {
    }
    process {
        $installerDir = Join-Path "${env:ProgramFiles(x86)}\Microsoft Visual Studio" 'Installer'
        $vswherePath = Join-Path $installerDir 'vswhere.exe'
        if (-not (Test-Path $vswherePath)) {
            throw "vswhere is not available"
        }
        $MSVCDirectory = & $vswherePath -latest -products * -find "VC\Tools\MSVC"
        $selectedToolset = $null
        $minor = $null
        foreach ($toolset in (Get-ChildItem $MSVCDirectory)) {
            $toolsetMajorVersion, $toolsetMinorVersion = $toolset.Name.split(".")[0,1]
            $requiredVs = $VsConfig.vs.$VsVersion
            $majorVersionCheck = [int]$requiredVs.major -eq [int]$toolsetMajorVersion
            $minorLowerBoundCheck = [int]$toolsetMinorVersion -ge [int]$requiredVs.minorMin
            $minorUpperBoundCheck = ($null -eq $requiredVs.minorMax) -or ([int]$toolsetMinorVersion -le [int]$requiredVs.minorMax)
            $archCompilerOk = $true
            if ($Arch -eq 'arm64') {
                $archCompilerOk = (Test-Path (Join-Path $toolset.FullName 'bin\Hostarm64\arm64\cl.exe')) -or (Test-Path (Join-Path $toolset.FullName 'bin\Hostx64\arm64\cl.exe'))
            }
            if ($majorVersionCheck -and $minorLowerBoundCheck -and $minorUpperBoundCheck -and $archCompilerOk) {
                if($null -eq $minor -or [int]$toolsetMinorVersion -gt [int]$minor) {
                    $selectedToolset = $toolset.Name.Trim()
                    $minor = $toolsetMinorVersion
                }
            }
        }

        if (-not $selectedToolset) {
            throw "toolset not available"
        }

        return $selectedToolset
    }
    end {
    }
}