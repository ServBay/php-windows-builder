function Add-BuildRequirements {
    <#
    .SYNOPSIS
        Add extension build requirements.
    .PARAMETER Extension
        Extension Name
    .PARAMETER ExtensionRef
        Extension Reference
    .PARAMETER PhpVersion
        PHP Version
    .PARAMETER Arch
        Extension Architecture
    .PARAMETER Ts
        Extension Thread Safety
    .PARAMETER VsVersion
        Visual Studio version
    .PARAMETER VsToolset
        Visual Studio toolset
    #>
    [OutputType()]
    param (
        [Parameter(Mandatory = $true, Position=0, HelpMessage='Extension Name')]
        [ValidateNotNull()]
        [ValidateLength(1, [int]::MaxValue)]
        [string] $Extension,
        [Parameter(Mandatory = $true, Position=1, HelpMessage='Extension Reference')]
        [ValidateNotNull()]
        [ValidateLength(1, [int]::MaxValue)]
        [string] $ExtensionRef,
        [Parameter(Mandatory = $true, Position=2, HelpMessage='PHP Version')]
        [ValidateNotNull()]
        [ValidateLength(1, [int]::MaxValue)]
        [string] $PhpVersion,
        [Parameter(Mandatory = $true, Position=3, HelpMessage='Extension Architecture')]
        [ValidateNotNull()]
        [ValidateLength(1, [int]::MaxValue)]
        [string] $Arch,
        [Parameter(Mandatory = $true, Position=4, HelpMessage='Extension Thread Safety')]
        [ValidateNotNull()]
        [ValidateLength(1, [int]::MaxValue)]
        [string] $Ts,
        [Parameter(Mandatory = $true, Position=5, HelpMessage='Visual Studio version')]
        [ValidateNotNull()]
        [ValidateLength(1, [int]::MaxValue)]
        [string] $VsVersion,
        [Parameter(Mandatory = $true, Position=6, HelpMessage='Visual Studio toolset')]
        [ValidateNotNull()]
        [ValidateLength(1, [int]::MaxValue)]
        [string] $VsToolset,
        [Parameter(Mandatory = $false, Position=7, HelpMessage='Local PHP build path')]
        [string] $PhpBuildPath = ''
    )
    begin {
    }
    process {
        Get-PhpSdk
        $config = Get-ExtensionConfig -Extension $Extension `
                                      -ExtensionRef $ExtensionRef `
                                      -PhpVersion $PhpVersion `
                                      -Arch $Arch `
                                      -Ts $Ts `
                                      -VsVersion $VsVersion `
                                      -VsToolset $VsToolset
        $buildDetails = Get-PhpBuildDetails -Config $Config
        $consumptionInputs = @{}
        $prefix = Get-PhpBuild -Config $config -BuildDetails $buildDetails -PhpBuildPath $PhpBuildPath -ConsumptionReceipt $consumptionInputs -ReceiptRole runtime
        $null = Get-PhpDevelBuild -Config $config -BuildDetails $buildDetails -PhpBuildPath $PhpBuildPath -ConsumptionReceipt $consumptionInputs -ReceiptRole devel
        $config | Add-Member -NotePropertyName core_consumption_inputs -NotePropertyValue $consumptionInputs -Force
        $config | Add-Member -NotePropertyName requested_ref -NotePropertyValue $ExtensionRef -Force
        Add-Dependencies -Config $config -Prefix $prefix
        return $config
    }
    end {
    }
}
