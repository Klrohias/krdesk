package com.klrotech.krdesk.transport

import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.SocketTimeoutException
import java.net.URI
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import java.util.UUID
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runInterruptible

internal class P2PUdp(private val allowLoopback: Boolean) : AutoCloseable {
    val socket = DatagramSocket()
    private val buffer = ByteArray(2048)

    suspend fun gather(stun: List<String>): List<InetSocketAddress> = runInterruptible(Dispatchers.IO) {
        val local = NetworkInterface.getNetworkInterfaces().toList().filter { it.isUp }.flatMap { network ->
            network.inetAddresses.toList().filterIsInstance<Inet4Address>().filter(::usable)
                .map { InetSocketAddress(it, socket.localPort) }
        }
        val mapped = stun.take(2).mapNotNull { stunMapping(it) }
        (mapped + local).distinct().take(16).also {
            if (it.isEmpty()) throw IOException("找不到可用于直连的 IPv4 地址。")
        }
    }

    suspend fun nominate(id: UUID, offer: String, answer: String, candidates: List<InetSocketAddress>): P2PPath =
        runInterruptible(Dispatchers.IO) {
            val endpoints = candidates.filter { it.port > 0 && usable(it.address) }.distinct().take(16)
            if (endpoints.isEmpty()) throw IOException("远程设备没有可用的 IPv4 候选地址。")
            val checks = Checks(id, offer, answer)
            val hello = checks.packet(0)
            val select = checks.packet(2)
            val deadline = System.nanoTime() + 10_000_000_000
            var selected: InetSocketAddress? = null
            var lastSend = 0L
            while (System.nanoTime() < deadline) {
                if (Thread.interrupted()) throw InterruptedException()
                val now = System.nanoTime()
                if (now - lastSend >= 100_000_000L) {
                    val path = selected
                    if (path == null) endpoints.forEach { send(hello, it) } else send(select, path)
                    lastSend = now
                }
                val (data, sender) = receive(40) ?: continue
                if (!usable(sender.address)) continue
                if (selected == null && checks.valid(data, 1)) {
                    selected = sender
                    send(select, sender)
                } else if (sender == selected && checks.valid(data, 3)) {
                    socket.soTimeout = 0
                    return@runInterruptible P2PPath(sender, checks.authorization())
                }
            }
            throw IOException("P2P 打洞超时，当前网络可能无法建立 UDP 直连。")
        }

    private fun stunMapping(url: String): InetSocketAddress? {
        val uri = runCatching { URI("udp://" + url.removePrefix("stun:")) }.getOrNull() ?: return null
        if (!url.startsWith("stun:") || uri.host == null) return null
        val ip = runCatching { InetAddress.getAllByName(uri.host).filterIsInstance<Inet4Address>().firstOrNull() }.getOrNull() ?: return null
        val server = InetSocketAddress(ip, uri.port.takeIf { it in 1..65535 } ?: 3478)
        val transaction = ByteArray(12).also(random::nextBytes)
        val cookie = byteArrayOf(0x21, 0x12, 0xa4.toByte(), 0x42)
        val request = byteArrayOf(0, 1, 0, 0) + cookie + transaction
        repeat(3) {
            if (Thread.interrupted()) throw InterruptedException()
            send(request, server)
            val deadline = System.nanoTime() + 150_000_000
            while (System.nanoTime() < deadline) {
                val (data, sender) = receive(30) ?: continue
                if (sender == server) mapped(data, transaction, cookie)?.let { return it }
            }
        }
        return null
    }

    private fun mapped(bytes: ByteArray, transaction: ByteArray, cookie: ByteArray): InetSocketAddress? {
        if (bytes.size < 20 || bytes[0] != 1.toByte() || bytes[1] != 1.toByte() ||
            !bytes.copyOfRange(4, 8).contentEquals(cookie) || !bytes.copyOfRange(8, 20).contentEquals(transaction) ||
            bytes.size != 20 + bytes.uint16(2)
        ) return null
        var offset = 20
        while (offset + 4 <= bytes.size) {
            val length = bytes.uint16(offset + 2)
            val start = offset + 4
            if (start + length > bytes.size) return null
            if (bytes.uint16(offset) == 0x20 && length == 8 && bytes[start + 1] == 1.toByte()) {
                val ip = InetAddress.getByAddress(ByteArray(4) { (bytes[start + 4 + it].toInt() xor cookie[it].toInt()).toByte() })
                val port = bytes.uint16(start + 2) xor 0x2112
                return if (port > 0 && usable(ip)) InetSocketAddress(ip, port) else null
            }
            offset = start + (length + 3) / 4 * 4
        }
        return null
    }

    private fun usable(address: InetAddress?): Boolean = address is Inet4Address && !address.isAnyLocalAddress &&
        !address.isMulticastAddress && !address.isLinkLocalAddress && (allowLoopback || !address.isLoopbackAddress) &&
        (address.address[0].toInt() and 255) in 1..223

    private fun send(bytes: ByteArray, endpoint: InetSocketAddress) {
        try { socket.send(DatagramPacket(bytes, bytes.size, endpoint)) }
        catch (_: java.net.NoRouteToHostException) { /* Try the other candidates. */ }
    }

    private fun receive(timeout: Int): Pair<ByteArray, InetSocketAddress>? {
        socket.soTimeout = timeout
        val packet = DatagramPacket(buffer, buffer.size)
        return try {
            socket.receive(packet)
            buffer.copyOf(packet.length) to InetSocketAddress(packet.address, packet.port)
        } catch (_: SocketTimeoutException) { null }
    }

    override fun close() = socket.close()

    private class Checks(id: UUID, offer: String, answer: String) {
        private val key = SecretKeySpec(MessageDigest.getInstance("SHA-256").digest("$offer:$answer".toByteArray()), "HmacSHA256")
        private val invitation = id.toString().toByteArray(Charsets.US_ASCII)
        private val magic = "KRP1".toByteArray(Charsets.US_ASCII)
        fun packet(kind: Int): ByteArray = magic + kind.toByte() + tag(kind)
        fun valid(packet: ByteArray, kind: Int): Boolean = MessageDigest.isEqual(packet, packet(kind))
        fun authorization(): String = Base64.getEncoder().encodeToString(tag(4))
        private fun tag(kind: Int): ByteArray = Mac.getInstance("HmacSHA256").run {
            init(key)
            doFinal(invitation + kind.toByte())
        }
    }

    companion object {
        private val random = SecureRandom()
        fun password(): String = Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32).also(random::nextBytes))
        fun candidate(host: String, port: Int): InetSocketAddress? {
            val bytes = host.split('.')
            if (bytes.size != 4 || port !in 1..65535) return null
            val ip = ByteArray(4) { index ->
                val part = bytes[index]
                (part.toIntOrNull()?.takeIf { it in 0..255 && it.toString() == part } ?: return null).toByte()
            }
            return InetSocketAddress(InetAddress.getByAddress(ip), port)
        }
        private fun ByteArray.uint16(offset: Int) = (this[offset].toInt() and 255) * 256 + (this[offset + 1].toInt() and 255)
    }
}

internal data class P2PPath(val endpoint: InetSocketAddress, val proof: String)
