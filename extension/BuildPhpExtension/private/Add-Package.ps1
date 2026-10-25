function Add-Package {
    <#
    .SYNOPSIS
        Create a package for the extension.
    .PARAMETER Config
        Extension Configuration
    #>
    [OutputType()]
    param (
        [Parameter(Mandatory = $true, Position=0, HelpMessage='Extension Configuration')]
        [PSCustomObject] $Config
    )
    begin {
    }
    process {
        Add-StepLog "Packaging $($Config.name) extension"
        try {
            Set-GAGroup start
            $currentDirectory = (Get-Location).Path
            $staleReceipt = Join-Path $currentDirectory 'artifacts\consumed-core.json'
            if (Test-Path -LiteralPath $staleReceipt) {
                Remove-Item -LiteralPath $staleReceipt -Force
            }
            $staleReceiptTemp = $staleReceipt + '.tmp'
            if (Test-Path -LiteralPath $staleReceiptTemp) {
                Remove-Item -LiteralPath $staleReceiptTemp -Force
            }
            New-Item -Path $currentDirectory\artifacts -ItemType Directory -Force | Out-Null
            $docsFiles = @("LICENSE", "COPYRIGHT", "COPYING")
            $docsFiles | ForEach-Object {
                if(Test-Path -Path $_) {
                    Copy-Item -Path $_ -Destination artifacts -Force
                }
            }
            if(Test-Path ..\deps) {
                Get-ChildItem -Path ..\deps -Recurse -Filter "LICENSE*" | ForEach-Object {
                    if(Test-Path -Path $_ -PathType Leaf) {
                        Copy-Item -Path $_.FullName -Destination artifacts -Force
                    }
                }
            }
            $Config.docs | ForEach-Object {
                if($null -ne $_ -and (Test-Path $_)) {
                    $directoryPath = [System.IO.Path]::GetDirectoryName($_)
                    $targetDir = Join-Path -Path artifacts -ChildPath $directoryPath
                    New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
                    Copy-Item -Path $_ -Destination $targetDir -Force
                } elseif($null -ne $_ -and -not(Test-Path $_)) {
                    Write-Host "⚠ Warning: Documentation file not found: $_"
                }
            }
            Get-ChildItem -Path $Config.build_directory -Recurse -Filter "*.dll" | ForEach-Object {
                Copy-Item -Path $_.FullName -Destination artifacts -Force
            }
            Get-ChildItem -Path "artifacts\*.dll" | ForEach-Object {
                $pdbFilePath = Join-Path -Path $Config.build_directory -ChildPath ($_.BaseName + ".pdb")
                if (Test-Path -Path $pdbFilePath) {
                    Copy-Item -Path $pdbFilePath -Destination artifacts -Force
                }
            }

            if(Test-Path ..\deps\bin) {
                $dllMap = Get-File -Url "https://downloads.php.net/~windows/pecl/deps/dllmapping.json"
                Get-ChildItem -Path ..\deps\bin -Recurse -Include "*.dll" | ForEach-Object {
                    if($dllMap.content.Contains($_.Name)) {
                        if(-not(Test-Path "php-bin\$($_.Name)")) {
                            Copy-Item -Path $_.FullName -Destination artifacts -Force
                        }
                    }
                }
                Get-ChildItem -Path ..\deps\bin -Recurse -Include "*.pdb" | ForEach-Object {
                    if(Test-Path "artifacts\$($_.Name.Replace('.pdb', '.dll'))") {
                        Copy-Item -Path $_.FullName -Destination artifacts -Force
                    }
                }
                if(Test-Path (Join-Path -Path ..\deps\bin -ChildPath "*.xml")) {
                    New-Item -ItemType Directory -Path artifacts\config -Force | Out-Null
                    Get-ChildItem -Path ..\deps\bin -Recurse -Filter "*.xml" | ForEach-Object {
                        Copy-Item -Path $_.FullName -Destination artifacts\config -Force
                    }
                }
            }

            Set-Location $currentDirectory\artifacts
            if(Test-Path -Path "vc140.pdb") {
                Remove-Item -Path "vc140.pdb" -Force
            }

            # Keep only the extension DLL for ddtrace.
            if($Config.name -eq 'ddtrace') {
                Get-ChildItem -Filter "*.dll" | ForEach-Object {
                    if($_.Name -ne "php_$($Config.name).dll") {
                        Remove-Item -Path $_.FullName -Force
                    }
                }
            }

            # As per https://github.com/ThePHPF/pie-design#windows-binaries
            $arch = $Config.arch
            if(-not(Test-Path -Path "php_$($Config.name).dll")) {
                throw "Failed to build extension"
            }
            if($env:ARTIFACT_NAMING_SCHEME -eq 'pecl') {
                $artifact = "php_$($Config.package_name)-$($Config.ref.ToLower())-$($Config.php_version)-$($Config.ts)-$($Config.vs_version)-$arch"
            } else {
                if($arch -eq 'x64') {
                    $arch = 'x86_64'
                }
                $artifact = "php_$($Config.package_name)-$($Config.ref)-$($Config.php_version)-$($Config.ts)-$($Config.vs_version)-$arch"
                @("php_$($Config.name).dll", "php_$($Config.name).pdb") | ForEach-Object {
                    $extension = $_.Split('.')[1]
                    if(Test-Path -Path $_) {
                        Move-Item -Path $_ -Destination "$artifact.$extension" -Force
                    }
                }
            }
            if($null -ne $env:GITHUB_OUTPUT) {
                Add-Content "artifact=$artifact.zip" -Path $env:GITHUB_OUTPUT -Encoding utf8
            }

            Compress-Archive -Path * -DestinationPath "$artifact.zip"
            Remove-Item * -Recurse -Force -Exclude *.zip

            if ($null -ne $Config.core_consumption_inputs) {
                $outputFile = Get-Item -LiteralPath (Join-Path (Get-Location).Path "$artifact.zip")
                if ($Config.php_version -eq 'master') {
                    $phpSeries = 'master'
                } elseif ($Config.php_version -match '^(\d+\.\d+)') {
                    $phpSeries = $Matches[1]
                } else {
                    throw "Cannot derive PHP series from '$($Config.php_version)'."
                }
                $producer = $null
                $producerValues = @(
                    $env:GITHUB_REPOSITORY,
                    $env:GITHUB_SHA,
                    $env:GITHUB_RUN_ID,
                    $env:GITHUB_RUN_ATTEMPT
                )
                if ($producerValues -notcontains $null -and $producerValues -notcontains '') {
                    $producer = [ordered]@{
                        repository = $env:GITHUB_REPOSITORY
                        commit = $env:GITHUB_SHA
                        run_id = [long]$env:GITHUB_RUN_ID
                        run_attempt = [long]$env:GITHUB_RUN_ATTEMPT
                    }
                }
                $consumptionReceipt = [ordered]@{
                    schema = 'servbay.php-extension-consumed-core.v1'
                    extension = [ordered]@{
                        name = $Config.name
                        package_name = $Config.package_name
                        ref = $Config.ref
                        requested_ref = $Config.requested_ref
                    }
                    request = [ordered]@{
                        php_version = $phpSeries
                        arch = $Config.arch
                        arch_canonical = if ($Config.arch -eq 'x64') { 'x86_64' } else { $Config.arch }
                        ts = $Config.ts
                        vs_version = $Config.vs_version
                        vs_toolset = $Config.vs_toolset
                    }
                    inputs = [ordered]@{
                        runtime = $Config.core_consumption_inputs.runtime
                        devel = $Config.core_consumption_inputs.devel
                    }
                    output = [ordered]@{
                        filename = $outputFile.Name
                        bytes = [long]$outputFile.Length
                        sha256 = (Get-FileHash -LiteralPath $outputFile.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
                    }
                    producer = $producer
                }
                $receiptPath = Join-Path (Get-Location).Path 'consumed-core.json'
                $temporaryReceipt = $receiptPath + '.tmp'
                $utf8 = New-Object System.Text.UTF8Encoding($false)
                [IO.File]::WriteAllText($temporaryReceipt, ($consumptionReceipt | ConvertTo-Json -Depth 10), $utf8)
                Move-Item -LiteralPath $temporaryReceipt -Destination $receiptPath
            }

            Set-Location $currentDirectory
            New-Item -Path $currentDirectory\artifacts\logs -ItemType Directory -Force | Out-Null
            Copy-Item -Path build-*.txt -Destination artifacts\logs\ -Force
            Set-Location $currentDirectory\artifacts\logs
            Compress-Archive -Path * -DestinationPath "$artifact.zip"
            Remove-Item * -Recurse -Force -Exclude *.zip
            Set-GAGroup end
            Add-BuildLog tick "Packaging" "Extension $($Config.name) packaged successfully"
        } catch {
            Add-BuildLog cross "Packaging" "Failed to package $($Config.name) extension"
            throw
        }
    }
    end {
    }
}
