Function Add-PhpDependencies {
    <#
    .SYNOPSIS
        Add a directory to PATH environment variable.
    .PARAMETER Config
        Configuration for the extension.
    #>
    [OutputType()]
    param(
        [Parameter(Mandatory = $true, Position=0, HelpMessage='Configuration for the extension')]
        [PSCustomObject] $Config
    )
    begin {
    }
    process {
        if($Config.php_libraries.Count -ne 0) {
            Add-StepLog "Adding libraries (core)"
        }
        $phpBaseUrl = 'https://downloads.php.net/~windows/php-sdk/deps'
        $phpTrunkBaseUrl = "https://downloads.php.net/~windows/php-sdk/deps/$($Config.vs_version)/$($Config.arch)"

        # Extract major.minor version (e.g., "8.5" from "8.5.0RC4")
        $phpMajorMinor = $Config.php_version
        if ($Config.php_version -match '^(\d+\.\d+)') {
            $phpMajorMinor = $matches[1]
        }
        if ($Config.arch -eq 'arm64' -and $phpMajorMinor -match '^(\d+)\.(\d+)$') {
            $minMinor = if ($Config.vs_version -eq 'vs17') { 4 } else { 2 }
            if ([int]$Matches[1] -lt 8 -or ([int]$Matches[1] -eq 8 -and [int]$Matches[2] -lt $minMinor)) {
                $phpMajorMinor = "8.$minMinor"
            }
        }
        Write-Host "Using PHP series version: $phpMajorMinor (from $($Config.php_version))"

        $phpSeries = Get-File -Url "$phpBaseUrl/series/packages-$phpMajorMinor-$($Config.vs_version)-$($Config.arch)-staging.txt"
        $phpTrunk = Get-File -Url $phpTrunkBaseUrl
        foreach ($library in $Config.php_libraries) {
            try {
                $matchesFound = $phpSeries.Content | Select-String -Pattern "(^|\n)$library.*"
                if ($matchesFound.Count -eq 0) {
                    foreach ($file in $phpTrunk.Links.Href) {
                        if ($file -match "^$library") {
                            $matchesFound = $file | Select-String -Pattern '.*'
                            break
                        }
                    }
                }
                $downloadUrl = $null
                if ($matchesFound.Count -gt 0) {
                    $file = $matchesFound.Matches[0].Value.Trim()
                    $downloadUrl = "$phpBaseUrl/$($Config.vs_version)/$($Config.arch)/$file"
                } elseif ($Config.arch -eq 'arm64') {
                    foreach ($fallbackVs in @('vs16', 'vs17')) {
                        if ($fallbackVs -eq $Config.vs_version) { continue }
                        try {
                            $fbIndex = Get-File -Url "$phpBaseUrl/$fallbackVs/arm64"
                            foreach ($fHref in $fbIndex.Links.Href) {
                                if ($fHref -match "^$library") {
                                    $file = $fHref.Trim()
                                    $downloadUrl = "$phpBaseUrl/$fallbackVs/arm64/$file"
                                    break
                                }
                            }
                            if ($downloadUrl) { break }
                        } catch { }
                    }
                    if (-not $downloadUrl) {
                        # Fallback to ServBay-hosted native ARM64 dep zips
                        $sbUrl = "https://github.com/ServBay/php-windows-builder/releases/download/arm64-deps/$library-arm64.zip"
                        $file = "$library-arm64.zip"
                        $downloadUrl = $sbUrl
                    }
                }
                if (-not $downloadUrl) {
                    throw "Failed to find $library"
                }
                Get-File -Url $downloadUrl -OutFile $library
                Expand-Archive $library "../deps" -Force
                Add-BuildLog tick "$library" "Added $($file -replace '\.zip$')"
            } catch {
                Add-BuildLog cross "$library" "Failed to download $library"
                throw
            }
        }
    }
    end {
    }
}