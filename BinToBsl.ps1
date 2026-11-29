#Requires -Version 5.1
<#
.SYNOPSIS
    Extracts a BSL module from a 1C ordinary form.
.DESCRIPTION
    Pass a BIN file or a directory to scan recursively. The module is saved
    beside the input as <name>/<name>.bsl in UTF-8.
.PARAMETER Force
    Replace an existing BSL file.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [string]$Path,

    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$endOfChain = 0x7fffffff
$utf8 = [System.Text.UTF8Encoding]::new($false, $true)
$pageHeaderPattern = '\A\r\n([0-9A-Fa-f]{8}) ([0-9A-Fa-f]{8}) ([0-9A-Fa-f]{8})'

function Read-ContainerEntry {
    param(
        [byte[]]$Container,
        [long]$Offset,
        [switch]$Module
    )

    $headerSize = 31
    $visited = [System.Collections.Generic.HashSet[long]]::new()
    $entry = [System.IO.MemoryStream]::new()
    $remaining = $null

    try {
        do {
            if ($Offset -lt 16 -or $Offset -gt $Container.Length - $headerSize -or -not $visited.Add($Offset)) {
                throw "Invalid container page offset: $Offset."
            }

            $header = [System.Text.Encoding]::ASCII.GetString($Container, $Offset, $headerSize)
            if ($header -cnotmatch $pageHeaderPattern) {
                throw "Invalid container page header at offset $Offset."
            }
            $entrySize = [Convert]::ToInt64($Matches[1], 16)
            $pageSize = [Convert]::ToInt64($Matches[2], 16)
            $nextPage = [Convert]::ToInt64($Matches[3], 16)
            $dataOffset = $Offset + $headerSize

            if ($header.Substring(28) -cne " `r`n") {
                # Some ordinary forms insert a UTF-8 BOM before the header's
                # final space and CRLF. Their recorded sizes can be stale.
                if (-not $Module -or $null -ne $remaining -or $nextPage -ne $endOfChain -or
                    $dataOffset + 3 -gt $Container.Length -or
                    $Container[$Offset + 28] -ne 0xef -or $Container[$Offset + 29] -ne 0xbb -or
                    $Container[$Offset + 30] -ne 0xbf -or
                    [System.Text.Encoding]::ASCII.GetString($Container, $dataOffset, 3) -cne " `r`n") {
                    throw "Invalid container page header ending at offset $Offset."
                }

                $moduleEnd = $dataOffset + $pageSize
                $dataOffset += 3
                if ($moduleEnd -lt $dataOffset -or $moduleEnd -gt $Container.Length) {
                    throw "Invalid module page size at offset $Offset."
                }
                # A complete page header or NUL padding marks the end of
                # this module. Start at the declared page boundary.
                while ($moduleEnd -lt $Container.Length -and $Container[$moduleEnd] -ne 0) {
                    if ($Container[$moduleEnd] -eq 13 -and $moduleEnd -le $Container.Length - $headerSize) {
                        $nextHeader = [System.Text.Encoding]::ASCII.GetString($Container, $moduleEnd, $headerSize)
                        if ($nextHeader -cmatch ($pageHeaderPattern + ' \r\n\z')) {
                            break
                        }
                    }
                    $moduleEnd++
                }
                $pageSize = $moduleEnd - $dataOffset
                $entrySize = $pageSize
            }
            if ($null -eq $remaining) {
                $remaining = $entrySize
            }

            $count = [Math]::Min($remaining, $pageSize)
            if (($pageSize -eq 0 -and $remaining -gt 0) -or $count -gt $Container.Length - $dataOffset) {
                throw "Invalid container page size at offset $Offset."
            }
            $entry.Write($Container, $dataOffset, $count)
            $remaining -= $count
            $Offset = $nextPage
        } while ($remaining -gt 0 -and $Offset -ne $endOfChain)

        if ($remaining -ne 0) {
            throw 'Incomplete container entry.'
        }
        return ,$entry.ToArray()
    }
    finally {
        $entry.Dispose()
    }
}

function Get-ModuleText {
    param([byte[]]$Container)

    $table = Read-ContainerEntry $Container 16
    $recordSize = 12
    if ($table.Length % $recordSize -ne 0) {
        throw 'Invalid container directory size.'
    }

    for ($record = 0; $record -lt $table.Length; $record += $recordSize) {
        if ([BitConverter]::ToUInt32($table, $record + 8) -ne $endOfChain) {
            throw 'Invalid container directory record.'
        }
        $metadataOffset = [BitConverter]::ToUInt32($table, $record)
        $metadata = Read-ContainerEntry $Container $metadataOffset
        # The name follows 20 bytes of attributes and precedes four zero bytes.
        if ($metadata.Length -lt 24 -or $metadata.Length % 2 -ne 0) {
            throw 'Invalid container entry metadata.'
        }
        $name = [System.Text.Encoding]::Unicode.GetString($metadata, 20, $metadata.Length - 24)
        if ($name -eq 'module') {
            $moduleOffset = [BitConverter]::ToUInt32($table, $record + 4)
            $bytes = Read-ContainerEntry $Container $moduleOffset -Module
            $moduleText = $utf8.GetString($bytes).TrimStart([char]0xfeff).TrimEnd([char]0)
            if ([string]::IsNullOrWhiteSpace($moduleText) -or $moduleText -match '[\x00-\x08\x0E-\x1F]') {
                throw 'The module does not contain readable BSL text.'
            }
            return $moduleText
        }
    }

    throw 'The container does not have a module entry.'
}

try {
    $item = Get-Item -LiteralPath $Path
    if ($item -is [System.IO.DirectoryInfo]) {
        $files = @(Get-ChildItem -LiteralPath $item.FullName -Filter '*.bin' -File -Recurse |
            Where-Object Extension -EQ '.bin')
    } elseif ($item -is [System.IO.FileInfo] -and $item.Extension -eq '.bin') {
        $files = @($item)
    } else {
        throw 'Specify a .bin file or a directory.'
    }
    if ($files.Count -eq 0) {
        throw 'No .bin files found.'
    }
}
catch {
    Write-Error -Message $_.Exception.Message -ErrorAction Continue
    exit 1
}

$failed = 0
foreach ($file in $files) {
    try {
        $moduleText = Get-ModuleText ([System.IO.File]::ReadAllBytes($file.FullName))
        $outputDir = Join-Path $file.DirectoryName $file.BaseName
        $outputPath = Join-Path $outputDir ($file.BaseName + '.bsl')
        if (-not $Force -and [System.IO.File]::Exists($outputPath)) {
            throw "Output already exists. Use -Force to replace it: $outputPath"
        }
        [void][System.IO.Directory]::CreateDirectory($outputDir)
        $tempPath = Join-Path $outputDir ([Guid]::NewGuid().ToString() + '.tmp')
        try {
            [System.IO.File]::WriteAllText($tempPath, $moduleText, $utf8)
            if ($Force -and [System.IO.File]::Exists($outputPath)) {
                [System.IO.File]::Replace($tempPath, $outputPath, [NullString]::Value)
            } else {
                [System.IO.File]::Move($tempPath, $outputPath)
            }
        }
        finally {
            [System.IO.File]::Delete($tempPath)
        }
        Write-Output $outputPath
    }
    catch {
        $failed++
        Write-Error -Message ("$($file.FullName): " + $_.Exception.Message) -ErrorAction Continue
    }
}

if ($failed -gt 0) {
    exit 1
}
exit 0
