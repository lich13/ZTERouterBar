package com.zte.routerbar.core

import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.net.URL
import java.security.MessageDigest
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONException

class AppUpdateException(override val message: String) : Exception(message)

data class AppRelease(
    val version: String,
    val apkName: String,
    val apkUrl: String,
    val apkSize: Long,
    val sha256: String
)

interface AppUpdateSource {
    /** Returns the newest published release above [currentVersion], or null when already up to date. */
    suspend fun findNewer(currentVersion: String): AppRelease?

    /** Returns a local APK whose size and SHA-256 match [release]. */
    suspend fun download(release: AppRelease, onProgress: (Long) -> Unit): File
}

/** Uses the default network, not the router's Wi-Fi: that Wi-Fi may have no internet at all. */
class GitHubUpdateSource(
    private val updatesDir: File,
    private val openConnection: (URL) -> HttpURLConnection = { it.openConnection() as HttpURLConnection }
) : AppUpdateSource {

    override suspend fun findNewer(currentVersion: String): AppRelease? = withContext(Dispatchers.IO) {
        try {
            val body = get(URL(RELEASES_API), { "版本服务暂不可用 [$it]" }) { connection ->
                connection.inputStream.use { it.readBytes() }.decodeToString()
            }
            selectNewer(body, currentVersion)
        } catch (_: SocketTimeoutException) {
            throw AppUpdateException("检查更新超时，请检查网络连接")
        } catch (_: IOException) {
            throw AppUpdateException("无法连接 GitHub 版本服务")
        } catch (_: JSONException) {
            throw AppUpdateException("版本信息格式无效")
        }
    }

    override suspend fun download(release: AppRelease, onProgress: (Long) -> Unit): File =
        withContext(Dispatchers.IO) {
            val apk = File(updatesDir, release.apkName)
            updatesDir.mkdirs()
            updatesDir.listFiles().orEmpty().filter { it != apk }.forEach { it.delete() }
            val part = File(updatesDir, "${release.apkName}.part")
            try {
                if (apk.length() == release.apkSize && sha256Of(apk) == release.sha256) return@withContext apk
                val digest = get(URL(release.apkUrl), { "下载安装包失败 [$it]" }) { connection ->
                    saveTo(part, connection, release.apkSize, onProgress)
                }
                if (part.length() != release.apkSize) throw AppUpdateException("安装包下载不完整，请重试")
                if (digest != release.sha256) throw AppUpdateException("安装包 SHA-256 校验未通过，已拒绝安装")
                if (!part.renameTo(apk)) throw AppUpdateException("保存安装包失败")
                apk
            } catch (_: SocketTimeoutException) {
                throw AppUpdateException("下载超时，请重试")
            } catch (_: IOException) {
                throw AppUpdateException("下载中断，请检查网络与存储空间后重试")
            } finally {
                part.delete()
            }
        }

    private suspend fun saveTo(
        target: File,
        connection: HttpURLConnection,
        expectedSize: Long,
        onProgress: (Long) -> Unit
    ): String = coroutineScope {
        val digest = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(BUFFER_BYTES)
        var received = 0L
        connection.inputStream.use { input ->
            target.outputStream().use { output ->
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    ensureActive()
                    received += count
                    if (received > expectedSize) throw AppUpdateException("安装包大小与发布记录不一致")
                    output.write(buffer, 0, count)
                    digest.update(buffer, 0, count)
                    onProgress(received)
                }
            }
        }
        digest.hex()
    }

    /** Redirects are followed by hand so that every hop is checked against [isTrustedUpdateUrl]. */
    private suspend fun <T> get(
        url: URL,
        httpFailure: (Int) -> String,
        redirectsLeft: Int = MAX_REDIRECTS,
        read: suspend (HttpURLConnection) -> T
    ): T {
        if (!isTrustedUpdateUrl(url)) throw AppUpdateException("更新地址不受信任")
        return coroutineScope {
            val connection = openConnection(url)
            // Blocking socket calls ignore coroutine cancellation; closing the connection aborts them.
            val closer = launch(start = CoroutineStart.UNDISPATCHED) {
                try {
                    awaitCancellation()
                } finally {
                    connection.disconnect()
                }
            }
            try {
                connection.connectTimeout = TIMEOUT_MS
                connection.readTimeout = TIMEOUT_MS
                connection.useCaches = false
                connection.instanceFollowRedirects = false
                connection.setRequestProperty("User-Agent", "ZTERouterBar")
                val status = connection.responseCode
                val location = connection.getHeaderField("Location")
                when {
                    status in 200..299 -> read(connection)
                    status in 300..399 && location != null -> {
                        if (redirectsLeft == 0) throw AppUpdateException("更新跳转次数过多")
                        get(URL(url, location), httpFailure, redirectsLeft - 1, read)
                    }
                    else -> throw AppUpdateException(httpFailure(status))
                }
            } catch (error: IOException) {
                ensureActive()
                throw error
            } finally {
                closer.cancel()
            }
        }
    }

    companion object {
        private const val REPOSITORY = "lich13/ZTERouterBar"
        private const val RELEASES_API = "https://api.github.com/repos/$REPOSITORY/releases?per_page=20"
        private const val DOWNLOAD_PREFIX = "https://github.com/$REPOSITORY/releases/download"
        private const val MAX_APK_BYTES = 128L * 1024 * 1024
        private const val MAX_REDIRECTS = 5
        private const val TIMEOUT_MS = 15_000
        private const val BUFFER_BYTES = 64 * 1024
        private val VERSION = Regex("""v?(\d{1,6})\.(\d{1,6})\.(\d{1,6})""")
        private val SHA256_DIGEST = Regex("""sha256:([0-9a-f]{64})""")

        fun isTrustedUpdateUrl(url: URL): Boolean {
            if (url.protocol != "https" || url.port != -1 || url.userInfo != null) return false
            val host = url.host.lowercase()
            return host == "github.com" || host == "api.github.com" || host.endsWith(".githubusercontent.com")
        }

        fun selectNewer(releasesJson: String, currentVersion: String): AppRelease? {
            val current = versionOf(currentVersion.substringBefore("-"))
                ?: throw AppUpdateException("当前版本号无效")
            val releases = JSONArray(releasesJson)
            val (version, release) = (0 until releases.length())
                .map { releases.getJSONObject(it) }
                .filterNot { it.optBoolean("draft") || it.optBoolean("prerelease") }
                .mapNotNull { item -> versionOf(item.getString("tag_name"))?.let { it to item } }
                .filter { (version, _) -> VERSION_ORDER.compare(version, current) > 0 }
                .maxWithOrNull(compareBy(VERSION_ORDER) { it.first })
                ?: return null

            val name = version.joinToString(".")
            val apkName = "ZTERouterBar_${name}_arm64-v8a.apk"
            val assets = release.getJSONArray("assets")
            val asset = (0 until assets.length())
                .map { assets.getJSONObject(it) }
                .firstOrNull { it.optString("name") == apkName }
                ?: throw AppUpdateException("新版本 v$name 尚未提供 Android 安装包")
            val url = asset.getString("browser_download_url")
            if (url != "$DOWNLOAD_PREFIX/${release.getString("tag_name")}/$apkName") {
                throw AppUpdateException("安装包下载地址不受信任")
            }
            val size = asset.getLong("size")
            if (size !in 1..MAX_APK_BYTES) throw AppUpdateException("安装包大小超出安全范围")
            val sha256 = SHA256_DIGEST.matchEntire(asset.optString("digest"))?.groupValues?.get(1)
                ?: throw AppUpdateException("发布包缺少 SHA-256 校验值，已拒绝下载")
            return AppRelease(version = name, apkName = apkName, apkUrl = url, apkSize = size, sha256 = sha256)
        }

        private val VERSION_ORDER = compareBy<List<Int>>({ it[0] }, { it[1] }, { it[2] })

        private fun versionOf(raw: String): List<Int>? =
            VERSION.matchEntire(raw)?.groupValues?.drop(1)?.map { it.toInt() }

        private fun sha256Of(file: File): String {
            val digest = MessageDigest.getInstance("SHA-256")
            file.inputStream().use { input ->
                val buffer = ByteArray(BUFFER_BYTES)
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    digest.update(buffer, 0, count)
                }
            }
            return digest.hex()
        }

        private fun MessageDigest.hex(): String = digest().joinToString("") { "%02x".format(it) }
    }
}
