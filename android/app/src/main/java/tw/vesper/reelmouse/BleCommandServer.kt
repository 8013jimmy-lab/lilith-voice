package tw.vesper.reelmouse

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.content.Context
import android.os.Build
import android.os.ParcelUuid
import java.util.concurrent.ConcurrentHashMap

/**
 * 接收 Vesper App 指令的地方：一個 BLE（低功耗藍牙）服務。
 * 不走網路，所以學校 Wi‑Fi 擋不到，也不用裝憑證；只要 iPhone 和 OPPO 在藍牙範圍內就好。
 */
@SuppressLint("MissingPermission")
class BleCommandServer(
    private val context: Context,
    private val onCommand: (String) -> String,
    private val log: (String) -> Unit,
) {
    private val manager = context.getSystemService(BluetoothManager::class.java)
    private var server: BluetoothGattServer? = null
    private val clients = ConcurrentHashMap<String, BluetoothDevice>()
    private val subscribers = ConcurrentHashMap<String, BluetoothDevice>()
    @Volatile private var status = "ready"
    @Volatile var advertising = false; private set

    var onStateChanged: (() -> Unit)? = null
    val clientCount: Int get() = clients.size

    private val statusChar = BluetoothGattCharacteristic(
        Protocol.STATUS,
        BluetoothGattCharacteristic.PROPERTY_READ or BluetoothGattCharacteristic.PROPERTY_NOTIFY,
        BluetoothGattCharacteristic.PERMISSION_READ,
    ).apply {
        addDescriptor(
            BluetoothGattDescriptor(
                Protocol.CCCD,
                BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE,
            )
        )
    }

    fun start() {
        val m = manager ?: return log("這支手機沒有藍牙")
        if (m.adapter?.isEnabled != true) return log("藍牙沒開")
        if (m.adapter.bluetoothLeAdvertiser == null) return log("這支手機不能當 BLE 周邊裝置，iPhone 沒辦法直接下指令")
        val s = m.openGattServer(context, callback) ?: return log("開不了 BLE 服務")
        server = s
        val service = BluetoothGattService(Protocol.SERVICE, BluetoothGattService.SERVICE_TYPE_PRIMARY)
        service.addCharacteristic(
            BluetoothGattCharacteristic(
                Protocol.COMMAND,
                BluetoothGattCharacteristic.PROPERTY_WRITE or BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
                BluetoothGattCharacteristic.PERMISSION_WRITE,
            )
        )
        service.addCharacteristic(statusChar)
        s.addService(service) // 加好之後（onServiceAdded）才開始廣播
    }

    fun stop() {
        stopAdvertising()
        server?.close()
        server = null
        clients.clear()
        subscribers.clear()
    }

    private fun startAdvertising() {
        val adv = manager?.adapter?.bluetoothLeAdvertiser ?: return
        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY) // iPhone 找得快；舊手機插著電，不在乎耗電
            .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
            .setConnectable(true)
            .setTimeout(0)
            .build()
        val data = AdvertiseData.Builder()
            .addServiceUuid(ParcelUuid(Protocol.SERVICE))
            .setIncludeDeviceName(false)
            .build()
        val scanResponse = AdvertiseData.Builder().setIncludeDeviceName(true).build()
        try {
            adv.startAdvertising(settings, data, scanResponse, advertiseCallback)
        } catch (e: Exception) {
            // 裝置名稱太長塞不下時，不帶名稱再試一次
            adv.startAdvertising(settings, data, advertiseCallback)
        }
    }

    private fun stopAdvertising() {
        try { manager?.adapter?.bluetoothLeAdvertiser?.stopAdvertising(advertiseCallback) } catch (_: Exception) {}
        advertising = false
    }

    private val advertiseCallback = object : AdvertiseCallback() {
        override fun onStartSuccess(settingsInEffect: AdvertiseSettings) {
            advertising = true
            log("等 Vesper 下指令中（BLE 廣播已開）")
            onStateChanged?.invoke()
        }

        override fun onStartFailure(errorCode: Int) {
            advertising = errorCode == AdvertiseCallback.ADVERTISE_FAILED_ALREADY_STARTED
            if (!advertising) log("BLE 廣播失敗（錯誤 $errorCode）")
            onStateChanged?.invoke()
        }
    }

    @Suppress("DEPRECATION")
    private fun setStatus(text: String) {
        status = text
        val s = server ?: return
        val bytes = text.toByteArray(Charsets.UTF_8)
        for (d in subscribers.values) {
            if (Build.VERSION.SDK_INT >= 33) {
                s.notifyCharacteristicChanged(d, statusChar, false, bytes)
            } else {
                statusChar.value = bytes
                s.notifyCharacteristicChanged(d, statusChar, false)
            }
        }
    }

    private val callback = object : BluetoothGattServerCallback() {
        override fun onServiceAdded(status: Int, service: BluetoothGattService) {
            if (status == BluetoothGatt.GATT_SUCCESS) startAdvertising() else log("BLE 服務加入失敗（$status）")
        }

        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                clients[device.address] = device
                log("Vesper 連上來了")
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                clients.remove(device.address)
                subscribers.remove(device.address)
            }
            // 有些手機連上後會自己停止廣播：沒人連的時候確保還在廣播，iPhone 才找得到
            if (clients.isEmpty()) { stopAdvertising(); startAdvertising() }
            onStateChanged?.invoke()
        }

        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice, requestId: Int, characteristic: BluetoothGattCharacteristic,
            preparedWrite: Boolean, responseNeeded: Boolean, offset: Int, value: ByteArray?,
        ) {
            if (characteristic.uuid != Protocol.COMMAND) {
                if (responseNeeded) server?.sendResponse(device, requestId, BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED, offset, null)
                return
            }
            val cmd = String(value ?: ByteArray(0), Charsets.UTF_8).trim().lowercase()
            val result = onCommand(cmd)
            // 指令收到就先回應，iPhone 不用等滑完
            if (responseNeeded) server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, null)
            setStatus(result)
        }

        override fun onCharacteristicReadRequest(
            device: BluetoothDevice, requestId: Int, offset: Int, characteristic: BluetoothGattCharacteristic,
        ) {
            val bytes = status.toByteArray(Charsets.UTF_8)
            val part = if (offset < bytes.size) bytes.copyOfRange(offset, bytes.size) else ByteArray(0)
            server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, part)
        }

        override fun onDescriptorWriteRequest(
            device: BluetoothDevice, requestId: Int, descriptor: BluetoothGattDescriptor,
            preparedWrite: Boolean, responseNeeded: Boolean, offset: Int, value: ByteArray?,
        ) {
            if (descriptor.uuid == Protocol.CCCD) {
                val on = value != null && value.isNotEmpty() && value[0].toInt() != 0
                if (on) subscribers[device.address] = device else subscribers.remove(device.address)
            }
            if (responseNeeded) server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, null)
        }

        override fun onDescriptorReadRequest(
            device: BluetoothDevice, requestId: Int, offset: Int, descriptor: BluetoothGattDescriptor,
        ) {
            val v = if (subscribers.containsKey(device.address)) BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
            else BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE
            server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, v)
        }
    }
}
