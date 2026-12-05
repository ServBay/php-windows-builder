function Get-PhpBuild {
    <#
    .SYNOPSIS
        Get the PHP build.
    .PARAMETER Config
        Extension Configuration
    .PARAMETER BuildDetails
        PHP Build Details
    #>
    [OutputType()]
    param (
        [Parameter(Mandatory = $true, Position=0, HelpMessage='Configuration for the extension')]
        [PSCustomObject] $Config,
        [Parameter(Mandatory = $true, Position=1, HelpMessage='Php Build Details')]
        [PSCustomObject] $BuildDetails,
        [Parameter(Mandatory = $false, Position=2, HelpMessage='Local PHP build path')]
        [string] $PhpBuildPath = '',
        [Parameter(Mandatory = $false, HelpMessage='Optional explicit input receipt accumulator')]
        [hashtable] $ConsumptionReceipt = $null,
        [Parameter(Mandatory = $false, HelpMessage='Receipt input role')]
        [ValidateSet('runtime', 'devel')]
        [string] $ReceiptRole = 'runtime'
    )
    begin {
    }
    process {
        try {
            Add-StepLog "Adding release build for PHP $( $Config.php_version )"
            Add-Type -Assembly "System.IO.Compression.Filesystem"
            $phpSemver, $baseUrl, $fallbackBaseUrl = $BuildDetails.phpSemver, $BuildDetails.baseUrl, $BuildDetails.fallbackBaseUrl

            # If phpSemver is empty and we have local build path, use php_version directly
            if (($null -eq $phpSemver -or $phpSemver -eq '') -and $PhpBuildPath -ne '') {
                Write-Host "phpSemver is empty, using php_version: $($Config.php_version)"
                $phpSemver = $Config.php_version
            }

            $tsPart = if ($Config.ts -eq "nts") { "nts-Win32" } else { "Win32" }
            $binZipFile = "php-$phpSemver-$tsPart-$( $Config.vs_version )-$( $Config.arch ).zip"
            $binUrl = "$baseUrl/$binZipFile"
            $fallBackUrl = "$fallbackBaseUrl/$binZipFile"
            $receiptSource = $null
            $receiptUrl = $null

            if ($Config.php_version -lt '7.4') {
                $fallBackUrl = $fallBackUrl.replace("vc", "VC")
            }

            # Check if local PHP build path is provided and file exists
            Write-Host "==> Checking for local PHP build"
            Write-Host "PhpBuildPath parameter: '$PhpBuildPath'"
            Write-Host "phpSemver from BuildDetails: '$($BuildDetails.phpSemver)'"
            Write-Host "phpSemver used: '$phpSemver'"
            Write-Host "Expected file name: $binZipFile"

            if ($PhpBuildPath -ne '' -and (Test-Path $PhpBuildPath)) {
                Write-Host "Local PHP build path exists: $PhpBuildPath"
                Write-Host "Files in directory:"
                Get-ChildItem -Path $PhpBuildPath | ForEach-Object { Write-Host "  - $($_.Name)" }

                $localZipFile = Join-Path $PhpBuildPath $binZipFile
                if (-not (Test-Path $localZipFile) -and $phpSemver -ne 'master') {
                    $fallbackPattern = '^php-(?!(?:devel-pack|debug-pack|test-pack)-)[^/]+?-' + [regex]::Escape($tsPart) + '-vs\d+-' + [regex]::Escape($Config.arch) + '\.zip$'
                    $fallbackCandidates = @(Get-ChildItem -LiteralPath $PhpBuildPath -File | Where-Object { $_.Name -match $fallbackPattern })
                    if ($fallbackCandidates.Count -eq 1) {
                        $localZipFile = $fallbackCandidates[0].FullName
                        $binZipFile = $fallbackCandidates[0].Name
                        Write-Host "Matched local PHP build with alternate VS tag: $binZipFile"
                    }
                }
                if ($phpSemver -eq 'master') {
                    $masterPattern = '^php-(?!(?:devel-pack|debug-pack|test-pack)-)[^/]+?-(?<thread>nts-)?Win32-' + [regex]::Escape($Config.vs_version) + '-' + [regex]::Escape($Config.arch) + '\.zip$'
                    $masterCandidates = @(Get-ChildItem -LiteralPath $PhpBuildPath -File | Where-Object {
                        $candidate = [regex]::Match($_.Name, $masterPattern)
                        if (-not $candidate.Success) { return $false }
                        $thread = if ($candidate.Groups['thread'].Success) { 'nts' } else { 'ts' }
                        $thread -eq $Config.ts
                    })
                    if ($masterCandidates.Count -gt 1) {
                        throw 'Multiple local PHP runtime ZIPs match the requested master host'
                    }
                    if ($masterCandidates.Count -eq 1) {
                        $localZipFile = $masterCandidates[0].FullName
                        $binZipFile = $masterCandidates[0].Name
                    }
                    if ($masterCandidates.Count -eq 0) {
                        throw 'No local PHP runtime ZIP matches the requested master host; refusing an independent download'
                    }
                }
                if (Test-Path $localZipFile) {
                    Write-Host "✓ Using local PHP build from: $localZipFile"
                    Copy-Item -Path $localZipFile -Destination $binZipFile -Force
                    $receiptSource = 'local'
                } else {
                    Write-Host "✗ Local PHP build not found at: $localZipFile"
                    Write-Host "Falling back to download"
                    try {
                        Get-File -Url $binUrl -OutFile $binZipFile
                        $receiptSource = 'primary'
                        $receiptUrl = $binUrl
                    } catch {
                        try {
                            Get-File -Url $fallBackUrl -OutFile $binZipFile
                            $receiptSource = 'fallback'
                            $receiptUrl = $fallBackUrl
                        } catch {
                            throw "Failed to download the build for PHP version $( $Config.php_version )."
                        }
                    }
                }
            } else {
                if ($PhpBuildPath -eq '') {
                    Write-Host "✗ PhpBuildPath is empty, downloading from web"
                } else {
                    Write-Host "✗ PhpBuildPath does not exist: $PhpBuildPath"
                    Write-Host "Downloading from web"
                }
                try {
                    Get-File -Url $binUrl -OutFile $binZipFile
                    $receiptSource = 'primary'
                    $receiptUrl = $binUrl
                } catch {
                    try {
                        Get-File -Url $fallBackUrl -OutFile $binZipFile
                        $receiptSource = 'fallback'
                        $receiptUrl = $fallBackUrl
                    } catch {
                        throw "Failed to download the build for PHP version $( $Config.php_version )."
                    }
                }
            }

            $currentDirectory = (Get-Location).Path
            $binZipFilePath = Join-Path $currentDirectory $binZipFile
            $binDirectoryPath = Join-Path $currentDirectory php-bin

            if ($null -ne $ConsumptionReceipt) {
                $selectedInput = Get-Item -LiteralPath $binZipFilePath
                if ($selectedInput.PSIsContainer) {
                    throw "Selected $ReceiptRole input is not a file"
                }
                $record = [ordered]@{
                    role = $ReceiptRole
                    filename = $selectedInput.Name
                    bytes = [long]$selectedInput.Length
                    sha256 = (Get-FileHash -LiteralPath $selectedInput.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
                    source = $receiptSource
                }
                if ($receiptSource -ne 'local') {
                    $record.url = $receiptUrl
                }
                $ConsumptionReceipt[$ReceiptRole] = $record
            }

            [System.IO.Compression.ZipFile]::ExtractToDirectory($binZipFilePath, $binDirectoryPath)
            Add-Path -PathItem $binDirectoryPath
            Add-Content -Path $binDirectoryPath\php.ini -Value "extension_dir=$binDirectoryPath\ext"
            Add-BuildLog tick PHP "PHP release build added successfully"
            return $binDirectoryPath
        } catch {
            Add-BuildLog cross PHP "Failed to download the PHP release build"
            throw
        }
    }
    end {
    }
}
