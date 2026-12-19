# 为每个 Build 生成一个 Metalink XML，双架构版本在同一文件内输出 x86 和 x64。
[CmdletBinding()]
param(
    [string[]]$Build = @(),
    [string[]]$Arch = @(),
    [string]$OutputDir = "",
    [switch]$TestMode,
    [ValidateSet("true", "false")]
    [string]$IncludeCheckpointLCU = "false"
)

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
if (-not $OutputDir) { $OutputDir = Join-Path $PSScriptRoot "XML" }
$OutputDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDir)

$CFG = @{
    "14393" = @{ OS = "windows10.0"; Version = "1607"; Label = "LTSB 2016"; Arches = @("x64", "x86"); LCU = "Cumulative Update for Windows 10 Version 1607"; NET = ".NET Framework 4.8 Windows 10 1607"; SSU = "Servicing Stack Update for Windows 10 Version 1607" }
    "17763" = @{ OS = "windows10.0"; Version = "1809"; Label = "LTSC 2019"; Arches = @("x64", "x86"); LCU = "Cumulative Update for Windows 10 Version 1809"; NET = ".NET Framework 4.8 Windows 10 1809" }
    "19041" = @{ OS = "windows10.0"; Version = "22H2"; Label = "22H2 / LTSC 2021"; Arches = @("x64", "x86"); LCU = "Cumulative Update for Windows 10 Version 22H2"; NET = ".NET Framework 4.8.1 Windows 10 22H2"; NetVersion = "4.8.1" }
    "26100" = @{ OS = "windows11.0"; Version = "26H2"; Label = "26H2"; Arches = @("x64"); LCU = "Cumulative Update for Windows 11 Version 26H2"; NET = ".NET Framework 3.5 and 4.8.1 for Windows 11, version 26H2"; CheckpointKB = 5043080 }
}

$catalogRoot = "https://www.catalog.update.microsoft.com"
$searchCache = @{}
$linksCache = @{}
$detailsCache = @{}
$urlStatusCache = @{}

function Invoke-CatalogRequest {
    param([string]$Uri, [hashtable]$Body)
    foreach ($delay in @(0, 500, 1500)) {
        if ($delay) { Start-Sleep -Milliseconds $delay }
        try {
            $request = @{ Uri = $Uri; UseBasicParsing = $true; TimeoutSec = 15; ErrorAction = "Stop" }
            if ($Body) {
                $request.Method = "Post"
                $request.Body = $Body
                $request.ContentType = "application/x-www-form-urlencoded"
            }
            return Invoke-WebRequest @request
        } catch {
            $lastError = $_
        }
    }
    Write-Warning "Catalog 请求失败：$Uri，$lastError"
}

function Search-Catalog($Query) {
    if ($searchCache.ContainsKey($Query)) { return $searchCache[$Query] }
    $uri = "$catalogRoot/v7/site/Search.aspx?q=$([uri]::EscapeDataString($Query))"
    $pattern = '(?is)<a\b[^>]*\bid\s*=\s*[''"]([a-f0-9-]{36})_link[''"][^>]*>(.*?)</a>'
    foreach ($attempt in 1..3) {
        $response = Invoke-CatalogRequest $uri
        if (-not $response) { return }
        $items = @(
            foreach ($match in [regex]::Matches($response.Content, $pattern)) {
                $title = [Net.WebUtility]::HtmlDecode(($match.Groups[2].Value -replace '<[^>]+>', '')).Trim()
                if ($title) { [pscustomobject]@{ Guid = $match.Groups[1].Value; Title = $title } }
            }
        )
        if ($items.Count -eq 0 -and $response.Content -match 'did not (?:find|return) any results|no updates were found|no results found') {
            $searchCache[$Query] = @()
            return
        }
        if ($items.Count -gt 0 -and ($items.Title -match 'Cumulative Update|Servicing Stack|Dynamic Update|Safe OS|\.NET Framework')) {
            $searchCache[$Query] = $items
            return $items
        }
        if ($attempt -lt 3) { Start-Sleep -Milliseconds (500 * $attempt) }
    }
    Write-Warning "Catalog 搜索结果无法识别：$Query"
}

function Get-KBNumber([string]$Text) {
    if ($Text -match '\bKB(\d+)\b' -or $Text -match '(?<![a-z0-9])KB(\d+)(?=[-_.])') {
        return [int]$Matches[1]
    }
    return 0
}

function Get-UrlFileName([string]$Url) {
    $uri = $null
    if ([uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri) -and $uri.Scheme -in @("http", "https")) {
        return [uri]::UnescapeDataString($uri.Segments[-1])
    }
    return ""
}

function Get-ArchFromUrl([string]$Url) {
    $uri = $null
    $path = $Url
    if ([uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri)) { $path = $uri.AbsolutePath }
    if ($path -match '(?:^|[/_.-])(x64|x86|arm64)(?=[/_.-]|$)') {
        return $Matches[1].ToLowerInvariant()
    }
    return ""
}

function Get-FileArch($File) {
    $hints = @(
        if ($File.Language -in @("x64", "x86", "arm64")) { $File.Language.ToLowerInvariant() }
        Get-ArchFromUrl $File.FileName
        Get-ArchFromUrl $File.Url
    )
    $arches = @($hints | Where-Object { $_ } | Select-Object -Unique)
    if ($arches.Count -eq 1) { return $arches[0] }
    return ""
}

function Get-Links($Guid) {
    if ($linksCache.ContainsKey($Guid)) { return $linksCache[$Guid] }
    $response = Invoke-CatalogRequest "$catalogRoot/DownloadDialog.aspx" @{ UpdateIDs = "[{size:0,UpdateID:'$Guid',UpdateIDInfo:'$Guid'}]" }
    if (-not $response) { return }
    $pattern = '(?i)downloadInformation\[\d+\]\.files\[\d+\]\.url\s*=\s*[''"]([^''"]+)[''"]'
    $links = @(
        foreach ($match in [regex]::Matches($response.Content, $pattern)) {
            $url = [Net.WebUtility]::HtmlDecode($match.Groups[1].Value) -replace '://www\.download\.windowsupdate\.', '://download.windowsupdate.'
            $name = Get-UrlFileName $url
            $kb = Get-KBNumber $name
            if ($kb -and $name -match '_([a-f0-9]{40})\.(msu|cab)$') {
                [pscustomobject]@{ FileName = $name; Url = $url; Sha1 = $Matches[1]; KB = $kb; Language = "" }
            }
        }
    )
    if ($links.Count -eq 0) {
        Write-Warning "Catalog 未返回带有效 SHA-1 的更新文件：$Guid"
        return
    }
    $linksCache[$Guid] = @($links | Sort-Object Url -Unique)
    return $linksCache[$Guid]
}

function Get-PackageFiles($Files, $Config, $TargetArch, $Kind) {
    $expectedOS = [regex]::Escape($Config.OS)
    foreach ($file in $Files) {
        if ($file.Sha1 -notmatch '^[a-f0-9]{40}$' -or (Get-FileArch $file) -ne $TargetArch) { continue }
        $name = Get-UrlFileName $file.Url
        if ($Kind -eq "CAB") {
            if ($name -match '\.cab$' -and ($name -notmatch '^windows\d+\.\d+' -or $name -match "^$expectedOS[-_]")) { $file }
            continue
        }
        if ($name -notmatch "^$expectedOS[-_].*\.msu$") { continue }
        $isNet = $name -match '[-_.]ndp[^/]*\.msu$'
        if ($Kind -ne "NET" -and -not $isNet) { $file }
        if ($Kind -eq "NET" -and $isNet -and ($Config.NetVersion -ne "4.8.1" -or $name -match '[-_.]ndp481(?=[-_.]|$)')) { $file }
    }
}

function Get-CabKind([string]$Title) {
    if ($Title -match 'Safe OS') { return "SafeOS" }
    if ($Title -match 'Setup Dynamic Update') { return "SetupDU" }
    return ""
}

function Select-CatalogCandidates($Items, $Config, $TargetArch, $Kind, [string]$CabKind = "") {
    $version = [regex]::Escape($Config.Version)
    $ranked = foreach ($item in $Items) {
        $title = $item.Title
        if ($title -match '\bserver operating system\b|\bWindows Server\b') { continue }
        if ($title -match '\bfor (x86|x64|arm64)(?![a-z0-9])' -and $Matches[1] -ne $TargetArch) { continue }
        if ($Kind -in @("LCU", "SSU") -and $title -notmatch "\bfor $TargetArch(?![a-z0-9])") { continue }
        $hasVersion = $title -match '\b(?:\d{2}H[12]|version\s+\d{4}|1507|1511|1607|1703|1709|1803|1809|1903|1909|2004)\b'
        $targetVersion = $title -match "\b$version\b"
        if ($hasVersion -and -not $targetVersion) { continue }

        $isMatch = switch ($Kind) {
            "LCU" { $title -match 'Cumulative Update' -and $title -notmatch '\.NET|Dynamic Update|Safe OS' }
            "SSU" { $title -match 'Servicing Stack' }
            "NET" {
                $title -match '\.NET Framework' -and
                    ($Config.NetVersion -ne "4.8.1" -or ($title -match '(?<![\d.])4\.8\.1(?![\d.])' -and $title -notmatch '4\.8\s+and\s+4\.8\.1'))
            }
            "CAB" {
                $candidateKind = Get-CabKind $title
                if ($CabKind) { $candidateKind -eq $CabKind }
                else { $candidateKind -or $title -match 'Dynamic Update' }
            }
        }
        if (-not $isMatch) { continue }

        $month = [regex]::Match($title, '\b\d{4}-(?:0[1-9]|1[0-2])\b').Value
        $preferredNet = $Kind -ne "NET" -or $Config.NetVersion -eq "4.8.1" -or $Config.OS -eq "windows11.0" -or $title -notmatch '4\.7\.2|4\.8\.1'
        [pscustomobject]@{
            Guid = $item.Guid; Title = $title; KB = Get-KBNumber $title; TargetVersion = $targetVersion
            TargetArch = $title -match "\bfor $TargetArch(?![a-z0-9])"; PreferredNet = $preferredNet; Month = $month
        }
    }
    $ranked | Sort-Object TargetVersion, TargetArch, PreferredNet, Month, KB, Guid -Descending
}

function Find-Download($Candidates, $Config, $TargetArch, $Kind) {
    foreach ($candidate in $Candidates) {
        $links = Get-Links $candidate.Guid
        $files = @(Get-PackageFiles $links $Config $TargetArch $Kind)
        if ($candidate.KB) {
            $package = $files | Where-Object KB -eq $candidate.KB | Select-Object -First 1
        } else {
            $package = $files | Sort-Object KB -Descending:($Kind -ne "SSU") | Select-Object -First 1
        }
        if ($package) { return [pscustomobject]@{ Package = $package; Files = $files } }
    }
}

function Bootstrap-Search($Config, $TargetArch, $Kind) {
    $term = $Config[$Kind]
    if ($Kind -eq "SSU") { $term = "$term for $TargetArch-based Systems" }
    $items = Search-Catalog $term
    Find-Download (Select-CatalogCandidates $items $Config $TargetArch $Kind) $Config $TargetArch $Kind
}

function Get-SupersedingUpdates($Guid) {
    if ($detailsCache.ContainsKey($Guid)) { return $detailsCache[$Guid] }
    $response = Invoke-CatalogRequest "$catalogRoot/v7/site/ScopedViewInline.aspx?updateid=$Guid"
    if (-not $response) { return }
    $section = [regex]::Match($response.Content, '(?is)<div\b[^>]*\bid\s*=\s*[''"]supersededbyInfo[''"][^>]*>(.*?)</div>')
    if (-not $section.Success) { return }
    $pattern = '(?is)<a\b[^>]*\bhref\s*=\s*[''"][^''"]*updateid=([a-f0-9-]{36})[^''"]*[''"][^>]*>(.*?)</a>'
    $items = @(
        foreach ($match in [regex]::Matches($section.Groups[1].Value, $pattern)) {
            $title = [Net.WebUtility]::HtmlDecode(($match.Groups[2].Value -replace '<[^>]+>', '')).Trim()
            if ($title) { [pscustomobject]@{ Guid = $match.Groups[1].Value; Title = $title } }
        }
    )
    $detailsCache[$Guid] = $items
    return $items
}

function Follow-Chain($Old, $Config, $TargetArch, $Kind) {
    if (-not $Old -or -not $Old.KB) { return }
    $items = Search-Catalog "KB$($Old.KB)"
    $entries = @(Select-CatalogCandidates $items $Config $TargetArch $Kind | Where-Object { -not $_.KB -or $_.KB -eq $Old.KB })
    foreach ($entry in $entries) {
        $cabKind = if ($Kind -eq "CAB") { Get-CabKind $entry.Title }
        $links = Get-SupersedingUpdates $entry.Guid
        $replacement = Find-Download (Select-CatalogCandidates $links $Config $TargetArch $Kind $cabKind) $Config $TargetArch $Kind
        if ($replacement) { return $replacement }
    }
    if ($Kind -eq "CAB") { Find-Download $entries $Config $TargetArch $Kind }
}

function Resolve-Update($Old, $Config, $TargetArch, $Kind) {
    $chain = Follow-Chain $Old $Config $TargetArch $Kind
    $bootstrap = Bootstrap-Search $Config $TargetArch $Kind
    if (-not $bootstrap) { return $chain }
    if (-not $chain -or $chain.Package.KB -ne $bootstrap.Package.KB) { return $bootstrap }
    if ($bootstrap.Files.Count -gt $chain.Files.Count) { return $bootstrap }
    return $chain
}

function Test-UrlGone([string]$Url) {
    if ($urlStatusCache.ContainsKey($Url)) { return $urlStatusCache[$Url] }
    $gone = $false
    $response = $null
    try {
        $request = [Net.HttpWebRequest]::Create($Url)
        $request.Timeout = 8000
        $request.AddRange(0, 0)
        $response = $request.GetResponse()
    } catch {
        $errorCause = $_.Exception
        while ($errorCause -and $errorCause -isnot [Net.WebException]) { $errorCause = $errorCause.InnerException }
        if ($errorCause) {
            $response = $errorCause.Response
            $gone = $response -and [int]$response.StatusCode -in @(404, 410)
        }
    } finally {
        if ($response) { $response.Dispose() }
    }
    $urlStatusCache[$Url] = $gone
    return $gone
}

function Get-ExistingFiles([string]$Content) {
    if ($null -eq $Content -or $Content -eq "") { throw "清单为空。" }
    $xml = [xml]$Content
    if ($xml.DocumentElement.LocalName -ne "metalink" -or $xml.DocumentElement.NamespaceURI -ne "urn:ietf:params:xml:ns:metalink") {
        throw "清单不是 Metalink XML。"
    }
    foreach ($node in $xml.DocumentElement.SelectNodes("*[local-name()='file']")) {
        $name = $node.GetAttribute("name")
        $sha = $node.SelectSingleNode("*[local-name()='hash' and @type='sha-1']")
        [pscustomobject]@{ FileName = $name; Url = [string]$node.url; Sha1 = if ($sha) { $sha.InnerText } else { "" }; KB = Get-KBNumber $name; Language = [string]$node.language }
    }
}

function Get-OldMsu($Files, $Config, $TargetArch, $Kind) {
    $candidates = Get-PackageFiles $Files $Config $TargetArch $Kind |
        Where-Object { $_.KB -gt 0 -and $_.KB -ne $Config.CheckpointKB } | Sort-Object KB -Descending
    if ($Kind -eq "NET" -or -not $Config.SSU) { return ($candidates | Select-Object -First 1) }
    foreach ($file in $candidates) {
        $items = Search-Catalog "KB$($file.KB)"
        if (Select-CatalogCandidates $items $Config $TargetArch $Kind | Where-Object KB -eq $file.KB) { return $file }
    }
}

function Convert-ToStandardFileName($File, $Config, $TargetArch) {
    $ext = [IO.Path]::GetExtension((Get-UrlFileName $File.Url)).ToLowerInvariant()
    $suffix = if ($Config.Arches.Count -gt 1) { "-$TargetArch" } else { "" }
    [pscustomobject]@{
        FileName = "KB$($File.KB)$suffix$ext"; Language = $TargetArch
        Sha1 = $File.Sha1; Url = $File.Url; KB = $File.KB
    }
}

function Update-Architecture($OldFiles, $Config, $TargetArch, [bool]$IncludeCheckpoints) {
    $oldLcu = Get-OldMsu $OldFiles $Config $TargetArch "LCU"
    $lcu = Resolve-Update $oldLcu $Config $TargetArch "LCU"
    if (-not $lcu) { throw "未解析到 LCU。" }

    $packages = @($lcu.Package)
    if ($IncludeCheckpoints -and $Config.CheckpointKB) {
        # 仅使用选中 LCU 自己的文件列表补足检查点。
        $checkpoints = @($lcu.Files | Where-Object KB -ne $lcu.Package.KB)
        $packages += $checkpoints
        if ($Config.CheckpointKB -notin $packages.KB) {
            $oldCheckpoint = $OldFiles | Where-Object KB -eq $Config.CheckpointKB
            foreach ($checkpoint in (Get-PackageFiles $oldCheckpoint $Config $TargetArch "LCU")) {
                if (Test-UrlGone $checkpoint.Url) {
                    throw [IO.InvalidDataException]::new("已有检查点 KB$($checkpoint.KB) 的下载链接已失效。")
                }
                $packages += $checkpoint
            }
        }
    }

    $requiredKinds = @("NET")
    if ($Config.SSU) { $requiredKinds += "SSU" }
    foreach ($kind in $requiredKinds) {
        $old = Get-OldMsu $OldFiles $Config $TargetArch $kind
        $update = Resolve-Update $old $Config $TargetArch $kind
        if ($update) { $packages += $update.Package }
        elseif ($old) {
            if (Test-UrlGone $old.Url) {
                throw [IO.InvalidDataException]::new("已有 $kind KB$($old.KB) 的下载链接已失效，且找不到替代包。")
            }
            $packages += $old
            Write-Warning "[$TargetArch] 暂用已有 $kind KB$($old.KB)。"
        } else { throw "未解析到可用的 $kind 更新。" }
    }

    foreach ($oldCab in ($OldFiles | Where-Object FileName -Match '\.cab$')) {
        $cab = Follow-Chain $oldCab $Config $TargetArch "CAB"
        if ($cab) { $packages += $cab.Package }
        elseif ((Get-PackageFiles @($oldCab) $Config $TargetArch "CAB") -and -not (Test-UrlGone $oldCab.Url)) {
            $packages += $oldCab
        } else {
            throw [IO.InvalidDataException]::new("已有 CAB KB$($oldCab.KB) 不可用，且找不到替代包。")
        }
    }

    foreach ($package in $packages) { Convert-ToStandardFileName $package $Config $TargetArch }
}

function Test-ExistingArchitecture($Files, $Config, $TargetArch) {
    $msus = @(Get-PackageFiles $Files $Config $TargetArch "LCU" |
        Where-Object { $_.KB -gt 0 -and $_.KB -ne $Config.CheckpointKB } |
        Select-Object -ExpandProperty KB -Unique)
    $requiredMsus = if ($Config.SSU) { 2 } else { 1 }
    return ($msus.Count -ge $requiredMsus -and [bool](Get-PackageFiles $Files $Config $TargetArch "NET"))
}

function New-Meta4($Files) {
    $sb = [Text.StringBuilder]::new()
    $null = $sb.AppendLine('<metalink xmlns="urn:ietf:params:xml:ns:metalink"')
    $tab = [string][char]9
    $null = $sb.AppendLine("${tab}xmlns:xsi=""http://www.w3.org/2001/XMLSchema-instance"" xsi:noNamespaceSchemaLocation=""metalink4.xsd"">")
    foreach ($file in $Files) {
        $name = [Security.SecurityElement]::Escape($file.FileName)
        $language = [Security.SecurityElement]::Escape($file.Language)
        $sha = [Security.SecurityElement]::Escape($file.Sha1)
        $url = [Security.SecurityElement]::Escape($file.Url)
        $null = $sb.AppendLine("$tab<file name=""$name"">")
        if ($language) { $null = $sb.AppendLine("$tab$tab<language>$language</language>") }
        $null = $sb.AppendLine("$tab$tab<hash type=""sha-1"">$sha</hash>")
        $null = $sb.AppendLine("$tab$tab<url>$url</url>")
        $null = $sb.AppendLine("$tab</file>")
    }
    $null = $sb.AppendLine('</metalink>')
    return $sb.ToString()
}

function Get-FileSignature($Files) {
    $fields = @($Files | Sort-Object FileName | Select-Object FileName, Language, Sha1, Url)
    ConvertTo-Json -InputObject $fields -Compress
}

function Write-Meta4($Path, $Content, $PreviousContent) {
    $null = [xml]$Content
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    $temp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $key = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Path.ToUpperInvariant())))
    } finally { $sha.Dispose() }
    $mutex = [Threading.Mutex]::new($false, "Local\Update-Meta4-$key")
    $locked = $false
    try {
        [IO.File]::WriteAllText($temp, $Content, [Text.UTF8Encoding]::new($true))
        # 持锁比较读取时的内容并替换，避免两个单架构进程相互覆盖。
        try { $locked = $mutex.WaitOne([TimeSpan]::FromSeconds(10)) }
        catch [Threading.AbandonedMutexException] { $locked = $true }
        if (-not $locked) { throw "等待写入清单超时：$Path" }

        if ($null -ne $PreviousContent) {
            if (-not [IO.File]::Exists($Path) -or [IO.File]::ReadAllText($Path) -cne $PreviousContent) {
                throw "清单在运行期间已被其他进程更新：$Path"
            }
            [IO.File]::Replace($temp, $Path, [NullString]::Value)
        } else {
            [IO.File]::Move($temp, $Path)
        }
    } finally {
        if ($locked) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}

$allowedBuilds = @("14393", "17763", "19041", "26100")
if ($Build.Count -eq 0) { $Build = $allowedBuilds }
if ($Arch.Count -eq 0) { $Arch = @("x64", "x86") }
$Build = @($Build -split ',' | ForEach-Object { $_.Trim() } | Select-Object -Unique)
$Arch = @($Arch -split ',' | ForEach-Object { $_.Trim().ToLowerInvariant() } | Select-Object -Unique)
$unknown = @($Build | Where-Object { $_ -notin $allowedBuilds }) + @($Arch | Where-Object { $_ -notin @("x64", "x86") })
if ($unknown.Count) { throw "不支持的 Build 或架构：$($unknown -join ', ')" }
$includeCheckpoints = $IncludeCheckpointLCU -eq "true"

$processed = 0
$failed = @()
foreach ($bn in $Build) {
    $config = $CFG[$bn]
    $selectedArches = @($Arch | Where-Object { $_ -in $config.Arches })
    if ($selectedArches.Count -eq 0) {
        Write-Warning "[$bn] 没有可处理的目标架构。"
        continue
    }

    $processed++
    $path = Join-Path $OutputDir "$bn.xml"
    Write-Host "--- [$bn] $($config.Label) ---" -ForegroundColor Yellow
    try {
        $original = $null
        $oldFiles = @()
        if ([IO.File]::Exists($path)) {
            $original = [IO.File]::ReadAllText($path)
            $oldFiles = @(Get-ExistingFiles $original)
        }

        $files = @($oldFiles | Where-Object { (Get-FileArch $_) -notin $selectedArches })
        foreach ($ar in $selectedArches) {
            $oldArch = @($oldFiles | Where-Object { (Get-FileArch $_) -eq $ar })
            if ($null -eq $original) {
                $legacyPath = Join-Path $OutputDir "script_$($bn)_$ar.meta4"
                if ([IO.File]::Exists($legacyPath)) {
                    $oldArch = @(Get-ExistingFiles ([IO.File]::ReadAllText($legacyPath)) | Where-Object { (Get-FileArch $_) -eq $ar })
                }
            }

            try {
                $updated = @(Update-Architecture $oldArch $config $ar $includeCheckpoints)
                $files += $updated
            } catch [IO.InvalidDataException] {
                throw "[$ar] $_"
            } catch {
                if ($null -eq $original -or -not (Test-ExistingArchitecture $oldArch $config $ar)) { throw "[$ar] $_" }
                if (-not $includeCheckpoints -and $config.CheckpointKB) {
                    # 这类清单的非 .NET MSU 由主 LCU 和检查点组成。
                    $oldLcu = Get-OldMsu $oldArch $config $ar "LCU"
                    $checkpointUrls = @(Get-PackageFiles $oldArch $config $ar "LCU" |
                        Where-Object { $_.Url -cne $oldLcu.Url } | Select-Object -ExpandProperty Url)
                    $oldArch = @($oldArch | Where-Object { $_.KB -ne $config.CheckpointKB -and $_.Url -cnotin $checkpointUrls })
                }
                Write-Warning "[$ar] $_ 保留该架构原有的 $($oldArch.Count) 个条目。"
                $files += $oldArch
            }
        }

        $files = @(
            foreach ($group in ($files | Group-Object FileName)) {
                if (($group.Group.Sha1 | Select-Object -Unique | Measure-Object).Count -gt 1) {
                    throw "出现同名但内容不同的包：$($group.Name)"
                }
                $group.Group | Sort-Object Url | Select-Object -First 1
            }
        )
        $sorted = @($files | Sort-Object Language, KB, FileName -Descending)
        if ($TestMode) {
            Write-Host "  [TEST] $($sorted.Count) entries for $bn"
        } elseif ((Get-FileSignature $sorted) -ceq (Get-FileSignature $oldFiles)) {
            Write-Host "  [OK] $bn.xml ($($sorted.Count) files, unchanged)"
        } else {
            Write-Meta4 $path (New-Meta4 $sorted) $original
            Write-Host "  [OK] $($sorted.Count) files -> $bn.xml"
        }
    } catch {
        Write-Warning "[$bn] 更新失败：$_"
        $failed += $bn
    }
}
if ($processed -eq 0) { throw "没有有效的 Build 与架构组合。" }
if ($failed.Count) { throw "生成清单失败：$($failed -join ', ')" }
