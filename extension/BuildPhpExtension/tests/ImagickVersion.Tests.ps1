param(
    [string] $PatchPath = "$PSScriptRoot\..\patches\imagick.ps1",
    [string] $FixtureRoot = (Join-Path ([IO.Path]::GetTempPath()) ('ImagickVersion-' + [guid]::NewGuid().ToString('N'))),
    [int] $FirstCase = 1,
    [int] $LastCase = [int]::MaxValue
)

$PatchPath = (Resolve-Path $PatchPath).Path

$ErrorActionPreference = 'Stop'
$script:ImagickPassed = 0
$script:ImagickFailed = 0
$script:ImagickSeen = 0
$TestDrive = $FixtureRoot
New-Item -ItemType Directory -Path $TestDrive -Force | Out-Null
$script:ImagickReport = Join-Path $TestDrive 'results.log'
[IO.File]::WriteAllText($script:ImagickReport, '')

function Write-ImagickResult {
    param([string] $Message)
    [IO.File]::AppendAllText($script:ImagickReport, $Message + [Environment]::NewLine)
    [Console]::WriteLine($Message)
}

function Assert-Imagick {
    param(
        [Parameter(ValueFromPipeline = $true)] $Actual,
        [string] $Operator,
        $Expected
    )
    process {
        $valid = switch ($Operator) {
            'Equal' { $Actual -ceq $Expected }
            'NotEqual' { $Actual -cne $Expected }
            'Match' { $Actual -match $Expected }
        }
        if (-not $valid) {
            throw "Expected [$Actual] to satisfy $Operator [$Expected]"
        }
    }
}

function Invoke-ImagickCase {
    param([string] $Name, [scriptblock] $Body)
    $script:ImagickSeen++
    if ($script:ImagickSeen -lt $FirstCase -or $script:ImagickSeen -gt $LastCase) {
        return
    }
    try {
        & $Body
        $script:ImagickPassed++
        Write-ImagickResult "PASS: $Name"
    } catch {
        $script:ImagickFailed++
        Write-ImagickResult "FAIL: $Name :: $($_.Exception.Message)"
    }
}


function New-ImagickFixture {
    param(
        [string] $Header = '#define PHP_IMAGICK_VERSION "@PACKAGE_VERSION@"',
        [string] $Metadata = '<package xmlns="http://pear.php.net/dtd/package-2.0"><name>imagick</name><version><release>3.8.1</release><api>3.8.0</api></version></package>',
        [string] $Source = ''
    )
    $fixture = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $fixture | Out-Null
    $encoding = New-Object System.Text.UTF8Encoding($false)
    if ($null -ne $Header -and $Header -ne '') {
        [IO.File]::WriteAllText((Join-Path $fixture 'php_imagick.h'), $Header, $encoding)
    }
    if ($null -ne $Metadata -and $Metadata -ne '') {
        [IO.File]::WriteAllText((Join-Path $fixture 'package.xml'), $Metadata, $encoding)
    }
    if ($Source -ne '') {
        [IO.File]::WriteAllText((Join-Path $fixture 'imagick.c'), $Source, $encoding)
    }
    return $fixture
}

function Invoke-ImagickPatch {
    param([string] $Fixture, [string] $PhpVersion = '8.2', [string] $Ref = '9.9.9')
    $ErrorActionPreference = 'Continue'
    $previousPhp = $env:PHP_VERSION_FOR_PATCHES
    $previousRef = $env:GITHUB_REF_NAME
    try {
        $env:PHP_VERSION_FOR_PATCHES = $PhpVersion
        $env:GITHUB_REF_NAME = $Ref
        Push-Location $Fixture
        try {
            $escapedPatch = $PatchPath.Replace("'", "''")
            $escapedFixture = $Fixture.Replace("'", "''")
            $command = "`$ErrorActionPreference = 'Stop'; `$ProgressPreference = 'SilentlyContinue'; Set-Location -LiteralPath '$escapedFixture'; try { & ([scriptblock]::Create([IO.File]::ReadAllText('$escapedPatch'))) 6>`$null } catch { [Console]::Error.WriteLine(`$_.Exception.Message); exit 1 }"
            $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
            $output = & powershell.exe -NoProfile -NonInteractive -EncodedCommand $encoded 2>&1
            return [PSCustomObject]@{ ExitCode = $LASTEXITCODE; Output = ($output -join "`n") }
        } finally {
            Pop-Location
        }
    } finally {
        $env:PHP_VERSION_FOR_PATCHES = $previousPhp
        $env:GITHUB_REF_NAME = $previousRef
    }
}

& {
    Invoke-ImagickCase 'uses package release rather than the environment ref on PHP 8.2' {
        $fixture = New-ImagickFixture
        (Invoke-ImagickPatch $fixture).ExitCode | Assert-Imagick -Operator Equal -Expected 0
        [IO.File]::ReadAllText((Join-Path $fixture 'php_imagick.h')) | Assert-Imagick -Operator Equal -Expected '#define PHP_IMAGICK_VERSION "3.8.1"'
    }

    Invoke-ImagickCase 'normalizes the version on master before applying compatibility fixes' {
        $fixture = New-ImagickFixture
        (Invoke-ImagickPatch $fixture 'master').ExitCode | Assert-Imagick -Operator Equal -Expected 0
        [IO.File]::ReadAllText((Join-Path $fixture 'php_imagick.h')) | Assert-Imagick -Operator Equal -Expected '#define PHP_IMAGICK_VERSION "3.8.1"'
    }

    Invoke-ImagickCase 'normalizes the version even when the PHP version cannot be parsed' {
        $fixture = New-ImagickFixture
        (Invoke-ImagickPatch $fixture 'unknown').ExitCode | Assert-Imagick -Operator Equal -Expected 0
        [IO.File]::ReadAllText((Join-Path $fixture 'php_imagick.h')) | Assert-Imagick -Operator Equal -Expected '#define PHP_IMAGICK_VERSION "3.8.1"'
    }

    Invoke-ImagickCase 'preserves LF, comments, other macros and UTF8 bytes, and is idempotent' {
        $header = "/* @PACKAGE_VERSION@ */`n/*`n#define PHP_IMAGICK_VERSION `"@PACKAGE_VERSION@`"`n*/`n# define PHP_IMAGICK_VERSION `"@PACKAGE_VERSION@`" // release`n#define OTHER_VERSION `"@PACKAGE_VERSION@`"`n/* caf$([char]0xe9) */`n"
        $expected = "/* @PACKAGE_VERSION@ */`n/*`n#define PHP_IMAGICK_VERSION `"@PACKAGE_VERSION@`"`n*/`n# define PHP_IMAGICK_VERSION `"3.8.1`" // release`n#define OTHER_VERSION `"@PACKAGE_VERSION@`"`n/* caf$([char]0xe9) */`n"
        $fixture = New-ImagickFixture -Header $header
        (Invoke-ImagickPatch $fixture).ExitCode | Assert-Imagick -Operator Equal -Expected 0
        [IO.File]::ReadAllText((Join-Path $fixture 'php_imagick.h')) | Assert-Imagick -Operator Equal -Expected $expected
        $encoding = New-Object System.Text.UTF8Encoding($false)
        [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $fixture 'php_imagick.h'))) | Assert-Imagick -Operator Equal -Expected ([Convert]::ToBase64String($encoding.GetBytes($expected)))
        $firstHash = (Get-FileHash (Join-Path $fixture 'php_imagick.h')).Hash
        (Invoke-ImagickPatch $fixture).ExitCode | Assert-Imagick -Operator Equal -Expected 0
        (Get-FileHash (Join-Path $fixture 'php_imagick.h')).Hash | Assert-Imagick -Operator Equal -Expected $firstHash
    }

    Invoke-ImagickCase 'preserves CRLF and an absent final newline' {
        $fixture = New-ImagickFixture -Header "// release`r`n#define PHP_IMAGICK_VERSION `"@PACKAGE_VERSION@`"`r`n#define KEEP 1"
        (Invoke-ImagickPatch $fixture).ExitCode | Assert-Imagick -Operator Equal -Expected 0
        [IO.File]::ReadAllText((Join-Path $fixture 'php_imagick.h')) | Assert-Imagick -Operator Equal -Expected "// release`r`n#define PHP_IMAGICK_VERSION `"3.8.1`"`r`n#define KEEP 1"
    }

    Invoke-ImagickCase 'accepts a PECL prerelease from metadata' {
        $fixture = New-ImagickFixture -Metadata '<package><name>imagick</name><version><release>3.8.0RC1</release></version></package>'
        (Invoke-ImagickPatch $fixture).ExitCode | Assert-Imagick -Operator Equal -Expected 0
        [IO.File]::ReadAllText((Join-Path $fixture 'php_imagick.h')) | Assert-Imagick -Operator Equal -Expected '#define PHP_IMAGICK_VERSION "3.8.0RC1"'
    }

    Invoke-ImagickCase 'leaves a concrete PECL header byte-identical without package.xml' {
        $fixture = New-ImagickFixture -Header '#define PHP_IMAGICK_VERSION "3.7.0"' -Metadata ''
        $before = (Get-FileHash (Join-Path $fixture 'php_imagick.h')).Hash
        (Invoke-ImagickPatch $fixture).ExitCode | Assert-Imagick -Operator Equal -Expected 0
        (Get-FileHash (Join-Path $fixture 'php_imagick.h')).Hash | Assert-Imagick -Operator Equal -Expected $before
    }

    Invoke-ImagickCase 'does not read invalid metadata for a concrete PECL header' {
        $fixture = New-ImagickFixture -Header '#define PHP_IMAGICK_VERSION "3.7.0"' -Metadata '<broken'
        (Invoke-ImagickPatch $fixture).ExitCode | Assert-Imagick -Operator Equal -Expected 0
        [IO.File]::ReadAllText((Join-Path $fixture 'php_imagick.h')) | Assert-Imagick -Operator Equal -Expected '#define PHP_IMAGICK_VERSION "3.7.0"'
    }

    Invoke-ImagickCase 'keeps the existing compatibility behavior when the header is absent' {
        $fixture = New-ImagickFixture -Header '' -Metadata '' -Source '#include "Zend/zend_smart_string.h"'
        (Invoke-ImagickPatch $fixture).ExitCode | Assert-Imagick -Operator Equal -Expected 0
        [IO.File]::ReadAllText((Join-Path $fixture 'imagick.c')) | Assert-Imagick -Operator Equal -Expected "#include `"Zend/zend_smart_string.h`"`n#include `"zend_smart_str.h`""
    }

    Invoke-ImagickCase 'ignores commented macros when no actual version macro exists' {
        $header = "/*`n#define PHP_IMAGICK_VERSION `"@PACKAGE_VERSION@`"`n*/`n#define OTHER_VERSION `"@PACKAGE_VERSION@`""
        $fixture = New-ImagickFixture -Header $header -Metadata ''
        (Invoke-ImagickPatch $fixture).ExitCode | Assert-Imagick -Operator Equal -Expected 0
        [IO.File]::ReadAllText((Join-Path $fixture 'php_imagick.h')) | Assert-Imagick -Operator Equal -Expected $header
    }

    Invoke-ImagickCase 'rejects duplicate actual version macros without changing the header' {
        $header = "#define PHP_IMAGICK_VERSION `"@PACKAGE_VERSION@`"`n#define PHP_IMAGICK_VERSION `"3.7.0`""
        $fixture = New-ImagickFixture -Header $header
        $result = Invoke-ImagickPatch $fixture
        $result.ExitCode | Assert-Imagick -Operator NotEqual -Expected 0
        $result.Output | Assert-Imagick -Operator Match -Expected 'PHP_IMAGICK_VERSION'
        [IO.File]::ReadAllText((Join-Path $fixture 'php_imagick.h')) | Assert-Imagick -Operator Equal -Expected $header
    }

    $invalidMetadata = @(
        @{ Name = 'missing metadata'; Xml = '' },
        @{ Name = 'malformed XML'; Xml = '<package' },
        @{ Name = 'wrong package name'; Xml = '<package><name>other</name><version><release>3.8.1</release></version></package>' },
        @{ Name = 'missing release'; Xml = '<package><name>imagick</name><version><api>3.8.1</api></version></package>' },
        @{ Name = 'empty release'; Xml = '<package><name>imagick</name><version><release /></version></package>' },
        @{ Name = 'placeholder release'; Xml = '<package><name>imagick</name><version><release>@PACKAGE_VERSION@</release></version></package>' },
        @{ Name = 'quote in release'; Xml = '<package><name>imagick</name><version><release>3.8.1&quot;</release></version></package>' },
        @{ Name = 'newline in release'; Xml = "<package><name>imagick</name><version><release>3.8.`n1</release></version></package>" },
        @{ Name = 'nonversion release'; Xml = '<package><name>imagick</name><version><release>master</release></version></package>' }
    )
    foreach ($case in $invalidMetadata) {
        Invoke-ImagickCase "rejects $($case.Name) without leaving a fake successful version" {
            $fixture = New-ImagickFixture -Metadata $case.Xml
            $result = Invoke-ImagickPatch $fixture
            $result.ExitCode | Assert-Imagick -Operator NotEqual -Expected 0
            $result.Output | Assert-Imagick -Operator Match -Expected 'package.xml'
            [IO.File]::ReadAllText((Join-Path $fixture 'php_imagick.h')) | Assert-Imagick -Operator Equal -Expected '#define PHP_IMAGICK_VERSION "@PACKAGE_VERSION@"'
        }
    }
}

& {
    Invoke-ImagickCase 'adds the current smart string include on PHP 8.2 and retains php_strtolower' {
        $fixture = New-ImagickFixture -Source "#include `"Zend/zend_smart_string.h`"`nphp_strtolower(value);"
        (Invoke-ImagickPatch $fixture).ExitCode | Assert-Imagick -Operator Equal -Expected 0
        [IO.File]::ReadAllText((Join-Path $fixture 'imagick.c')) | Assert-Imagick -Operator Equal -Expected "#include `"Zend/zend_smart_string.h`"`n#include `"zend_smart_str.h`"`nphp_strtolower(value);"
    }

    Invoke-ImagickCase 'adds the fallback smart string include on PHP 8.1' {
        $fixture = New-ImagickFixture -Source '#include "ext/standard/php_smart_string.h"'
        (Invoke-ImagickPatch $fixture '8.1').ExitCode | Assert-Imagick -Operator Equal -Expected 0
        [IO.File]::ReadAllText((Join-Path $fixture 'imagick.c')) | Assert-Imagick -Operator Equal -Expected "#include `"ext/standard/php_smart_string.h`"`n#include `"zend_smart_str.h`""
    }

    Invoke-ImagickCase 'replaces php_strtolower and adds the include on master without duplication' {
        $fixture = New-ImagickFixture -Source "#include `"Zend/zend_smart_string.h`"`nphp_strtolower(value);"
        (Invoke-ImagickPatch $fixture 'master').ExitCode | Assert-Imagick -Operator Equal -Expected 0
        $expected = "#include `"Zend/zend_smart_string.h`"`n#include `"zend_smart_str.h`"`nzend_str_tolower(value);"
        [IO.File]::ReadAllText((Join-Path $fixture 'imagick.c')) | Assert-Imagick -Operator Equal -Expected $expected
        (Invoke-ImagickPatch $fixture 'master').ExitCode | Assert-Imagick -Operator Equal -Expected 0
        [IO.File]::ReadAllText((Join-Path $fixture 'imagick.c')) | Assert-Imagick -Operator Equal -Expected $expected
    }

    Invoke-ImagickCase 'does not change compatibility code when PHP cannot be parsed' {
        $source = "#include `"Zend/zend_smart_string.h`"`nphp_strtolower(value);"
        $fixture = New-ImagickFixture -Source $source
        (Invoke-ImagickPatch $fixture 'unknown').ExitCode | Assert-Imagick -Operator Equal -Expected 0
        [IO.File]::ReadAllText((Join-Path $fixture 'imagick.c')) | Assert-Imagick -Operator Equal -Expected $source
    }

    Invoke-ImagickCase 'does not change compatibility code for PHP 8.0' {
        $source = "#include `"Zend/zend_smart_string.h`"`nphp_strtolower(value);"
        $fixture = New-ImagickFixture -Source $source
        (Invoke-ImagickPatch $fixture '8.0').ExitCode | Assert-Imagick -Operator Equal -Expected 0
        [IO.File]::ReadAllText((Join-Path $fixture 'imagick.c')) | Assert-Imagick -Operator Equal -Expected $source
    }
}

Write-ImagickResult ('TEST_RESULT=' + ([PSCustomObject]@{
    TotalCount = $script:ImagickPassed + $script:ImagickFailed
    PassedCount = $script:ImagickPassed
    FailedCount = $script:ImagickFailed
} | ConvertTo-Json -Compress))
exit ([int]($script:ImagickFailed -gt 0))
