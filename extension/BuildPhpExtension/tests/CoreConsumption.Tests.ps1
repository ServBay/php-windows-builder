param(
    [string] $SourceRoot = "$PSScriptRoot\..",
    [string] $FixtureRoot = (Join-Path ([IO.Path]::GetTempPath()) ('CoreConsumption-' + [guid]::NewGuid().ToString('N')))
)

$SourceRoot = (Resolve-Path $SourceRoot).Path
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$script:Passed = 0
$script:Failed = 0
$script:Seen = 0
$script:FirstCase = 1
$script:LastCase = [int]::MaxValue
$script:Report = Join-Path $FixtureRoot 'results.log'
New-Item -ItemType Directory -Path $FixtureRoot -Force | Out-Null
[IO.File]::WriteAllText($script:Report, '')

function Write-TestResult {
    param([string] $Message)
    [IO.File]::AppendAllText($script:Report, $Message + [Environment]::NewLine)
    [Console]::WriteLine($Message)
}

function Assert-True {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) {
        throw $Message
    }
}

function Invoke-TestCase {
    param([string] $Name, [scriptblock] $Body)
    $script:Seen++
    if ($script:Seen -lt $script:FirstCase -or $script:Seen -gt $script:LastCase) {
        return
    }
    try {
        & $Body
        $script:Passed++
        Write-TestResult "PASS: $Name"
    } catch {
        $script:Failed++
        Write-TestResult "FAIL: $Name :: $($_.Exception.Message)"
    }
}

function New-ZipFile {
    param([string] $Path, [string] $Content)
    $directory = Join-Path $FixtureRoot ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $directory | Out-Null
    [IO.File]::WriteAllText((Join-Path $directory 'payload.txt'), $Content, (New-Object Text.UTF8Encoding($false)))
    [System.IO.Compression.ZipFile]::CreateFromDirectory($directory, $Path)
}

function Get-Sha256 {
    param([string] $Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Add-StepLog { param($Message) }
function Add-BuildLog { param($Kind, $Area, $Message) }
function Add-Path { param($PathItem) }
function Get-File {
    param([string] $Url, [string] $OutFile)
    if ($global:CoreConsumptionDownload -and $Url -eq $global:CoreConsumptionDownload.FailingUrl) {
        throw 'primary failure'
    }
    if ($null -eq $global:CoreConsumptionDownload) {
        throw 'Unexpected download'
    }
    [IO.File]::WriteAllBytes((Join-Path (Get-Location).Path $OutFile), $global:CoreConsumptionDownload.Bytes)
}

. ([ScriptBlock]::Create([IO.File]::ReadAllText((Join-Path $SourceRoot 'private\Get-PhpBuild.ps1'))))
. ([ScriptBlock]::Create([IO.File]::ReadAllText((Join-Path $SourceRoot 'private\Get-PhpDevelBuild.ps1'))))

function New-HelperFixture {
    param([ValidateSet('runtime', 'devel')] [string] $Role)
    $root = Join-Path $FixtureRoot ([guid]::NewGuid().ToString('N'))
    $local = Join-Path $root 'local'
    $working = Join-Path $root 'work'
    New-Item -ItemType Directory -Path $local,$working | Out-Null
    $suffix = if ($Role -eq 'runtime') { 'nts-Win32-vs17-x64.zip' } else { 'nts-Win32-vs17-x64.zip' }
    $filename = if ($Role -eq 'runtime') { "php-8.4.27-$suffix" } else { "php-devel-pack-8.4.27-$suffix" }
    return [PSCustomObject]@{ Root = $root; Local = $local; Working = $working; Filename = $filename }
}

function Invoke-Helper {
    param(
        [ValidateSet('runtime', 'devel')] [string] $Role,
        [ValidateSet('local', 'primary', 'fallback')] [string] $Source,
        [string] $Payload = 'payload'
    )
    $fixture = New-HelperFixture $Role
    $localPath = Join-Path $fixture.Local $fixture.Filename
    New-ZipFile -Path $localPath -Content 'different-local-content'
    $downloadedPath = Join-Path $fixture.Root 'downloaded.zip'
    New-ZipFile -Path $downloadedPath -Content $Payload
    $baseUrl = 'https://downloads.php.net/~windows/releases'
    $fallbackUrl = 'https://downloads.php.net/~windows/releases/archives'
    $global:CoreConsumptionDownload = [PSCustomObject]@{
        Bytes = [IO.File]::ReadAllBytes($downloadedPath)
        FailingUrl = if ($Source -eq 'fallback') { "$baseUrl/$($fixture.Filename)" } else { '' }
    }
    $config = [PSCustomObject]@{ php_version = '8.4'; arch = 'x64'; ts = 'nts'; vs_version = 'vs17' }
    $details = [PSCustomObject]@{ phpSemver = '8.4.27'; baseUrl = $baseUrl; fallbackBaseUrl = $fallbackUrl }
    $receipt = @{}
    Push-Location $fixture.Working
    try {
        if ($Source -eq 'local') {
            if ($Role -eq 'runtime') {
                $result = @(Get-PhpBuild $config $details $fixture.Local -ConsumptionReceipt $receipt -ReceiptRole runtime)
            } else {
                $result = @(Get-PhpDevelBuild $config $details $fixture.Local -ConsumptionReceipt $receipt -ReceiptRole devel)
            }
        } else {
            if ($Role -eq 'runtime') {
                $result = @(Get-PhpBuild $config $details '' -ConsumptionReceipt $receipt -ReceiptRole runtime)
            } else {
                $result = @(Get-PhpDevelBuild $config $details '' -ConsumptionReceipt $receipt -ReceiptRole devel)
            }
        }
    } finally {
        Pop-Location
        $global:CoreConsumptionDownload = $null
    }
    Assert-True ($result.Count -eq 1) 'Helper must retain a single path result'
    Assert-True ($receipt[$Role].role -eq $Role) 'Receipt role mismatch'
    Assert-True ($receipt[$Role].source -eq $Source) 'Receipt source mismatch'
    $expectedPath = if ($Source -eq 'local') { $localPath } else { $downloadedPath }
    Assert-True ($receipt[$Role].bytes -eq (Get-Item $expectedPath).Length) 'Receipt bytes mismatch'
    Assert-True ($receipt[$Role].sha256 -eq (Get-Sha256 $expectedPath)) 'Receipt SHA mismatch'
    if ($Source -eq 'local') {
        Assert-True (-not $receipt[$Role].Contains('url')) 'Local receipt must omit URL'
    } else {
        Assert-True ($receipt[$Role].url.EndsWith('/' + $fixture.Filename)) 'Receipt URL mismatch'
    }
}

function Invoke-MasterHelper {
    param(
        [ValidateSet('runtime', 'devel')] [string] $Role,
        [ValidateSet('nts', 'ts')] [string] $Ts = 'nts'
    )
    $fixture = New-HelperFixture $Role
    $threadPart = if ($Ts -eq 'nts') { 'nts-Win32' } else { 'Win32' }
    $actualName = if ($Role -eq 'runtime') {
        ('php-8.6.0-dev-' + $threadPart + '-vs17-x64.zip')
    } else {
        ('php-devel-pack-8.6.0-dev-' + $threadPart + '-vs17-x64.zip')
    }
    $localPath = Join-Path $fixture.Local $actualName
    New-ZipFile -Path $localPath -Content ($Role + '-master-local')
    $oppositeThread = if ($Ts -eq 'nts') { 'Win32' } else { 'nts-Win32' }
    $oppositeName = if ($Role -eq 'runtime') {
        ('php-8.6.0-dev-' + $oppositeThread + '-vs17-x64.zip')
    } else {
        ('php-devel-pack-8.6.0-dev-' + $oppositeThread + '-vs17-x64.zip')
    }
    New-ZipFile -Path (Join-Path $fixture.Local $oppositeName) -Content 'opposite-thread-decoy'
    $decoys = @(if ($Role -eq 'runtime') {
        @('php-devel-pack-8.6.0-dev-nts-Win32-vs17-x64.zip')
    } else {
        @('php-8.6.0-dev-nts-Win32-vs17-x64.zip')
    })
    $decoys += @(
        'php-debug-pack-8.6.0-dev-nts-Win32-vs17-x64.zip',
        'php-test-pack-8.6.0-dev.zip',
        'php-8.6.0-dev-nts-Win32-vs18-x64.zip',
        'php-8.6.0-dev-nts-Win32-vs17-x86.zip')
    foreach ($decoy in $decoys) {
        New-ZipFile -Path (Join-Path $fixture.Local $decoy) -Content ('decoy-' + $decoy)
    }
    $config = [PSCustomObject]@{ php_version = 'master'; arch = 'x64'; ts = $Ts; vs_version = 'vs17' }
    $details = [PSCustomObject]@{ phpSemver = 'master'; baseUrl = 'https://example.invalid'; fallbackBaseUrl = 'https://example.invalid/fallback' }
    $receipt = @{}
    Push-Location $fixture.Working
    try {
        if ($Role -eq 'runtime') {
            $result = @(Get-PhpBuild $config $details $fixture.Local -ConsumptionReceipt $receipt -ReceiptRole runtime)
        } else {
            $result = @(Get-PhpDevelBuild $config $details $fixture.Local -ConsumptionReceipt $receipt -ReceiptRole devel)
        }
    } finally {
        Pop-Location
    }
    Assert-True ($result.Count -eq 1) 'Master helper must retain a single path result'
    Assert-True ($receipt[$Role].filename -eq $actualName) 'Master helper did not select the actual local core name'
    Assert-True ($receipt[$Role].source -eq 'local') 'Master helper fell back to an independent download'
}

function Assert-MasterMissingRejected {
    param([ValidateSet('runtime', 'devel')] [string] $Role)
    $fixture = New-HelperFixture $Role
    $config = [PSCustomObject]@{ php_version = 'master'; arch = 'x64'; ts = 'nts'; vs_version = 'vs17' }
    $details = [PSCustomObject]@{ phpSemver = 'master'; baseUrl = 'https://example.invalid'; fallbackBaseUrl = 'https://example.invalid/fallback' }
    Push-Location $fixture.Working
    try {
        if ($Role -eq 'runtime') {
            Get-PhpBuild $config $details $fixture.Local -ConsumptionReceipt @{} -ReceiptRole runtime | Out-Null
        } else {
            Get-PhpDevelBuild $config $details $fixture.Local -ConsumptionReceipt @{} -ReceiptRole devel | Out-Null
        }
    } catch {
        Assert-True ($_.Exception.Message -match 'refusing an independent download') 'Master mismatch raised the wrong error'
        return
    } finally {
        Pop-Location
    }
    throw 'Master helper unexpectedly fell back to download'
}

function Assert-MasterAmbiguousRejected {
    param([ValidateSet('runtime', 'devel')] [string] $Role)
    $fixture = New-HelperFixture $Role
    $prefix = if ($Role -eq 'runtime') { 'php-' } else { 'php-devel-pack-' }
    foreach ($version in '8.6.0-dev-a', '8.6.0-dev-b') {
        New-ZipFile -Path (Join-Path $fixture.Local ($prefix + $version + '-nts-Win32-vs17-x64.zip')) -Content $version
    }
    $config = [PSCustomObject]@{ php_version = 'master'; arch = 'x64'; ts = 'nts'; vs_version = 'vs17' }
    $details = [PSCustomObject]@{ phpSemver = 'master'; baseUrl = 'https://example.invalid'; fallbackBaseUrl = 'https://example.invalid/fallback' }
    Push-Location $fixture.Working
    try {
        if ($Role -eq 'runtime') {
            Get-PhpBuild $config $details $fixture.Local -ConsumptionReceipt @{} -ReceiptRole runtime | Out-Null
        } else {
            Get-PhpDevelBuild $config $details $fixture.Local -ConsumptionReceipt @{} -ReceiptRole devel | Out-Null
        }
    } catch {
        Assert-True ($_.Exception.Message -match 'Multiple local PHP') 'Ambiguous master host raised the wrong error'
        return
    } finally {
        Pop-Location
    }
    throw 'Ambiguous master host unexpectedly selected one ZIP'
}

Invoke-TestCase 'runtime uses the exact local ZIP' {
    Invoke-Helper runtime local
}
Invoke-TestCase 'devel uses the exact local ZIP' {
    Invoke-Helper devel local
}
Invoke-TestCase 'runtime local miss uses primary bytes rather than same-named local bytes' {
    Invoke-Helper runtime primary 'primary-bytes'
}
Invoke-TestCase 'devel primary failure records the actual fallback bytes' {
    Invoke-Helper devel fallback 'fallback-bytes'
}
Invoke-TestCase 'master runtime discovers the unique actual local core ZIP' {
    Invoke-MasterHelper runtime
}
Invoke-TestCase 'master devel discovers the unique actual local core ZIP' {
    Invoke-MasterHelper devel
}
Invoke-TestCase 'master runtime selects TS without swallowing an NTS competitor' {
    Invoke-MasterHelper runtime ts
}
Invoke-TestCase 'master devel selects TS without swallowing an NTS competitor' {
    Invoke-MasterHelper devel ts
}
Invoke-TestCase 'master runtime refuses an independent core download when the provided host is absent' {
    Assert-MasterMissingRejected runtime
}
Invoke-TestCase 'master devel refuses an independent core download when the provided host is absent' {
    Assert-MasterMissingRejected devel
}
Invoke-TestCase 'master runtime ambiguity is rejected rather than guessed' {
    Assert-MasterAmbiguousRejected runtime
}
Invoke-TestCase 'master devel ambiguity is rejected rather than guessed' {
    Assert-MasterAmbiguousRejected devel
}

function Get-PhpSdk { }
function Get-ExtensionConfig {
    param($Extension, $ExtensionRef, $PhpVersion, $Arch, $Ts, $VsVersion, $VsToolset)
    return [PSCustomObject]@{ name = $Extension; ref = $ExtensionRef; php_version = $PhpVersion; arch = $Arch; ts = $Ts; vs_version = $VsVersion; vs_toolset = $VsToolset }
}
function Get-PhpBuildDetails { param($Config) return [PSCustomObject]@{ phpSemver = '8.4.27'; baseUrl = 'primary'; fallbackBaseUrl = 'fallback' } }
function Get-PhpBuild {
    param($Config, $BuildDetails, $PhpBuildPath, $ConsumptionReceipt, $ReceiptRole)
    $ConsumptionReceipt.runtime = [ordered]@{ role = 'runtime'; filename = 'runtime.zip'; bytes = 1; sha256 = ('1' * 64); source = 'local' }
    return 'php-bin'
}
function Get-PhpDevelBuild {
    param($Config, $BuildDetails, $PhpBuildPath, $ConsumptionReceipt, $ReceiptRole)
    $ConsumptionReceipt.devel = [ordered]@{ role = 'devel'; filename = 'devel.zip'; bytes = 1; sha256 = ('2' * 64); source = 'primary'; url = 'https://downloads.php.net/~windows/releases/devel.zip' }
    return 'php-dev'
}
function Add-Dependencies { param($Config, $Prefix) }
. ([ScriptBlock]::Create([IO.File]::ReadAllText((Join-Path $SourceRoot 'private\Add-BuildRequirements.ps1'))))

Invoke-TestCase 'build requirements attaches both exact inputs to the returned Config object' {
    $config = Add-BuildRequirements -Extension demo -ExtensionRef 1.2.3 -PhpVersion 8.4 -Arch x64 -Ts nts -VsVersion vs17 -VsToolset 14.44.35207
    Assert-True (@($config).Count -eq 1) 'BuildRequirements leaked the devel path into its success stream'
    Assert-True ($config -is [PSCustomObject]) 'BuildRequirements result changed shape'
    Assert-True ($config.name -eq 'demo') 'Config result changed'
    Assert-True ($config.core_consumption_inputs.runtime.sha256 -eq ('1' * 64)) 'Runtime input was not attached'
    Assert-True ($config.core_consumption_inputs.devel.sha256 -eq ('2' * 64)) 'Devel input was not attached'
    Assert-True ($config.requested_ref -eq '1.2.3') 'Requested ref was not retained'
}

. ([ScriptBlock]::Create([IO.File]::ReadAllText((Join-Path $SourceRoot 'private\Add-Package.ps1'))))

function Set-GAGroup { param([string] $State) }

function New-PackageFixture {
    param([bool] $WithDll = $true)
    $root = Join-Path $FixtureRoot ([guid]::NewGuid().ToString('N'))
    $release = Join-Path $root 'Release'
    New-Item -ItemType Directory -Path $release -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $root 'build-demo.txt'), 'compile log', (New-Object Text.UTF8Encoding($false)))
    if ($WithDll) {
        [IO.File]::WriteAllBytes((Join-Path $release 'php_demo.dll'), [Text.Encoding]::ASCII.GetBytes('native-dll'))
        [IO.File]::WriteAllBytes((Join-Path $release 'php_demo.pdb'), [Text.Encoding]::ASCII.GetBytes('symbols'))
    }
    $runtimePath = Join-Path $root 'runtime-core.zip'
    $develPath = Join-Path $root 'devel-core.zip'
    New-ZipFile -Path $runtimePath -Content 'runtime-core'
    New-ZipFile -Path $develPath -Content 'devel-core'
    $inputs = @{
        runtime = [ordered]@{ role = 'runtime'; filename = [IO.Path]::GetFileName($runtimePath); bytes = [long](Get-Item $runtimePath).Length; sha256 = (Get-Sha256 $runtimePath); source = 'local' }
        devel = [ordered]@{ role = 'devel'; filename = [IO.Path]::GetFileName($develPath); bytes = [long](Get-Item $develPath).Length; sha256 = (Get-Sha256 $develPath); source = 'primary'; url = 'https://downloads.php.net/~windows/releases/' + [IO.Path]::GetFileName($develPath) }
    }
    $config = [PSCustomObject]@{
        name = 'demo'; package_name = 'demo'; ref = '123'; requested_ref = 'refs/pull/123/merge'; php_version = '8.4.16'; arch = 'x64'; ts = 'nts'
        vs_version = 'vs17'; vs_toolset = '14.44.35207'; debug_symbols = $true; docs = @()
        build_directory = 'Release'; core_consumption_inputs = $inputs
    }
    return [PSCustomObject]@{ Root = $root; Config = $config }
}

function Invoke-Package {
    param([PSCustomObject] $Fixture)
    $previous = @{}
    foreach ($name in 'GITHUB_REPOSITORY','GITHUB_SHA','GITHUB_RUN_ID','GITHUB_RUN_ATTEMPT') {
        $previous[$name] = [Environment]::GetEnvironmentVariable($name)
    }
    $env:GITHUB_REPOSITORY = 'ServBay/PHP-Windows-Portable'
    $env:GITHUB_SHA = 'a' * 40
    $env:GITHUB_RUN_ID = '123'
    $env:GITHUB_RUN_ATTEMPT = '2'
    Push-Location $Fixture.Root
    try {
        Add-Package -Config $Fixture.Config
    } finally {
        Pop-Location
        foreach ($name in $previous.Keys) {
            [Environment]::SetEnvironmentVariable($name, $previous[$name])
        }
    }
}

Invoke-TestCase 'successful package writes a path-free receipt bound to the final ZIP outside archived members' {
    $fixture = New-PackageFixture
    $artifacts = Join-Path $fixture.Root 'artifacts'
    New-Item -ItemType Directory -Path $artifacts -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $artifacts 'consumed-core.json'), 'stale-success')
    [IO.File]::WriteAllText((Join-Path $artifacts 'consumed-core.json.tmp'), 'stale-temp-success')
    Invoke-Package $fixture
    $receiptPath = Join-Path $artifacts 'consumed-core.json'
    Assert-True (Test-Path $receiptPath) 'Receipt is missing'
    $receipt = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json
    $runtime = Get-ChildItem -LiteralPath $artifacts -Filter '*.zip' | Select-Object -First 1
    Assert-True ($receipt.schema -eq 'servbay.php-extension-consumed-core.v1') 'Schema mismatch'
    Assert-True ($receipt.request.php_version -eq '8.4') 'Full PHP version was not normalized to its series'
    Assert-True ($receipt.extension.ref -eq '123') 'Normalized output ref mismatch'
    Assert-True ($receipt.extension.requested_ref -eq 'refs/pull/123/merge') 'Requested ref mismatch'
    Assert-True ($receipt.output.filename -eq $runtime.Name) 'Output filename mismatch'
    Assert-True ($receipt.output.bytes -eq $runtime.Length) 'Output bytes mismatch'
    Assert-True ($receipt.output.sha256 -eq (Get-Sha256 $runtime.FullName)) 'Output SHA mismatch'
    Assert-True ($receipt.producer.run_id -eq 123 -and $receipt.producer.run_attempt -eq 2) 'Producer identity mismatch'
    Assert-True (-not ((Get-Content $receiptPath -Raw).Contains($fixture.Root))) 'Receipt leaked a host path'
    $zip = [System.IO.Compression.ZipFile]::OpenRead($runtime.FullName)
    try {
        Assert-True (-not ($zip.Entries.FullName -contains 'consumed-core.json')) 'Receipt entered runtime ZIP'
        Assert-True (-not ($zip.Entries.FullName -contains 'consumed-core.json.tmp')) 'Receipt temp entered runtime ZIP'
    } finally { $zip.Dispose() }
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $artifacts 'consumed-core.json.tmp'))) 'Receipt temp was not removed'
    $log = Get-ChildItem -LiteralPath (Join-Path $artifacts 'logs') -Filter '*.zip' | Select-Object -First 1
    $zip = [System.IO.Compression.ZipFile]::OpenRead($log.FullName)
    try { Assert-True (-not ($zip.Entries.FullName -contains 'consumed-core.json')) 'Receipt entered logs ZIP' } finally { $zip.Dispose() }
}

Invoke-TestCase 'failed packaging does not leave a successful receipt' {
    $fixture = New-PackageFixture -WithDll $false
    $failed = $false
    try { Invoke-Package $fixture } catch { $failed = $true }
    Assert-True $failed 'Packaging unexpectedly succeeded'
    Assert-True (-not (Test-Path (Join-Path $fixture.Root 'artifacts\consumed-core.json'))) 'Failed packaging left a receipt'
}

Invoke-TestCase 'prerelease PHP versions normalize to their real series' {
    $fixture = New-PackageFixture
    $fixture.Config.php_version = '8.5.0RC4'
    Invoke-Package $fixture
    $receipt = Get-Content -LiteralPath (Join-Path $fixture.Root 'artifacts\consumed-core.json') -Raw | ConvertFrom-Json
    Assert-True ($receipt.request.php_version -eq '8.5') 'Prerelease PHP version was not normalized to its series'
}

foreach ($path in (Get-ChildItem -Path (Join-Path $SourceRoot 'private') -Filter '*.ps1')) {
    $tokens = $null
    $errors = $null
    [Management.Automation.Language.Parser]::ParseInput([IO.File]::ReadAllText($path.FullName), $path.FullName, [ref]$tokens, [ref]$errors) | Out-Null
    Assert-True ($errors.Count -eq 0) ("AST error in " + $path.Name + ": " + ($errors.Message -join '; '))
}

Write-TestResult ("SUMMARY: TotalCount={0}; PassedCount={1}; FailedCount={2}" -f $script:Seen, $script:Passed, $script:Failed)
if ($script:Failed -gt 0) { exit 1 }
