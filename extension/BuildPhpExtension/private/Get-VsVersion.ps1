function Get-VsVersion {
    <#
    .SYNOPSIS
        Get the Visual Studio version.
    .PARAMETER PhpVersion
        PHP Version
    .PARAMETER Arch
        Optional target architecture (x86, x64, arm64)
    #>
    [OutputType()]
    param (
        [Parameter(Mandatory = $true, Position=0, HelpMessage='PHP Version')]
        [ValidateNotNull()]
        [ValidateLength(1, [int]::MaxValue)]
        [string] $PhpVersion,
        [Parameter(Mandatory = $false, Position=1, HelpMessage='Target Architecture')]
        [string] $Arch = ''
    )
    begin {
        $jsonPath = [System.IO.Path]::Combine($PSScriptRoot, '..\config\vs.json')
    }
    process {
        $jsonContent = Get-Content -Path $jsonPath -Raw
        $VsConfig = ConvertFrom-Json -InputObject $jsonContent
        if($PhpVersion -eq 'master') { $majorMinor = 'master'; } else { $majorMinor = $PhpVersion.Substring(0, 3); }
        $VsVersion = $($VsConfig.php.$majorMinor)
        if ($Arch -eq 'arm64' -and $VsVersion -in @('vc14', 'vc15')) {
            # Windows ARM64 PHP SDK deps and configs start at vs16.
            $VsVersion = 'vs16'
        }
        $selectedToolset = $null
        try {
            $selectedToolset = Get-VsVersionHelper -VsVersion $VsVersion -VsConfig $VsConfig -Arch $Arch
        } catch {
            if ($Arch -eq 'arm64') {
                # windows-11-arm ships VS 2022 (vs17) / VS 2026 (vs18) ARM64 tools which are
                # ABI-compatible with vs16 (v14x) and cannot install legacy x64 vs_enterprise.exe.
                foreach ($fallbackVs in @('vs17', 'vs18')) {
                    try {
                        $selectedToolset = Get-VsVersionHelper -VsVersion $fallbackVs -VsConfig $VsConfig -Arch $Arch
                        if ($selectedToolset) {
                            # Align reported VS family with the actual compiler & PHP core ZIP toolset
                            # (e.g. PHP 8.2/8.3 ARM64 compiled with VS 2022 14.44 emits Win32-vs17-arm64.zip).
                            $VsVersion = $fallbackVs
                            break
                        }
                    } catch {}
                }
            }
            if (-not $selectedToolset) {
                Add-Vs -VsVersion $VsVersion -VsConfig $VsConfig
                $selectedToolset = Get-VsVersionHelper -VsVersion $VsVersion -VsConfig $VsConfig -Arch $Arch
            }
        }
        return [PSCustomObject]@{
            vs = $VsVersion
            toolset = $selectedToolset
        }
    }
    end {
    }
}
