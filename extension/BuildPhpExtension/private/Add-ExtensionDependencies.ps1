Function Add-ExtensionDependencies {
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
        if($Config.extension_libraries.Count -ne 0) {
            Add-StepLog "Adding libraries (third-party)"
        }
        $Config.extension_libraries | ForEach-Object {
            $zipName = $_
            $library = $zipName.split('-')[0]
            try {
                switch ($zipName)
                {
                    boost {
                        Add-Boost
                    }
                    instantclient {
                        Add-OciSdk -Config $Config
                    }
                    odbc_cli {
                        Add-OdbcCli -Config $Config
                    }
                    Default {
                        if ($Config.arch -eq 'arm64' -and $zipName -like '*-arm64.zip') {
                            $sbUrl = "https://github.com/ServBay/php-windows-builder/releases/download/arm64-deps/$zipName"
                            Write-Host "Downloading ServBay ARM64 dependency from $sbUrl"
                            Get-File -Url $sbUrl -OutFile $zipName
                        } else {
                            $url = "https://downloads.php.net/~windows/pecl/deps/$zipName"
                            try {
                                Get-File -Url $url -OutFile $zipName
                            } catch {
                                if ($Config.arch -eq 'arm64') {
                                    $sbUrl = "https://github.com/ServBay/php-windows-builder/releases/download/arm64-deps/$library-arm64.zip"
                                    Write-Host "Upstream $url unavailable on arm64; falling back to $sbUrl"
                                    Get-File -Url $sbUrl -OutFile $zipName
                                } else {
                                    throw
                                }
                            }
                        }
                        Expand-Archive -Path $zipName -DestinationPath "..\deps" -Force
                        if(Test-Path "..\deps\LICENSE") {
                            Rename-Item -Path "..\deps\LICENSE" -NewName "LICENSE.$library"
                        }
                        if(Test-Path "..\deps\lib\ossl-modules") {
                            Move-Item -Path "..\deps\lib\ossl-modules\*" -Destination "..\deps\lib"
                            Remove-Item -Path "..\deps\lib\ossl-modules" -Force -Recurse
                        }
                    }
                }
                Add-BuildLog tick "$library" "Added $($zipName -replace '\.zip$')"
            } catch {
                Add-BuildLog cross "$library" "Failed to download $library"
                throw
            }
        }
    }
    end {
    }
}