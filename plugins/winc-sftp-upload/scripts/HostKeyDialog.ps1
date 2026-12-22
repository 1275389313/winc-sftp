param(
    [Parameter(Mandatory = $true)]
    [string]$Title,

    [Parameter(Mandatory = $true)]
    [string]$MessageFile,

    [Parameter(Mandatory = $true)]
    [string]$OkText,

    [Parameter(Mandatory = $true)]
    [string]$ResultFile,

    [int]$Width = 620,
    [int]$Height = 360
)

$ErrorActionPreference = 'Stop'

function Write-WincSftpDialogResult {
    param([string]$Value)
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($ResultFile, $Value, $utf8)
}

function Read-WincSftpDialogMessage {
    param([string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        return [System.Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)
    }
    return [System.Text.Encoding]::UTF8.GetString($bytes)
}

try {
    $message = Read-WincSftpDialogMessage -Path $MessageFile
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $Title
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.ShowInTaskbar = $true
    $form.TopMost = $true
    $form.Width = $Width
    $form.Height = $Height
    $form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

    $box = New-Object System.Windows.Forms.TextBox
    $box.Multiline = $true
    $box.ReadOnly = $true
    $box.ScrollBars = 'Vertical'
    $box.BorderStyle = 'None'
    $box.BackColor = $form.BackColor
    $box.Left = 16
    $box.Top = 16
    $box.Width = [Math]::Max(200, $Width - 50)
    $box.Height = [Math]::Max(160, $Height - 120)
    $box.Text = $message
    $form.Controls.Add($box)

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = $OkText
    $ok.Left = $Width - 290
    $ok.Top = $Height - 90
    $ok.Width = 120
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $form.AcceptButton = $ok
    $form.Controls.Add($ok)

    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = '取消'
    $cancel.Left = $Width - 154
    $cancel.Top = $Height - 90
    $cancel.Width = 120
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.CancelButton = $cancel
    $form.Controls.Add($cancel)

    $result = $form.ShowDialog()
    $form.Dispose()
    if ($result -eq [System.Windows.Forms.DialogResult]::OK) {
        Write-WincSftpDialogResult 'OK'
        exit 0
    }
    Write-WincSftpDialogResult 'CANCEL'
    exit 0
} catch {
    $reason = $_.Exception.Message
    if ([string]::IsNullOrWhiteSpace($reason)) {
        $reason = '无法显示主机指纹确认窗口。'
    }
    try {
        Write-WincSftpDialogResult ('ERROR:' + $reason)
    } catch {
    }
    [Console]::Error.WriteLine($reason)
    exit 1
}
