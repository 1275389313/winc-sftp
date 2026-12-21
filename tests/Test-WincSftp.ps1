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

$projects = New-Object System.Collections.Generic.List[string]
try {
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
    Assert-True -Condition ($badText -notlike "*$secret*") 'cli invalid json hides password'
} finally {
    foreach ($dir in $projects) {
        if (Test-Path -LiteralPath $dir) {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Write-Output "passed=$passed failed=$failed"
if ($failed -gt 0) { exit 1 }
exit 0
