# Static libyaml (e.g. ServBay ARM64 libyaml-arm64.zip) exports non-dllimport symbols;
# define YAML_DECLARE_STATIC so php-yaml does not look for __imp_yaml_* imports.
$hasStaticYaml = (Test-Path "..\deps\lib\yaml_a.lib") -or (-not (Test-Path "..\deps\bin\yaml*.dll"))
if ($hasStaticYaml) {
    if (Test-Path "php_yaml.h") {
        $yh = Get-Content "php_yaml.h" -Raw
        if ($yh -notmatch 'YAML_DECLARE_STATIC') {
            $yh = "#ifndef YAML_DECLARE_STATIC`r`n#define YAML_DECLARE_STATIC 1`r`n#endif`r`n" + $yh
            Set-Content "php_yaml.h" -Value $yh -NoNewline
            Write-Host "Patched php_yaml.h with #define YAML_DECLARE_STATIC 1 for static libyaml"
        }
    }
    if (Test-Path "config.w32") {
        $cw = Get-Content "config.w32" -Raw
        if ($cw -notmatch 'YAML_DECLARE_STATIC') {
            $cw = $cw -replace 'EXTENSION\("yaml",', 'ADD_FLAG("CFLAGS_YAML", "/DYAML_DECLARE_STATIC");`r`n    EXTENSION("yaml",'
            Set-Content "config.w32" -Value $cw -NoNewline
            Write-Host "Patched yaml config.w32 with /DYAML_DECLARE_STATIC"
        }
    }
}

# Check if PHP version is 8.6 or higher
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

# Apply PHP 8.6+ compatibility patch
if (($major -eq 8 -and $minor -ge 6) -or $major -gt 8) {
    Write-Host "Applying PHP 8.6+ compatibility patch for yaml..."

    # Replace zval_dtor with zval_ptr_dtor_nogc in all .c files
    Get-ChildItem -Path . -Filter "*.c" -Recurse | ForEach-Object {
        $content = Get-Content $_.FullName -Raw
        if ($content -match 'zval_dtor\(') {
            $content = $content -replace 'zval_dtor\(', 'zval_ptr_dtor_nogc('
            Set-Content $_.FullName -Value $content -NoNewline
            Write-Host "Replaced zval_dtor in $($_.Name)"
        }
    }
}
