package dev.mapsoly.mapsoly

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.ArrayDeque
import java.util.UUID

/**
 * Mapsoly Link over Bluetooth LE (docs/link-protocol.md): a GATT client of
 * the Link service. `linkConnect` answers with a link id once notifications
 * are on; the device's bytes arrive on `mapsoly/android/link` as
 * `{id, data}` and the end of a link as `{id, closed: true}`.
 *
 * Pairing is the system's: `linkPair` starts bonding and Android shows its
 * dialog with the six digits, the same as on the device's screen.
 */
@SuppressLint("MissingPermission")
class LinkBleBridge(private val context: Context, messenger: BinaryMessenger) :
    EventChannel.StreamHandler {
    companion object {
        val SERVICE: UUID = UUID.fromString("7c710000-31b7-4a2d-98c1-5a6f6c790001")
        val TX: UUID = UUID.fromString("7c710001-31b7-4a2d-98c1-5a6f6c790001")
        val RX: UUID = UUID.fromString("7c710002-31b7-4a2d-98c1-5a6f6c790001")
        val CCCD: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
    }

    private val adapter: BluetoothAdapter? =
        (context.applicationContext.getSystemService(Context.BLUETOOTH_SERVICE)
            as? BluetoothManager)?.adapter
    private val main = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null
    private val links = HashMap<Int, Link>() // main thread only
    private var nextId = 1

    init {
        EventChannel(messenger, "mapsoly/android/link").setStreamHandler(this)
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        sink = events
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    private fun emit(event: Map<String, Any>) = main.post { sink?.success(event) }

    private fun usable(result: MethodChannel.Result): BluetoothAdapter? {
        val a = adapter
        if (a == null) {
            result.error("unavailable", "no Bluetooth adapter", null)
            return null
        }
        if (!a.isEnabled) {
            result.error("off", "Bluetooth is switched off", null)
            return null
        }
        return a
    }

    /** Link devices nearby (and bonded ones) as `{address, name, paired, rssi}`. */
    fun scan(ms: Int, result: MethodChannel.Result) {
        val a = usable(result) ?: return
        val scanner = a.bluetoothLeScanner
        if (scanner == null) {
            result.error("unavailable", "no BLE scanner", null)
            return
        }
        val found = LinkedHashMap<String, Map<String, Any?>>()
        try {
            for (d in a.bondedDevices) {
                if (d.type == BluetoothDevice.DEVICE_TYPE_LE || d.name?.startsWith("Mapsoly") == true) {
                    if (d.name?.startsWith("Mapsoly") == true) {
                        found[d.address] = mapOf("address" to d.address, "name" to d.name, "paired" to true, "rssi" to null)
                    }
                }
            }
        } catch (e: SecurityException) {
            result.error("permission", "Bluetooth permission not granted", null)
            return
        }
        val callback = object : ScanCallback() {
            override fun onScanResult(callbackType: Int, r: ScanResult) {
                val d = r.device
                val name = r.scanRecord?.deviceName ?: try { d.name } catch (e: SecurityException) { null }
                found[d.address] = mapOf(
                    "address" to d.address,
                    "name" to (name ?: d.address),
                    "paired" to (d.bondState == BluetoothDevice.BOND_BONDED),
                    "rssi" to r.rssi,
                )
            }
        }
        val filter = ScanFilter.Builder().setServiceUuid(ParcelUuid(SERVICE)).build()
        val settings = ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build()
        try {
            scanner.startScan(listOf(filter), settings, callback)
        } catch (e: SecurityException) {
            result.error("permission", "Bluetooth permission not granted", null)
            return
        }
        main.postDelayed({
            try {
                scanner.stopScan(callback)
            } catch (e: Exception) {
            }
            result.success(found.values.toList())
        }, ms.toLong().coerceIn(1000, 30000))
    }

    /** Bonds with the device; the system shows the code. Answers true when bonded. */
    fun pair(address: String, result: MethodChannel.Result) {
        val a = usable(result) ?: return
        val device = try {
            a.getRemoteDevice(address.uppercase())
        } catch (e: IllegalArgumentException) {
            result.error("address", "not a Bluetooth address: $address", null)
            return
        }
        try {
            if (device.bondState == BluetoothDevice.BOND_BONDED) {
                result.success(true)
                return
            }
            var answered = false
            val receiver = object : BroadcastReceiver() {
                override fun onReceive(c: Context, intent: Intent) {
                    val d: BluetoothDevice? = if (Build.VERSION.SDK_INT >= 33) {
                        intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE, BluetoothDevice::class.java)
                    } else {
                        @Suppress("DEPRECATION") intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE)
                    }
                    if (d?.address != device.address || answered) return
                    when (intent.getIntExtra(BluetoothDevice.EXTRA_BOND_STATE, BluetoothDevice.ERROR)) {
                        BluetoothDevice.BOND_BONDED -> finish(true)
                        BluetoothDevice.BOND_NONE -> finish(false)
                    }
                }

                fun finish(ok: Boolean) {
                    answered = true
                    try {
                        context.unregisterReceiver(this)
                    } catch (e: Exception) {
                    }
                    result.success(ok)
                }
            }
            context.registerReceiver(receiver, IntentFilter(BluetoothDevice.ACTION_BOND_STATE_CHANGED))
            if (!device.createBond()) {
                answered = true
                context.unregisterReceiver(receiver)
                result.success(false)
            }
        } catch (e: SecurityException) {
            result.error("permission", "Bluetooth permission not granted", null)
        }
    }

    /** Removes the bond (a hidden call; false where the system refuses it). */
    fun forget(address: String): Boolean {
        val device = try {
            adapter?.getRemoteDevice(address.uppercase())
        } catch (e: IllegalArgumentException) {
            null
        } ?: return false
        return try {
            device.javaClass.getMethod("removeBond").invoke(device) as? Boolean ?: false
        } catch (e: Exception) {
            false
        }
    }

    fun connect(address: String, result: MethodChannel.Result) {
        val a = usable(result) ?: return
        val device = try {
            a.getRemoteDevice(address.uppercase())
        } catch (e: IllegalArgumentException) {
            result.error("address", "not a Bluetooth address: $address", null)
            return
        }
        val id = nextId++
        val link = Link(id, result)
        links[id] = link
        try {
            link.gatt = device.connectGatt(context, false, link, BluetoothDevice.TRANSPORT_LE)
        } catch (e: SecurityException) {
            links.remove(id)
            result.error("permission", "Bluetooth permission not granted", null)
            return
        }
        // No answer in 20 s: give up.
        main.postDelayed({ link.fail("timeout") }, 20000)
    }

    fun write(id: Int, data: ByteArray?) {
        if (data == null) return
        links[id]?.write(data)
    }

    fun close(id: Int) {
        links[id]?.close()
    }

    fun closeAll() {
        for (l in links.values.toList()) l.close()
    }

    private inner class Link(val id: Int, var pending: MethodChannel.Result?) : BluetoothGattCallback() {
        var gatt: BluetoothGatt? = null
        var rx: BluetoothGattCharacteristic? = null
        var chunk = 20
        val queue = ArrayDeque<ByteArray>() // main thread
        var writing = false
        var closed = false

        fun fail(why: String) = main.post {
            val p = pending ?: return@post
            pending = null
            p.error("connect", why, null)
            close()
        }

        fun ready() = main.post {
            val p = pending ?: return@post
            pending = null
            p.success(id)
        }

        fun close() = main.post {
            if (closed) return@post
            closed = true
            links.remove(id)
            try {
                gatt?.disconnect()
                gatt?.close()
            } catch (e: SecurityException) {
            }
            pending?.error("connect", "closed", null)
            pending = null
            emit(mapOf("id" to id, "closed" to true))
        }

        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, state: Int) {
            if (state == BluetoothProfile.STATE_CONNECTED) {
                if (!g.requestMtu(247)) g.discoverServices()
            } else if (state == BluetoothProfile.STATE_DISCONNECTED) {
                if (pending != null) fail("disconnected ($status)") else close()
            }
        }

        override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) {
            if (status == BluetoothGatt.GATT_SUCCESS && mtu > 23) chunk = mtu - 3
            g.discoverServices()
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            val svc = g.getService(SERVICE)
            val tx = svc?.getCharacteristic(TX)
            rx = svc?.getCharacteristic(RX)
            val cccd = tx?.getDescriptor(CCCD)
            if (tx == null || rx == null || cccd == null) {
                fail("no Mapsoly Link service")
                return
            }
            g.setCharacteristicNotification(tx, true)
            val on = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
            if (Build.VERSION.SDK_INT >= 33) {
                g.writeDescriptor(cccd, on)
            } else {
                @Suppress("DEPRECATION")
                cccd.value = on
                @Suppress("DEPRECATION")
                g.writeDescriptor(cccd)
            }
        }

        override fun onDescriptorWrite(g: BluetoothGatt, d: BluetoothGattDescriptor, status: Int) {
            // A bonded device: Android encrypts and retries by itself; an
            // error here means the bond is missing or refused.
            if (status == BluetoothGatt.GATT_SUCCESS) ready() else fail("notifications refused ($status)")
        }

        @Deprecated("Android 12 and older")
        override fun onCharacteristicChanged(g: BluetoothGatt, c: BluetoothGattCharacteristic) {
            @Suppress("DEPRECATION")
            if (Build.VERSION.SDK_INT < 33) c.value?.let { emit(mapOf("id" to id, "data" to it)) }
        }

        override fun onCharacteristicChanged(g: BluetoothGatt, c: BluetoothGattCharacteristic, value: ByteArray) {
            emit(mapOf("id" to id, "data" to value))
        }

        fun write(data: ByteArray) = main.post {
            if (closed) return@post
            var at = 0
            while (at < data.size) {
                val end = minOf(at + chunk, data.size)
                queue.add(data.copyOfRange(at, end))
                at = end
            }
            pump()
        }

        // One write at a time: Android drops a write issued while another
        // is outstanding.
        fun pump() {
            if (writing || closed) return
            val c = rx ?: return
            val g = gatt ?: return
            val next = queue.poll() ?: return
            writing = true
            val ok = try {
                if (Build.VERSION.SDK_INT >= 33) {
                    g.writeCharacteristic(c, next, BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE) ==
                        BluetoothGatt.GATT_SUCCESS
                } else {
                    @Suppress("DEPRECATION")
                    c.writeType = BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
                    @Suppress("DEPRECATION")
                    c.value = next
                    @Suppress("DEPRECATION")
                    g.writeCharacteristic(c)
                }
            } catch (e: SecurityException) {
                false
            }
            if (!ok) {
                writing = false
                queue.addFirst(next)
                main.postDelayed({ pump() }, 50) // busy: try again shortly
            }
        }

        override fun onCharacteristicWrite(g: BluetoothGatt, c: BluetoothGattCharacteristic, status: Int) {
            main.post {
                writing = false
                pump()
            }
        }
    }
}
