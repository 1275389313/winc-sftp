# 通过 SSH 握手读取主机公钥。不登录，不读取密码。
# ssh-keyscan 不可用或失败时，作为确认前后读取完整主机公钥的回退。

Set-StrictMode -Version Latest

function Read-WincSftpExactBytes {
    param(
        [System.IO.Stream]$Stream,
        [int]$Count
    )
    $buffer = New-Object byte[] $Count
    $offset = 0
    while ($offset -lt $Count) {
        $read = $Stream.Read($buffer, $offset, $Count - $offset)
        if ($read -le 0) {
            throw '读取主机公钥时连接中断。'
        }
        $offset += $read
    }
    return $buffer
}

function Read-WincSftpSshLine {
    param([System.IO.Stream]$Stream)
    $bytes = New-Object System.Collections.Generic.List[byte]
    while ($true) {
        $value = $Stream.ReadByte()
        if ($value -lt 0) {
            throw '读取主机公钥时连接中断。'
        }
        if ($value -eq 10) { break }
        if ($value -ne 13) {
            [void]$bytes.Add([byte]$value)
        }
        if ($bytes.Count -gt 255) {
            throw 'SSH 握手横幅过长。'
        }
    }
    return [System.Text.Encoding]::ASCII.GetString($bytes.ToArray())
}

function Read-WincSftpSshBanner {
    param([System.IO.Stream]$Stream)
    for ($i = 0; $i -lt 20; $i++) {
        $line = Read-WincSftpSshLine -Stream $Stream
        if ($line.StartsWith('SSH-')) {
            return $line
        }
    }
    throw '服务器没有返回 SSH 横幅。'
}

function ConvertTo-WincSftpUInt32Bytes {
    param([int]$Value)
    $out = New-Object byte[] 4
    $out[0] = [byte](($Value -shr 24) -band 0xFF)
    $out[1] = [byte](($Value -shr 16) -band 0xFF)
    $out[2] = [byte](($Value -shr 8) -band 0xFF)
    $out[3] = [byte]($Value -band 0xFF)
    return $out
}

function ConvertFrom-WincSftpUInt32Bytes {
    param(
        [byte[]]$Data,
        [int]$Offset
    )
    return (([int]$Data[$Offset] -shl 24) -bor ([int]$Data[$Offset + 1] -shl 16) -bor ([int]$Data[$Offset + 2] -shl 8) -bor [int]$Data[$Offset + 3])
}

function ConvertTo-WincSftpSshNameList {
    param([string]$Value)
    if ($null -eq $Value) { $Value = '' }
    return ConvertTo-WincSftpSshStringBlob -Data ([System.Text.Encoding]::ASCII.GetBytes($Value))
}

function Write-WincSftpSshPacket {
    param(
        [System.IO.Stream]$Stream,
        [byte[]]$Payload
    )
    if ($null -eq $Payload) {
        $Payload = [byte[]]@()
    }
    $block = 8
    $paddingLength = $block - (($Payload.Length + 5) % $block)
    if ($paddingLength -lt 4) {
        $paddingLength += $block
    }
    $packetLength = $Payload.Length + $paddingLength + 1
    $packet = New-Object byte[] (4 + $packetLength)
    $lenBytes = ConvertTo-WincSftpUInt32Bytes -Value $packetLength
    [Array]::Copy($lenBytes, 0, $packet, 0, 4)
    $packet[4] = [byte]$paddingLength
    if ($Payload.Length -gt 0) {
        [Array]::Copy($Payload, 0, $packet, 5, $Payload.Length)
    }
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $padding = New-Object byte[] $paddingLength
        $rng.GetBytes($padding)
        [Array]::Copy($padding, 0, $packet, 5 + $Payload.Length, $paddingLength)
    } finally {
        $rng.Dispose()
    }
    $Stream.Write($packet, 0, $packet.Length)
    $Stream.Flush()
}

function Read-WincSftpSshPacket {
    param([System.IO.Stream]$Stream)
    $lenBytes = Read-WincSftpExactBytes -Stream $Stream -Count 4
    $packetLength = ConvertFrom-WincSftpUInt32Bytes -Data $lenBytes -Offset 0
    if ($packetLength -lt 2 -or $packetLength -gt 35000) {
        throw 'SSH 握手数据包无效。'
    }
    $rest = Read-WincSftpExactBytes -Stream $Stream -Count $packetLength
    $paddingLength = [int]$rest[0]
    $payloadLength = $packetLength - $paddingLength - 1
    if ($payloadLength -lt 1 -or $paddingLength -lt 4) {
        throw 'SSH 握手数据包无效。'
    }
    $payload = New-Object byte[] $payloadLength
    [Array]::Copy($rest, 1, $payload, 0, $payloadLength)
    return $payload
}

function Read-WincSftpSshPacketSkippingIgnorable {
    param([System.IO.Stream]$Stream)
    while ($true) {
        $payload = Read-WincSftpSshPacket -Stream $Stream
        $msg = [int]$payload[0]
        if ($msg -eq 2 -or $msg -eq 3 -or $msg -eq 4) {
            continue
        }
        if ($msg -eq 1) {
            throw '服务器拒绝了 SSH 握手。'
        }
        return $payload
    }
}

function Read-WincSftpSshBinaryString {
    param(
        [byte[]]$Payload,
        [int]$Offset
    )
    if ($Offset + 4 -gt $Payload.Length) {
        throw '主机公钥格式无效。'
    }
    $len = ConvertFrom-WincSftpUInt32Bytes -Data $Payload -Offset $Offset
    $start = $Offset + 4
    if ($len -lt 0 -or $start + $len -gt $Payload.Length) {
        throw '主机公钥格式无效。'
    }
    $data = New-Object byte[] $len
    if ($len -gt 0) {
        [Array]::Copy($Payload, $start, $data, 0, $len)
    }
    return [pscustomobject]@{
        Data   = $data
        Offset = ($start + $len)
    }
}

function New-WincSftpSshKexInitPayload {
    param(
        [string]$KexAlgorithms,
        [string]$HostKeyAlgorithms
    )
    $cookie = New-Object byte[] 16
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($cookie)
    } finally {
        $rng.Dispose()
    }
    $ms = New-Object System.IO.MemoryStream
    try {
        $ms.WriteByte(20)
        $ms.Write($cookie, 0, $cookie.Length)
        foreach ($list in @(
            $KexAlgorithms,
            $HostKeyAlgorithms,
            'aes128-ctr,aes256-ctr',
            'aes128-ctr,aes256-ctr',
            'hmac-sha2-256,hmac-sha1',
            'hmac-sha2-256,hmac-sha1',
            'none',
            'none',
            '',
            ''
        )) {
            $encoded = ConvertTo-WincSftpSshNameList -Value $list
            $ms.Write($encoded, 0, $encoded.Length)
        }
        $ms.WriteByte(0)
        $zero = ConvertTo-WincSftpUInt32Bytes -Value 0
        $ms.Write($zero, 0, 4)
        return $ms.ToArray()
    } finally {
        $ms.Dispose()
    }
}

function Get-WincSftpKexInitNameList {
    param(
        [byte[]]$Payload,
        [int]$Index
    )
    $offset = 17
    for ($i = 0; $i -lt 10; $i++) {
        $item = Read-WincSftpSshBinaryString -Payload $Payload -Offset $offset
        if ($i -eq $Index) {
            return [System.Text.Encoding]::ASCII.GetString($item.Data)
        }
        $offset = [int]$item.Offset
    }
    return ''
}

function New-WincSftpEcdhNistp256PublicKey {
    $ecdh = $null
    try {
        try {
            $ecdh = [System.Security.Cryptography.ECDiffieHellman]::Create()
            $ecdh.KeySize = 256
        } catch {
            $ecdh = $null
        }
        if ($null -eq $ecdh) {
            $ecdh = New-Object System.Security.Cryptography.ECDiffieHellmanCng 256
        }
        $params = $ecdh.ExportParameters($false)
        $x = ConvertTo-WincSftpFixedBigEndianBytes -Value (ConvertFrom-WincSftpBigEndianBytes $params.Q.X) -Length 32
        $y = ConvertTo-WincSftpFixedBigEndianBytes -Value (ConvertFrom-WincSftpBigEndianBytes $params.Q.Y) -Length 32
        $point = New-Object byte[] 65
        $point[0] = 4
        [Array]::Copy($x, 0, $point, 1, 32)
        [Array]::Copy($y, 0, $point, 33, 32)
        return $point
    } finally {
        if ($null -ne $ecdh) { $ecdh.Dispose() }
    }
}

function New-WincSftpDhGroup14PublicValue {
    $primeHex = 'FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3BE39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA051015728E5A8AACAA68FFFFFFFFFFFFFFFF'
    $prime = [System.Numerics.BigInteger]::Parse($primeHex, [System.Globalization.NumberStyles]::HexNumber)
    $privateBytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($privateBytes)
    } finally {
        $rng.Dispose()
    }
    $privateBytes[0] = [byte]($privateBytes[0] -band 0x7F)
    $private = ConvertFrom-WincSftpBigEndianBytes $privateBytes
    if ($private -lt 2) {
        $private = [System.Numerics.BigInteger]2
    }
    $public = [System.Numerics.BigInteger]::ModPow([System.Numerics.BigInteger]2, $private, $prime)
    return ConvertTo-WincSftpSshMpintBlob -Value $public
}

function ConvertTo-WincSftpLiveHostKeyFromBlob {
    param([byte[]]$Blob)
    if ($null -eq $Blob -or $Blob.Length -lt 4) {
        throw '主机公钥格式无效。'
    }
    $fields = @(Read-WincSftpSshBlobFields -Blob $Blob)
    if ($fields.Count -lt 1) {
        throw '主机公钥格式无效。'
    }
    $sshType = [System.Text.Encoding]::ASCII.GetString($fields[0])
    $b64 = [Convert]::ToBase64String($Blob)
    return ConvertTo-WincSftpPuttyHostKey -SshKeyType $sshType -Base64Blob $b64
}

function Get-WincSftpHostKeyBlobFromKexReply {
    param(
        [byte[]]$Payload,
        [string]$KexAlgorithm
    )
    if ($null -eq $Payload -or $Payload.Length -lt 5) {
        throw 'SSH 握手没有返回主机公钥。'
    }
    $msg = [int]$Payload[0]
    if ($msg -ne 31) {
        throw 'SSH 握手没有返回主机公钥。'
    }
    $item = Read-WincSftpSshBinaryString -Payload $Payload -Offset 1
    return $item.Data
}

function Invoke-WincSftpSshHostKeyHandshake {
    param(
        [string]$HostName,
        [int]$Port,
        [string]$KexAlgorithm,
        [int]$TimeoutSeconds = 8
    )

    $connectHost = $HostName
    if ($connectHost.StartsWith('[') -and $connectHost.EndsWith(']')) {
        $connectHost = $connectHost.Substring(1, $connectHost.Length - 2)
    }

    $client = New-Object System.Net.Sockets.TcpClient
    $stream = $null
    try {
        $client.NoDelay = $true
        $async = $client.BeginConnect($connectHost, $Port, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne($TimeoutSeconds * 1000, $false)) {
            throw '读取主机公钥超时。'
        }
        $client.EndConnect($async)
        $client.ReceiveTimeout = $TimeoutSeconds * 1000
        $client.SendTimeout = $TimeoutSeconds * 1000
        $stream = $client.GetStream()
        $stream.ReadTimeout = $TimeoutSeconds * 1000
        $stream.WriteTimeout = $TimeoutSeconds * 1000

        $bannerBytes = [System.Text.Encoding]::ASCII.GetBytes("SSH-2.0-WincSftp_0.1`r`n")
        $stream.Write($bannerBytes, 0, $bannerBytes.Length)
        $stream.Flush()
        [void](Read-WincSftpSshBanner -Stream $stream)

        $hostKeyAlgorithms = 'ssh-ed25519,ecdsa-sha2-nistp256,ecdsa-sha2-nistp384,ecdsa-sha2-nistp521,rsa-sha2-512,rsa-sha2-256,ssh-rsa'
        $kexInit = New-WincSftpSshKexInitPayload -KexAlgorithms $KexAlgorithm -HostKeyAlgorithms $hostKeyAlgorithms
        Write-WincSftpSshPacket -Stream $stream -Payload $kexInit
        $serverKex = Read-WincSftpSshPacketSkippingIgnorable -Stream $stream
        if ([int]$serverKex[0] -ne 20) {
            throw 'SSH 握手没有完成密钥交换准备。'
        }
        $serverKexAlgs = Get-WincSftpKexInitNameList -Payload $serverKex -Index 0
        $serverHostAlgs = Get-WincSftpKexInitNameList -Payload $serverKex -Index 1
        if ($serverKexAlgs -notlike ('*' + $KexAlgorithm + '*')) {
            throw '服务器不支持当前密钥交换算法。'
        }
        if ([string]::IsNullOrWhiteSpace($serverHostAlgs)) {
            throw '服务器没有提供主机公钥算法。'
        }

        if ($KexAlgorithm -eq 'ecdh-sha2-nistp256') {
            $publicPoint = New-WincSftpEcdhNistp256PublicKey
            $pointBlob = ConvertTo-WincSftpSshStringBlob -Data $publicPoint
            $init = New-Object byte[] (1 + $pointBlob.Length)
            $init[0] = 30
            [Array]::Copy($pointBlob, 0, $init, 1, $pointBlob.Length)
        } elseif ($KexAlgorithm -eq 'diffie-hellman-group14-sha256' -or $KexAlgorithm -eq 'diffie-hellman-group14-sha1') {
            $mpint = New-WincSftpDhGroup14PublicValue
            $init = New-Object byte[] (1 + $mpint.Length)
            $init[0] = 30
            [Array]::Copy($mpint, 0, $init, 1, $mpint.Length)
        } else {
            throw '暂不支持这种密钥交换算法。'
        }
        Write-WincSftpSshPacket -Stream $stream -Payload $init
        $reply = Read-WincSftpSshPacketSkippingIgnorable -Stream $stream
        $blob = Get-WincSftpHostKeyBlobFromKexReply -Payload $reply -KexAlgorithm $KexAlgorithm
        return ConvertTo-WincSftpLiveHostKeyFromBlob -Blob $blob
    } finally {
        if ($null -ne $stream) { $stream.Dispose() }
        $client.Close()
    }
}

function Get-WincSftpLiveHostKeysFromSsh {
    param(
        [string]$HostName,
        [int]$Port
    )
    if ([string]::IsNullOrWhiteSpace($HostName) -or $Port -le 0) {
        return @()
    }
    $algorithms = @(
        'ecdh-sha2-nistp256',
        'diffie-hellman-group14-sha256',
        'diffie-hellman-group14-sha1'
    )
    foreach ($algorithm in $algorithms) {
        try {
            $key = Invoke-WincSftpSshHostKeyHandshake -HostName $HostName -Port $Port -KexAlgorithm $algorithm -TimeoutSeconds 8
            if ($null -ne $key -and $key.PuttyType -and $key.PuttyValue) {
                return @($key)
            }
        } catch {
            $message = [string]$_.Exception.Message
            if ($message -match '超时|连接中断|没有返回 SSH 横幅|Connection refused|actively refused|No connection|Name or service not known|nodename nor servname|network is unreachable|No route to host') {
                return @()
            }
            continue
        }
    }
    return @()
}

function Get-WincSftpFingerprintTokens {
    param($Items)
    $tokens = New-Object System.Collections.Generic.List[string]
    foreach ($item in @($Items)) {
        if ($null -eq $item) { continue }
        $text = [string]$item
        if ($item -is [pscustomobject]) {
            if ($item.PSObject.Properties['Fingerprint'] -and $item.Fingerprint) {
                $text = [string]$item.Fingerprint
            } elseif ($item.PSObject.Properties['Display'] -and $item.Display) {
                $text = [string]$item.Display
            }
        }
        $shaMatches = [regex]::Matches($text, 'SHA256:[A-Za-z0-9+/=]+')
        foreach ($shaMatch in $shaMatches) {
            if (-not $tokens.Contains($shaMatch.Value)) {
                [void]$tokens.Add($shaMatch.Value)
            }
        }
    }
    return $tokens.ToArray()
}

function Test-WincSftpConfirmedFingerprintsMatch {
    param(
        $ConfirmedFingerprints,
        $LiveKeys
    )
    $want = @(Get-WincSftpFingerprintTokens -Items $ConfirmedFingerprints)
    $got = @(Get-WincSftpFingerprintTokens -Items $LiveKeys)
    if ($want.Count -eq 0 -or $got.Count -eq 0) {
        return $true
    }
    foreach ($token in $got) {
        if ($want -contains $token) {
            return $true
        }
    }
    return $false
}
