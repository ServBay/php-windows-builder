function Invoke-PhpBuild {
    <#
    .SYNOPSIS
        Build PHP.
    .PARAMETER PhpVersion
        PHP Version
    .PARAMETER Arch
        PHP Architecture
    .PARAMETER Ts
        PHP Build Type
    #>
    [OutputType()]
    param (
        [Parameter(Mandatory = $false, Position=0, HelpMessage='PHP Version')]
        [string] $PhpVersion = '',
        [Parameter(Mandatory = $true, Position=1, HelpMessage='PHP Architecture')]
        [ValidateNotNull()]
        [ValidateSet('x86', 'x64', 'arm64')]
        [string] $Arch,
        [Parameter(Mandatory = $true, Position=2, HelpMessage='PHP Build Type')]
        [ValidateNotNull()]
        [ValidateSet('nts', 'ts')]
        [string] $Ts,
        [Parameter(Mandatory = $false, Position=3, HelpMessage='SDK build branch for deps/CRT; set to master to build a pre-GA source against master deps')]
        [string] $BuildBranch = ''
    )
    begin {
    }
    process {
        Set-NetSecurityProtocolType
        $fetchSrc = $True
        if($null -eq $PhpVersion -or $PhpVersion -eq '') {
            $fetchSrc = $False
            $PhpVersion = Get-SourcePhpVersion
        }
        # CRT/deps come from the build branch when overridden (e.g. build a pre-GA
        # tag against master's SDK deps, since the tag's own branch has no published
        # deps yet); otherwise they come from the PHP version itself.
        $vsRef = if ($BuildBranch) { $BuildBranch } else { $PhpVersion }
        $VsConfig = (Get-VsVersion -PhpVersion $vsRef -Arch $Arch)
        if($null -eq $VsConfig.vs) {
            throw "PHP version $vsRef is not supported."
        }
        # libsdk otherwise guesses the SDK branch from the source's php_version.h;
        # pin it to the build branch so a pre-GA source resolves deps/CRT from an
        # available branch (libsdk honors master via this env in guessCurrentBranchName).
        if ($BuildBranch) {
            $env:PHP_RMTOOLS_PHP_BUILD_BRANCH = $BuildBranch
        } elseif ($Arch -eq 'arm64' -and $PhpVersion -match '^(\d+)\.(\d+)') {
            $armMaj = [int]$Matches[1]
            $armMin = [int]$Matches[2]
            if ($armMaj -lt 8 -or ($armMaj -eq 8 -and $armMin -lt 2)) {
                # Earliest upstream php-sdk/deps arm64 series is 8.2 (vs16/arm64).
                $env:PHP_RMTOOLS_PHP_BUILD_BRANCH = '8.2'
            }
        }

        $currentDirectory = (Get-Location).Path

        $tempDirectory = [System.IO.Path]::GetTempPath()

        $buildDirectory = [System.IO.Path]::Combine($tempDirectory, ("php-" + [System.Guid]::NewGuid().ToString()))

        New-Item "$buildDirectory" -ItemType "directory" -Force > $null 2>&1

        Set-Location "$buildDirectory"

        Add-BuildRequirements -PhpVersion $PhpVersion -Arch $Arch -FetchSrc:$fetchSrc

        Copy-Item -Path $PSScriptRoot\..\config -Destination . -Recurse
        $buildPath = "$buildDirectory\config\$($VsConfig.vs)\$Arch\php-$PhpVersion"
        $sourcePath = "$buildDirectory\php-$PhpVersion-src"
        if(-not($fetchSrc)) {
            $sourcePath = $currentDirectory
        }
        Move-Item $sourcePath $buildPath
        Set-Location "$buildPath"

        # Vendored security backports for releases upstream no longer patches.
        # Matched on the upstream x.y.z, so mainstream versions build unmodified.
        Invoke-PhpSecurityPatch -PhpVersion $PhpVersion

        # PHP 8.5+ libbcmath xsse.h uses GCC vector compound literals and inline asm
        # under _M_ARM64 which MSVC ARM64 does not support; disable NEON SIMD under
        # _MSC_VER so libbcmath uses its portable scalar C fallback cleanly.
        if ($Arch -eq 'arm64') {
            foreach ($simdPath in @("ext\bcmath\libbcmath\src\xsse.h", "Zend\zend_simd.h")) {
                if (Test-Path $simdPath) {
                    $simdText = [System.IO.File]::ReadAllText((Resolve-Path $simdPath))
                    if ($simdText.Contains('defined(__aarch64__) || defined(_M_ARM64)')) {
                        $simdText = $simdText.Replace('defined(__aarch64__) || defined(_M_ARM64)', 'defined(__aarch64__) || (defined(_M_ARM64) && !defined(_MSC_VER))')
                        [System.IO.File]::WriteAllText((Resolve-Path $simdPath), $simdText)
                        Write-Host "Patched $simdPath to use scalar C fallback on MSVC ARM64"
                    }
                }
            }
        }

        if ($Arch -eq 'arm64') {
            $confutilsPath = "win32\build\confutils.js"
            if (Test-Path $confutilsPath) {
                $cuText = [System.IO.File]::ReadAllText((Resolve-Path $confutilsPath))
                $cuChanged = $false
                if ($cuText.Contains('if (version.match(/x64/))') -and -not $cuText.Contains('ARM64')) {
                    $cuText = $cuText.Replace('if (version.match(/x64/))', 'if (version.match(/x64|ARM64/i))')
                    $cuChanged = $true
                    Write-Host "Patched win32/build/confutils.js to recognize ARM64 as 64-bit"
                }
                if (-not $cuText.Contains("TARGET_ARCH == 'arm64'") -and $cuText.Contains('if ("no" == PHP_NATIVE_INTRINSICS || "yes" == PHP_NATIVE_INTRINSICS)')) {
                    $cuText = $cuText.Replace(
                        'if ("no" == PHP_NATIVE_INTRINSICS || "yes" == PHP_NATIVE_INTRINSICS)',
                        'configure_subst.Add("PHP_SIMD_SCALE", "NEON"); return; if ("no" == PHP_NATIVE_INTRINSICS || "yes" == PHP_NATIVE_INTRINSICS)'
                    )
                    $cuChanged = $true
                    Write-Host "Patched win32/build/confutils.js to skip x86 SSE2 intrinsics on ARM64"
                }
                if ($cuChanged) {
                    [System.IO.File]::WriteAllText((Resolve-Path $confutilsPath), $cuText)
                }
            }
            # Backport PHP 8.2 armasm64 fiber assembly for PHP 8.1 on Windows ARM64
            if ((Test-Path "Zend\zend_fibers.c") -and -not (Test-Path "Zend\asm\jump_arm64_aapcs_pe_armasm.asm")) {
                $fiberResDir = Join-Path $PSScriptRoot "..\resources\arm64-fiber"
                Copy-Item (Join-Path $fiberResDir "jump_arm64_aapcs_pe_armasm.asm") "Zend\asm\" -Force
                Copy-Item (Join-Path $fiberResDir "make_arm64_aapcs_pe_armasm.asm") "Zend\asm\" -Force
                $cfgPath = "win32\build\config.w32"
                if (Test-Path $cfgPath) {
                    $cfgText = [System.IO.File]::ReadAllText((Resolve-Path $cfgPath))
                    $cfgText = $cfgText.Replace("var FIBER_ASSEMBLER = X64 ? PATH_PROG('ML64') : PATH_PROG('ML');", "var FIBER_ASSEMBLER = PATH_PROG('armasm64');")
                    $cfgText = $cfgText.Replace("ADD_FLAG('LDFLAGS', '`$(BUILD_DIR)\Zend\jump_' + FIBER_ASM_ARCH + '_ms_pe_masm.obj');", "ADD_FLAG('LDFLAGS', '`$(BUILD_DIR)\Zend\jump_arm64_aapcs_pe_armasm.obj');")
                    $cfgText = $cfgText.Replace("ADD_FLAG('LDFLAGS', '`$(BUILD_DIR)\Zend\make_' + FIBER_ASM_ARCH + '_ms_pe_masm.obj');", "ADD_FLAG('LDFLAGS', '`$(BUILD_DIR)\Zend\make_arm64_aapcs_pe_armasm.obj');")
                    [System.IO.File]::WriteAllText((Resolve-Path $cfgPath), $cfgText)
                }
                $fragPath = "win32\build\Makefile.frag.w32"
                if (Test-Path $fragPath) {
                    $armFrag = @"
`$(BUILD_DIR)\Zend\jump_arm64_aapcs_pe_armasm.obj: Zendsm\jump_arm64_aapcs_pe_armasm.asm
`t`$(FIBER_ASSEMBLER) -nologo -machine ARM64 -o `$(BUILD_DIR)\Zend\jump_arm64_aapcs_pe_armasm.obj Zendsm\jump_arm64_aapcs_pe_armasm.asm

`$(BUILD_DIR)\Zend\make_arm64_aapcs_pe_armasm.obj: Zendsm\make_arm64_aapcs_pe_armasm.asm
`t`$(FIBER_ASSEMBLER) -nologo -machine ARM64 -o `$(BUILD_DIR)\Zend\make_arm64_aapcs_pe_armasm.obj Zendsm\make_arm64_aapcs_pe_armasm.asm

`$(BUILD_DIR)\`$(PHPDLL): `$(BUILD_DIR)\Zend\jump_arm64_aapcs_pe_armasm.obj `$(BUILD_DIR)\Zend\make_arm64_aapcs_pe_armasm.obj
"@
                    [System.IO.File]::WriteAllText((Resolve-Path $fragPath), $armFrag)
                }
                Write-Host "Backported ARM64 armasm64 fiber assembly for PHP 8.1"
            }
        }

        # PHP 8.6 removed XtOffsetOf from Zend/zend_portability.h; restore it (guarded)
        # so the compiled devel pack ships it and PECL extensions that include this
        # header keep building. Versions that still define it are unaffected.
        $zpHeader = "Zend\zend_portability.h"
        if ((Test-Path $zpHeader) -and -not (Select-String -Path $zpHeader -SimpleMatch 'define XtOffsetOf' -Quiet)) {
            Add-Content -Path $zpHeader -Value "`n#ifndef XtOffsetOf`n# define XtOffsetOf(s_type, field) offsetof(s_type, field)`n#endif"
        }

        # brotli/zstd are only in the deps bundle from 8.2 on; naming them on
        # older branches fails the final link with
        #   LINK : fatal error LNK1181: cannot open input file 'brotlidec.lib'
        # The runner reads this to decide which extra libs to request.
        $featureMinor = [int](($PhpVersion -split '\.')[1])
        $featureMajor = [int](($PhpVersion -split '\.')[0])
        $env:PHP_BUILD_NEEDS_BROTLI = if ($featureMajor -gt 8 -or ($featureMajor -eq 8 -and $featureMinor -ge 2)) { "1" } else { "0" }

        New-Item "..\obj" -ItemType "directory" > $null 2>&1
        Copy-Item "..\config.$Ts.bat"

        $task = "$PSScriptRoot\..\runner\task-$Ts.bat"

        & "$buildDirectory\php-sdk\phpsdk-starter.bat" -c $VsConfig.vs -a $Arch -s $VsConfig.toolset -t $task
        if (-not $?) {
            throw "build failed with errorlevel $LastExitCode"
        }

        $artifacts = if ($Ts -eq "ts") {"..\obj\Release_TS\php-*.zip"} else {"..\obj\Release\php-*.zip"}
        New-Item "$currentDirectory\artifacts" -ItemType "directory" -Force > $null 2>&1
        xcopy $artifacts "$currentDirectory\artifacts\*"
        Move-Item "$buildDirectory\php-$PhpVersion-src.zip" "$currentDirectory\artifacts\"

        Set-Location "$currentDirectory"
    }
    end {
    }
}