# Flash a DFU package to an Adafruit nRF52 bootloader over BLE (Nordic legacy DFU)
param(
    [Parameter(Mandatory=$true)]
    [string]$ZipFile,
    [string]$DeviceName = "",
    [int]$ScanTimeoutSec = 60,
    [int]$PacketSize = 20,
    [int]$Prn = 10,
    [switch]$Trace
)

$ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.Runtime.WindowsRuntime
Add-Type -AssemblyName System.IO.Compression.FileSystem
[Windows.Devices.Bluetooth.BluetoothLEDevice, Windows.Devices.Bluetooth, ContentType = WindowsRuntime] | Out-Null
[Windows.Devices.Bluetooth.Advertisement.BluetoothLEAdvertisementWatcher, Windows.Devices.Bluetooth, ContentType = WindowsRuntime] | Out-Null
[Windows.Devices.Bluetooth.GenericAttributeProfile.GattCharacteristic, Windows.Devices.Bluetooth, ContentType = WindowsRuntime] | Out-Null

# WinRT event handlers run on worker threads without a PowerShell runspace,
# so they are bound to this C# queue and polled from PowerShell.
Add-Type -TypeDefinition @"
using System.Collections.Concurrent;

public class WinRtEventQueue
{
    public readonly BlockingCollection<object> Items = new BlockingCollection<object>();

    public void Handler<TSender, TArgs>(TSender sender, TArgs args)
    {
        Items.Add(args);
    }
}
"@

$Gatt = "Windows.Devices.Bluetooth.GenericAttributeProfile"
$Uncached = [Windows.Devices.Bluetooth.BluetoothCacheMode]::Uncached
$DfuServiceUuid = [Guid]"00001530-1212-efde-1523-785feabcd123"
$ControlPointUuid = [Guid]"00001531-1212-efde-1523-785feabcd123"
$PacketUuid = [Guid]"00001532-1212-efde-1523-785feabcd123"
$BufferExtensions = [System.Runtime.InteropServices.WindowsRuntime.WindowsRuntimeBufferExtensions]
# PowerShell cannot bind an IBuffer returned from WinRT (System.__ComObject), so invoke via reflection
$BufferToArray = $BufferExtensions.GetMethod("ToArray", [Type[]]@([Windows.Storage.Streams.IBuffer, Windows.Storage.Streams, ContentType = WindowsRuntime]))

# Wait for a WinRT IAsyncOperation<T> to complete and return its result
$asTaskGeneric = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq "AsTask" -and $_.GetParameters().Count -eq 1 -and
    $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
} | Select-Object -First 1
$asTaskCache = @{}
function Await($Operation, [Type]$ResultType) {
    if (-not $asTaskCache.ContainsKey($ResultType)) {
        $asTaskCache[$ResultType] = $asTaskGeneric.MakeGenericMethod($ResultType)
    }
    $task = $asTaskCache[$ResultType].Invoke($null, @($Operation))
    $task.Wait() | Out-Null
    return $task.Result
}

# Subscribe a WinRT event (TypedEventHandler<TSender, TArgs>) to a new WinRtEventQueue
function New-EventQueue($Source, [string]$EventName, [Type]$SenderType, [Type]$ArgsType) {
    $queue = New-Object WinRtEventQueue
    $handlerType = [Windows.Foundation.TypedEventHandler``2].MakeGenericType($SenderType, $ArgsType)
    $Source."add_$EventName"([Delegate]::CreateDelegate($handlerType, $queue, $queue.GetType().GetMethod("Handler").MakeGenericMethod($SenderType, $ArgsType))) | Out-Null
    return $queue
}

function Read-ZipEntry($Zip, [string]$Name) {
    $entry = $Zip.GetEntry($Name)
    if (-not $entry) { throw "'$Name' not found in $ZipFile" }
    $stream = $entry.Open()
    $memory = New-Object IO.MemoryStream
    $stream.CopyTo($memory)
    $stream.Close()
    return ,$memory.ToArray()
}

function Test-CancelKey {
    try {
        return [Console]::KeyAvailable -and [Console]::ReadKey($true).KeyChar -in 'q', 'Q'
    } catch {
        return $false
    }
}

function Find-DfuDevice {
    $advertisement = "Windows.Devices.Bluetooth.Advertisement"
    $watcher = New-Object "$advertisement.BluetoothLEAdvertisementWatcher"
    $watcher.ScanningMode = ("$advertisement.BluetoothLEScanningMode" -as [Type])::Active
    $queue = New-EventQueue $watcher "Received" $watcher.GetType() ("$advertisement.BluetoothLEAdvertisementReceivedEventArgs" -as [Type])
    $watcher.Start()
    try {
        $deadline = (Get-Date).AddSeconds($ScanTimeoutSec)
        while ((Get-Date) -lt $deadline) {
            if (Test-CancelKey) {
                Write-Host "Cancelled."
                exit 0
            }

            $received = $null
            if (-not $queue.Items.TryTake([ref]$received, 100)) { continue }
            $name = $received.Advertisement.LocalName

            $matched = if ($DeviceName) {
                $name -like "*$DeviceName*"
            } else {
                $received.Advertisement.ServiceUuids -contains $DfuServiceUuid -or $name -match "DFU"
            }
            if ($matched) {
                Write-Host ("Found '{0}' ({1:X12})" -f $name, $received.BluetoothAddress)
                return $received.BluetoothAddress
            }
        }
        throw "No DFU device found within $ScanTimeoutSec seconds."
    } finally {
        $watcher.Stop()
    }
}

function Get-Characteristic($Service, [Guid]$Uuid) {
    $result = Await ($Service.GetCharacteristicsForUuidAsync($Uuid, $Uncached)) ("$Gatt.GattCharacteristicsResult" -as [Type])
    if ($result.Status -ne "Success" -or $result.Characteristics.Count -eq 0) {
        throw "DFU characteristic $Uuid not found ($($result.Status))."
    }
    return $result.Characteristics[0]
}

$WriteWithResponse = ("$Gatt.GattWriteOption" -as [Type])::WriteWithResponse
$WriteWithoutResponse = ("$Gatt.GattWriteOption" -as [Type])::WriteWithoutResponse
$CommunicationStatus = "$Gatt.GattCommunicationStatus" -as [Type]

function Write-Characteristic($Characteristic, [byte[]]$Bytes, [int]$Offset, [int]$Count, $Option) {
    $buffer = $BufferExtensions::AsBuffer($Bytes, $Offset, $Count)
    $status = Await ($Characteristic.WriteValueAsync($buffer, $Option)) $CommunicationStatus
    if ($status -ne "Success") { throw "GATT write failed ($status)." }
}

function Write-ControlPoint([byte[]]$Bytes) {
    if ($Trace) { Write-Host "  -> $([BitConverter]::ToString($Bytes))" }
    Write-Characteristic $script:controlPoint $Bytes 0 $Bytes.Length $WriteWithResponse
}

function Write-Packets([byte[]]$Data, [switch]$WaitPrn) {
    $count = 0
    for ($offset = 0; $offset -lt $Data.Length; $offset += $PacketSize) {
        $size = [Math]::Min($PacketSize, $Data.Length - $offset)
        Write-Characteristic $script:packet $Data $offset $size $WriteWithoutResponse

        $count++
        if ($WaitPrn -and $Prn -gt 0 -and $count % $Prn -eq 0 -and $offset + $size -lt $Data.Length) {
            $notification = Wait-Notification 30
            if ($notification[0] -ne 0x11) { throw "Unexpected DFU notification: $($notification -join ',')" }
            $percent = [int](($offset + $size) * 100 / $Data.Length)
            [Console]::Write("`rUploading... $percent% ")
        }
    }
}

function Wait-Notification([int]$TimeoutSec) {
    $received = $null
    if (-not $script:notifications.Items.TryTake([ref]$received, $TimeoutSec * 1000)) {
        if ($Trace) {
            $cccd = Await ($script:controlPoint.ReadClientCharacteristicConfigurationDescriptorAsync()) ("$Gatt.GattReadClientCharacteristicConfigurationDescriptorResult" -as [Type])
            Write-Host "  connection=$($device.ConnectionStatus) cccd=$($cccd.Status)/$($cccd.ClientCharacteristicConfigurationDescriptor)"
        }
        throw "Timed out waiting for DFU notification."
    }
    [byte[]]$bytes = $BufferToArray.Invoke($null, @($received.CharacteristicValue))
    if ($Trace) { Write-Host "  <- $([BitConverter]::ToString($bytes))" }
    return ,$bytes
}

function Wait-Response([byte]$Opcode, [int]$TimeoutSec = 30) {
    while ($true) {
        $response = Wait-Notification $TimeoutSec
        # Skip packet receipt notifications left over from the upload
        if ($response[0] -eq 0x11) { continue }
        if ($response[0] -ne 0x10 -or $response[1] -ne $Opcode) {
            throw "Unexpected DFU response: $($response -join ',')"
        }
        # A START request rejected with "invalid state" means an earlier session already started DFU
        # (and erased the application), so continue from the init packet.
        if ($Opcode -eq 0x01 -and $response[2] -eq 2) {
            Write-Host "Resuming an interrupted DFU session..."
            return
        }
        if ($response[2] -ne 1) { throw "DFU request 0x$('{0:X2}' -f $Opcode) failed with status $($response[2])." }
        return
    }
}

if (-not (Test-Path $ZipFile)) {
    Write-Error "File '$ZipFile' not found."
    exit 1
}

$zip = [IO.Compression.ZipFile]::OpenRead($ZipFile)
try {
    $manifest = [Text.Encoding]::UTF8.GetString((Read-ZipEntry $zip "manifest.json")) | ConvertFrom-Json
    $application = $manifest.manifest.application
    $firmware = Read-ZipEntry $zip $application.bin_file
    $initPacket = Read-ZipEntry $zip $application.dat_file
} finally {
    $zip.Dispose()
}

Write-Host "DFU package: $ZipFile ($($firmware.Length) bytes)"
Write-Host "Scanning for DFU device... Put the target into BLE DFU mode. (Press 'q' to cancel)"

$device = $null
try {
    $address = Find-DfuDevice
    Write-Host "Connecting..."
    $device = Await ([Windows.Devices.Bluetooth.BluetoothLEDevice]::FromBluetoothAddressAsync($address)) ([Windows.Devices.Bluetooth.BluetoothLEDevice])
    if (-not $device) { throw "Failed to connect to the DFU device." }
    # Keep the link up between GATT operations so control point notifications are not lost
    $session = Await ([Windows.Devices.Bluetooth.GenericAttributeProfile.GattSession]::FromDeviceIdAsync($device.BluetoothDeviceId)) ("$Gatt.GattSession" -as [Type])
    $session.MaintainConnection = $true
    if ($Trace) { Write-Host "  apartment=$([Threading.Thread]::CurrentThread.GetApartmentState()) mtu=$($session.MaxPduSize)" }

    $services = Await ($device.GetGattServicesForUuidAsync($DfuServiceUuid, $Uncached)) ("$Gatt.GattDeviceServicesResult" -as [Type])
    if ($services.Status -ne "Success" -or $services.Services.Count -eq 0) {
        throw "DFU service not found ($($services.Status))."
    }
    $service = $services.Services[0]
    $script:controlPoint = Get-Characteristic $service $ControlPointUuid
    $script:packet = Get-Characteristic $service $PacketUuid

    $script:notifications = New-EventQueue $controlPoint "ValueChanged" $controlPoint.GetType() ("$Gatt.GattValueChangedEventArgs" -as [Type])
    $notify = ("$Gatt.GattClientCharacteristicConfigurationDescriptorValue" -as [Type])::Notify
    $status = Await ($controlPoint.WriteClientCharacteristicConfigurationDescriptorAsync($notify)) $CommunicationStatus
    if ($status -ne "Success") { throw "Failed to enable DFU notifications ($status)." }

    Write-Host "Starting DFU (erasing the application may take a few minutes)..."
    # Start DFU for an application image: sizes of SoftDevice, bootloader and application
    Write-ControlPoint @(0x01, 0x04)
    $sizes = New-Object byte[] 12
    [BitConverter]::GetBytes([uint32]$firmware.Length).CopyTo($sizes, 8)
    Write-Packets $sizes
    $startedAt = Get-Date
    Wait-Response 0x01 300
    if ($Trace) { Write-Host "  start took $([int]((Get-Date) - $startedAt).TotalSeconds)s" }

    Write-Host "Sending init packet..."
    Write-ControlPoint @(0x02, 0x00)
    Write-Packets $initPacket
    Write-ControlPoint @(0x02, 0x01)
    Wait-Response 0x02

    Write-ControlPoint @(0x08, ($Prn -band 0xFF), (($Prn -shr 8) -band 0xFF))
    Write-ControlPoint @(0x03)
    Write-Packets $firmware -WaitPrn
    Wait-Response 0x03 60
    Write-Host "`rUploading... 100%"

    Write-Host "Validating..."
    Write-ControlPoint @(0x04)
    Wait-Response 0x04

    # The device resets right after this request, so the write may not complete
    try { Write-ControlPoint @(0x05) } catch {}
    Write-Host "Flash completed!"
} catch {
    Write-Host ""
    Write-Host "DFU failed: $($_.Exception.GetBaseException().Message)" -ForegroundColor Red
    exit 1
} finally {
    if ($device) { $device.Dispose() }
}
