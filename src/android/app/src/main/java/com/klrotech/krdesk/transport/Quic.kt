package com.klrotech.krdesk.transport

import com.klrotech.krdesk.device.Endpoint
import com.klrotech.krdesk.protocol.ALPN
import com.klrotech.krdesk.protocol.MAX_FRAME
import java.io.IOException
import java.net.DatagramSocket
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.security.interfaces.ECPublicKey
import java.time.Duration
import javax.net.ssl.X509TrustManager
import kotlinx.coroutines.runInterruptible
import tech.kwik.core.QuicClientConnection
import tech.kwik.core.QuicConnection

internal class FingerprintCheck(private val expected: String?) : X509TrustManager {
    @Volatile var seen: String? = null
        private set

    override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()

    override fun checkClientTrusted(chain: Array<out X509Certificate>, type: String) {
        throw CertificateException("Unexpected client certificate")
    }

    override fun checkServerTrusted(chain: Array<out X509Certificate>, type: String) {
        val publicKey = chain.firstOrNull()?.publicKey as? ECPublicKey ?: throw CertificateException("Expected an EC certificate")
        if (publicKey.params.curve.field.fieldSize != 256) throw CertificateException("Expected a P-256 certificate")
        val digest = MessageDigest.getInstance("SHA-256").digest(publicKey.encoded)
        val fingerprint = digest.joinToString("") { "%02X".format(it.toInt() and 255) }
        seen = fingerprint
        if (expected == null || expected != fingerprint) throw CertificateException("Untrusted device fingerprint")
    }
}

internal fun quic(endpoint: Endpoint, check: FingerprintCheck, socket: DatagramSocket? = null): QuicClientConnection =
    QuicClientConnection.newBuilder()
        .host(endpoint.host).port(endpoint.port)
        .version(QuicConnection.QuicVersion.V1)
        .applicationProtocol(ALPN)
        .enableDatagramExtension()
        .maxOpenPeerInitiatedUnidirectionalStreams(2)
        .defaultStreamReceiveBufferSize((MAX_FRAME + 21).toLong())
        .connectTimeout(Duration.ofSeconds(8))
        .maxIdleTimeout(Duration.ofSeconds(10))
        .noServerHostnameVerification()
        .customTrustManager(check)
        .apply { if (socket != null) socketFactory { socket } }
        .build()

internal suspend fun discover(endpoint: Endpoint): String = runInterruptible {
    val check = FingerprintCheck(null)
    val connection = quic(endpoint, check)
    try {
        connection.connect()
    } catch (failure: IOException) {
        return@runInterruptible check.seen ?: throw failure
    } finally {
        connection.close()
    }
    error("设备指纹探测未拒绝握手。")
}
