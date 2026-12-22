$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$lib = Join-Path $root 'plugins\winc-sftp-upload\scripts\WincSftp.ps1'
$upload = Join-Path $root 'plugins\winc-sftp-upload\scripts\upload.ps1'
. $lib

$failed = 0
$passed = 0

function Assert-True {
    param([bool]$Condition, [string]$Name)
    if ($Condition) {
        $script:passed++
        Write-Output "PASS $Name"
    } else {
        $script:failed++
        Write-Output "FAIL $Name"
    }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Name)
    Assert-True -Condition ($Expected -eq $Actual) -Name "$Name (expected=$Expected actual=$Actual)"
}

function Assert-Throws {
    param(
        [scriptblock]$Script,
        [string]$Contains,
        [string]$Name,
        [string]$MustNotContain
    )
    try {
        & $Script
        Assert-True -Condition $false -Name "$Name (did not throw)"
    } catch {
        $message = $_.Exception.Message
        $ok = $message -like "*$Contains*"
        if ($MustNotContain) {
            $ok = $ok -and ($message -notlike "*$MustNotContain*")
        }
        Assert-True -Condition $ok -Name "$Name (message=$message)"
    }
}

function New-TestProject {
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('winc-sftp-test-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $dir '.vscode') | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $dir 'src') | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $dir 'dist') | Out-Null
    Set-Content -LiteralPath (Join-Path $dir 'src\a.txt') -Value 'hello' -Encoding ASCII
    Set-Content -LiteralPath (Join-Path $dir 'dist\app.js') -Value 'app' -Encoding ASCII
    Set-Content -LiteralPath (Join-Path $dir 'readme.txt') -Value 'root' -Encoding ASCII
    return $dir
}

function Write-TestConfig {
    param([string]$Project, [string]$Json)
    $path = Join-Path $Project '.vscode\sftp.json'
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($path, $Json, $utf8)
}

function Test-WincSftpUtf8Bom {
    param([string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    return ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
}

function Get-WincSftpParseErrors {
    param([string]$Path)
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    return @($errors)
}

function Test-WincSftpGbkWouldBreakQuotes {
    param([string]$Utf8Text)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Utf8Text)
    $i = 0
    $keptQuotes = 0
    $expectedQuotes = ([regex]::Matches($Utf8Text, "'")).Count
    while ($i -lt $bytes.Length) {
        $b = $bytes[$i]
        if ($b -ge 0x81 -and $b -le 0xFE -and ($i + 1) -lt $bytes.Length) {
            $trail = $bytes[$i + 1]
            if ($trail -eq 0x27) {
                $i += 2
                continue
            }
            $i += 2
            continue
        }
        if ($b -eq 0x27) { $keptQuotes++ }
        $i++
    }
    return ($expectedQuotes -gt 0 -and $keptQuotes -lt $expectedQuotes)
}

$projects = New-Object System.Collections.Generic.List[string]
try {
    $pluginScriptDir = Join-Path $root 'plugins'
    $pluginScriptDir = Join-Path $pluginScriptDir 'winc-sftp-upload'
    $pluginScriptDir = Join-Path $pluginScriptDir 'scripts'
    foreach ($scriptName in @('HostKey.ps1', 'HostKeyFetch.ps1', 'HostKeyDialog.ps1', 'upload.ps1', 'WincSftp.ps1')) {
        $scriptPath = Join-Path $pluginScriptDir $scriptName
        Assert-True -Condition (Test-Path -LiteralPath $scriptPath -PathType Leaf) -Name ("plugin script exists " + $scriptName)
        Assert-True -Condition (Test-WincSftpUtf8Bom -Path $scriptPath) -Name ("plugin script utf8 bom " + $scriptName)
        $parseErrors = @(Get-WincSftpParseErrors -Path $scriptPath)
        Assert-Equal 0 $parseErrors.Count ("plugin script parse " + $scriptName)
        $utf8 = New-Object System.Text.UTF8Encoding $false
        $scriptText = [System.IO.File]::ReadAllText($scriptPath, $utf8)
        Assert-True -Condition ($scriptText -notmatch [char]0xFFFD) -Name ("plugin script utf8 text " + $scriptName)
    }
    $hostKeyPath = Join-Path $pluginScriptDir 'HostKey.ps1'
    $hostKeyUtf8 = New-Object System.Text.UTF8Encoding $false
    $hostKeyText = [System.IO.File]::ReadAllText($hostKeyPath, $hostKeyUtf8)
    Assert-True -Condition ($hostKeyText.Contains('主机公钥格式无效')) -Name 'HostKey.ps1 keeps Chinese error text'
    Assert-True -Condition (Test-WincSftpGbkWouldBreakQuotes -Utf8Text $hostKeyText) -Name 'HostKey.ps1 needs BOM so GBK misread cannot swallow quotes'

    $project = New-TestProject
    [void]$projects.Add($project)
    $secret = 'fake-password-not-real'

    Write-TestConfig $project @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site"
}
"@
    $mapped = Resolve-WincSftpUploadTarget -ProjectRoot $project -FilePath (Join-Path $project 'src\a.txt')
    Assert-Equal '/var/www/site/src/a.txt' $mapped.RemotePath 'map without context'
    Assert-Equal 'src/a.txt' $mapped.Relative 'relative unix path'
    Assert-Equal 22 $mapped.Config.Port 'default port 22'

    Write-TestConfig $project @"
{
  "host": "example.test",
  "port": 2222,
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site",
  "context": "dist",
  "protocol": "sftp"
}
"@
    $mapped = Resolve-WincSftpUploadTarget -ProjectRoot $project -FilePath (Join-Path $project 'dist\app.js')
    Assert-Equal '/var/www/site/app.js' $mapped.RemotePath 'map with context'
    Assert-Equal 2222 $mapped.Config.Port 'custom port'

    Assert-Throws -Name 'file outside context' -Contains '基准目录' -MustNotContain $secret -Script {
        Resolve-WincSftpUploadTarget -ProjectRoot $project -FilePath (Join-Path $project 'src\a.txt')
    }

    Write-TestConfig $project ('{ "host": "example.test", "username": "demo", "password": "' + $secret + '" }')
    Assert-Throws -Name 'missing remotePath' -Contains 'remotePath' -MustNotContain $secret -Script {
        Resolve-WincSftpUploadTarget -ProjectRoot $project -FilePath (Join-Path $project 'src\a.txt')
    }

    Write-TestConfig $project ('{ "username": "demo", "password": "' + $secret + '", "remotePath": "/tmp" }')
    Assert-Throws -Name 'missing host' -Contains 'host' -MustNotContain $secret -Script {
        Resolve-WincSftpUploadTarget -ProjectRoot $project -FilePath (Join-Path $project 'src\a.txt')
    }

    Write-TestConfig $project ('{ "host": "example.test", "password": "' + $secret + '", "remotePath": "/tmp" }')
    Assert-Throws -Name 'missing username' -Contains 'username' -MustNotContain $secret -Script {
        Resolve-WincSftpUploadTarget -ProjectRoot $project -FilePath (Join-Path $project 'src\a.txt')
    }

    Write-TestConfig $project '{ "host": "example.test", "username": "demo", "remotePath": "/tmp" }'
    Assert-Throws -Name 'missing password' -Contains 'password' -Script {
        Resolve-WincSftpUploadTarget -ProjectRoot $project -FilePath (Join-Path $project 'src\a.txt')
    }

    Write-TestConfig $project '{ this is not json'
    Assert-Throws -Name 'invalid json' -Contains '合法 JSON' -MustNotContain $secret -Script {
        Resolve-WincSftpUploadTarget -ProjectRoot $project -FilePath (Join-Path $project 'src\a.txt')
    }

    Write-TestConfig $project ('[{"host":"example.test","username":"demo","password":"' + $secret + '","remotePath":"/tmp"}]')
    Assert-Throws -Name 'array config' -Contains '数组' -MustNotContain $secret -Script {
        Resolve-WincSftpUploadTarget -ProjectRoot $project -FilePath (Join-Path $project 'src\a.txt')
    }

    Write-TestConfig $project ('{ "host": "example.test", "username": "demo", "password": "' + $secret + '", "remotePath": "/tmp", "profiles": { "dev": {} } }')
    Assert-Throws -Name 'profiles config' -Contains 'profiles' -MustNotContain $secret -Script {
        Resolve-WincSftpUploadTarget -ProjectRoot $project -FilePath (Join-Path $project 'src\a.txt')
    }

    Write-TestConfig $project ('{ "host": "example.test", "username": "demo", "password": "' + $secret + '", "remotePath": "/tmp", "protocol": "ftp" }')
    Assert-Throws -Name 'ftp protocol' -Contains 'protocol' -MustNotContain $secret -Script {
        Resolve-WincSftpUploadTarget -ProjectRoot $project -FilePath (Join-Path $project 'src\a.txt')
    }

    $missing = Join-Path ([System.IO.Path]::GetTempPath()) ('winc-sftp-missing-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $missing | Out-Null
    [void]$projects.Add($missing)
    New-Item -ItemType Directory -Path (Join-Path $missing 'src') | Out-Null
    Set-Content -LiteralPath (Join-Path $missing 'src\a.txt') -Value 'x' -Encoding ASCII
    Assert-Throws -Name 'missing config file' -Contains 'sftp.json' -Script {
        Resolve-WincSftpUploadTarget -ProjectRoot $missing -FilePath (Join-Path $missing 'src\a.txt')
    }

    Assert-Equal '/remote/src/a.txt' (Join-WincSftpRemotePath -RemotePath '/remote/' -RelativePath 'src\a.txt') 'join remote and windows separators'
    Assert-Equal '/src/a.txt' (Join-WincSftpRemotePath -RemotePath '/' -RelativePath 'src/a.txt') 'join remote root'

    $pscp = Find-WincSftpPscp
    Assert-True -Condition (-not [string]::IsNullOrWhiteSpace($pscp) -and (Test-Path -LiteralPath $pscp)) 'find pscp including Program Files fallback'

    $notFound = Find-WincSftpTool -Name 'pscp-missing-tool.exe' -ExtraPaths @('C:\definitely-missing-winc-sftp\pscp.exe')
    Assert-True -Condition ($null -eq $notFound) 'missing pscp returns null'

    Write-TestConfig $project @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site"
}
"@
    Assert-Throws -Name 'missing pscp path' -Contains '找不到 pscp.exe' -MustNotContain $secret -Script {
        Invoke-WincSftpUpload -ProjectRoot $project -FilePath (Join-Path $project 'src\a.txt') -PscpPath 'C:\definitely-missing-winc-sftp\pscp.exe'
    }

    Write-TestConfig $project @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site"
}
"@
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $resolveOut = & powershell -NoProfile -ExecutionPolicy Bypass -File $upload -ProjectRoot $project -FilePath (Join-Path $project 'src\a.txt') -ResolveOnly 2>&1
    $resolveCode = $LASTEXITCODE
    $resolveText = (($resolveOut | ForEach-Object { "$_" }) -join "`n").Trim()
    $ErrorActionPreference = $prev
    Assert-Equal 0 $resolveCode 'cli resolve exit'
    Assert-Equal '/var/www/site/src/a.txt' $resolveText 'cli resolve only'
    Assert-True -Condition ($resolveText -notlike "*$secret*") 'cli resolve hides password'

    Write-TestConfig $project '{ bad'
    $ErrorActionPreference = 'Continue'
    $bad = & powershell -NoProfile -ExecutionPolicy Bypass -File $upload -ProjectRoot $project -FilePath (Join-Path $project 'src\a.txt') -ResolveOnly 2>&1
    $badCode = $LASTEXITCODE
    $badText = (($bad | ForEach-Object { "$_" }) -join "`n")
    $ErrorActionPreference = $prev
    Assert-True -Condition ($badCode -ne 0) 'cli invalid json exits nonzero'
    Assert-True -Condition (-not [string]::IsNullOrWhiteSpace($badText)) 'cli invalid json still prints failure reason'
    Assert-True -Condition ($badText -like '*合法 JSON*') 'cli invalid json failure text is visible'
    Assert-True -Condition ($badText -notlike "*$secret*") 'cli invalid json hides password'

    $ed25519Pub = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDodZ1mjbVfaesTG/r/Dk+4sSXt7nQbj6qbMNAyO2MN0 fixture'
    $edParts = $ed25519Pub.Split(' ')
    $converted = ConvertTo-WincSftpPuttyHostKey -SshKeyType $edParts[0] -Base64Blob $edParts[1]
    Assert-Equal 'ssh-ed25519' $converted.PuttyType 'convert ed25519 type'
    Assert-Equal '0x31822cd67d4cb4d239d3697282c4c428c7e3338a1223abea5538ab3c15779158,0x74c3d88e0c34cca6eae3069d7b7b492cee93c3bffec6c47ada576da359671d3a' $converted.PuttyValue 'convert ed25519 putty value'
    Assert-Equal 'SHA256:SGdFd0U/ngCZZ3S5sb1nnb934y18jcdd2ZqbjT/jx6g' $converted.Fingerprint 'convert ed25519 fingerprint'

    $rsaPub = 'ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQC4rIQbRHhJ7heVW6jET33gNHmwYEu5HAz9e3YAYp+Y7l8XrHTShRUSyEqVfcHdgiySI3UU7Ro6OFtJ72vR8T42Zm0t7BmgNJdh3PgZwbl/ZmIjFlr0Oy1Cx0TtptNKKSgB1oXY5JDsKerWB5xWiBeTPtyUT6J1c6ehOomTN2TDl6VuY2bcE1whje/0WZcfIoZKN8eAR2z61/5jT0T2wGWSUg7DABvLx1yJ4m2ltN7HyU/DIymXkV3KGLcfExcRf6XEdlRHiW1yWMOzOcPZGDyh7LzAOjWpdUHkzb3rMXvYDUoGcGqocd88upojiZU59GvX/Y/qC5u85c1nCBPdm6S/ fixture'
    $rsaParts = $rsaPub.Split(' ')
    $rsaConverted = ConvertTo-WincSftpPuttyHostKey -SshKeyType $rsaParts[0] -Base64Blob $rsaParts[1]
    Assert-Equal 'rsa2' $rsaConverted.PuttyType 'convert rsa type'
    Assert-True -Condition ($rsaConverted.PuttyValue.StartsWith('0x10001,0xb8ac841b447849ee17955ba8c44f7de03479b0604bb91c0cfd7b7600629f98ee')) 'convert rsa putty value'
    Assert-Equal 'SHA256:a0FhONZAtfuwLHsnQeXD9wBnHHlrz9jusjitbFVMBzM' $rsaConverted.Fingerprint 'convert rsa fingerprint'

    $ecdsaPub = 'ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEOF/4qEjmPVFlt1iVxCHiwIiKYQM4diBm/ahMgVHw6uMkK16GJKudfYX0w0Oprni+wkgnxKtiawCu2qZpYNH0I= fixture'
    $ecdsaParts = $ecdsaPub.Split(' ')
    $ecdsaConverted = ConvertTo-WincSftpPuttyHostKey -SshKeyType $ecdsaParts[0] -Base64Blob $ecdsaParts[1]
    Assert-Equal 'ecdsa-sha2-nistp256' $ecdsaConverted.PuttyType 'convert ecdsa type'
    Assert-Equal 'nistp256,0x4385ff8a848e63d5165b75895c421e2c0888a610338762066fda84c8151f0eae,0x3242b5e8624ab9d7d85f4c343a9ae78bec24827c4ab626b00aedaa66960d1f42' $ecdsaConverted.PuttyValue 'convert ecdsa putty value'

    $mismatchHostParsed = ConvertFrom-WincSftpKeyscanOutput -Output "203.0.113.10 $ed25519Pub" -HostName 'example.test' -Port 22
    Assert-Equal 0 @($mismatchHostParsed).Count 'keyscan parser rejects unmatched host by default'
    $anyHostParsed = ConvertFrom-WincSftpKeyscanOutput -Output "203.0.113.10 $ed25519Pub" -HostName 'example.test' -Port 22 -AcceptAnyHost
    Assert-Equal 1 @($anyHostParsed).Count 'targeted keyscan accepts keys even if host field differs'
    Assert-Equal $converted.Fingerprint $anyHostParsed[0].Fingerprint 'targeted keyscan fingerprint matches converted key'
    $pscpStyle = @('ssh-ed25519 255 ' + $converted.Fingerprint)
    Assert-True -Condition (Test-WincSftpConfirmedFingerprintsMatch -ConfirmedFingerprints $pscpStyle -LiveKeys @($converted)) 'pscp display fingerprint matches live key'

    $unknownParsed = ConvertFrom-WincSftpPscpHostKeyOutput -Output @"
The host key is not cached for this server:
  example.test (port 22)
The server's ssh-ed25519 key fingerprint is:
  ssh-ed25519 255 SHA256:SGdFd0U/ngCZZ3S5sb1nnb934y18jcdd2ZqbjT/jx6g
"@
    Assert-Equal 'Unknown' $unknownParsed.Status 'parse unknown host key output'
    Assert-True -Condition ($unknownParsed.Fingerprints -contains 'ssh-ed25519 255 SHA256:SGdFd0U/ngCZZ3S5sb1nnb934y18jcdd2ZqbjT/jx6g') 'parse fingerprint line'

    $mismatchParsed = ConvertFrom-WincSftpPscpHostKeyOutput -Output @"
WARNING - POTENTIAL SECURITY BREACH!
The server's host key does not match the one PuTTY has cached for this server
"@
    Assert-Equal 'Mismatch' $mismatchParsed.Status 'parse mismatch host key output'

    $liveKey = $converted
    $script:WincSftpHostKeyMemoryStore = @{}
    $script:confirmCalls = 0
    $script:WincSftpHostKeyProbeHandler = {
        param($HostName, $Port, $Username, $PscpPath)
        return [pscustomobject]@{
            Status       = 'Unknown'
            Fingerprints = @($liveKey.Display)
            LiveKeys     = @($liveKey)
            Output       = ''
        }
    }
    $script:WincSftpHostKeyConfirmHandler = {
        param($HostName, $Port, $Fingerprints)
        $script:confirmCalls++
        if ($HostName -ne 'example.test' -or $Port -ne 22) {
            throw 'confirm prompt missing host or port'
        }
        if (-not ($Fingerprints -contains $liveKey.Display)) {
            throw 'confirm prompt missing fingerprint'
        }
        return $true
    }
    $accepted = Assert-WincSftpHostKeyTrusted -HostName 'example.test' -Port 22 -Username 'demo' -PscpPath 'pscp.exe'
    Assert-Equal 1 $script:confirmCalls 'unknown fingerprint asks for confirmation'
    Assert-True -Condition (-not $accepted.AcceptHostKeyOnce) 'accepted unknown fingerprint writes store'
    $storedAfterAccept = @(Get-WincSftpStoredHostKeys -HostName 'example.test' -Port 22)
    Assert-Equal 1 $storedAfterAccept.Count 'accepted unknown fingerprint is stored'
    Assert-Equal $liveKey.PuttyValue $storedAfterAccept[0].PuttyValue 'stored value matches confirmed key'

    $script:WincSftpHostKeyMemoryStore = @{}
    $script:confirmCalls = 0
    $script:WincSftpHostKeyConfirmHandler = {
        param($HostName, $Port, $Fingerprints)
        $script:confirmCalls++
        return $false
    }
    Assert-Throws -Name 'reject unknown fingerprint' -Contains '未确认主机指纹' -MustNotContain $secret -Script {
        Assert-WincSftpHostKeyTrusted -HostName 'example.test' -Port 22 -Username 'demo' -PscpPath 'pscp.exe'
    }
    Assert-Equal 1 $script:confirmCalls 'reject still showed confirmation'
    $storedAfterReject = @(Get-WincSftpStoredHostKeys -HostName 'example.test' -Port 22)
    Assert-Equal 0 $storedAfterReject.Count 'reject does not write trust record'

    $savedRsa = ConvertFrom-WincSftpStoredHostKey -PuttyType $rsaConverted.PuttyType -PuttyValue $rsaConverted.PuttyValue
    Assert-Equal $rsaConverted.Fingerprint $savedRsa.Fingerprint 'stored rsa fingerprint matches live conversion'
    $savedEd = ConvertFrom-WincSftpStoredHostKey -PuttyType $converted.PuttyType -PuttyValue $converted.PuttyValue
    Assert-Equal $converted.Fingerprint $savedEd.Fingerprint 'stored ed25519 fingerprint matches live conversion'
    $savedEcdsa = ConvertFrom-WincSftpStoredHostKey -PuttyType $ecdsaConverted.PuttyType -PuttyValue $ecdsaConverted.PuttyValue
    Assert-Equal $ecdsaConverted.Fingerprint $savedEcdsa.Fingerprint 'stored ecdsa fingerprint matches live conversion'
    $changedPrompt = Format-WincSftpChangedHostKeyPrompt -HostName 'example.test' -Port 22 -SavedFingerprints @($savedRsa.Display) -CurrentFingerprints @($liveKey.Display)
    Assert-True -Condition ($changedPrompt.Contains('主机：example.test')) 'mismatch prompt shows host'
    Assert-True -Condition ($changedPrompt.Contains('端口：22')) 'mismatch prompt shows port'
    Assert-True -Condition ($changedPrompt.Contains($savedRsa.Display)) 'mismatch prompt shows saved fingerprint'
    Assert-True -Condition ($changedPrompt.Contains($liveKey.Display)) 'mismatch prompt shows current fingerprint'

    $script:WincSftpHostKeyMemoryStore = @{
        'rsa2@22:example.test' = $rsaConverted.PuttyValue
    }
    $script:confirmCalls = 0
    $script:mismatchConfirmCalls = 0
    $script:WincSftpHostKeyProbeHandler = {
        param($HostName, $Port, $Username, $PscpPath)
        $stored = @(Get-WincSftpStoredHostKeys -HostName $HostName -Port $Port)
        $cmp = Compare-WincSftpHostKeys -StoredKeys $stored -LiveKeys @($liveKey)
        return [pscustomobject]@{
            Status       = $cmp
            Fingerprints = @($liveKey.Display)
            LiveKeys     = @($liveKey)
            Output       = ''
        }
    }
    $script:WincSftpHostKeyConfirmHandler = {
        param($HostName, $Port, $Fingerprints)
        $script:confirmCalls++
        return $true
    }
    $script:WincSftpHostKeyMismatchConfirmHandler = {
        param($HostName, $Port, $SavedFingerprints, $CurrentFingerprints)
        $script:mismatchConfirmCalls++
        if ($HostName -ne 'example.test' -or $Port -ne 22) {
            throw 'mismatch prompt missing host or port'
        }
        if (-not ($SavedFingerprints -contains $savedRsa.Display)) {
            throw 'mismatch prompt missing saved fingerprint'
        }
        if (-not ($CurrentFingerprints -contains $liveKey.Display)) {
            throw 'mismatch prompt missing current fingerprint'
        }
        $during = @(Get-WincSftpStoredHostKeys -HostName $HostName -Port $Port)
        if ($during.Count -ne 1 -or $during[0].PuttyValue -ne $rsaConverted.PuttyValue) {
            throw 'saved fingerprint changed before user confirmation'
        }
        return $false
    }
    Assert-Throws -Name 'reject mismatched fingerprint' -Contains '未确认替换主机指纹' -MustNotContain $secret -Script {
        Assert-WincSftpHostKeyTrusted -HostName 'example.test' -Port 22 -Username 'demo' -PscpPath 'pscp.exe' -VerifyLive
    }
    Assert-Equal 0 $script:confirmCalls 'mismatch does not use unknown fingerprint dialog'
    Assert-Equal 1 $script:mismatchConfirmCalls 'mismatch asks for confirmation'
    $storedAfterRejectMismatch = @(Get-WincSftpStoredHostKeys -HostName 'example.test' -Port 22)
    Assert-Equal 1 $storedAfterRejectMismatch.Count 'reject mismatch keeps one saved key'
    Assert-Equal 'rsa2' $storedAfterRejectMismatch[0].PuttyType 'reject mismatch keeps saved key type'
    Assert-Equal $rsaConverted.PuttyValue $storedAfterRejectMismatch[0].PuttyValue 'reject mismatch leaves saved fingerprint unchanged'

    $script:mismatchConfirmCalls = 0
    $script:WincSftpHostKeyMismatchConfirmHandler = {
        param($HostName, $Port, $SavedFingerprints, $CurrentFingerprints)
        $script:mismatchConfirmCalls++
        $during = @(Get-WincSftpStoredHostKeys -HostName $HostName -Port $Port)
        if ($during.Count -ne 1 -or $during[0].PuttyValue -ne $rsaConverted.PuttyValue) {
            throw 'saved fingerprint changed before user confirmation'
        }
        return $true
    }
    $replaced = Assert-WincSftpHostKeyTrusted -HostName 'example.test' -Port 22 -Username 'demo' -PscpPath 'pscp.exe' -VerifyLive
    Assert-Equal 1 $script:mismatchConfirmCalls 'accept mismatch asks for confirmation'
    Assert-True -Condition (-not $replaced.AcceptHostKeyOnce) 'accepted mismatch writes store'
    $storedAfterReplace = @(Get-WincSftpStoredHostKeys -HostName 'example.test' -Port 22)
    Assert-Equal 1 $storedAfterReplace.Count 'accepted mismatch replaces saved keys'
    Assert-Equal 'ssh-ed25519' $storedAfterReplace[0].PuttyType 'accepted mismatch stores current key type'
    Assert-Equal $liveKey.PuttyValue $storedAfterReplace[0].PuttyValue 'accepted mismatch stores current fingerprint'

    $script:WincSftpHostKeyMemoryStore = @{
        'ssh-ed25519@22:example.test' = $liveKey.PuttyValue
    }
    $script:confirmCalls = 0
    $script:mismatchConfirmCalls = 0
    $script:probeCalls = 0
    $script:WincSftpHostKeyProbeHandler = {
        param($HostName, $Port, $Username, $PscpPath)
        $script:probeCalls++
        throw 'trusted fingerprint should not fetch live host key'
    }
    $trusted = Assert-WincSftpHostKeyTrusted -HostName 'example.test' -Port 22 -Username 'demo' -PscpPath 'pscp.exe'
    Assert-Equal 0 $script:probeCalls 'trusted fingerprint skips live host key fetch'
    Assert-Equal 0 $script:confirmCalls 'trusted fingerprint skips confirmation'
    Assert-Equal 0 $script:mismatchConfirmCalls 'trusted fingerprint skips mismatch confirmation'
    Assert-True -Condition (-not $trusted.AcceptHostKeyOnce) 'trusted fingerprint continues upload'

    $script:WincSftpHostKeyMemoryStore = @{
        'rsa2@22:example.test' = $rsaConverted.PuttyValue
    }
    $script:WincSftpHostKeyProbeHandler = {
        param($HostName, $Port, $Username, $PscpPath)
        return [pscustomobject]@{
            Status       = 'Mismatch'
            Fingerprints = @()
            LiveKeys     = @()
            Output       = ''
        }
    }
    $script:WincSftpHostKeyMismatchConfirmHandler = {
        param($HostName, $Port, $SavedFingerprints, $CurrentFingerprints)
        return $true
    }
    Assert-Throws -Name 'confirm without live keys still reports failure' -Contains '确认后无法读取当前主机指纹' -MustNotContain $secret -Script {
        Assert-WincSftpHostKeyTrusted -HostName 'example.test' -Port 22 -Username 'demo' -PscpPath 'pscp.exe' -VerifyLive
    }
    $storedAfterEmptyLive = @(Get-WincSftpStoredHostKeys -HostName 'example.test' -Port 22)
    Assert-Equal 1 $storedAfterEmptyLive.Count 'failed rewrite keeps one saved key'
    Assert-Equal $rsaConverted.PuttyValue $storedAfterEmptyLive[0].PuttyValue 'failed rewrite leaves saved fingerprint unchanged'

    $script:WincSftpHostKeyMemoryStore = @{
        'rsa2@22:example.test' = $rsaConverted.PuttyValue
    }
    $script:WincSftpHostKeyLiveFetchHandler = {
        param($HostName, $Port)
        if ($HostName -ne 'example.test' -or $Port -ne 22) {
            throw 'after confirm live fetch used a different host or port'
        }
        return @($liveKey)
    }
    $script:WincSftpHostKeyMismatchConfirmHandler = {
        param($HostName, $Port, $SavedFingerprints, $CurrentFingerprints)
        return $true
    }
    $recovered = Assert-WincSftpHostKeyTrusted -HostName 'example.test' -Port 22 -Username 'demo' -PscpPath 'pscp.exe' -VerifyLive
    Assert-True -Condition (-not $recovered.AcceptHostKeyOnce) 'confirm rereads live keys after pscp-only probe'
    $storedAfterRecover = @(Get-WincSftpStoredHostKeys -HostName 'example.test' -Port 22)
    Assert-Equal $liveKey.PuttyValue $storedAfterRecover[0].PuttyValue 'confirm after empty live keys still rewrites store'

    $script:WincSftpHostKeyMemoryStore = @{}
    $script:WincSftpHostKeyProbeHandler = {
        param($HostName, $Port, $Username, $PscpPath)
        return [pscustomobject]@{
            Status       = 'Unknown'
            Fingerprints = @('ssh-ed25519 255 ' + $liveKey.Fingerprint)
            LiveKeys     = @()
            Output       = ''
        }
    }
    $script:WincSftpHostKeyConfirmHandler = {
        param($HostName, $Port, $Fingerprints)
        return $true
    }
    $script:WincSftpHostKeyLiveFetchHandler = {
        param($HostName, $Port)
        return @($liveKey)
    }
    $unknownRecovered = Assert-WincSftpHostKeyTrusted -HostName 'example.test' -Port 22 -Username 'demo' -PscpPath 'pscp.exe'
    Assert-True -Condition (-not $unknownRecovered.AcceptHostKeyOnce) 'unknown confirm rereads live keys after pscp-only probe'
    $storedAfterUnknownRecover = @(Get-WincSftpStoredHostKeys -HostName 'example.test' -Port 22)
    Assert-Equal 1 $storedAfterUnknownRecover.Count 'unknown confirm writes store after reread'
    Assert-Equal $liveKey.PuttyValue $storedAfterUnknownRecover[0].PuttyValue 'unknown confirm stores reread fingerprint'

    $script:WincSftpHostKeyMemoryStore = @{}
    $script:WincSftpHostKeyLiveFetchHandler = {
        param($HostName, $Port)
        return @()
    }
    Assert-Throws -Name 'confirm reread still fails when live keys stay empty' -Contains '确认后无法读取当前主机指纹' -MustNotContain $secret -Script {
        Assert-WincSftpHostKeyTrusted -HostName 'example.test' -Port 22 -Username 'demo' -PscpPath 'pscp.exe'
    }
    $storedAfterUnknownEmpty = @(Get-WincSftpStoredHostKeys -HostName 'example.test' -Port 22)
    Assert-Equal 0 $storedAfterUnknownEmpty.Count 'failed unknown reread does not write trust record'
    $script:WincSftpHostKeyLiveFetchHandler = $null

    $uploadProject = New-TestProject
    [void]$projects.Add($uploadProject)
    Write-TestConfig $uploadProject @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site"
}
"@
    $fakePscp = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $script:pscpCalls = 0
    $script:pscpSawBatch = $false
    $script:WincSftpHostKeyMemoryStore = @{
        'rsa2@22:example.test' = $rsaConverted.PuttyValue
    }
    $script:mismatchConfirmCalls = 0
    $script:WincSftpHostKeyProbeHandler = {
        param($HostName, $Port, $Username, $PscpPath)
        $stored = @(Get-WincSftpStoredHostKeys -HostName $HostName -Port $Port)
        $cmp = Compare-WincSftpHostKeys -StoredKeys $stored -LiveKeys @($liveKey)
        return [pscustomobject]@{
            Status       = $cmp
            Fingerprints = @($liveKey.Display)
            LiveKeys     = @($liveKey)
            Output       = ''
        }
    }
    $script:WincSftpHostKeyMismatchConfirmHandler = {
        param($HostName, $Port, $SavedFingerprints, $CurrentFingerprints)
        $script:mismatchConfirmCalls++
        return $true
    }
    $script:WincSftpProcessHandler = {
        param($FilePath, $ArgumentList, $Password, $TimeoutSeconds, $StandardInput)
        $script:pscpCalls++
        if ($ArgumentList -contains '-batch') {
            $script:pscpSawBatch = $true
        }
        if ($script:pscpCalls -eq 1) {
            return [pscustomobject]@{
                ExitCode = 1
                Output   = "WARNING - POTENTIAL SECURITY BREACH!`nThe server's host key does not match the one PuTTY has cached for this server"
            }
        }
        return [pscustomobject]@{ ExitCode = 0; Output = 'upload ok' }
    }
    $continued = Invoke-WincSftpUpload -ProjectRoot $uploadProject -FilePath (Join-Path $uploadProject 'src\a.txt') -PscpPath $fakePscp
    Assert-True -Condition $continued.Ok 'confirm mismatch continues upload'
    Assert-Equal 1 $script:mismatchConfirmCalls 'confirm mismatch asked after pscp reports changed fingerprint'
    Assert-True -Condition ($script:pscpCalls -ge 2) 'confirm mismatch retries pscp after rewrite'
    Assert-True -Condition $script:pscpSawBatch 'confirm mismatch keeps pscp in batch mode'
    $storedAfterContinue = @(Get-WincSftpStoredHostKeys -HostName 'example.test' -Port 22)
    Assert-Equal $liveKey.PuttyValue $storedAfterContinue[0].PuttyValue 'confirm mismatch rewrites store before upload'

    $script:pscpCalls = 0
    $script:WincSftpHostKeyMemoryStore = @{
        'ssh-ed25519@22:example.test' = $liveKey.PuttyValue
    }
    $script:WincSftpProcessHandler = {
        param($FilePath, $ArgumentList, $Password, $TimeoutSeconds, $StandardInput)
        $script:pscpCalls++
        return [pscustomobject]@{ ExitCode = 1; Output = 'Access denied' }
    }
    Assert-Throws -Name 'confirm then upload failure still throws' -Contains '认证未通过' -MustNotContain $secret -Script {
        Invoke-WincSftpUpload -ProjectRoot $uploadProject -FilePath (Join-Path $uploadProject 'src\a.txt') -PscpPath $fakePscp
    }
    Assert-True -Condition ($script:pscpCalls -ge 1) 'failed upload after confirm still called pscp'


    Assert-True -Condition (Test-WincSftpKeyscanTimeoutFlagRejected -Output 'ssh-keyscan: unknown option -- T') 'keyscan timeout flag rejection is detected'
    Assert-True -Condition (-not (Test-WincSftpKeyscanTimeoutFlagRejected -Output "example.test ssh-ed25519 AAAA")) 'keyscan success output is not treated as timeout-flag rejection'

    $script:probeCalls = 0
    $script:liveFetchCalls = 0
    $script:pscpCalls = 0
    $script:mkdirCalls = 0
    $script:confirmCalls = 0
    $script:mismatchConfirmCalls = 0
    $script:WincSftpHostKeyMemoryStore = @{
        'ssh-ed25519@22:example.test' = $liveKey.PuttyValue
    }
    $script:WincSftpHostKeyProbeHandler = {
        param($HostName, $Port, $Username, $PscpPath)
        $script:probeCalls++
        throw 'trusted upload should not probe host key'
    }
    $script:WincSftpHostKeyLiveFetchHandler = {
        param($HostName, $Port)
        $script:liveFetchCalls++
        throw 'trusted upload should not fetch live host key'
    }
    $script:WincSftpHostKeyConfirmHandler = {
        param($HostName, $Port, $Fingerprints)
        $script:confirmCalls++
        return $true
    }
    $script:WincSftpHostKeyMismatchConfirmHandler = {
        param($HostName, $Port, $SavedFingerprints, $CurrentFingerprints)
        $script:mismatchConfirmCalls++
        return $true
    }
    $script:WincSftpProcessHandler = {
        param($FilePath, $ArgumentList, $Password, $TimeoutSeconds, $StandardInput)
        if ($ArgumentList -contains '-b') {
            $script:mkdirCalls++
            return [pscustomobject]@{ ExitCode = 0; Output = 'mkdir ok' }
        }
        $script:pscpCalls++
        if ($Password -and ($ArgumentList -join ' ') -like "*$Password*") {
            throw 'password leaked into command line'
        }
        return [pscustomobject]@{ ExitCode = 0; Output = 'upload ok' }
    }
    $trustedUpload = Invoke-WincSftpUpload -ProjectRoot $uploadProject -FilePath (Join-Path $uploadProject 'src\a.txt') -PscpPath $fakePscp -PsftpPath $fakePscp
    Assert-True -Condition $trustedUpload.Ok 'trusted upload succeeds with one pscp'
    Assert-Equal 1 $script:pscpCalls 'trusted upload calls pscp once'
    Assert-Equal 0 $script:mkdirCalls 'existing remote directory skips mkdir'
    Assert-Equal 0 $script:probeCalls 'trusted upload skips extra fingerprint probe'
    Assert-Equal 0 $script:liveFetchCalls 'trusted upload skips extra live fingerprint fetch'
    Assert-Equal 0 $script:confirmCalls 'trusted upload skips unknown fingerprint dialog'
    Assert-Equal 0 $script:mismatchConfirmCalls 'trusted upload skips mismatch dialog'

    $script:pscpCalls = 0
    $script:mkdirCalls = 0
    $script:probeCalls = 0
    $script:WincSftpProcessHandler = {
        param($FilePath, $ArgumentList, $Password, $TimeoutSeconds, $StandardInput)
        if ($ArgumentList -contains '-b') {
            $script:mkdirCalls++
            return [pscustomobject]@{ ExitCode = 0; Output = 'mkdir ok' }
        }
        $script:pscpCalls++
        if ($script:pscpCalls -eq 1) {
            return [pscustomobject]@{ ExitCode = 1; Output = 'scp: /var/www/site/src/a.txt: No such file or directory' }
        }
        return [pscustomobject]@{ ExitCode = 0; Output = 'upload ok' }
    }
    $createdUpload = Invoke-WincSftpUpload -ProjectRoot $uploadProject -FilePath (Join-Path $uploadProject 'src\a.txt') -PscpPath $fakePscp -PsftpPath $fakePscp
    Assert-True -Condition $createdUpload.Ok 'missing remote directory creates then uploads'
    Assert-Equal 2 $script:pscpCalls 'missing remote directory retries pscp after mkdir'
    Assert-Equal 1 $script:mkdirCalls 'missing remote directory runs mkdir once'
    Assert-Equal 0 $script:probeCalls 'missing remote directory still skips fingerprint probe when trusted'

    $script:probeCalls = 0
    $script:confirmCalls = 0
    $script:pscpCalls = 0
    $script:WincSftpHostKeyMemoryStore = @{}
    $script:WincSftpHostKeyProbeHandler = {
        param($HostName, $Port, $Username, $PscpPath)
        $script:probeCalls++
        return [pscustomobject]@{
            Status       = 'Unknown'
            Fingerprints = @($liveKey.Display)
            LiveKeys     = @($liveKey)
            Output       = ''
        }
    }
    $script:WincSftpHostKeyConfirmHandler = {
        param($HostName, $Port, $Fingerprints)
        $script:confirmCalls++
        return $true
    }
    $script:WincSftpProcessHandler = {
        param($FilePath, $ArgumentList, $Password, $TimeoutSeconds, $StandardInput)
        $script:pscpCalls++
        return [pscustomobject]@{ ExitCode = 0; Output = 'upload ok' }
    }
    $unknownUpload = Invoke-WincSftpUpload -ProjectRoot $uploadProject -FilePath (Join-Path $uploadProject 'src\a.txt') -PscpPath $fakePscp
    Assert-True -Condition $unknownUpload.Ok 'unknown fingerprint confirm then upload'
    Assert-Equal 1 $script:probeCalls 'unknown fingerprint still probes before upload'
    Assert-Equal 1 $script:confirmCalls 'unknown fingerprint still asks for confirmation'
    Assert-Equal 1 $script:pscpCalls 'unknown fingerprint uploads once after confirm'

    $script:WincSftpHostKeyLiveFetchHandler = $null

    $manifestPath = Join-Path $root 'plugins\winc-sftp-upload\plugin.json'
    $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-Equal '0.1.9' $manifest.version 'plugin version is 0.1.9'
    $requiresPrograms = @($manifest.requires | ForEach-Object { $_.program })
    Assert-True -Condition ($requiresPrograms -contains 'pscp') 'plugin requires pscp before run'
    Assert-True -Condition ($requiresPrograms -contains 'psftp') 'plugin requires psftp before run'
    $folderCommand = @($manifest.contributes.commands | Where-Object { $_.id -eq 'upload-folder' })
    $saveCommand = @($manifest.contributes.commands | Where-Object { $_.id -eq 'upload-on-save' })
    Assert-Equal 1 $folderCommand.Count 'plugin declares folder upload command'
    Assert-Equal 1 $saveCommand.Count 'plugin declares upload on save command'
    Assert-True -Condition ($folderCommand[0].args -contains '-Folder') 'folder command passes Folder switch'
    Assert-True -Condition ($folderCommand[0].args -contains '${file:path}') 'folder command uses clicked folder path'
    Assert-True -Condition (-not ($folderCommand[0].args -contains '${files:paths}')) 'folder command does not require multi-select'
    Assert-Equal 'all' $folderCommand[0].save 'folder upload saves open files first'
    $folderMenu = @($manifest.contributes.menus | Where-Object { $_.command -eq 'upload-folder' })
    Assert-Equal 1 $folderMenu.Count 'plugin declares folder menu'
    Assert-True -Condition (@($folderMenu[0].where) -contains 'folder') 'folder menu is on folder right-click'
    Assert-True -Condition (@($folderMenu[0].when.projectFiles) -contains '.vscode/sftp.json') 'folder menu appears only when sftp.json exists'
    $fileMenu = @($manifest.contributes.menus | Where-Object { $_.command -eq 'upload-file' })
    Assert-Equal 1 $fileMenu.Count 'plugin declares file menu'
    Assert-True -Condition (@($fileMenu[0].where) -contains 'file') 'file menu is on file right-click'
    Assert-True -Condition (@($fileMenu[0].where) -contains 'editor') 'file menu is on editor right-click'
    Assert-True -Condition (@($fileMenu[0].where) -contains 'tab') 'file menu is on tab right-click'
    Assert-True -Condition (@($fileMenu[0].when.projectFiles) -contains '.vscode/sftp.json') 'file menu appears only when sftp.json exists'
    $fileCommandEarly = @($manifest.contributes.commands | Where-Object { $_.id -eq 'upload-file' })
    Assert-True -Condition (@($fileCommandEarly[0].when.projectFiles) -contains '.vscode/sftp.json') 'file command appears only when sftp.json exists'
    Assert-True -Condition (@($folderCommand[0].when.projectFiles) -contains '.vscode/sftp.json') 'folder command appears only when sftp.json exists'
    Assert-True -Condition (@($saveCommand[0].when.projectFiles) -contains '.vscode/sftp.json') 'save command appears only when sftp.json exists'
    Assert-True -Condition ($saveCommand[0].args -contains '-OnSave') 'save command passes OnSave switch'
    Assert-Equal 'background' $saveCommand[0].in 'save command runs in background'
    Assert-Equal 'notify' $saveCommand[0].output 'save command notifies output'
    Assert-True -Condition (-not $saveCommand[0].PSObject.Properties['confirm']) 'save command has no confirm dialog'
    Assert-True -Condition (@($saveCommand[0].runOnSave.projectFiles) -contains '.vscode/sftp.json') 'save command runs only when sftp.json exists'

    $folderProject = New-TestProject
    [void]$projects.Add($folderProject)
    New-Item -ItemType Directory -Path (Join-Path $folderProject 'src\nested') | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $folderProject 'src\empty') | Out-Null
    Set-Content -LiteralPath (Join-Path $folderProject 'src\nested\b.txt') -Value 'nested' -Encoding ASCII
    Write-TestConfig $folderProject @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site"
}
"@
    $folderMapped = Resolve-WincSftpFolderTarget -ProjectRoot $folderProject -FolderPath (Join-Path $folderProject 'src')
    Assert-Equal '/var/www/site/src' $folderMapped.RemotePath 'folder map keeps directory name'
    Assert-Equal 'src' $folderMapped.Relative 'folder relative path'
    $nestedMapped = Resolve-WincSftpUploadTarget -ProjectRoot $folderProject -FilePath (Join-Path $folderProject 'src\nested\b.txt')
    Assert-Equal '/var/www/site/src/nested/b.txt' $nestedMapped.RemotePath 'nested file keeps hierarchy'
    $rootMapped = Resolve-WincSftpFolderTarget -ProjectRoot $folderProject -FolderPath $folderProject
    Assert-Equal '/var/www/site' $rootMapped.RemotePath 'project root folder maps to remotePath'
    Assert-Equal '' $rootMapped.Relative 'project root folder relative path is empty'
    Assert-Throws -Name 'file command still rejects folder' -Contains '文件夹' -MustNotContain $secret -Script {
        Resolve-WincSftpUploadTarget -ProjectRoot $folderProject -FilePath (Join-Path $folderProject 'src')
    }
    Assert-Throws -Name 'folder command rejects file' -Contains '文件夹' -MustNotContain $secret -Script {
        Resolve-WincSftpFolderTarget -ProjectRoot $folderProject -FolderPath (Join-Path $folderProject 'src\a.txt')
    }

    $outside = Join-Path ([System.IO.Path]::GetTempPath()) ('winc-sftp-outside-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $outside | Out-Null
    [void]$projects.Add($outside)
    Assert-Throws -Name 'folder outside project rejected' -Contains '基准目录' -MustNotContain $secret -Script {
        Resolve-WincSftpFolderTarget -ProjectRoot $folderProject -FolderPath $outside
    }

    Write-TestConfig $folderProject @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site",
  "context": "src"
}
"@
    $contextFolder = Resolve-WincSftpFolderTarget -ProjectRoot $folderProject -FolderPath (Join-Path $folderProject 'src\nested')
    Assert-Equal '/var/www/site/nested' $contextFolder.RemotePath 'folder map with context'
    Assert-Throws -Name 'folder outside context rejected' -Contains '基准目录' -MustNotContain $secret -Script {
        Resolve-WincSftpFolderTarget -ProjectRoot $folderProject -FolderPath (Join-Path $folderProject 'dist')
    }

    Write-TestConfig $folderProject @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site"
}
"@
    $ErrorActionPreference = 'Continue'
    $folderResolve = & powershell -NoProfile -ExecutionPolicy Bypass -File $upload -ProjectRoot $folderProject -FilePath (Join-Path $folderProject 'src') -Folder -ResolveOnly 2>&1
    $folderResolveCode = $LASTEXITCODE
    $folderResolveText = (($folderResolve | ForEach-Object { "$_" }) -join "`n").Trim()
    $ErrorActionPreference = $prev
    Assert-Equal 0 $folderResolveCode 'cli folder resolve exit'
    Assert-Equal '/var/www/site/src' $folderResolveText 'cli folder resolve only'
    Assert-True -Condition ($folderResolveText -notlike "*$secret*") 'cli folder resolve hides password'

    $script:uploadedRemotes = New-Object System.Collections.Generic.List[string]
    $script:pscpCalls = 0
    $script:mkdirCalls = 0
    $script:probeCalls = 0
    $script:liveFetchCalls = 0
    $script:confirmCalls = 0
    $script:mkdirBatch = ''
    $script:WincSftpHostKeyMemoryStore = @{
        'ssh-ed25519@22:example.test' = $liveKey.PuttyValue
    }
    $script:WincSftpHostKeyProbeHandler = {
        param($HostName, $Port, $Username, $PscpPath)
        $script:probeCalls++
        throw 'trusted folder upload should not probe host key'
    }
    $script:WincSftpHostKeyLiveFetchHandler = {
        param($HostName, $Port)
        $script:liveFetchCalls++
        throw 'trusted folder upload should not fetch live host key'
    }
    $script:psftpPutCalls = 0
    $script:pwFiles = New-Object System.Collections.Generic.List[string]
    $script:WincSftpProcessHandler = {
        param($FilePath, $ArgumentList, $Password, $TimeoutSeconds, $StandardInput)
        if ($Password -and ($ArgumentList -join ' ') -like "*$Password*") {
            throw 'password leaked into command line'
        }
        $pwIndex = [array]::IndexOf($ArgumentList, '-pwfile')
        if ($pwIndex -ge 0) {
            [void]$script:pwFiles.Add([string]$ArgumentList[$pwIndex + 1])
        }
        if ($ArgumentList -contains '-b') {
            $batchIndex = [array]::IndexOf($ArgumentList, '-b')
            $batchPath = $ArgumentList[$batchIndex + 1]
            $batchText = [System.IO.File]::ReadAllText($batchPath)
            if ($batchText -like '*put *') {
                $script:psftpPutCalls++
                foreach ($line in @($batchText -split '\r?\n')) {
                    if ($line -like 'put *') {
                        [void]$script:uploadedRemotes.Add($line)
                    }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = 'upload ok' }
            }
            $script:mkdirCalls++
            $script:mkdirBatch = $batchText
            return [pscustomobject]@{ ExitCode = 0; Output = 'mkdir ok' }
        }
        $script:pscpCalls++
        [void]$script:uploadedRemotes.Add([string]$ArgumentList[-1])
        return [pscustomobject]@{ ExitCode = 0; Output = 'upload ok' }
    }
    $folderUpload = Invoke-WincSftpFolderUpload -ProjectRoot $folderProject -FolderPath (Join-Path $folderProject 'src') -PscpPath $fakePscp -PsftpPath $fakePscp
    Assert-True -Condition $folderUpload.Ok 'trusted folder upload succeeds'
    Assert-Equal 2 $folderUpload.FileCount 'folder upload sends nested files'
    Assert-Equal 0 $script:pscpCalls 'trusted folder upload reuses psftp instead of pscp per file'
    Assert-Equal 1 $script:psftpPutCalls 'trusted folder upload puts files in one psftp batch'
    Assert-Equal 0 $script:probeCalls 'trusted folder upload skips extra fingerprint probe'
    Assert-Equal 0 $script:liveFetchCalls 'trusted folder upload skips extra live fingerprint fetch'
    Assert-Equal 0 $script:confirmCalls 'trusted folder upload skips confirmation'
    $remoteText = ($script:uploadedRemotes -join "`n")
    Assert-True -Condition ($remoteText -like '*/var/www/site/src/a.txt*') 'folder upload keeps src/a.txt hierarchy'
    Assert-True -Condition ($remoteText -like '*/var/www/site/src/nested/b.txt*') 'folder upload keeps nested hierarchy'
    Assert-True -Condition ($remoteText -notlike "*$secret*") 'folder upload remote spec hides password'
    Assert-Equal 1 $script:mkdirCalls 'empty directory is created once'
    Assert-True -Condition ($script:mkdirBatch -like '*"/var/www/site/src/empty"*') 'empty directory keeps folder hierarchy'
    Assert-True -Condition ($script:mkdirBatch -notlike "*$secret*") 'mkdir batch hides password'
    $uniquePw = @($script:pwFiles | Select-Object -Unique)
    Assert-Equal 1 $uniquePw.Count 'folder upload reuses one password file'

    $script:pscpCalls = 0
    $script:uploadedRemotes.Clear()
    $configUpload = Invoke-WincSftpFolderUpload -ProjectRoot $folderProject -FolderPath $folderProject -PscpPath $fakePscp -PsftpPath $fakePscp
    Assert-True -Condition $configUpload.Ok 'project folder upload succeeds'
    $projectRemoteText = ($script:uploadedRemotes -join "`n")
    Assert-True -Condition ($projectRemoteText -notlike '*sftp.json*') 'folder upload skips sftp.json so password is not sent'
    Assert-True -Condition ($projectRemoteText -like '*/var/www/site/readme.txt*') 'project folder upload maps root file to remotePath'

    $parser = New-WincSftpPscpProgressState
    $cr = [string][char]13
    $firstStats = Add-WincSftpPscpProgressChunk -State $parser -Chunk ($cr + 'a.txt               | 1 kB |   0.1 kB/s | ETA: 00:00:02 |  10%' + $cr)
    Assert-Equal 1 @($firstStats).Count 'pscp carriage-return stats become one complete line'
    Assert-True -Condition ((@($firstStats)[0]) -like '*10%*') 'pscp progress line keeps percent'
    $samePercent = Add-WincSftpPscpProgressChunk -State $parser -Chunk ($cr + 'a.txt               | 2 kB |   0.2 kB/s | ETA: 00:00:02 |  10%' + $cr)
    Assert-Equal 0 @($samePercent).Count 'pscp progress skips unchanged percent'
    $halfStats = Add-WincSftpPscpProgressChunk -State $parser -Chunk ('a.txt               | 5 kB |   0.5 kB/s | ETA: 00:00:01 |  50%' + $cr)
    Assert-Equal 1 @($halfStats).Count 'pscp progress emits a later percent'
    $pendingOnly = Add-WincSftpPscpProgressChunk -State $parser -Chunk 'a.txt               | 10 kB |   1.0 kB/s | ETA: 00:00:00 | 100%'
    Assert-Equal 0 @($pendingOnly).Count 'pscp progress waits for a line ending'
    $flushedStats = Add-WincSftpPscpProgressChunk -State $parser -Chunk '' -Flush
    Assert-Equal 1 @($flushedStats).Count 'pscp progress flushes the last unterminated stats line'
    Assert-True -Condition ((@($flushedStats)[0]) -like '*100%*') 'flushed pscp progress keeps 100 percent'

    $script:WincSftpLiveCapture = New-Object System.Collections.Generic.List[string]
    $script:WincSftpLiveLog = $true
    $script:pscpCalls = 0
    $script:WincSftpProcessHandler = {
        param($FilePath, $ArgumentList, $Password, $TimeoutSeconds, $StandardInput)
        if ($Password -and ($ArgumentList -join ' ') -like "*$Password*") {
            throw 'password leaked into command line'
        }
        if ($ArgumentList -contains '-b') {
            $batchIndex = [array]::IndexOf($ArgumentList, '-b')
            $batchPath = $ArgumentList[$batchIndex + 1]
            $batchText = [System.IO.File]::ReadAllText($batchPath)
            if ($batchText -like '*put *') {
                $script:psftpPutCalls++
                return [pscustomobject]@{ ExitCode = 0; Output = 'upload ok' }
            }
            $script:mkdirCalls++
            return [pscustomobject]@{ ExitCode = 0; Output = 'mkdir ok' }
        }
        $script:pscpCalls++
        return [pscustomobject]@{ ExitCode = 0; Output = 'upload ok' }
    }
    $liveFile = Invoke-WincSftpUpload -ProjectRoot $folderProject -FilePath (Join-Path $folderProject 'src\a.txt') -PscpPath $fakePscp -PsftpPath $fakePscp
    Assert-True -Condition $liveFile.Ok 'live single-file upload still succeeds'
    $liveFileText = ($script:WincSftpLiveCapture -join "`n")
    Assert-True -Condition ($liveFileText -like '*开始上传：src/a.txt*') 'live single-file upload writes a start line'
    Assert-True -Condition ($liveFileText -notlike "*$secret*") 'live single-file lines hide password'

    $script:WincSftpLiveCapture.Clear()
    $script:pscpCalls = 0
    $script:mkdirCalls = 0
    $liveFolder = Invoke-WincSftpFolderUpload -ProjectRoot $folderProject -FolderPath (Join-Path $folderProject 'src') -PscpPath $fakePscp -PsftpPath $fakePscp
    Assert-True -Condition $liveFolder.Ok 'live folder upload still succeeds'
    $liveFolderText = ($script:WincSftpLiveCapture -join "`n")
    Assert-True -Condition ($liveFolderText -like '*开始上传文件夹：src（2 个文件）*') 'live folder upload writes the file total'
    Assert-True -Condition ($liveFolderText -like '*已完成 1/2：*') 'live folder upload writes the first completed count'
    Assert-True -Condition ($liveFolderText -like '*已完成 2/2：*') 'live folder upload writes the finished count'
    Assert-True -Condition ($liveFolderText -like '*已创建空目录（1 个）*') 'live folder upload reports empty directories'
    Assert-True -Condition ($liveFolderText -notlike "*$secret*") 'live folder lines hide password'

    Write-TestConfig $folderProject @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site",
  "uploadOnSave": true
}
"@
    $script:WincSftpLiveCapture.Clear()
    $script:pscpCalls = 0
    $liveSave = Invoke-WincSftpUploadOnSave -ProjectRoot $folderProject -FilePath (Join-Path $folderProject 'src\a.txt') -PscpPath $fakePscp -PsftpPath $fakePscp
    Assert-True -Condition ($liveSave.Ok -and -not $liveSave.Skipped) 'live uploadOnSave true still uploads'
    $liveSaveText = ($script:WincSftpLiveCapture -join "`n")
    Assert-True -Condition ($liveSaveText -like '*开始上传：src/a.txt*') 'live uploadOnSave writes a start line'
    Assert-True -Condition ($liveSaveText -notlike "*$secret*") 'live uploadOnSave lines hide password'

    Write-TestConfig $folderProject @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site",
  "uploadOnSave": false
}
"@
    $script:WincSftpLiveCapture.Clear()
    $script:pscpCalls = 0
    $quietSave = Invoke-WincSftpUploadOnSave -ProjectRoot $folderProject -FilePath (Join-Path $folderProject 'src\a.txt') -PscpPath $fakePscp
    Assert-True -Condition $quietSave.Skipped 'live flag does not upload when uploadOnSave is false'
    Assert-Equal 0 $script:pscpCalls 'uploadOnSave false still does not call pscp'
    Assert-Equal 0 $script:WincSftpLiveCapture.Count 'uploadOnSave false writes no live lines'

    $script:WincSftpLiveLog = $false
    $script:WincSftpLiveCapture = $null

    $fileCommand = @($manifest.contributes.commands | Where-Object { $_.id -eq 'upload-file' })
    Assert-Equal 'background' $fileCommand[0].in 'file upload stays a background command'
    Assert-Equal 'notify' $fileCommand[0].output 'file upload still notifies after it ends'
    Assert-Equal 'background' $folderCommand[0].in 'folder upload stays a background command'
    Assert-Equal 'notify' $folderCommand[0].output 'folder upload still notifies after it ends'

    $pythonLive = Get-Command 'python3' -ErrorAction SilentlyContinue
    if (-not $pythonLive) { $pythonLive = Get-Command 'python' -ErrorAction SilentlyContinue }
    Assert-True -Condition ($null -ne $pythonLive) 'python is available for pscp progress mock'
    if ($pythonLive) {
        $mockProgress = Join-Path $root 'tests\mock_pscp_progress.py'
        $childScript = Join-Path ([System.IO.Path]::GetTempPath()) ('winc-sftp-live-' + [guid]::NewGuid().ToString('N') + '.ps1')
        $stderrLive = Join-Path ([System.IO.Path]::GetTempPath()) ('winc-sftp-live-err-' + [guid]::NewGuid().ToString('N') + '.txt')
        $stdoutLive = Join-Path ([System.IO.Path]::GetTempPath()) ('winc-sftp-live-out-' + [guid]::NewGuid().ToString('N') + '.txt')
        $childBody = @"
`$ErrorActionPreference = 'Stop'
. '$lib'
Enable-WincSftpLiveLog
`$result = Invoke-WincSftpProcess -FilePath '$($pythonLive.Source)' -ArgumentList @('$mockProgress', '$secret') -Password '$secret' -TimeoutSeconds 20
if (`$result.ExitCode -ne 0) { exit `$result.ExitCode }
if (`$result.Output -like '*$secret*') { exit 3 }
Write-Output 'stream-ok'
"@
        $utf8NoBom = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllText($childScript, $childBody, $utf8NoBom)
        $liveProc = Start-Process -FilePath 'powershell' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $childScript) -PassThru -RedirectStandardOutput $stdoutLive -RedirectStandardError $stderrLive -NoNewWindow
        $sawMid = $false
        $deadline = [datetime]::UtcNow.AddSeconds(8)
        while ([datetime]::UtcNow -lt $deadline) {
            Start-Sleep -Milliseconds 50
            $errNow = ''
            if (Test-Path -LiteralPath $stderrLive) {
                $errNow = [System.IO.File]::ReadAllText($stderrLive)
            }
            if ($errNow -like '*上传进度：*10%*' -and -not $liveProc.HasExited) {
                $sawMid = $true
                break
            }
            if ($liveProc.HasExited) { break }
        }
        if (-not $liveProc.HasExited) {
            [void]$liveProc.WaitForExit(15000)
        }
        $errFinal = ''
        $outFinal = ''
        if (Test-Path -LiteralPath $stderrLive) { $errFinal = [System.IO.File]::ReadAllText($stderrLive) }
        if (Test-Path -LiteralPath $stdoutLive) { $outFinal = [System.IO.File]::ReadAllText($stdoutLive) }
        Assert-True -Condition $sawMid 'pscp percent appears on stderr before the upload process ends'
        Assert-True -Condition ($errFinal -like '*上传进度：*100%*') 'pscp percent continues through 100'
        Assert-True -Condition ($errFinal.Contains("`n")) 'live progress lines end with a newline'
        Assert-True -Condition ($errFinal -notlike "*$secret*") 'live progress stderr hides password'
        Assert-True -Condition ($outFinal -like '*stream-ok*') 'streamed process still returns success'
        Assert-True -Condition ($outFinal -notlike "*$secret*") 'streamed process stdout hides password'
        Assert-Equal 0 $liveProc.ExitCode 'streamed process exits zero'
        Remove-Item -LiteralPath $childScript, $stderrLive, $stdoutLive -Force -ErrorAction SilentlyContinue
    }

    $script:pscpCalls = 0
    $script:probeCalls = 0
    Write-TestConfig $folderProject @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site",
  "uploadOnSave": false
}
"@
    $script:WincSftpProcessHandler = {
        param($FilePath, $ArgumentList, $Password, $TimeoutSeconds, $StandardInput)
        $script:pscpCalls++
        throw 'uploadOnSave false should not start pscp'
    }
    $skippedOff = Invoke-WincSftpUploadOnSave -ProjectRoot $folderProject -FilePath (Join-Path $folderProject 'src\a.txt') -PscpPath $fakePscp
    Assert-True -Condition $skippedOff.Skipped 'uploadOnSave false skips upload'
    Assert-Equal 0 $script:pscpCalls 'uploadOnSave false does not call pscp'
    Assert-Equal 0 $script:probeCalls 'uploadOnSave false does not probe fingerprint'

    Write-TestConfig $folderProject @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site"
}
"@
    $skippedMissingFlag = Invoke-WincSftpUploadOnSave -ProjectRoot $folderProject -FilePath (Join-Path $folderProject 'src\a.txt') -PscpPath $fakePscp
    Assert-True -Condition $skippedMissingFlag.Skipped 'missing uploadOnSave skips upload'
    Assert-Equal 0 $script:pscpCalls 'missing uploadOnSave does not call pscp'

    $ErrorActionPreference = 'Continue'
    $saveOff = & powershell -NoProfile -ExecutionPolicy Bypass -File $upload -ProjectRoot $folderProject -FilePath (Join-Path $folderProject 'src\a.txt') -OnSave 2>&1
    $saveOffCode = $LASTEXITCODE
    $saveOffText = (($saveOff | ForEach-Object { "$_" }) -join "`n").Trim()
    $ErrorActionPreference = $prev
    Assert-Equal 0 $saveOffCode 'cli uploadOnSave omitted exits zero'
    Assert-Equal '' $saveOffText 'cli uploadOnSave omitted stays silent'
    Assert-True -Condition ($saveOffText -notlike "*$secret*") 'cli uploadOnSave omitted hides password'

    Write-TestConfig $folderProject @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site",
  "uploadOnSave": true
}
"@
    $script:pscpCalls = 0
    $script:probeCalls = 0
    $script:uploadedRemotes.Clear()
    $script:WincSftpProcessHandler = {
        param($FilePath, $ArgumentList, $Password, $TimeoutSeconds, $StandardInput)
        if ($Password -and ($ArgumentList -join ' ') -like "*$Password*") {
            throw 'password leaked into command line'
        }
        $script:pscpCalls++
        [void]$script:uploadedRemotes.Add([string]$ArgumentList[-1])
        return [pscustomobject]@{ ExitCode = 0; Output = 'upload ok' }
    }
    $savedUpload = Invoke-WincSftpUploadOnSave -ProjectRoot $folderProject -FilePath (Join-Path $folderProject 'src\a.txt') -PscpPath $fakePscp -PsftpPath $fakePscp
    Assert-True -Condition ($savedUpload.Ok -and -not $savedUpload.Skipped) 'uploadOnSave true uploads saved file'
    Assert-Equal 1 $script:pscpCalls 'uploadOnSave true calls pscp once'
    Assert-Equal 0 $script:probeCalls 'uploadOnSave true skips extra fingerprint probe when trusted'
    Assert-True -Condition (($script:uploadedRemotes -join '') -like '*:/var/www/site/src/a.txt') 'uploadOnSave keeps remote relative path'
    Assert-Equal '已上传 src/a.txt' $savedUpload.Message 'uploadOnSave success uses a short notice'

    $script:pscpCalls = 0
    $skippedConfig = Invoke-WincSftpUploadOnSave -ProjectRoot $folderProject -FilePath (Join-Path $folderProject '.vscode\sftp.json') -PscpPath $fakePscp
    Assert-True -Condition $skippedConfig.Skipped 'saving sftp.json does not upload the password file'
    Assert-Equal 0 $script:pscpCalls 'saving sftp.json does not call pscp'

    Write-TestConfig $folderProject @"
{
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site",
  "uploadOnSave": true
}
"@
    Assert-Throws -Name 'uploadOnSave true missing host fails' -Contains 'host' -MustNotContain $secret -Script {
        Invoke-WincSftpUploadOnSave -ProjectRoot $folderProject -FilePath (Join-Path $folderProject 'src\a.txt') -PscpPath $fakePscp
    }
    $ErrorActionPreference = 'Continue'
    $saveMissing = & powershell -NoProfile -ExecutionPolicy Bypass -File $upload -ProjectRoot $folderProject -FilePath (Join-Path $folderProject 'src\a.txt') -OnSave 2>&1
    $saveMissingCode = $LASTEXITCODE
    $saveMissingText = (($saveMissing | ForEach-Object { "$_" }) -join "`n")
    $ErrorActionPreference = $prev
    Assert-True -Condition ($saveMissingCode -ne 0) 'cli uploadOnSave incomplete exits nonzero'
    Assert-True -Condition ($saveMissingText -like '*host*') 'cli uploadOnSave incomplete prints missing field'
    Assert-True -Condition ($saveMissingText -notlike "*$secret*") 'cli uploadOnSave incomplete hides password'

    $missingSave = Join-Path ([System.IO.Path]::GetTempPath()) ('winc-sftp-nosave-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $missingSave | Out-Null
    [void]$projects.Add($missingSave)
    New-Item -ItemType Directory -Path (Join-Path $missingSave 'src') | Out-Null
    Set-Content -LiteralPath (Join-Path $missingSave 'src\a.txt') -Value 'x' -Encoding ASCII
    $skippedNoConfig = Invoke-WincSftpUploadOnSave -ProjectRoot $missingSave -FilePath (Join-Path $missingSave 'src\a.txt') -PscpPath $fakePscp
    Assert-True -Condition $skippedNoConfig.Skipped 'missing sftp.json cannot enable uploadOnSave'

    Write-TestConfig $folderProject '{ bad'
    $ErrorActionPreference = 'Continue'
    $saveBad = & powershell -NoProfile -ExecutionPolicy Bypass -File $upload -ProjectRoot $folderProject -FilePath (Join-Path $folderProject 'src\a.txt') -OnSave 2>&1
    $saveBadCode = $LASTEXITCODE
    $saveBadText = (($saveBad | ForEach-Object { "$_" }) -join "`n")
    Write-TestConfig $folderProject @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site"
}
"@
    $folderMissing = & powershell -NoProfile -ExecutionPolicy Bypass -File $upload -ProjectRoot $folderProject -FilePath (Join-Path $folderProject 'src\missing-dir') -Folder 2>&1
    $folderMissingCode = $LASTEXITCODE
    $folderMissingText = (($folderMissing | ForEach-Object { "$_" }) -join "`n")
    $ErrorActionPreference = $prev
    Assert-True -Condition ($saveBadCode -ne 0) 'cli uploadOnSave invalid json exits nonzero'
    Assert-True -Condition ($saveBadText -like '*合法 JSON*') 'cli uploadOnSave invalid json prints reason'
    Assert-True -Condition ($saveBadText -notlike "*$secret*") 'cli uploadOnSave invalid json hides password'
    Assert-True -Condition ($folderMissingCode -ne 0) 'cli folder upload failure exits nonzero'
    Assert-True -Condition ($folderMissingText -like '*文件夹不存在*') 'cli folder upload failure prints reason'
    Assert-True -Condition ($folderMissingText -notlike "*$secret*") 'cli folder upload failure hides password'

    $script:WincSftpProcessHandler = $null
    $sleepHost = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    Assert-Throws -Name 'hung upload process times out with reason' -Contains '连接服务器超时' -Script {
        Invoke-WincSftpProcess -FilePath $sleepHost -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 8') -Password '' -TimeoutSeconds 2
    }

    $ErrorActionPreference = 'Continue'
    $missingFile = & powershell -NoProfile -ExecutionPolicy Bypass -File $upload -ProjectRoot $uploadProject -FilePath (Join-Path $uploadProject 'src\missing.txt') 2>&1
    $missingFileCode = $LASTEXITCODE
    $missingFileText = (($missingFile | ForEach-Object { "$_" }) -join "`n")
    $ErrorActionPreference = $prev
    Assert-True -Condition ($missingFileCode -ne 0) 'cli upload failure exits nonzero'
    Assert-True -Condition (-not [string]::IsNullOrWhiteSpace($missingFileText)) 'cli upload failure still prints reason'
    Assert-True -Condition ($missingFileText -like '*要上传的文件不存在*') 'cli upload failure reason is visible'
    Assert-True -Condition ($missingFileText -notlike "*$secret*") 'cli upload failure hides password'

    Assert-True -Condition (Test-WincSftpIgnoredRelativePath -RelativeUnix 'src/skip.log' -IsDirectory $false -Patterns @('*.log')) 'ignore glob matches nested log'
    Assert-True -Condition (-not (Test-WincSftpIgnoredRelativePath -RelativeUnix 'src/a.txt' -IsDirectory $false -Patterns @('*.log'))) 'ignore glob keeps unmatched file'
    Assert-True -Condition (Test-WincSftpIgnoredRelativePath -RelativeUnix '.git/config' -IsDirectory $false -Patterns @('/.git')) 'ignore anchored directory skips children'
    Assert-True -Condition (-not (Test-WincSftpIgnoredRelativePath -RelativeUnix 'src/.gitkeep' -IsDirectory $false -Patterns @('/.git'))) 'ignore anchored directory does not match other names'

    Write-TestConfig $folderProject @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site",
  "ignore": ["*.log", "/.vscode"]
}
"@
    Set-Content -LiteralPath (Join-Path $folderProject 'src\skip.log') -Value 'skip' -Encoding ASCII
    $ignoredEntries = Get-WincSftpFolderEntries -FolderPath (Join-Path $folderProject 'src') -ConfigPath (Join-Path $folderProject '.vscode\sftp.json') -LocalBase $folderProject -IgnorePatterns @('*.log', '/.vscode')
    $ignoredNames = @($ignoredEntries.Files | ForEach-Object { [System.IO.Path]::GetFileName($_) })
    Assert-True -Condition ($ignoredNames -notcontains 'skip.log') 'folder listing honors ignore glob'
    Assert-True -Condition ($ignoredNames -contains 'a.txt') 'folder listing keeps files that ignore does not match'
    Remove-Item -LiteralPath (Join-Path $folderProject 'src\skip.log') -Force

    $ignoreFilePath = Join-Path $folderProject '.sftpignore'
    $utf8NoBomIgnore = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($ignoreFilePath, "*.log`n", $utf8NoBomIgnore)
    Write-TestConfig $folderProject @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site",
  "ignoreFile": ".sftpignore"
}
"@
    $ignoreFileConfig = Read-WincSftpConfig -ProjectRoot $folderProject
    Assert-True -Condition (@($ignoreFileConfig.IgnorePatterns) -contains '*.log') 'ignoreFile patterns are loaded when the file exists'

    Write-TestConfig $folderProject @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site",
  "ignoreFile": "missing-ignore-file"
}
"@
    $missingIgnoreConfig = Read-WincSftpConfig -ProjectRoot $folderProject
    Assert-Equal 0 @($missingIgnoreConfig.IgnorePatterns).Count 'missing ignoreFile keeps current behavior'

    Write-TestConfig $folderProject @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site"
}
"@
    Assert-Throws -Name 'right click refuses sftp.json' -Contains 'sftp.json' -MustNotContain $secret -Script {
        Invoke-WincSftpUpload -ProjectRoot $folderProject -FilePath (Join-Path $folderProject '.vscode\sftp.json') -PscpPath $fakePscp
    }
    $ErrorActionPreference = 'Continue'
    $cliConfigUpload = & powershell -NoProfile -ExecutionPolicy Bypass -File $upload -ProjectRoot $folderProject -FilePath (Join-Path $folderProject '.vscode\sftp.json') 2>&1
    $cliConfigUploadCode = $LASTEXITCODE
    $cliConfigUploadText = (($cliConfigUpload | ForEach-Object { "$_" }) -join "`n")
    $ErrorActionPreference = $prev
    Assert-True -Condition ($cliConfigUploadCode -ne 0) 'cli right click sftp.json exits nonzero'
    Assert-True -Condition ($cliConfigUploadText -like '*sftp.json*') 'cli right click sftp.json prints refusal'
    Assert-True -Condition ($cliConfigUploadText -notlike "*$secret*") 'cli right click sftp.json hides password'

    Write-TestConfig $folderProject ('[{"host":"example.test","username":"demo","password":"' + $secret + '","remotePath":"/tmp","uploadOnSave":true}]')
    Assert-Throws -Name 'save upload array config fails' -Contains '数组' -MustNotContain $secret -Script {
        Invoke-WincSftpUploadOnSave -ProjectRoot $folderProject -FilePath (Join-Path $folderProject 'src\a.txt') -PscpPath $fakePscp
    }
    Write-TestConfig $folderProject ('{ "host": "example.test", "username": "demo", "password": "' + $secret + '", "remotePath": "/tmp", "profiles": { "dev": {} }, "uploadOnSave": true }')
    Assert-Throws -Name 'save upload profiles config fails' -Contains 'profiles' -MustNotContain $secret -Script {
        Invoke-WincSftpUploadOnSave -ProjectRoot $folderProject -FilePath (Join-Path $folderProject 'src\a.txt') -PscpPath $fakePscp
    }
    Write-TestConfig $folderProject ('{ "host": "example.test", "username": "demo", "password": "' + $secret + '", "remotePath": "/tmp", "uploadOnSave": "true" }')
    Assert-Throws -Name 'save upload nonboolean uploadOnSave fails' -Contains 'uploadOnSave' -MustNotContain $secret -Script {
        Invoke-WincSftpUploadOnSave -ProjectRoot $folderProject -FilePath (Join-Path $folderProject 'src\a.txt') -PscpPath $fakePscp
    }

    Write-TestConfig $folderProject @"
{
  "host": "example.test",
  "username": "demo",
  "password": "$secret",
  "remotePath": "/var/www/site"
}
"@
    $script:pscpCalls = 0
    $script:psftpPutCalls = 0
    $script:mkdirCalls = 0
    $script:uploadedRemotes.Clear()
    $script:WincSftpProcessHandler = {
        param($FilePath, $ArgumentList, $Password, $TimeoutSeconds, $StandardInput)
        if ($Password -and ($ArgumentList -join ' ') -like "*$Password*") {
            throw 'password leaked into command line'
        }
        if ($ArgumentList -contains '-b') {
            $batchIndex = [array]::IndexOf($ArgumentList, '-b')
            $batchPath = $ArgumentList[$batchIndex + 1]
            $batchText = [System.IO.File]::ReadAllText($batchPath)
            if ($batchText -like '*put *') {
                $script:psftpPutCalls++
                $lines = New-Object System.Collections.Generic.List[string]
                $failed = $false
                foreach ($line in @($batchText -split '\r?\n')) {
                    if ($line -notlike 'put *') { continue }
                    if ($line -like '*nested/b.txt*' -or $line -like '*nested\b.txt*') {
                        $failed = $true
                        [void]$lines.Add('remote open "/var/www/site/src/nested/b.txt": failure')
                        break
                    }
                    if ($line -match '"(/[^"]+)"\s*$') {
                        [void]$lines.Add(('localfile => ' + $Matches[1]))
                    }
                }
                if ($failed) {
                    return [pscustomobject]@{ ExitCode = 1; Output = ($lines -join "`n") }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = ($lines -join "`n") }
            }
            $script:mkdirCalls++
            return [pscustomobject]@{ ExitCode = 0; Output = 'mkdir ok' }
        }
        $script:pscpCalls++
        return [pscustomobject]@{ ExitCode = 0; Output = 'upload ok' }
    }
    Assert-Throws -Name 'folder upload failure reports succeeded count and failed file' -Contains '失败文件：src/nested/b.txt' -MustNotContain $secret -Script {
        Invoke-WincSftpFolderUpload -ProjectRoot $folderProject -FolderPath (Join-Path $folderProject 'src') -PscpPath $fakePscp -PsftpPath $fakePscp
    }
    try {
        Invoke-WincSftpFolderUpload -ProjectRoot $folderProject -FolderPath (Join-Path $folderProject 'src') -PscpPath $fakePscp -PsftpPath $fakePscp
        Assert-True -Condition $false -Name 'folder upload failure includes succeeded count (did not throw)'
    } catch {
        Assert-True -Condition ($_.Exception.Message -like '*已成功 * 个文件*') -Name 'folder upload failure includes succeeded count'
    }

    $python = Get-Command 'python3' -ErrorAction SilentlyContinue
    if (-not $python) {
        $python = Get-Command 'python' -ErrorAction SilentlyContinue
    }
    if ($python) {
        $mock = Join-Path $PSScriptRoot 'ssh_kex_mock.py'
        $blob = $liveKey.Base64Blob
        $stdoutFile = [System.IO.Path]::GetTempFileName()
        $stderrFile = [System.IO.Path]::GetTempFileName()
        $mockProc = Start-Process -FilePath $python.Source -ArgumentList @($mock, $blob) -PassThru -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile -NoNewWindow
        try {
            $portText = ''
            for ($i = 0; $i -lt 50; $i++) {
                Start-Sleep -Milliseconds 100
                if (Test-Path -LiteralPath $stdoutFile) {
                    $portText = [System.IO.File]::ReadAllText($stdoutFile)
                }
                if ($portText -match 'PORT=(\d+)') { break }
                if ($mockProc.HasExited) { break }
            }
            Assert-True -Condition ($portText -match 'PORT=(\d+)') 'local ssh kex mock started'
            if ($portText -match 'PORT=(\d+)') {
                $mockPort = [int]$Matches[1]
                $sshKeys = @(Get-WincSftpLiveHostKeysFromSsh -HostName '127.0.0.1' -Port $mockPort)
                Assert-Equal 1 $sshKeys.Count 'native ssh handshake reads host key without ssh-keyscan'
                if ($sshKeys.Count -gt 0) {
                    Assert-Equal $liveKey.Fingerprint $sshKeys[0].Fingerprint 'native ssh handshake fingerprint matches fixture'
                    Assert-Equal $liveKey.PuttyValue $sshKeys[0].PuttyValue 'native ssh handshake putty value matches fixture'
                }
            }
        } finally {
            if ($mockProc -and -not $mockProc.HasExited) {
                try { $mockProc.Kill() } catch { }
            }
            Remove-Item -LiteralPath $stdoutFile -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $stderrFile -Force -ErrorAction SilentlyContinue
        }
    }
} finally {
    $script:WincSftpLiveLog = $false
    $script:WincSftpLiveCapture = $null
    $script:WincSftpProcessHandler = $null
    $script:WincSftpHostKeyProbeHandler = $null
    $script:WincSftpHostKeyLiveFetchHandler = $null
    $script:WincSftpHostKeyConfirmHandler = $null
    $script:WincSftpHostKeyMismatchConfirmHandler = $null
    foreach ($dir in $projects) {
        if (Test-Path -LiteralPath $dir) {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Write-Output "passed=$passed failed=$failed"
if ($failed -gt 0) { exit 1 }
exit 0
