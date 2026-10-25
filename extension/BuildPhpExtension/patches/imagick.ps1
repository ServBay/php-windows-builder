# Git sources retain this placeholder; PECL replaces it from package.xml when packaging.
if (Test-Path -LiteralPath 'php_imagick.h') {
    $headerPath = (Get-Item -LiteralPath 'php_imagick.h').FullName
    # Map bytes one-to-one so changing the ASCII version preserves all other bytes.
    $headerEncoding = [Text.Encoding]::GetEncoding(28591)
    $headerContent = $headerEncoding.GetString([IO.File]::ReadAllBytes($headerPath))
    # Mask comments without changing offsets, while retaining string/character literals.
    $cTokens = '/\*[\s\S]*?\*/|//[^\r\n]*|"(?:\\.|[^"\\])*"|''(?:\\.|[^''\\])*'''
    $headerCode = [regex]::Replace($headerContent, $cTokens, {
        param($token)
        if ($token.Value.StartsWith('/')) {
            return [regex]::Replace($token.Value, '[^\r\n]', ' ')
        }
        return $token.Value
    })
    $versionMacros = [regex]::Matches($headerCode, '(?m)^[\t ]*#[\t ]*define[\t ]+PHP_IMAGICK_VERSION\b[^\r\n]*')
    if ($versionMacros.Count -gt 1) {
        throw 'Imagick php_imagick.h contains multiple PHP_IMAGICK_VERSION macros.'
    }
    if ($versionMacros.Count -eq 1) {
        $placeholder = [regex]::Match($versionMacros[0].Value, '\bPHP_IMAGICK_VERSION[\t ]+"(?<version>@PACKAGE_VERSION@)"[\t ]*$')
        if ($placeholder.Success) {
            $metadataPath = Join-Path (Split-Path -Parent $headerPath) 'package.xml'
            try {
                $packageXml = New-Object System.Xml.XmlDocument
                $packageXml.XmlResolver = $null
                $packageXml.Load($metadataPath)
            } catch {
                throw "Imagick package.xml could not be read: $($_.Exception.Message)"
            }
            if ([string]$packageXml.package.name -cne 'imagick') {
                throw 'Imagick package.xml must identify package.name as imagick.'
            }
            $releaseVersion = [string]$packageXml.package.version.release
            if ($releaseVersion -cnotmatch '\A[0-9]+(?:\.[0-9]+){1,3}(?:[-._]?[A-Za-z][A-Za-z0-9]*)?\z') {
                throw 'Imagick package.xml must contain a valid package.version.release.'
            }
            $versionOffset = $versionMacros[0].Index + $placeholder.Groups['version'].Index
            $headerContent = $headerContent.Remove($versionOffset, $placeholder.Groups['version'].Length).Insert($versionOffset, $releaseVersion)
            [IO.File]::WriteAllBytes($headerPath, $headerEncoding.GetBytes($headerContent))
            Write-Host "Set Imagick source release version to $releaseVersion from package.xml"
        }
    }
}

# Check if PHP version is 8.1 or higher
$phpVersion = $env:PHP_VERSION_FOR_PATCHES

# Treat "master" as PHP 8.6
if ($phpVersion -eq "master") {
    $major = 8
    $minor = 6
} elseif ($phpVersion -match '^(\d+)\.(\d+)') {
    $major = [int]$matches[1]
    $minor = [int]$matches[2]
} else {
    # Cannot parse version, skip patching
    exit 0
}

if ($major -eq 8 -and $minor -in @(1,2,3,4,5,6)) {
    Write-Host "Applying PHP 8.1+ compatibility patch for imagick..."

    if (Test-Path "imagick.c") {
        $content = Get-Content imagick.c -Raw

        # Ensure zend_smart_str.h is included (provides smart_str functions)
        # imagick 3.8.1 has: #if PHP_VERSION_ID >= 70200 / #include "Zend/zend_smart_string.h"
        # We need to also include zend_smart_str.h for the smart_str type
        if ($content -match '#include "Zend/zend_smart_string\.h"' -and $content -notmatch '#include "zend_smart_str\.h"') {
            $content = $content -replace '#include "Zend/zend_smart_string\.h"', "#include `"Zend/zend_smart_string.h`"`n#include `"zend_smart_str.h`""
            Write-Host "✓ Added zend_smart_str.h include"
        }
        # Fallback: if the old pattern exists (imagick < 3.8.1)
        if ($content -notmatch '#include "zend_smart_str\.h"') {
            if ($content -match '#include "ext/standard/php_smart_string\.h"') {
                $content = $content -replace '#include "ext/standard/php_smart_string\.h"', "#include `"ext/standard/php_smart_string.h`"`n#include `"zend_smart_str.h`""
                Write-Host "✓ Added zend_smart_str.h include (fallback path)"
            }
        }

        # Fix php_strtolower -> zend_str_tolower (PHP 8.4+)
        if ($minor -ge 4) {
            $content = $content -replace 'php_strtolower\(', 'zend_str_tolower('
            Write-Host "✓ Replaced php_strtolower with zend_str_tolower"
        }

        Set-Content imagick.c -Value $content -NoNewline
        Write-Host "✓ Patched imagick.c"
    }
}
