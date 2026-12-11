param(
    [Parameter(Mandatory)]
    [ValidatePattern('^\d+\.\d+\.\d+-cdn\.\d+$')]
    [string]$Version
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot/../../..").Path
$bundle = Join-Path $root 'build/windows/x64/runner/Release'
$output = Join-Path $root 'dist/cdn-windows'
$installerName = "PiliPlus-CDN-$Version-windows-x64-setup"
foreach ($file in 'piliplus.exe', 'data/app.so', 'libmpv-2.dll', 'licenses/libmpv-GPL.txt') {
    if (!(Test-Path -LiteralPath (Join-Path $bundle $file) -PathType Leaf)) {
        throw "Incomplete Windows bundle: $file not found"
    }
}

$compiler = (Get-Command ISCC.exe -ErrorAction SilentlyContinue).Source
if (!$compiler) {
    $compiler = Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6/ISCC.exe'
}
if (!(Test-Path -LiteralPath $compiler -PathType Leaf)) {
    throw 'Inno Setup 6 was not found'
}

New-Item -ItemType Directory -Path $output -Force | Out-Null
$template = [IO.File]::ReadAllText("$PSScriptRoot/inno_setup.iss")
# Use Restart Manager rather than force-killing every process called piliplus.exe.
$template = [regex]::Replace($template, '(?ms)^\[Code\]\r?\n.*?(?=^\[Languages\])', '')
$template = $template.Replace('compiler:Languages\ChineseSimplified.isl', "$PSScriptRoot/ChineseSimplified.isl")
$template = $template.Replace('ArchitecturesAllowed=x64', 'ArchitecturesAllowed=x64compatible')
$template = $template.Replace('ArchitecturesInstallIn64BitMode=x64', 'ArchitecturesInstallIn64BitMode=x64compatible')
$template = $template.Replace('WizardStyle=modern', "WizardStyle=modern`r`nCloseApplications=yes`r`nRestartApplications=no")
$template = $template.Replace('{autoprograms}\\{{DISPLAY_NAME}}', '{autoprograms}\\PiliPlus')
$fields = @{
    APP_ID = '5ef970f9-2b9e-4155-b7d6-a9d4dbd6b226'
    APP_VERSION = $Version
    DISPLAY_NAME = 'PiliPlus CDN'
    PUBLISHER_NAME = 'PiliPlus'
    PUBLISHER_URL = 'https://github.com/Xiaode2333/PiliPlus'
    INSTALL_DIR_NAME = '{autopf}\PiliPlus'
    OUTPUT_BASE_FILENAME = $installerName
    SETUP_ICON_FILE = Join-Path $root 'windows/runner/resources/app_icon.ico'
    PRIVILEGES_REQUIRED = 'admin'
    SOURCE_DIR = $bundle
    EXECUTABLE_NAME = 'piliplus.exe'
}
foreach ($key in $fields.Keys) {
    $template = $template.Replace('{{' + $key + '}}', $fields[$key])
}
if ($template.Contains('{{')) {
    throw 'Unresolved Inno Setup template field'
}
$scriptPath = Join-Path $output 'piliplus-cdn.iss'
[IO.File]::WriteAllText($scriptPath, $template, [Text.UTF8Encoding]::new($true))
& $compiler /Qp $scriptPath
if ($LASTEXITCODE -ne 0) {
    throw "Inno Setup failed with exit code $LASTEXITCODE"
}
