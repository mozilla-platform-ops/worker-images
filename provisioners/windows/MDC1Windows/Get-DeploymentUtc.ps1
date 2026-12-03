# Use the same datacenter peer as the Ronin Windows time profile.
$server = 'infoblox1.private.mdc1.mozilla.com'
$client = $null
try {
    $lookup = [Net.Dns]::BeginGetHostAddresses($server, $null, $null)
    if (-not $lookup.AsyncWaitHandle.WaitOne(2000)) { throw 'DNS lookup timed out.' }
    $address = [Net.Dns]::EndGetHostAddresses($lookup) |
        Where-Object AddressFamily -eq InterNetwork | Select-Object -First 1
    if (-not $address) { throw 'Datacenter time peer has no IPv4 address.' }

    $client = [Net.Sockets.UdpClient]::new()
    $client.Client.ReceiveTimeout = 2000
    $client.Connect($address, 123)
    $request = [byte[]]::new(48)
    $request[0] = 0x23 # NTPv4 client
    $nonce = [byte[]]::new(8)
    $random = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $random.GetBytes($nonce) } finally { $random.Dispose() }
    [Array]::Copy($nonce, 0, $request, 40, 8)

    $roundTrip = [Diagnostics.Stopwatch]::StartNew()
    $null = $client.Send($request, $request.Length)
    $peer = [Net.IPEndPoint]::new([Net.IPAddress]::Any, 0)
    $reply = $client.Receive([ref]$peer)
    $roundTrip.Stop()
    if ($reply.Length -lt 48 -or ($reply[0] -band 7) -ne 4 -or ($reply[0] -shr 6) -eq 3 -or
        $reply[1] -notin (1..15) -or [Convert]::ToBase64String($reply, 24, 8) -ne [Convert]::ToBase64String($nonce)) {
        throw 'Invalid NTP server response.'
    }

    $seconds = ([long]$reply[40] -shl 24) + ([long]$reply[41] -shl 16) + ([long]$reply[42] -shl 8) + $reply[43]
    $fraction = ([long]$reply[44] -shl 24) + ([long]$reply[45] -shl 16) + ([long]$reply[46] -shl 8) + $reply[47]
    $epoch = [datetimeoffset]'1900-01-01T00:00:00Z'
    $era = [math]::Round((([datetimeoffset]::UtcNow - $epoch).TotalSeconds - $seconds) / 4294967296)
    $epoch.AddSeconds($era * 4294967296 + $seconds + $fraction / 4294967296 + $roundTrip.Elapsed.TotalSeconds / 2)
}
catch { Write-Warning "Deployment time reference unavailable: $($_.Exception.Message)" }
finally { if ($client) { $client.Dispose() } }
