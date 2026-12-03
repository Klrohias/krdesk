package com.klrotech.krdesk.cloud

import com.klrotech.krdesk.device.Endpoint
import com.klrotech.krdesk.device.RemoteTarget
import com.klrotech.krdesk.protocol.protobuf.Authentication
import com.klrotech.krdesk.transport.P2PUdp
import com.klrotech.krdesk.transport.SessionConnector
import com.klrotech.krdesk.transport.openQuicSession
import java.io.IOException
import java.net.URI
import java.util.Base64
import java.util.HexFormat
import java.util.UUID
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

internal data class CloudConnection(val endpoint: URI, val token: String, val installation: UUID) {
    private val loopback: Boolean
        get() = endpoint.host == "localhost" || endpoint.host == "[::1]" ||
            P2PUdp.candidate(endpoint.host, 1)?.address?.isLoopbackAddress == true

    val available: Boolean get() = endpoint.scheme == "https" || loopback

    fun connector(target: RemoteTarget.AccountDevice): SessionConnector =
        connector("target_id", target.id.toString(), requiresCode = false)

    fun connector(target: RemoteTarget.DeviceId): SessionConnector =
        connector("target_public_id", target.number, requiresCode = true)

    private fun connector(targetField: String, target: String, requiresCode: Boolean): SessionConnector = SessionConnector {
        val api = CloudApi(endpoint)
        val udp = P2PUdp(loopback)
        var invitation: UUID? = null
        var handedOff = false
        try {
            api.request("p2p/device", "PUT", token, JSONObject().put("installation_id", installation.toString()))
            val config = JSONObject(api.request("p2p/config", token = token)).getJSONArray("stun_urls")
            val local = udp.gather(List(config.length()) { config.getString(it) })
            val secret = P2PUdp.password()
            val candidates = JSONArray(local.map { JSONObject().put("host", it.address.hostAddress).put("port", it.port) })
            val offer = JSONObject().put("password", secret).put("candidates", candidates)
            val body = JSONObject().put(targetField, target).put("offer", offer)
            val invitationInfo = JSONObject(api.request("p2p/connections", "POST", token, body))
            invitation = UUID.fromString(invitationInfo.getString("id"))
            if (invitationInfo.optBoolean("requires_code") != requiresCode) {
                throw IOException("云平台返回了不匹配的验证方式。")
            }
            val answer = awaitAnswer(api, invitation)
            val digest = Base64.getUrlDecoder().decode(answer.getString("pin"))
            if (digest.size != 32) throw IOException("云平台返回的远程设备身份无效。")
            val pin = HexFormat.of().withUpperCase().formatHex(digest)
            val remote = answer.getJSONArray("candidates")
            val paths = (0 until minOf(remote.length(), 16)).mapNotNull { index ->
                val candidate = remote.getJSONObject(index)
                P2PUdp.candidate(candidate.getString("host"), candidate.getInt("port"))
            }
            val path = udp.nominate(invitation, secret, answer.getString("password"), paths)
            val targetEndpoint = Endpoint.parse(path.endpoint.address.hostAddress.orEmpty(), path.endpoint.port.toString())
                ?: throw IOException("远程端返回的 UDP 地址无效。")
            val auth = Authentication.newBuilder().setCloudSession(invitation.toString()).setCloudProof(path.proof).build()
            val link = openQuicSession(targetEndpoint, pin, udp.socket, auth)
            handedOff = true
            link
        } finally {
            if (!handedOff) {
                udp.close()
                invitation?.let { id ->
                    withContext(NonCancellable) { runCatching { api.request("p2p/connections/$id", "DELETE", token) } }
                }
            }
        }
    }

    private suspend fun awaitAnswer(api: CloudApi, id: UUID): JSONObject {
        val deadline = System.nanoTime() + 29_000_000_000L
        while (System.nanoTime() < deadline) {
            val invitation = JSONObject(api.request("p2p/connections/$id", token = token))
            when (invitation.getString("state")) {
                "accepted" -> return invitation.getJSONObject("answer")
                "pending" -> delay(2_000)
                else -> throw IOException("远程设备当前无法接入。")
            }
        }
        throw IOException("等待远程设备应答超时。")
    }
}
