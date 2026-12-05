function Get-PhpDevelBuild {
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
        [string] $ReceiptRole = 'devel'
    )
    begin {
    }
    process {
        try {
            Add-StepLog "Adding developer build for PHP $($Config.php_version)"
            Add-Type -Assembly "System.IO.Compression.Filesystem"
            $phpSemver, $baseUrl, $fallbackBaseUrl = $BuildDetails.phpSemver, $BuildDetails.baseUrl, $BuildDetails.fallbackBaseUrl

            # If phpSemver is empty and we have local build path, use php_version directly
            if (($null -eq $phpSemver -or $phpSemver -eq '') -and $PhpBuildPath -ne '') {
                Write-Host "phpSemver is empty, using php_version: $($Config.php_version)"
                $phpSemver = $Config.php_version
            }

            $tsPart = if ($Config.ts -eq "nts") {"nts-Win32"} else {"Win32"}
            $binZipFile = "php-devel-pack-$phpSemver-$tsPart-$($Config.vs_version)-$($Config.arch).zip"
            $binUrl = "$baseUrl/$binZipFile"
            $fallBackUrl = "$fallbackBaseUrl/$binZipFile"
            $receiptSource = $null
            $receiptUrl = $null

            if($Config.php_version -lt '7.4') {
                $fallBackUrl = $fallBackUrl.replace("vc", "VC")
            }

            # Check if local PHP build path is provided and file exists
            Write-Host "==> Checking for local PHP devel build"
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
                    $fallbackPattern = '^php-devel-pack-[^/]+?-' + [regex]::Escape($tsPart) + '-vs\d+-' + [regex]::Escape($Config.arch) + '\.zip$'
                    $fallbackCandidates = @(Get-ChildItem -LiteralPath $PhpBuildPath -File | Where-Object { $_.Name -match $fallbackPattern })
                    if ($fallbackCandidates.Count -eq 1) {
                        $localZipFile = $fallbackCandidates[0].FullName
                        $binZipFile = $fallbackCandidates[0].Name
                        Write-Host "Matched local PHP devel pack with alternate VS tag: $binZipFile"
                    }
                }
                if ($phpSemver -eq 'master') {
                    $masterPattern = '^php-devel-pack-[^/]+?-(?<thread>nts-)?Win32-' + [regex]::Escape($Config.vs_version) + '-' + [regex]::Escape($Config.arch) + '\.zip$'
                    $masterCandidates = @(Get-ChildItem -LiteralPath $PhpBuildPath -File | Where-Object {
                        $candidate = [regex]::Match($_.Name, $masterPattern)
                        if (-not $candidate.Success) { return $false }
                        $thread = if ($candidate.Groups['thread'].Success) { 'nts' } else { 'ts' }
                        $thread -eq $Config.ts
                    })
                    if ($masterCandidates.Count -gt 1) {
                        throw 'Multiple local PHP devel ZIPs match the requested master host'
                    }
                    if ($masterCandidates.Count -eq 1) {
                        $localZipFile = $masterCandidates[0].FullName
                        $binZipFile = $masterCandidates[0].Name
                    }
                    if ($masterCandidates.Count -eq 0) {
                        throw 'No local PHP devel ZIP matches the requested master host; refusing an independent download'
                    }
                }
                if (Test-Path $localZipFile) {
                    Write-Host "✓ Using local PHP devel build from: $localZipFile"
                    Copy-Item -Path $localZipFile -Destination $binZipFile -Force
                    $receiptSource = 'local'
                } else {
                    Write-Host "✗ Local PHP devel build not found at: $localZipFile"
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
                            throw "Failed to download the build for PHP version $($Config.php_version)."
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
                        throw "Failed to download the build for PHP version $($Config.php_version)."
                    }
                }
            }

            $currentDirectory = (Get-Location).Path
            $binZipFilePath = Join-Path $currentDirectory $binZipFile
            $binDirectoryPath = Join-Path $currentDirectory php-dev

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

            Write-Host "==> Devel pack extracted to: $binDirectoryPath"
            Write-Host "Contents after extraction:"
            Get-ChildItem -Path $binDirectoryPath -Directory | ForEach-Object { Write-Host "  DIR: $($_.Name)" }

            # Check if there's a subdirectory and move its contents
            $subdirs = Get-ChildItem -Path $binDirectoryPath -Directory | Where-Object { $_.Name -match '^php-' }
            if ($subdirs.Count -gt 0) {
                $subdir = $subdirs[0]
                Write-Host "Moving contents from subdirectory: $($subdir.Name)"
                Move-Item "$($subdir.FullName)\*" $binDirectoryPath\ -Force
                Remove-Item $subdir.FullName -Recurse -Force
            }

            Write-Host "Final php-dev structure:"
            Get-ChildItem -Path $binDirectoryPath -Directory | ForEach-Object { Write-Host "  DIR: $($_.Name)" }
            if (Test-Path "$binDirectoryPath\include\ext\standard") {
                Write-Host "  ✓ include/ext/standard exists"
                Get-ChildItem -Path "$binDirectoryPath\include\ext\standard" -Filter "php_smart_string.h" | ForEach-Object {
                    Write-Host "    ✓ Found: $($_.Name)"
                }
            } else {
                Write-Host "  ✗ include/ext/standard NOT FOUND"
            }

            Add-Path -PathItem $binDirectoryPath
            Add-BuildLog tick PHP "PHP developer build added successfully"
            return $binDirectoryPath
        } catch {
            Add-BuildLog cross PHP "Failed to download the PHP developer build"
            throw
        }
    }
    end {
    }
}
