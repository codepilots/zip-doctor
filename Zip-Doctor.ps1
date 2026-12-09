<#
.SYNOPSIS
Repairs ZIP entry names, nested ZIPs, and Windows-incompatible paths.
.DESCRIPTION
Scans ZIP files directly inside Directory (not its subdirectories).
Removes __MACOSX directories at every archive depth. Paths inside each outer
ZIP, including nested ZIP filenames and separators, are limited to 60 UTF-16
code units. The outer ZIP filename and its Windows directory are not counted;
the outer ZIP is renamed only if its name is invalid (for example, contains a
comma). Extensions are preserved when space permits; ZIP extensions are
always preserved. When a path is too long, nested ZIP filenames are shortened
first, then the folders containing them, and the entries inside nested ZIPs
only as a last resort.

Changed archives receive a root zip-doctor.txt audit log. Unchanged archives
are not rewritten. Existing doctor logs are appended on subsequent repairs.
An unrelated file named zip-doctor.txt is renamed rather than overwritten.
zip-doctor-summary.md is overwritten with the results of each run.

Archives are rebuilt in temporary files without extracting entry paths onto
the filesystem. A failed repair leaves that original ZIP untouched, while
other ZIPs are still processed. Corrupt/encrypted/unsupported nested ZIPs,
duplicate file entries, and paths too deep for the limit cause explicit errors.
Have a backup: successful repairs replace the originals. Digitally signed
archives will lose their signature validity when changed. Temporary disk
space is needed for nested archives and rebuilt output.
.EXAMPLE
.\Zip-Doctor.ps1 -Directory 'C:\Downloads\Archives'
#>
#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })]
    [string] $Directory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

# .NET Framework cannot even read ZIP entries containing certain Windows-invalid
# characters. Patch only central-directory name bytes in a disposable copy.
if (-not ('ZipDoctor.CentralDirectory' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
namespace ZipDoctor {
    public static class CentralDirectory {
        public static string[] Prepare(string source, string destination) {
            File.Copy(source, destination);
            File.SetAttributes(destination, FileAttributes.Normal);
            using (var stream = new FileStream(destination, FileMode.Open, FileAccess.ReadWrite))
            using (var reader = new BinaryReader(stream, Encoding.UTF8, true)) {
                int length = (int)Math.Min(stream.Length, 65557);
                stream.Position = stream.Length - length;
                byte[] tail = reader.ReadBytes(length);
                int end = -1;
                for (int i = length - 22; i >= 0; i--) {
                    if (BitConverter.ToUInt32(tail, i) == 0x06054b50 &&
                        i + 22 + BitConverter.ToUInt16(tail, i + 20) == length) {
                        end = i;
                        break;
                    }
                }
                if (end < 0) throw new InvalidDataException("ZIP end record not found.");
                if (BitConverter.ToUInt16(tail, end + 4) != 0 ||
                    BitConverter.ToUInt16(tail, end + 6) != 0 ||
                    BitConverter.ToUInt16(tail, end + 8) != BitConverter.ToUInt16(tail, end + 10))
                    throw new InvalidDataException("Multi-volume ZIPs are not supported.");
                long count = BitConverter.ToUInt16(tail, end + 10);
                long offset = BitConverter.ToUInt32(tail, end + 16);
                if (count == 65535 || offset == UInt32.MaxValue ||
                    BitConverter.ToUInt32(tail, end + 12) == UInt32.MaxValue) {
                    long endPosition = stream.Length - length + end;
                    if (endPosition < 20) throw new InvalidDataException("Missing ZIP64 locator.");
                    stream.Position = endPosition - 20;
                    if (reader.ReadUInt32() != 0x07064b50 || reader.ReadUInt32() != 0)
                        throw new InvalidDataException("Invalid ZIP64 locator.");
                    ulong record = reader.ReadUInt64();
                    if (reader.ReadUInt32() != 1 || record > (ulong)stream.Length)
                        throw new InvalidDataException("Invalid or multi-volume ZIP64.");
                    stream.Position = (long)record;
                    if (reader.ReadUInt32() != 0x06064b50 || reader.ReadUInt64() < 44)
                        throw new InvalidDataException("Invalid ZIP64 end record.");
                    reader.ReadUInt16(); reader.ReadUInt16();
                    if (reader.ReadUInt32() != 0 || reader.ReadUInt32() != 0)
                        throw new InvalidDataException("Multi-volume ZIP64 is not supported.");
                    ulong diskCount = reader.ReadUInt64();
                    ulong totalCount = reader.ReadUInt64();
                    reader.ReadUInt64();
                    ulong directoryOffset = reader.ReadUInt64();
                    if (diskCount != totalCount || totalCount > Int32.MaxValue ||
                        directoryOffset > (ulong)stream.Length)
                        throw new InvalidDataException("Invalid ZIP64 central directory.");
                    count = (long)totalCount;
                    offset = (long)directoryOffset;
                }
                var names = new List<string>();
                var legacy = Encoding.GetEncoding(437);
                var utf8 = new UTF8Encoding(false, true);
                for (long i = 0; i < count; i++) {
                    if (offset < 0 || offset > stream.Length - 46)
                        throw new InvalidDataException("Central directory is outside the ZIP.");
                    stream.Position = offset;
                    byte[] header = reader.ReadBytes(46);
                    if (BitConverter.ToUInt32(header, 0) != 0x02014b50)
                        throw new InvalidDataException("Invalid central-directory entry.");
                    ushort flags = BitConverter.ToUInt16(header, 8);
                    if ((flags & 1) != 0)
                        throw new InvalidDataException("Encrypted ZIP entries are not supported.");
                    int nameLength = BitConverter.ToUInt16(header, 28);
                    int extraLength = BitConverter.ToUInt16(header, 30);
                    int commentLength = BitConverter.ToUInt16(header, 32);
                    byte[] name = reader.ReadBytes(nameLength);
                    if (name.Length != nameLength) throw new EndOfStreamException();
                    names.Add(((flags & 2048) != 0 ? (Encoding)utf8 : legacy).GetString(name));
                    bool changed = false;
                    for (int j = 0; j < name.Length; j++) {
                        byte b = name[j];
                        if (b < 32 || b == 34 || b == 60 || b == 62 || b == 124) {
                            name[j] = 95;
                            changed = true;
                        }
                    }
                    if (changed) {
                        stream.Position = offset + 46;
                        stream.Write(name, 0, name.Length);
                    }
                    offset += 46L + nameLength + extraLength + commentLength;
                }
                return names.ToArray();
            }
        }
    }
}
'@
}

$script:Limit = 60
$script:Compact = $false
$script:LogName = 'zip-doctor.txt'
$script:LogHeader = 'ZIP Doctor change log'
$script:Utf8 = New-Object System.Text.UTF8Encoding($false)

function New-Node {
    param([string] $Name, [string] $Kind, $Entry)
    [pscustomobject]@{
        Name = $Name
        NewName = $Name
        Kind = $Kind
        Entry = $Entry
        OriginalPath = $null
        Children = New-Object 'System.Collections.Generic.List[object]'
        Changes = New-Object 'System.Collections.Generic.List[string]'
        Removals = New-Object 'System.Collections.Generic.List[string]'
        NeedsLog = $false
        Archive = $null
        Tail = 0
        Minimum = 1
        DesiredTail = 0
        Desired = 1
        KeepTail = 0
        Keep = 1
        ShortestName = 1
    }
}

function Get-Base36 {
    param([int] $Number)
    $result = ''
    do {
        $result = '0123456789abcdefghijklmnopqrstuvwxyz'[$Number % 36] + $result
        $Number = [int][Math]::Floor($Number / 36)
    } while ($Number -gt 0)
    $result
}

function Get-SafeName {
    param([string] $Name)
    $name = [regex]::Replace($Name, '[<>:"/\\|?*,\p{Cc}]', '_').TrimEnd(' ', '.')
    if ($name -eq '') { $name = '_' }
    if ($name -match '^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|CLOCK\$|COM[1-9\u00b9\u00b2\u00b3]|LPT[1-9\u00b9\u00b2\u00b3]) *(\.|$)') {
        $name = '_' + $name
    }
    $name
}

function Get-NamePrefix {
    param([string] $Name, [int] $Length)
    $prefix = $Name.Substring(0, $Length)
    if ($Length -gt 0 -and [char]::IsHighSurrogate($prefix[$Length - 1])) {
        $prefix = $prefix.Substring(0, $Length - 1) + '_'
    }
    $prefix
}

function Get-FittedName {
    param([string] $Name, [int] $Budget, [string] $Suffix = '')
    $extension = [IO.Path]::GetExtension($Name)
    $stem = $Name.Substring(0, $Name.Length - $extension.Length)
    # Dotfiles such as .gitignore are all stem, not all extension.
    if ($stem.Length -eq 0) { $stem = $Name; $extension = '' }
    if ($extension.Length + $Suffix.Length + 1 -le $Budget) {
        $length = [Math]::Min($stem.Length, $Budget - $extension.Length - $Suffix.Length)
        $prefix = (Get-NamePrefix $stem $length).TrimEnd(' ', '.')
        if ($prefix -eq '') { $prefix = '_' }
        $candidate = $prefix + $Suffix + $extension
    }
    else {
        $length = [Math]::Min($Name.Length, $Budget - $Suffix.Length)
        if ($length -lt 1) { return $null }
        $candidate = (Get-NamePrefix $Name $length) + $Suffix
    }
    # Truncation itself can produce a reserved device name or a trailing dot.
    $candidate = Get-SafeName $candidate
    if ($candidate.Length -gt $Budget) {
        $candidate = '_' + $candidate.Substring(2)
    }
    $candidate
}

function Get-UniqueName {
    param([string] $Name, [int] $Budget, $Used, [int] $Count, [bool] $IsZip)
    if ($Budget -lt 1 -or ($IsZip -and $Budget -lt 5)) {
        throw "Cannot fit '$Name' into the combined $script:Limit-character path limit."
    }
    $safe = Get-SafeName $Name
    for ($i = 0; $i -le $Count + 100; $i++) {
        $suffix = ''
        if ($i -gt 0) { $suffix = '~' + (Get-Base36 $i) }
        $candidate = Get-FittedName $safe $Budget $suffix
        if ($candidate -and (-not $IsZip -or $candidate.EndsWith('.zip', [StringComparison]::OrdinalIgnoreCase))) {
            if ($Used.Add($candidate)) { return $candidate }
        }
        if ($i -gt 0) {
            $candidate = Get-Base36 $i
            if ($IsZip) { $candidate += '.zip' }
            if ($candidate.Length -le $Budget -and $Used.Add($candidate)) { return $candidate }
        }
    }
    throw "Cannot allocate a unique Windows filename for '$Name' within $Budget characters."
}

function Read-ZipTree {
    param($Node, [string] $Path, $State, [int] $Depth = 0)
    if ($Depth -gt 30) {
        throw 'Nested archive depth exceeds what can fit in a 60-character combined path.'
    }
    $readablePath = Join-Path $State.Temp ([guid]::NewGuid().ToString() + '.zip')
    $originalNames = [ZipDoctor.CentralDirectory]::Prepare($Path, $readablePath)
    $archive = [IO.Compression.ZipFile]::Open($readablePath, [IO.Compression.ZipArchiveMode]::Read, [Text.Encoding]::GetEncoding(437))
    $State.Handles.Add($archive)
    $Node.Archive = $archive
    $entries = $archive.get_Entries()
    if ($entries.Count -ne $originalNames.Length) { throw 'ZIP central-directory entry count mismatch.' }
    $directories = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    $files = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $directories.Add('', $Node)
    for ($entryIndex = 0; $entryIndex -lt $entries.Count; $entryIndex++) {
        $entry = $entries[$entryIndex]
        $originalName = $originalNames[$entryIndex]
        $pathName = $originalName.Replace('\', '/')
        $isDirectory = $pathName.EndsWith('/') -or
            (($entry.ExternalAttributes -band 16) -ne 0) -or
            (($entry.ExternalAttributes -band 0xF0000000L) -eq 0x40000000L)
        $parts = @($pathName.Split('/') | Where-Object { $_ -ne '' })
        if ($parts.Count -eq 0) { throw "ZIP contains an entry with no filename: '$originalName'." }
        $directoryCount = $parts.Count - 1
        if ($isDirectory) { $directoryCount = $parts.Count }
        $remove = $false
        for ($i = 0; $i -lt $directoryCount; $i++) {
            if ($parts[$i] -ieq '__MACOSX') { $remove = $true; break }
        }
        if ($remove) {
            $Node.Removals.Add("Removed '$originalName' (__MACOSX).")
            continue
        }
        if (2 * $parts.Count - 1 -gt $script:Limit) {
            throw "Entry '$originalName' has too many path components to fit within 60 characters."
        }
        $parent = $Node
        $key = ''
        for ($i = 0; $i -lt $directoryCount; $i++) {
            $key += $parts[$i] + '/'
            if (-not $directories.ContainsKey($key)) {
                $folder = New-Node $parts[$i] 'Directory' $null
                $parent.Children.Add($folder)
                $directories.Add($key, $folder)
            }
            $parent = $directories[$key]
        }
        if ($isDirectory) {
            if ($null -ne $parent.Entry) { throw "Duplicate directory entry '$originalName'." }
            $parent.Entry = $entry
            $parent.OriginalPath = $originalName
            continue
        }
        $key += $parts[-1]
        if (-not $files.Add($key)) { throw "Duplicate file entry '$originalName'." }
        $child = New-Node $parts[-1] 'File' $entry
        $child.OriginalPath = $originalName
        $parent.Children.Add($child)
        if ($parts.Count -eq 1 -and $parts[0] -ieq $script:LogName) {
            $reader = New-Object IO.StreamReader($entry.Open(), $script:Utf8, $true)
            try {
                $buffer = New-Object char[] $script:LogHeader.Length
                $read = $reader.ReadBlock($buffer, 0, $buffer.Length)
                if ($read -eq $buffer.Length -and (-join $buffer) -ceq $script:LogHeader) {
                    $child.Kind = 'Log'
                }
            }
            finally { $reader.Dispose() }
        }
        if ($parts[-1].EndsWith('.zip', [StringComparison]::OrdinalIgnoreCase)) {
            $child.Kind = 'Archive'
            $nestedPath = Join-Path $State.Temp ([guid]::NewGuid().ToString() + '.zip')
            $inputStream = $entry.Open()
            $outputStream = [IO.File]::Create($nestedPath)
            try { $inputStream.CopyTo($outputStream) }
            finally { $outputStream.Dispose(); $inputStream.Dispose() }
            Read-ZipTree $child $nestedPath $State ($Depth + 1)
        }
    }
}

function Measure-Tree {
    param($Node, [int] $NameWidth = 1)
    $minimumName = $NameWidth
    if ($Node.Kind -eq 'Archive') { $minimumName = [Math]::Max(5, $NameWidth + 4) }
    $Node.ShortestName = $minimumName
    if (-not $script:Compact -and $Node.Kind -ne 'Log' -and $null -ne $Node.Name) {
        # Reserve a readable stem plus extension so parent folders cannot consume the whole budget.
        $safe = Get-SafeName $Node.Name
        $extension = ''
        if ($Node.Kind -ne 'Directory') { $extension = [IO.Path]::GetExtension($safe) }
        if ($extension.Length -gt 10 -or $extension -eq $safe) { $extension = '' }
        $minimumName = [Math]::Max($minimumName, [Math]::Min($safe.Length, 8 + $extension.Length))
    }
    if ($Node.Kind -eq 'Log') { $minimumName = $script:LogName.Length }
    $maxChild = 0
    $maxDesired = 0
    $maxKeep = 0
    $width = (Get-Base36 ($Node.Children.Count + 1)).Length
    foreach ($child in $Node.Children) {
        Measure-Tree $child $width
        $maxChild = [Math]::Max($maxChild, $child.Minimum)
        $maxDesired = [Math]::Max($maxDesired, $child.Desired)
        $maxKeep = [Math]::Max($maxKeep, $child.Keep)
    }
    if ($Node.Kind -eq 'Archive' -and $Node.NeedsLog) {
        $maxChild = [Math]::Max($maxChild, $script:LogName.Length)
        $maxDesired = [Math]::Max($maxDesired, $script:LogName.Length)
        $maxKeep = [Math]::Max($maxKeep, $script:LogName.Length)
    }
    $Node.Tail = 0
    $Node.DesiredTail = 0
    $Node.KeepTail = 0
    if ($maxChild -gt 0) { $Node.Tail = 1 + $maxChild }
    if ($maxDesired -gt 0) { $Node.DesiredTail = 1 + $maxDesired }
    if ($maxKeep -gt 0) { $Node.KeepTail = 1 + $maxKeep }
    $Node.Minimum = $minimumName + $Node.Tail
    # Length needed to keep this node and everything beneath it unshortened.
    $desiredName = $script:LogName.Length
    if ($Node.Kind -ne 'Log' -and $null -ne $Node.Name) { $desiredName = (Get-SafeName $Node.Name).Length }
    $Node.Desired = [Math]::Max($Node.Minimum, $desiredName + $Node.DesiredTail)
    # Length needed to keep nested ZIP contents unshortened when nested ZIP names
    # and the folders leading to them are shortened first.
    if ($Node.Kind -eq 'Archive') { $keep = $Node.ShortestName + $Node.DesiredTail }
    elseif ($Node.Kind -eq 'Directory') { $keep = $minimumName + $Node.KeepTail }
    else { $keep = $Node.Minimum }
    $Node.Keep = [Math]::Min($Node.Desired, $keep)
}

function Set-TreeNames {
    param($Node, [string] $Prefix)
    $used = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    if ($Node.Kind -eq 'Archive' -and
        ($Node.NeedsLog -or @($Node.Children | Where-Object { $_.Kind -eq 'Log' }).Count -gt 0)) {
        [void] $used.Add($script:LogName)
    }
    foreach ($child in $Node.Children) {
        if ($child.Kind -eq 'Log') {
            $child.NewName = $script:LogName
        }
        else {
            $available = $script:Limit - $Prefix.Length - [int]($Prefix -ne '')
            $budget = $available - $child.Tail
            # Shorten nested ZIP names, then folders leading to them, before nested ZIP contents.
            if ($child.Kind -eq 'Archive') {
                $preferred = [Math]::Max($available - $child.DesiredTail, $child.ShortestName)
                $budget = [Math]::Min($budget, $preferred)
            }
            elseif ($child.Kind -eq 'Directory') {
                $preferred = [Math]::Max($available - $child.KeepTail, $child.Minimum - $child.Tail)
                $budget = [Math]::Min($budget, $preferred)
            }
            $child.NewName = Get-UniqueName $child.Name $budget $used $Node.Children.Count ($child.Kind -eq 'Archive')
        }
        $childPrefix = $child.NewName
        if ($Prefix -ne '') { $childPrefix = $Prefix + '/' + $child.NewName }
        Set-TreeNames $child $childPrefix
    }
}

function Collect-Changes {
    param($Node, $Owner, [string] $LocalPath = '')
    if ($Node.Kind -eq 'Archive') {
        $Node.Changes.Clear()
        foreach ($removal in $Node.Removals) { $Node.Changes.Add($removal) }
    }
    foreach ($child in $Node.Children) {
        $newPath = $LocalPath + $child.NewName
        if ($child.Kind -eq 'Directory') { $newPath += '/' }
        if ($null -ne $child.Entry -and $child.OriginalPath -cne $newPath) {
            $Owner.Changes.Add("Renamed '$($child.OriginalPath)' -> '$newPath'.")
        }
        if ($child.Kind -eq 'Archive') {
            Collect-Changes $child $child
            foreach ($change in $child.Changes) {
                $Owner.Changes.Add("Nested ZIP '$newPath': $change")
            }
        }
        elseif ($child.Kind -eq 'Directory') {
            Collect-Changes $child $Owner $newPath
        }
    }
}

function Set-RequiredLogs {
    param($Node)
    $changed = $false
    if ($Node.Kind -eq 'Archive' -and $Node.Changes.Count -gt 0 -and -not $Node.NeedsLog) {
        $Node.NeedsLog = $true
        $changed = $true
    }
    foreach ($child in $Node.Children) {
        if (Set-RequiredLogs $child) { $changed = $true }
    }
    $changed
}

function Copy-Entry {
    param($Archive, [string] $Name, $Source)
    $target = $Archive.CreateEntry($Name, [IO.Compression.CompressionLevel]::Optimal)
    $target.LastWriteTime = $Source.LastWriteTime
    $target.ExternalAttributes = $Source.ExternalAttributes
    $inputStream = $Source.Open()
    $outputStream = $target.Open()
    try { $inputStream.CopyTo($outputStream) }
    finally { $outputStream.Dispose(); $inputStream.Dispose() }
}

function Write-ZipTree {
    param($Node, [string] $Path, $State)
    $archive = [IO.Compression.ZipFile]::Open($Path, [IO.Compression.ZipArchiveMode]::Create)
    try {
        Write-Children $Node $Node $archive '' $State
        $log = $archive.CreateEntry($script:LogName)
        $writer = New-Object IO.StreamWriter($log.Open(), $script:Utf8)
        try {
            foreach ($previous in $Node.Children) {
                if ($previous.Kind -eq 'Log') {
                    $reader = New-Object IO.StreamReader($previous.Entry.Open(), $script:Utf8, $true)
                    try { $writer.WriteLine($reader.ReadToEnd()) }
                    finally { $reader.Dispose() }
                }
            }
            $writer.WriteLine($script:LogHeader + ' - ' + [DateTime]::UtcNow.ToString('o'))
            foreach ($change in $Node.Changes) { $writer.WriteLine($change) }
        }
        finally { $writer.Dispose() }
    }
    finally { $archive.Dispose() }
}

function Write-Children {
    param($Folder, $Owner, $Archive, [string] $Prefix, $State)
    foreach ($child in $Folder.Children) {
        $path = $Prefix + $child.NewName
        if ($child.Kind -eq 'Log') { continue }
        if ($child.Kind -eq 'Directory') {
            $path += '/'
            if ($null -ne $child.Entry) { Copy-Entry $Archive $path $child.Entry }
            Write-Children $child $Owner $Archive $path $State
        }
        elseif ($child.Kind -eq 'Archive' -and $child.Changes.Count -gt 0) {
            $nestedPath = Join-Path $State.Temp ([guid]::NewGuid().ToString() + '.zip')
            Write-ZipTree $child $nestedPath $State
            $target = $Archive.CreateEntry($path, [IO.Compression.CompressionLevel]::Optimal)
            $target.LastWriteTime = $child.Entry.LastWriteTime
            $target.ExternalAttributes = $child.Entry.ExternalAttributes
            $inputStream = [IO.File]::OpenRead($nestedPath)
            $outputStream = $target.Open()
            try { $inputStream.CopyTo($outputStream) }
            finally { $outputStream.Dispose(); $inputStream.Dispose() }
        }
        else { Copy-Entry $Archive $path $child.Entry }
    }
}

function ConvertTo-ReportText {
    param([string] $Text)
    $Text.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;').Replace("`r", '\r').Replace("`n", '\n')
}

$directoryPath = (Resolve-Path -LiteralPath $Directory).ProviderPath
$zipFiles = @(Get-ChildItem -LiteralPath $directoryPath -File |
    Where-Object { $_.Extension -ieq '.zip' } | Sort-Object Name)
$occupied = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($item in Get-ChildItem -LiteralPath $directoryPath -Force) { [void] $occupied.Add($item.Name) }
$report = New-Object 'System.Collections.Generic.List[string]'
$report.Add('# ZIP Doctor summary')
$report.Add('')
$report.Add('Run (UTC): ' + [DateTime]::UtcNow.ToString('o'))
$report.Add('Limit: 60 characters for paths inside each outer ZIP, including nested ZIP paths; the outer ZIP filename is not counted.')
$report.Add('')
$failures = 0
if ($zipFiles.Count -eq 0) { $report.Add('No ZIP files found.') }
foreach ($file in $zipFiles) {
    $tempDirectory = Join-Path ([IO.Path]::GetTempPath()) ('zip-doctor-' + [guid]::NewGuid().ToString())
    $state = [pscustomobject]@{
        Temp = $tempDirectory
        Handles = New-Object 'System.Collections.Generic.List[object]'
    }
    $replacement = $null
    $report.Add('## ' + (ConvertTo-ReportText $file.Name))
    $report.Add('')
    try {
        [void] [IO.Directory]::CreateDirectory($tempDirectory)
        $root = New-Node $file.Name 'Archive' $null
        Read-ZipTree $root $file.FullName $state
        foreach ($script:Compact in @($false, $true)) {
            try {
                do {
                    Measure-Tree $root
                    $available = New-Object 'System.Collections.Generic.HashSet[string]' ($occupied, [StringComparer]::OrdinalIgnoreCase)
                    [void] $available.Remove($file.Name)
                    # The outer name is outside the limit; it is only renamed if it is invalid.
                    $root.NewName = Get-UniqueName $file.Name 255 $available $available.Count $true
                    Set-TreeNames $root ''
                    Collect-Changes $root $root
                    if ($root.Name -cne $root.NewName) {
                        $root.Changes.Insert(0, "Renamed outer ZIP '$($root.Name)' -> '$($root.NewName)'.")
                    }
                } while (Set-RequiredLogs $root)
                break
            }
            catch {
                # Readable allocation did not fit; retry with the most compact allocation.
                if ($script:Compact) { throw }
            }
        }
        if ($root.Changes.Count -eq 0) {
            $report.Add('Unchanged; no log added and archive not rewritten.')
            Write-Host "Unchanged: $($file.Name)"
        }
        else {
            # Keep the final replacement on the same volume as the original.
            $replacement = Join-Path $directoryPath ('.zip-doctor-' + [guid]::NewGuid().ToString() + '.tmp')
            Write-ZipTree $root $replacement $state
            foreach ($handle in $state.Handles) { $handle.Dispose() }
            $state.Handles.Clear()
            $destination = Join-Path $directoryPath $root.NewName
            if ($root.Name -ceq $root.NewName) {
                [IO.File]::Replace($replacement, $file.FullName, [System.Management.Automation.Language.NullString]::Value)
            }
            else {
                # Rename the original first so a failed replacement can be rolled back.
                [IO.File]::Move($file.FullName, $destination)
                try { [IO.File]::Replace($replacement, $destination, [System.Management.Automation.Language.NullString]::Value) }
                catch {
                    [IO.File]::Move($destination, $file.FullName)
                    throw
                }
            }
            [void] $occupied.Remove($file.Name)
            [void] $occupied.Add($root.NewName)
            $report.Add('<pre>')
            foreach ($change in $root.Changes) { $report.Add((ConvertTo-ReportText $change)) }
            $report.Add('</pre>')
            Write-Host "Repaired: $($file.Name) -> $($root.NewName)"
        }
    }
    catch {
        $failures++
        $message = "FAILED: $($file.Name): $($_.Exception.Message)"
        $report.Add('<pre>' + (ConvertTo-ReportText $message) + '</pre>')
        Write-Warning $message
    }
    finally {
        foreach ($handle in $state.Handles) { $handle.Dispose() }
        if ($replacement -and [IO.File]::Exists($replacement)) { [IO.File]::Delete($replacement) }
        if ([IO.Directory]::Exists($tempDirectory)) { [IO.Directory]::Delete($tempDirectory, $true) }
    }
    $report.Add('')
}
$summaryPath = Join-Path $directoryPath 'zip-doctor-summary.md'
[IO.File]::WriteAllLines($summaryPath, $report, $script:Utf8)
Write-Host "Summary: $summaryPath"
if ($failures -gt 0) { throw "$failures ZIP file(s) could not be repaired. See '$summaryPath'." }
