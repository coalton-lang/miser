# Check both the C runtime linkage and the absence of redistributable DLLs.
param(
    [Parameter(Mandatory)][ValidateSet('static', 'ucrt')][string] $Runtime,
    [Parameter(Mandatory)][string[]] $Files
)

$ErrorActionPreference = 'Stop'
$dumpbin = Get-Command dumpbin.exe -CommandType Application -ErrorAction SilentlyContinue
if (-not $dumpbin) {
    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    $dumpbin = & $vswhere -latest -products '*' -find 'VC\Tools\MSVC\**\bin\Host*\*\dumpbin.exe' |
        Select-Object -First 1
    if (-not $dumpbin) { throw 'Could not find dumpbin.exe in Visual Studio.' }
}

foreach ($file in $Files) {
    $output = & $dumpbin /nologo /dependents $file
    if ($LASTEXITCODE -ne 0) { throw "dumpbin failed for ${file}: $output" }
    $imports = foreach ($line in $output) {
        if ($line -match '^\s+(\S+\.dll)\s*$') { $Matches[1] }
    }
    if (-not $imports) { throw "No DLL imports found in $file." }
    $other = @($imports | Where-Object { $_ -notin 'KERNEL32.dll', 'SHELL32.dll', 'WS2_32.dll' })
    if ($Runtime -eq 'ucrt') {
        if (-not $other) { throw "$file does not import the system UCRT." }
        $other = $other -notmatch '^(ucrtbase|api-ms-win-crt-.+)\.dll$'
    }
    if ($other) { throw "Unexpected DLLs in $file ($Runtime): $($other -join ', ')" }
}
