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
                if ($cuText.Contains('Dnsapi.lib psapi.lib")') -and -not $cuText.Contains('bcrypt.lib')) {
                    $cuText = $cuText.Replace('Dnsapi.lib psapi.lib")', 'Dnsapi.lib psapi.lib bcrypt.lib")')
                    $cuChanged = $true
                    Write-Host "Patched win32/build/confutils.js to link bcrypt.lib on PHP <=7.1 ARM64"
                }
                if ($cuChanged) {
                    [System.IO.File]::WriteAllText((Resolve-Path $confutilsPath), $cuText)
                }
            }
            # Backport PHP 8.1+ phpize.js.in fix: initialize `n = "";` before MODULES.Add(n, item)
            # (on Windows 11 ARM64 cscript/JScript, MODULES.Add(undefined, item) drops root config.w32)
            $phpizeJsIn = "win32\build\phpize.js.in"
            if (Test-Path $phpizeJsIn) {
                $pjText = [System.IO.File]::ReadAllText((Resolve-Path $phpizeJsIn))
                if (-not $pjText.Contains('n = "";') -and $pjText.Contains('item = new Module_Item(n, c, dir_line, deps, contents);')) {
                    $pjText = [regex]::Replace($pjText, '(\r?\n)(\t\titem = new Module_Item\(n, c, dir_line, deps, contents\);)', "`$1`t`tn = `"`";`$1`$2", 1)
                    [System.IO.File]::WriteAllText((Resolve-Path $phpizeJsIn), $pjText)
                    Write-Host "Backported PHP 8.1+ n = `"`" fix into win32/build/phpize.js.in"
                }
            }
            # PHP 7.2/7.3 ext/zip/config.w32 links static libzip_a.lib without liblzma_a.lib/libzstd_a.lib
            # required by VS16/ARM64 php-sdk 8.2 libzip_a.lib (zip_algorithm_xz.obj).
            $zipCfg = "ext\zip\config.w32"
            if (Test-Path $zipCfg) {
                $zt = [System.IO.File]::ReadAllText((Resolve-Path $zipCfg))
                $zOld = 'CHECK_LIB("libbz2_a.lib", "zip", PHP_ZIP) && CHECK_LIB("zlib_a.lib", "zip", PHP_ZIP)'
                if ($zt.Contains('CHECK_LIB("libzip_a.lib", "zip", PHP_ZIP)') -and $zt.Contains($zOld) -and -not $zt.Contains('liblzma_a.lib')) {
                    $zt = $zt.Replace($zOld, $zOld + ' && (CHECK_LIB("liblzma_a.lib", "zip", PHP_ZIP) || true) && (CHECK_LIB("libzstd_a.lib", "zip", PHP_ZIP) || true)')
                    [System.IO.File]::WriteAllText((Resolve-Path $zipCfg), $zt)
                    Write-Host "Patched ext/zip/config.w32 to link liblzma_a.lib and libzstd_a.lib on ARM64"
                }
            }
            # PHP <=7.3 ext/curl/config.w32 links static libcurl_a.lib without brotlidec/brotlicommon/libzstd_a
            # required by VS16/ARM64 php-sdk 8.2 libcurl_a.lib.
            $curlCfg = "ext\curl\config.w32"
            if (Test-Path $curlCfg) {
                $ct = [System.IO.File]::ReadAllText((Resolve-Path $curlCfg))
                $cOld = 'CHECK_LIB("libcurl_a.lib;libcurl.lib", "curl", PHP_CURL)'
                if ($ct.Contains($cOld) -and -not $ct.Contains('brotlidec.lib')) {
                    $ct = $ct.Replace($cOld, $cOld + ' && (CHECK_LIB("brotlidec.lib", "curl", PHP_CURL) || true) && (CHECK_LIB("brotlicommon.lib", "curl", PHP_CURL) || true) && (CHECK_LIB("libzstd_a.lib", "curl", PHP_CURL) || true)')
                    [System.IO.File]::WriteAllText((Resolve-Path $curlCfg), $ct)
                    Write-Host "Patched ext/curl/config.w32 to link brotli and zstd libs on ARM64"
                }
            }
            # PHP <=7.2 bundled PCRE1 (ext/pcre/pcrelib) SLJIT lacks MSVC ARM64 support and calls x86 __cpuid.
            if (Test-Path "ext\pcre\pcrelib") {
                $pcreCfg = "ext\pcre\config.w32"
                if (Test-Path $pcreCfg) {
                    $pt = [System.IO.File]::ReadAllText((Resolve-Path $pcreCfg))
                    $pt2 = $pt.Replace('ARG_WITH("pcre-jit", "Enable PCRE JIT support", "yes");', 'ARG_WITH("pcre-jit", "Enable PCRE JIT support", "no");')
                    $pt2 = $pt2.Replace("AC_DEFINE('HAVE_PCRE_JIT_SUPPORT', 1, 'PCRE library');", "// HAVE_PCRE_JIT_SUPPORT disabled on MSVC ARM64")
                    if ($pt2 -ne $pt) {
                        [System.IO.File]::WriteAllText((Resolve-Path $pcreCfg), $pt2)
                        Write-Host "Disabled legacy PCRE1 JIT on ARM64 in ext/pcre/config.w32"
                    }
                }
                Get-ChildItem "ext\pcre\pcrelib" -Filter "*.h" -ErrorAction SilentlyContinue | ForEach-Object {
                    $ht = [System.IO.File]::ReadAllText($_.FullName)
                    if ($ht.Contains('#define SUPPORT_JIT')) {
                        $ht = $ht -replace '(?m)^#define\s+SUPPORT_JIT.*$', '/* SUPPORT_JIT disabled on MSVC ARM64 */'
                        [System.IO.File]::WriteAllText($_.FullName, $ht)
                        Write-Host "Disabled SUPPORT_JIT in $($_.Name) on ARM64"
                    }
                }
            }
            # PHP <=7.3 ext/intl ICU 70+ compatibility (bool operator== + C++17 + U_DEFINE_FALSE_AND_TRUE + U_USING_ICU_NAMESPACE)
            $cpH = "ext\intl\breakiterator\codepointiterator_internal.h"
            if (Test-Path $cpH) {
                $ht = [System.IO.File]::ReadAllText((Resolve-Path $cpH))
                if ($ht.Contains('virtual UBool operator==(const BreakIterator& that) const;')) {
                    $ht = $ht.Replace('virtual UBool operator==(const BreakIterator& that) const;', 'virtual bool operator==(const BreakIterator& that) const;')
                    [System.IO.File]::WriteAllText((Resolve-Path $cpH), $ht)
                    Write-Host "Patched ext/intl/breakiterator/codepointiterator_internal.h for ICU 70+"
                }
            }
            $cpC = "ext\intl\breakiterator\codepointiterator_internal.cpp"
            if (Test-Path $cpC) {
                $ct = [System.IO.File]::ReadAllText((Resolve-Path $cpC))
                if ($ct.Contains('UBool CodePointBreakIterator::operator==(const BreakIterator& that) const')) {
                    $ct = $ct.Replace('UBool CodePointBreakIterator::operator==(const BreakIterator& that) const', 'bool CodePointBreakIterator::operator==(const BreakIterator& that) const')
                    [System.IO.File]::WriteAllText((Resolve-Path $cpC), $ct)
                    Write-Host "Patched ext/intl/breakiterator/codepointiterator_internal.cpp for ICU 70+"
                }
            }
            $intlCfg = "ext\intl\config.w32"
            if (Test-Path $intlCfg) {
                $it = [System.IO.File]::ReadAllText((Resolve-Path $intlCfg))
                if ($it.Contains('ADD_FLAG("CFLAGS_INTL", "/EHsc') -and -not $it.Contains('U_DEFINE_FALSE_AND_TRUE')) {
                    $it = $it.Replace('ADD_FLAG("CFLAGS_INTL", "/EHsc', 'ADD_FLAG("CFLAGS_INTL", "/EHsc /std:c++17 /DU_DEFINE_FALSE_AND_TRUE=1 /DU_USING_ICU_NAMESPACE=1')
                    [System.IO.File]::WriteAllText((Resolve-Path $intlCfg), $it)
                    Write-Host "Patched ext/intl/config.w32 with /std:c++17 and ICU 70+ macros"
                }
            }
            # PHP <=7.2 win32/build/mkdist.php uses deprecated $hdr_data{$i} curly brace indexing,
            # which is a fatal parse error under php-sdk's host PHP 8.x runtime.
            $mkd = "win32\build\mkdist.php"
            if (Test-Path $mkd) {
                $mt = [System.IO.File]::ReadAllText((Resolve-Path $mkd))
                if ($mt.Contains('$hdr_data{$i}')) {
                    $mt = $mt.Replace('$hdr_data{$i}', '$hdr_data[$i]')
                    [System.IO.File]::WriteAllText((Resolve-Path $mkd), $mt)
                    Write-Host "Patched win32/build/mkdist.php curly brace string indexing for PHP 8 host"
                }
            }
            # PHP 7.0 oniguruma 6.9+ & libtidy 5.x compatibility (php-sdk 8.2 deps)
            $mbReg = "ext\mbstring\php_mbregex.c"
            if (Test-Path $mbReg) {
                $mbt = [System.IO.File]::ReadAllText((Resolve-Path $mbReg))
                if ($mbt.Contains('rc->options != options || rc->enc != enc || rc->syntax != syntax')) {
                    $mbt = $mbt.Replace('rc->options != options || rc->enc != enc || rc->syntax != syntax', 'onig_get_options(rc) != options || onig_get_encoding(rc) != enc || onig_get_syntax(rc) != syntax')
                    [System.IO.File]::WriteAllText((Resolve-Path $mbReg), $mbt)
                    Write-Host "Patched ext/mbstring/php_mbregex.c for Oniguruma 6.9+"
                }
            }
            $tidyC = "ext\tidy\tidy.c"
            if (Test-Path $tidyC) {
                $tdt = [System.IO.File]::ReadAllText((Resolve-Path $tidyC))
                if ($tdt.Contains('#include "buffio.h"')) {
                    $tdt = $tdt.Replace('#include "buffio.h"', '#include "tidybuffio.h"')
                    [System.IO.File]::WriteAllText((Resolve-Path $tidyC), $tdt)
                    Write-Host "Patched ext/tidy/tidy.c to include tidybuffio.h for libtidy 5.x"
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
                    $cfgText = $cfgText.Replace("jump_' + FIBER_ASM_ARCH + '_ms_pe_masm.obj", "jump_arm64_aapcs_pe_armasm.obj")
                    $cfgText = $cfgText.Replace("make_' + FIBER_ASM_ARCH + '_ms_pe_masm.obj", "make_arm64_aapcs_pe_armasm.obj")
                    [System.IO.File]::WriteAllText((Resolve-Path $cfgPath), $cfgText)
                }
                $fragPath = "win32\build\Makefile.frag.w32"
                if (Test-Path $fragPath) {
                    $armFrag = @"
`$(BUILD_DIR)\Zend\jump_arm64_aapcs_pe_armasm.obj: Zend\asm\jump_arm64_aapcs_pe_armasm.asm
`t`$(FIBER_ASSEMBLER) -nologo -machine ARM64 -o `$(BUILD_DIR)\Zend\jump_arm64_aapcs_pe_armasm.obj Zend\asm\jump_arm64_aapcs_pe_armasm.asm

`$(BUILD_DIR)\Zend\make_arm64_aapcs_pe_armasm.obj: Zend\asm\make_arm64_aapcs_pe_armasm.asm
`t`$(FIBER_ASSEMBLER) -nologo -machine ARM64 -o `$(BUILD_DIR)\Zend\make_arm64_aapcs_pe_armasm.obj Zend\asm\make_arm64_aapcs_pe_armasm.asm

`$(BUILD_DIR)\`$(PHPDLL): `$(BUILD_DIR)\Zend\jump_arm64_aapcs_pe_armasm.obj `$(BUILD_DIR)\Zend\make_arm64_aapcs_pe_armasm.obj
"@
                    [System.IO.File]::WriteAllText((Resolve-Path $fragPath), $armFrag)
                }
                Write-Host "Backported ARM64 armasm64 fiber assembly for PHP 8.1"
            }
            # PHP <8.2 win32/codepage.c unconditionally includes <emmintrin.h> (x86 SSE2);
            # backport PHP 8.2's ARM64 NEON implementation cleanly.
            $cpPath = "win32\codepage.c"
            if (Test-Path $cpPath) {
                $cpText = [System.IO.File]::ReadAllText((Resolve-Path $cpPath))
                if ($cpText.Contains('#include <emmintrin.h>') -and -not $cpText.Contains('_M_ARM64')) {
                    $cpText = $cpText.Replace('#include <emmintrin.h>', "#ifdef _M_ARM64`r`n# include <arm_neon.h>`r`n#else`r`n# include <emmintrin.h>`r`n#endif")
                    $cpText = $cpText -replace '(?s)__m128i vec_err = _mm_setzero_si128\(\);.*?if \(_mm_movemask_epi8\(vec_err\)\) \{\s*ASCII_FAIL_RETURN\(\)\s*\}', @'
#ifdef _M_ARM64
		uint8x16_t ver_err = {0};
		while (end - idx > 15) {
			const uint8x16_t block = vld1q_u8((const void*)idx);
			ver_err = vorrq_u8(ver_err, block);
			idx += 16;
		}
		ver_err = vshrq_n_u8(ver_err, 7);
		if (vmaxvq_u8(ver_err)) {
			ASCII_FAIL_RETURN()
		}
#else
		__m128i vec_err = _mm_setzero_si128();
		while (end - idx > 15) {
			const __m128i block = _mm_load_si128((__m128i *)idx);
			vec_err = _mm_or_si128(vec_err, block);
			idx += 16;
		}
		if (_mm_movemask_epi8(vec_err)) {
			ASCII_FAIL_RETURN()
		}
#endif
'@
                                        # PHP 7.3 variant: no vec_err accumulator, checks _mm_movemask_epi8(block) per 16-byte chunk
                    $cpText = $cpText -replace '(?s)while \(end - idx > 15\) \{\s*const __m128i block = _mm_load_si128\(\(__m128i \*\)idx\);\s*if \(_mm_movemask_epi8\(block\)\) \{\s*ASCII_FAIL_RETURN\(\)\s*\}\s*idx \+= 16;\s*\}', @'
#ifdef _M_ARM64
		uint8x16_t ver_err = {0};
		while (end - idx > 15) {
			const uint8x16_t block = vld1q_u8((const void*)idx);
			ver_err = vorrq_u8(ver_err, block);
			idx += 16;
		}
		ver_err = vshrq_n_u8(ver_err, 7);
		if (vmaxvq_u8(ver_err)) {
			ASCII_FAIL_RETURN()
		}
#else
		while (end - idx > 15) {
			const __m128i block = _mm_load_si128((__m128i *)idx);
			if (_mm_movemask_epi8(block)) {
				ASCII_FAIL_RETURN()
			}
			idx += 16;
		}
#endif
'@
                    $cpText = $cpText -replace '(?s)const __m128i mask = _mm_set1_epi32\(0\);.*?ret_idx \+= 8;\s*\}', @'
#ifdef _M_ARM64
			while (end - idx > 15) {
				uint8x16x2_t vec = {{
					vld1q_u8((const void*)idx),
					{0},
				}};
				vst2q_u8((void*)ret_idx, vec);
				idx += 16;
				ret_idx += 16;
			}
#else
			const __m128i mask = _mm_set1_epi32(0);
			while (end - idx > 15) {
				const __m128i block = _mm_load_si128((__m128i *)idx);
				const __m128i lo = _mm_unpacklo_epi8(block, mask);
				_mm_storeu_si128((__m128i *)ret_idx, lo);
				ret_idx += 8;
				const __m128i hi = _mm_unpackhi_epi8(block, mask);
				_mm_storeu_si128((__m128i *)ret_idx, hi);
				idx += 16;
				ret_idx += 8;
			}
#endif
'@
                    [System.IO.File]::WriteAllText((Resolve-Path $cpPath), $cpText)
                    Write-Host "Patched win32/codepage.c with ARM64 NEON implementation"
                }
            }
            # PHP 7.x main/php_stdint.h skips win32/php_inttypes.h when MSVC SDK already defined _STDINT,
            # leaving PRId64/PRIu32 undefined on MSVC 14.44 ARM64. Always include <inttypes.h>.
            $siPath = "main\php_stdint.h"
            if (Test-Path $siPath) {
                $siText = [System.IO.File]::ReadAllText((Resolve-Path $siPath))
                if ($siText.Contains('#  include "win32/php_inttypes.h"') -and -not $siText.Contains('#  include <inttypes.h>')) {
                    $siText = $siText.Replace("#  include `"win32/php_inttypes.h`"`r`n# endif", "#  include `"win32/php_inttypes.h`"`r`n# endif`r`n# if _MSC_VER >= 1900`r`n#  include <inttypes.h>`r`n# endif")
                    $siText = $siText.Replace("#  include `"win32/php_inttypes.h`"`n# endif", "#  include `"win32/php_inttypes.h`"`n# endif`n# if _MSC_VER >= 1900`n#  include <inttypes.h>`n# endif")
                    [System.IO.File]::WriteAllText((Resolve-Path $siPath), $siText)
                    Write-Host "Patched main/php_stdint.h to include <inttypes.h> on MSVC >=1900"
                }
            }
            # PHP <8.2 Zend/zend_portability.h enables x86 SSSE3/SSE4.2/AVX2/PCLMUL
            # resolvers whenever defined(ZEND_WIN32), pulling <nmmintrin.h>/<immintrin.h> on ARM64.
            $zpArm = "Zend\zend_portability.h"
            if (Test-Path $zpArm) {
                $zpText = [System.IO.File]::ReadAllText((Resolve-Path $zpArm))
                if ($zpText.Contains('|| defined(ZEND_WIN32)')) {
                    $zpText = $zpText.Replace('|| defined(ZEND_WIN32)', '|| (defined(ZEND_WIN32) && !defined(_M_ARM64))')
                    $zpText = $zpText.Replace('defined(ZEND_WIN32) && !defined(ZEND_INTRIN', '(defined(ZEND_WIN32) && !defined(_M_ARM64)) && !defined(ZEND_INTRIN')
                    [System.IO.File]::WriteAllText((Resolve-Path $zpArm), $zpText)
                    Write-Host "Patched Zend/zend_portability.h to disable x86 SIMD resolvers on ARM64"
                }
            }
            $cpuPath = "Zend\zend_cpuinfo.c"
            if (Test-Path $cpuPath) {
                $cpuText = [System.IO.File]::ReadAllText((Resolve-Path $cpuPath))
                if ($cpuText.Contains('defined(ZEND_WIN32) && !defined(__clang__)') -and -not $cpuText.Contains('_M_ARM64')) {
                    $cpuText = $cpuText.Replace('defined(ZEND_WIN32) && !defined(__clang__)', 'defined(ZEND_WIN32) && !defined(__clang__) && !defined(_M_ARM64)')
                    [System.IO.File]::WriteAllText((Resolve-Path $cpuPath), $cpuText)
                    Write-Host "Patched Zend/zend_cpuinfo.c to skip x86 __cpuidex on ARM64"
                }
            }
            $gdInterp = "ext\gd\libgd\gd_interpolation.c"
            if (Test-Path $gdInterp) {
                $gdText = [System.IO.File]::ReadAllText((Resolve-Path $gdInterp))
                if ($gdText.Contains('# include <emmintrin.h>') -and -not $gdText.Contains('_M_ARM64')) {
                    $gdText = $gdText.Replace('# include <emmintrin.h>', "# if !defined(_M_ARM64)`r`n#  include <emmintrin.h>`r`n# endif")
                    [System.IO.File]::WriteAllText((Resolve-Path $gdInterp), $gdText)
                    Write-Host "Patched ext/gd/libgd/gd_interpolation.c to skip unused <emmintrin.h> on ARM64"
                }
            }
            # PHP <8.1 on ARM64 builds against the 8.2+ ARM64 deps bundle (OpenSSL 3.x),
            # where RSA_SSLV23_PADDING was removed. Guard both references like upstream PHP 8.1+.
            $osslC = "ext\openssl\openssl.c"
            if (Test-Path $osslC) {
                $osslText = [System.IO.File]::ReadAllText((Resolve-Path $osslC))
                if ($osslText.Contains('RSA_SSLV23_PADDING') -and -not $osslText.Contains('ifdef RSA_SSLV23_PADDING')) {
                    $osslText = [regex]::Replace(
                        $osslText,
                        '(?m)^([ \t]*REGISTER_LONG_CONSTANT\("OPENSSL_SSLV23_PADDING",\s*RSA_SSLV23_PADDING,[^\r\n]+\r?\n)',
                        "#ifdef RSA_SSLV23_PADDING`r`n`$1#endif`r`n"
                    )
                    $osslText = [regex]::Replace(
                        $osslText,
                        '(?m)^([ \t]*case\s+RSA_SSLV23_PADDING:\r?\n)',
                        "#ifdef RSA_SSLV23_PADDING`r`n`$1#endif`r`n"
                    )
                    [System.IO.File]::WriteAllText((Resolve-Path $osslC), $osslText)
                    Write-Host "Patched ext/openssl/openssl.c to guard removed RSA_SSLV23_PADDING under OpenSSL 3"
                }
            }
            $crcX86 = "ext\standard\crc32_x86.c"
            if (Test-Path $crcX86) {
                $crcText = [System.IO.File]::ReadAllText((Resolve-Path $crcX86))
                if (-not $crcText.Contains('_M_ARM64')) {
                    $crcText = "#ifndef _M_ARM64`r`n" + $crcText + "`r`n#endif`r`n"
                    [System.IO.File]::WriteAllText((Resolve-Path $crcX86), $crcText)
                    Write-Host "Guarded ext/standard/crc32_x86.c against ARM64"
                }
            }
            # PHP <8.2 on ARM64 links against the 8.2 arm64 deps bundle (libxml2 2.10+),
            # which removed legacy xmlXPtr* range exports listed in older php_libxml2.def.
            if ($PhpVersion -match '^(\d+)\.(\d+)' -and ([int]$Matches[1] -lt 8 -or ([int]$Matches[1] -eq 8 -and [int]$Matches[2] -lt 2))) {
                $defTarget = "ext\libxml\php_libxml2.def"
                $defSrc = Join-Path $PSScriptRoot "..\resources\arm64-fiber\php_libxml2.def"
                if ((Test-Path $defTarget) -and (Test-Path $defSrc)) {
                    Copy-Item $defSrc $defTarget -Force
                    Write-Host "Replaced ext/libxml/php_libxml2.def with PHP 8.2 libxml2 2.10+ export list for ARM64"
                }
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
        $env:PHP_BUILD_NEEDS_BROTLI = if ($Arch -eq "arm64" -or $featureMajor -gt 8 -or ($featureMajor -eq 8 -and $featureMinor -ge 2)) { "1" } else { "0" }

        New-Item "..\obj" -ItemType "directory" > $null 2>&1
        Copy-Item "..\config.$Ts.bat"

        $task = "$PSScriptRoot\..\runner\task-$Ts.bat"

                # php-sdk drops pgo/tpl/php/php-7.0-pgo-*.ini (starts at 7.1); mirror from 7.1 when missing
        $pgoTplDir = Join-Path $buildDirectory "php-sdk\pgo\tpl\php"
        if ($PhpVersion -match '^(\d+\.\d+)' -and (Test-Path $pgoTplDir)) {
            $mm = $Matches[1]
            foreach ($tsTag in @("nts", "ts")) {
                $want = Join-Path $pgoTplDir "php-$mm-pgo-$tsTag.ini"
                $srcTpl = Join-Path $pgoTplDir "php-7.1-pgo-$tsTag.ini"
                if (-not (Test-Path $want) -and (Test-Path $srcTpl)) {
                    Copy-Item $srcTpl $want -Force
                    Write-Host "Mirrored PGO template php-7.1-pgo-$tsTag.ini -> php-$mm-pgo-$tsTag.ini"
                }
            }
        }
        & "$buildDirectory\php-sdk\phpsdk-starter.bat" -c $VsConfig.vs -a $Arch -s $VsConfig.toolset -t $task
        if (-not $?) {
            throw "build failed with errorlevel $LastExitCode"
        }

        $artifacts = if ($Ts -eq "ts") {"..\obj\Release_TS\php-*.zip"} else {"..\obj\Release\php-*.zip"}
        New-Item "$currentDirectory\artifacts" -ItemType "directory" -Force > $null 2>&1
        xcopy $artifacts "$currentDirectory\artifacts\*"
        if ($Arch -eq "arm64") {
            # Older PHP (<8.2) confutils.js predates VS 2022 (19.44) & ARM64 and names snap ZIPs
            # e.g. php-8.0.30-nts-Win32-19.44.35230-x64-NEON.zip. Normalize to canonical vs17/vs18-arm64
            # names matching the actual compiler toolset (aligned with extension/BuildPhpExtension).
            $artifactVs = $VsConfig.vs
            if ($VsConfig.toolset -match '^14\.(\d+)') {
                $tMinor = [int]$Matches[1]
                if ($tMinor -ge 50) { $artifactVs = 'vs18' }
                elseif ($tMinor -ge 30) { $artifactVs = 'vs17' }
                elseif ($tMinor -ge 20) { $artifactVs = 'vs16' }
            }
            $tsPrefix = if ($Ts -eq "nts") { "nts-Win32" } else { "Win32" }
            Get-ChildItem -LiteralPath "$currentDirectory\artifacts" -Filter "php-*.zip" -File | ForEach-Object {
                $n = $_.Name
                if ($n -like "*-src.zip") { return }
                $target = $null
                if ($n -match '^php-(debug-pack|devel-pack)-.+-(?:nts-)?Win32-.+\.zip$') {
                    $target = "php-$($Matches[1])-$PhpVersion-$tsPrefix-$artifactVs-arm64.zip"
                } elseif ($n -match '^php-test-pack-.+\.zip$') {
                    $target = "php-test-pack-$PhpVersion.zip"
                } elseif ($n -match '^php-(?!debug-pack-|devel-pack-|test-pack-).+-(?:nts-)?Win32-.+\.zip$') {
                    $target = "php-$PhpVersion-$tsPrefix-$artifactVs-arm64.zip"
                }
                if ($target -and $target -ne $n) {
                    Write-Host "Normalizing ARM64 artifact filename: $n -> $target"
                    Move-Item -LiteralPath $_.FullName -Destination (Join-Path "$currentDirectory\artifacts" $target) -Force
                }
            }
        }
        Move-Item "$buildDirectory\php-$PhpVersion-src.zip" "$currentDirectory\artifacts\"

        Set-Location "$currentDirectory"
    }
    end {
    }
}