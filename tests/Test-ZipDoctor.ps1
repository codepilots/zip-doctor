<#
.SYNOPSIS
End-to-end tests for Zip-Doctor.ps1.
.DESCRIPTION
Builds ZIP fixtures in a temporary directory, runs Zip-Doctor.ps1 against
them, and inspects the results. Needs no modules. Stops at the first failure
and exits non-zero; prints ALL TESTS PASSED on success.
.EXAMPLE
powershell -ExecutionPolicy Bypass -File .\tests\Test-ZipDoctor.ps1
#>
#requires -Version 5.1
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$doctor = Join-Path (Split-Path -Parent $PSScriptRoot) 'Zip-Doctor.ps1'
$work = Join-Path $env:TEMP ('zip-doctor-tests-' + [guid]::NewGuid().ToString())
[void][IO.Directory]::CreateDirectory($work)
$utf8 = New-Object Text.UTF8Encoding($false)

function Assert($Condition, [string] $Message) {
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}
function New-Zip([string] $Path, $Entries) {
    $zip = [IO.Compression.ZipFile]::Open($Path, [IO.Compression.ZipArchiveMode]::Create)
    $names = New-Object 'System.Collections.Generic.List[byte[]]'
    try {
        foreach ($item in $Entries.GetEnumerator()) {
            $name = $utf8.GetBytes($item.Key)
            $names.Add($name)
            $entry = $zip.CreateEntry(('x' * $name.Length))
            $stream = $entry.Open()
            try {
                $bytes = $item.Value
                if ($bytes -is [string]) { $bytes = $utf8.GetBytes($bytes) }
                $stream.Write($bytes, 0, $bytes.Length)
            } finally { $stream.Dispose() }
        }
    } finally { $zip.Dispose() }
    # Create cross-platform ZIP names that .NET Framework's Windows writer rejects.
    $bytes = [IO.File]::ReadAllBytes($Path)
    $offset = [BitConverter]::ToUInt32($bytes, $bytes.Length - 6)
    foreach ($name in $names) {
        $local = [BitConverter]::ToUInt32($bytes, $offset + 42)
        [Array]::Copy($name, 0, $bytes, $offset + 46, $name.Length)
        [Array]::Copy($name, 0, $bytes, $local + 30, $name.Length)
        $bytes[$offset + 9] = $bytes[$offset + 9] -bor 8
        $bytes[$local + 7] = $bytes[$local + 7] -bor 8
        $offset += 46 + $name.Length + [BitConverter]::ToUInt16($bytes, $offset + 30) + [BitConverter]::ToUInt16($bytes, $offset + 32)
    }
    [IO.File]::WriteAllBytes($Path, $bytes)
}
function Read-AllZip($Zip, [string] $Prefix, $Payloads, $Logs) {
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $Zip.Entries) {
        $full = $entry.FullName.TrimEnd('/')
        if ($Prefix -ne '') { $full = $Prefix + '/' + $full }
        Assert ($full.Length -le 60) "Path exceeds 60: $full ($($full.Length))"
        Assert (-not $entry.FullName.Contains('\')) "Backslash remains: $full"
        Assert ($seen.Add($entry.FullName.TrimEnd('/'))) "Case-insensitive duplicate: $full"
        foreach ($part in $entry.FullName.TrimEnd('/').Split('/')) {
            Assert ($part -notmatch '[<>:"\\|?*,\p{Cc}]') "Invalid character: $full"
            Assert ($part -notmatch '[ .]$') "Trailing dot or space: $full"
            Assert ($part -notmatch '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)') "Reserved name: $full"
            Assert ($part -ine '__MACOSX') "Mac directory remains: $full"
        }
        if ($entry.FullName.EndsWith('/')) { continue }
        $inputStream = $entry.Open()
        $memory = New-Object IO.MemoryStream
        try { $inputStream.CopyTo($memory) } finally { $inputStream.Dispose() }
        try {
            $memory.Position = 0
            if ($entry.FullName.EndsWith('.zip', [StringComparison]::OrdinalIgnoreCase)) {
                $nested = New-Object IO.Compression.ZipArchive($memory, [IO.Compression.ZipArchiveMode]::Read, $true)
                try { Read-AllZip $nested $full $Payloads $Logs } finally { $nested.Dispose() }
            }
            else {
                $text = $utf8.GetString($memory.ToArray())
                if ($entry.FullName -ceq 'zip-doctor.txt' -and $text.StartsWith('ZIP Doctor change log')) {
                    $Logs.Add($text)
                }
                else { $Payloads.Add($text) }
            }
        } finally { $memory.Dispose() }
    }
}
function Inspect([string] $Path) {
    $payloads = New-Object 'System.Collections.Generic.List[string]'
    $logs = New-Object 'System.Collections.Generic.List[string]'
    $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    try { Read-AllZip $zip '' $payloads $logs }
    finally { $zip.Dispose() }
    [pscustomobject]@{ Payloads = $payloads; Logs = $logs }
}
function Add-Zip64Footer([string] $Path) {
    $bytes = [IO.File]::ReadAllBytes($Path)
    $end = $bytes.Length - 22
    $count = [BitConverter]::ToUInt16($bytes, $end + 10)
    $size = [BitConverter]::ToUInt32($bytes, $end + 12)
    $offset = [BitConverter]::ToUInt32($bytes, $end + 16)
    $memory = New-Object IO.MemoryStream
    $writer = New-Object IO.BinaryWriter($memory)
    try {
        $writer.Write($bytes, 0, $end)
        $writer.Write([uint32]0x06064b50)
        $writer.Write([uint64]44)
        $writer.Write([uint16]45)
        $writer.Write([uint16]45)
        $writer.Write([uint32]0)
        $writer.Write([uint32]0)
        $writer.Write([uint64]$count)
        $writer.Write([uint64]$count)
        $writer.Write([uint64]$size)
        $writer.Write([uint64]$offset)
        $writer.Write([uint32]0x07064b50)
        $writer.Write([uint32]0)
        $writer.Write([uint64]$end)
        $writer.Write([uint32]1)
        for ($i = 8; $i -lt 20; $i++) { $bytes[$end + $i] = 255 }
        $writer.Write($bytes, $end, 22)
        [IO.File]::WriteAllBytes($Path, $memory.ToArray())
    } finally { $writer.Dispose(); $memory.Dispose() }
}
try {
    $noOp = Join-Path $work 'noop'
    [void][IO.Directory]::CreateDirectory($noOp)
    $noOpZip = Join-Path $noOp (('a' * 50) + '.zip')
    New-Zip $noOpZip ([ordered]@{ 'a' = 'payload:unchanged' })
    $hash = (Get-FileHash -LiteralPath $noOpZip).Hash
    & $doctor -Directory $noOp
    Assert ((Get-FileHash -LiteralPath $noOpZip).Hash -eq $hash) 'No-op ZIP changed'
    $inspection = Inspect $noOpZip
    Assert ($inspection.Logs.Count -eq 0) 'No-op ZIP received a log'
    Write-Host 'PASS: byte-identical no-op with long valid outer name'

    $exact = Join-Path $work 'exact'
    [void][IO.Directory]::CreateDirectory($exact)
    $small = Join-Path $work 'small.zip'
    New-Zip $small ([ordered]@{ 'a' = 'payload:exact' })
    $exactZip = Join-Path $exact (('a' * 70) + '.zip')
    New-Zip $exactZip ([ordered]@{
        (('b' * 54) + '.zip') = [IO.File]::ReadAllBytes($small)
        'project/.gitignore' = 'payload:dotfile'
    })
    $emptyZip = Join-Path $exact 'empty.zip'
    New-Zip $emptyZip ([ordered]@{})
    $userLogZip = Join-Path $exact 'user-log.zip'
    New-Zip $userLogZip ([ordered]@{ 'zip-doctor.txt' = 'user content, not a doctor log' })
    $hashes = @{}
    foreach ($path in @($exactZip, $emptyZip, $userLogZip)) { $hashes[$path] = (Get-FileHash -LiteralPath $path).Hash }
    & $doctor -Directory $exact
    foreach ($path in $hashes.Keys) { Assert ((Get-FileHash -LiteralPath $path).Hash -eq $hashes[$path]) "Valid archive unnecessarily rewritten: $path" }
    $inspection = Inspect $exactZip
    Assert ($inspection.Payloads.Contains('payload:exact')) 'Exact-60 nested path lost'
    Write-Host 'PASS: long outer name not counted; exact 60-character nested path, dotfile, empty ZIP and unrelated log are unchanged'

    $readable = Join-Path $work 'readable'
    [void][IO.Directory]::CreateDirectory($readable)
    New-Zip (Join-Path $readable 'a.zip') ([ordered]@{
        'deep folder name that is fairly long/another very long file name, with comma.txt' = 'payload:readable'
    })
    & $doctor -Directory $readable
    $zip = [IO.Compression.ZipFile]::OpenRead((Join-Path $readable 'a.zip'))
    try { $names = @($zip.Entries | ForEach-Object { $_.FullName }) } finally { $zip.Dispose() }
    $shortened = @($names | Where-Object { $_ -ne 'zip-doctor.txt' })
    Assert ($shortened.Count -eq 1) "Unexpected entries: $($names -join ', ')"
    $leaf = $shortened[0].Split('/')[-1]
    Assert ($leaf.EndsWith('.txt') -and $leaf.Length -ge 8) "Shortened file name not readable: $($shortened[0])"
    Assert ($leaf -notmatch ' \.txt$') "Shortened stem kept a trailing space: $($shortened[0])"
    Write-Host 'PASS: long folder and file share the budget; extension kept'

    $preferNested = Join-Path $work 'prefer-nested'
    [void][IO.Directory]::CreateDirectory($preferNested)
    $innerFile = 'some folder/another long file name two.txt'
    $preferInner = Join-Path $work 'prefer-inner.zip'
    New-Zip $preferInner ([ordered]@{ $innerFile = 'payload:prefer' })
    New-Zip (Join-Path $preferNested 'p.zip') ([ordered]@{
        ('a long directory name/' + ('n' * 40) + '.zip') = [IO.File]::ReadAllBytes($preferInner)
    })
    & $doctor -Directory $preferNested
    $zip = [IO.Compression.ZipFile]::OpenRead((Join-Path $preferNested 'p.zip'))
    try {
        $nestedEntry = @($zip.Entries | Where-Object { $_.FullName -like '*.zip' })[0]
        Assert ($nestedEntry.FullName.StartsWith('a long dire')) "Parent folder over-shortened: $($nestedEntry.FullName)"
        $memory = New-Object IO.MemoryStream
        $stream = $nestedEntry.Open()
        try { $stream.CopyTo($memory) } finally { $stream.Dispose() }
        $nested = New-Object IO.Compression.ZipArchive($memory)
        try { $innerNames = @($nested.Entries | ForEach-Object { $_.FullName }) } finally { $nested.Dispose() }
    } finally { $zip.Dispose() }
    Assert ($innerNames -ccontains $innerFile) "Entry inside nested ZIP was shortened: $($innerNames -join ', ')"
    $preferLog = [IO.File]::ReadAllText((Join-Path $preferNested 'zip-doctor-summary.md'))
    Assert (-not $preferLog.Contains('Nested ZIP')) "Nested ZIP contents reported as changed: $preferLog"
    Write-Host 'PASS: nested ZIP name and parent folder shortened in preference to its contents'

    $complex = Join-Path $work 'complex'
    [void][IO.Directory]::CreateDirectory($complex)
    $innerPath = Join-Path $work 'inner.zip'
    New-Zip $innerPath ([ordered]@{
        '__MACOSX/junk' = 'discard'
        'a very long directory component with commas,,,/a very long document filename.txt' = 'payload:deep'
        'CON.txt' = 'payload:device'
        'AUXILIARY' = 'payload:shortened-device'
    })
    $middlePath = Join-Path $work 'middle.zip'
    New-Zip $middlePath ([ordered]@{
        'a very long nested archive filename.zip' = [IO.File]::ReadAllBytes($innerPath)
        '..\bad,folder\NUL' = 'payload:backslash'
        'empty,folder/' = ''
    })
    $original = Join-Path $complex (('outer,' * 12) + '.zip')
    New-Zip $original ([ordered]@{
        '__MACOSX/' = ''
        '__MACOSX/._entry' = 'discard'
        'sub/__macosx/file.txt' = 'discard'
        'a very long outer directory/a very long middle archive filename.zip' = [IO.File]::ReadAllBytes($middlePath)
        'foo<.txt' = 'payload:collision1'
        'foo>.txt' = 'payload:collision2'
        'FOO_.TXT' = 'payload:collision3'
        'report.txt. ' = 'payload:trailing'
        'COM1.data' = 'payload:com'
        'zip-doctor.txt' = 'payload:user-log'
        'same' = 'payload:file-dir'
        'same/inside.txt' = 'payload:inside'
        'Case/x' = 'payload:case1'
        'case/y' = 'payload:case2'
        'CONIN$.txt' = 'payload:console'
        'CON .txt' = 'payload:spaced-device'
        (('unicode' + [char]::ConvertFromUtf32(0x1f4c4)) * 12 + '.txt') = 'payload:unicode'
    })
    & $doctor -Directory $complex
    $result = @(Get-ChildItem -LiteralPath $complex -Filter '*.zip')
    Assert ($result.Count -eq 1) 'Expected exactly one repaired outer ZIP'
    Assert ($result[0].Name -ceq (('outer_' * 12) + '.zip')) "Outer ZIP should only have commas replaced: $($result[0].Name)"
    $inspection = Inspect $result[0].FullName
    $expected = @('payload:deep','payload:device','payload:shortened-device','payload:backslash',
        'payload:collision1','payload:collision2','payload:collision3','payload:trailing',
        'payload:com','payload:user-log','payload:file-dir','payload:inside','payload:case1','payload:case2',
        'payload:console','payload:spaced-device','payload:unicode')
    Assert ($inspection.Payloads.Count -eq $expected.Count) "Payload count changed: $($inspection.Payloads -join ', '); logs: $($inspection.Logs -join '; ')"
    foreach ($text in $expected) { Assert ($inspection.Payloads.Contains($text)) "Lost payload: $text" }
    Assert ($inspection.Logs.Count -eq 3) 'Expected change logs in all three changed ZIPs'
    $summary = [IO.File]::ReadAllText((Join-Path $complex 'zip-doctor-summary.md'))
    Assert ($summary.Contains('Removed') -and $summary.Contains('Renamed') -and $summary.Contains('Nested ZIP')) 'Incomplete summary'
    Assert (@(Get-ChildItem -LiteralPath $complex -Force).Count -eq 2) 'Temporary files leaked'
    Write-Host 'PASS: nested paths <=60, sanitation, collisions, logs and preserved payloads'
    $hash = (Get-FileHash -LiteralPath $result[0].FullName).Hash
    & $doctor -Directory $complex
    Assert ((Get-FileHash -LiteralPath $result[0].FullName).Hash -eq $hash) 'Second run was not idempotent'
    Write-Host 'PASS: byte-identical repeat run'

    $zip = [IO.Compression.ZipFile]::Open($result[0].FullName, [IO.Compression.ZipArchiveMode]::Update)
    try { [void] $zip.CreateEntry('__MACOSX/new-junk') } finally { $zip.Dispose() }
    & $doctor -Directory $complex
    $inspection = Inspect $result[0].FullName
    Assert ((@([regex]::Matches($inspection.Logs[-1], 'ZIP Doctor change log'))).Count -eq 2) 'Previous audit log not retained'
    Write-Host 'PASS: audit history retained on later repair'

    $crowded = Join-Path $work 'crowded'
    [void][IO.Directory]::CreateDirectory($crowded)
    $many = [ordered]@{}
    for ($i = 1; $i -le 50; $i++) {
        $many[('a/' * 20) + ('?' * $i) + '.data'] = 'payload:item' + $i
    }
    $many['nested<.zip'] = [IO.File]::ReadAllBytes($small)
    $many['NESTED>.ZIP'] = [IO.File]::ReadAllBytes($small)
    New-Zip (Join-Path $crowded 'many,.zip') $many
    & $doctor -Directory $crowded
    $crowdedZip = @(Get-ChildItem -LiteralPath $crowded -Filter '*.zip')[0]
    $inspection = Inspect $crowdedZip.FullName
    Assert ($inspection.Payloads.Count -eq 52) 'Crowded collision set lost payloads'
    for ($i = 1; $i -le 50; $i++) { Assert ($inspection.Payloads.Contains('payload:item' + $i)) 'Collision lost a payload' }
    Write-Host 'PASS: crowded short-name collisions and nested ZIP case collisions'

    $zip64 = Join-Path $work 'zip64'
    [void][IO.Directory]::CreateDirectory($zip64)
    $zip64Path = Join-Path $zip64 'test.zip'
    New-Zip $zip64Path ([ordered]@{ 'bad<.txt' = 'payload:zip64' })
    Add-Zip64Footer $zip64Path
    & $doctor -Directory $zip64
    $inspection = Inspect $zip64Path
    Assert ($inspection.Payloads.Contains('payload:zip64')) 'ZIP64 content lost'
    Write-Host 'PASS: ZIP64 central-directory repair'

    $rootCollision = Join-Path $work 'roots'
    [void][IO.Directory]::CreateDirectory($rootCollision)
    $existingPath = Join-Path $rootCollision 'bad_.zip'
    New-Zip $existingPath ([ordered]@{ 'keep.txt' = 'payload:keep' })
    $existingHash = (Get-FileHash -LiteralPath $existingPath).Hash
    New-Zip (Join-Path $rootCollision 'bad,.zip') ([ordered]@{ 'keep.txt' = 'payload:rename' })
    & $doctor -Directory $rootCollision
    Assert ((Get-FileHash -LiteralPath $existingPath).Hash -eq $existingHash) 'Root name collision overwrote existing ZIP'
    $allRootPayloads = @()
    foreach ($file in Get-ChildItem -LiteralPath $rootCollision -Filter '*.zip') { $allRootPayloads += (Inspect $file.FullName).Payloads }
    Assert ($allRootPayloads -contains 'payload:keep' -and $allRootPayloads -contains 'payload:rename') 'Root collision lost content'
    Write-Host 'PASS: outer ZIP filename collision preserves both originals'

    $failures = Join-Path $work 'failures'
    [void][IO.Directory]::CreateDirectory($failures)
    $broken = Join-Path $failures 'broken.zip'
    New-Zip $broken ([ordered]@{ 'bad.zip' = 'not a ZIP'; 'invalid,.txt' = 'original' })
    $deep = Join-Path $failures 'deep.zip'
    $deepName = ('a/' * 65) + 'x'
    New-Zip $deep ([ordered]@{ $deepName = 'deep' })
    $duplicate = Join-Path $failures 'duplicate.zip'
    New-Zip $duplicate ([ordered]@{ 'a' = 'first' })
    $zip = [IO.Compression.ZipFile]::Open($duplicate, [IO.Compression.ZipArchiveMode]::Update)
    try { [void] $zip.CreateEntry('a') } finally { $zip.Dispose() }
    $locked = Join-Path $failures 'locked,.zip'
    New-Zip $locked ([ordered]@{ 'a' = 'readonly' })
    [IO.File]::SetAttributes($locked, [IO.FileAttributes]::ReadOnly)
    $hashes = @{}
    foreach ($path in @($broken, $deep, $duplicate, $locked)) { $hashes[$path] = (Get-FileHash -LiteralPath $path).Hash }
    $failed = $false
    try {
        try { & $doctor -Directory $failures } catch { $failed = $true }
    } finally { [IO.File]::SetAttributes($locked, [IO.FileAttributes]::Normal) }
    Assert $failed 'Invalid archives did not cause an explicit failure'
    foreach ($path in $hashes.Keys) { Assert ((Get-FileHash -LiteralPath $path).Hash -eq $hashes[$path]) "Original changed on failure: $path" }
    $summary = [IO.File]::ReadAllText((Join-Path $failures 'zip-doctor-summary.md'))
    Assert ([regex]::Matches($summary, 'FAILED:').Count -eq 4) 'Not all failures reported'
    Assert (@(Get-ChildItem -LiteralPath $failures -Force).Count -eq 5) 'Failure cleanup leaked files'
    Write-Host 'PASS: corrupt nested ZIP, impossible depth, duplicate entries and failed replacement preserve originals'
    Write-Host 'ALL TESTS PASSED'
}
finally {
    [IO.Directory]::Delete($work, $true)
}
