param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectRoot,

    [Parameter(Mandatory = $true)]
    [string]$FilePath,

    [switch]$ResolveOnly,

    [switch]$Folder,

    [switch]$OnSave
)

$ErrorActionPreference = 'Stop'
try {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false
} catch {
}

function Write-WincSftpRawFailure {
    param([string]$Message)
    $text = $Message
    if ([string]::IsNullOrWhiteSpace($text)) {
        $text = '上传失败。'
    }
    try { [Console]::Error.WriteLine($text) } catch { }
    try { [Console]::Out.WriteLine($text) } catch { }
    try { [Console]::Out.Flush() } catch { }
    try { [Console]::Error.Flush() } catch { }
}

$lib = Join-Path $PSScriptRoot 'WincSftp.ps1'
try {
    . $lib
} catch {
    Write-WincSftpRawFailure ('无法加载上传脚本：' + $_.Exception.Message)
    exit 1
}

function Write-WincSftpFailure {
    param([string]$Message)
    $text = $Message
    try {
        $text = Protect-WincSftpText -Text $Message -Password ''
    } catch {
        $text = $Message
    }
    Write-WincSftpRawFailure $text
    exit 1
}

trap {
    $message = $_.Exception.Message
    if ([string]::IsNullOrWhiteSpace($message)) {
        $message = '上传失败。'
    }
    Write-WincSftpFailure $message
}

try {
    if ($OnSave -and $Folder) {
        throw '保存后上传不能同时按文件夹处理。'
    }

    if ($OnSave) {
        $state = Read-WincSftpUploadOnSave -ProjectRoot $ProjectRoot
        if (-not $state.Enabled) {
            exit 0
        }
    }

    if (-not $ResolveOnly) {
        Enable-WincSftpLiveLog
    }

    if ($ResolveOnly) {
        if ($Folder) {
            $target = Resolve-WincSftpFolderTarget -ProjectRoot $ProjectRoot -FolderPath $FilePath
        } else {
            $target = Resolve-WincSftpUploadTarget -ProjectRoot $ProjectRoot -FilePath $FilePath
        }
        Write-Output $target.RemotePath
        exit 0
    }

    if ($OnSave) {
        $result = Invoke-WincSftpUploadOnSave -ProjectRoot $ProjectRoot -FilePath $FilePath
        if ($result.Skipped) {
            exit 0
        }
    } elseif ($Folder) {
        $result = Invoke-WincSftpFolderUpload -ProjectRoot $ProjectRoot -FolderPath $FilePath
    } else {
        $result = Invoke-WincSftpUpload -ProjectRoot $ProjectRoot -FilePath $FilePath
    }

    if (-not $result.Ok) {
        Write-WincSftpFailure '上传失败。'
    }
    if ([string]::IsNullOrWhiteSpace([string]$result.Message)) {
        Write-Output '上传成功。'
    } else {
        Write-Output $result.Message
    }
    exit 0
} catch {
    $message = $_.Exception.Message
    if ([string]::IsNullOrWhiteSpace($message)) {
        $message = '上传失败。'
    }
    Write-WincSftpFailure $message
}
