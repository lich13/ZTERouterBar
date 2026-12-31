package com.zte.routerbar.core

import java.io.ByteArrayInputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.concurrent.CountDownLatch
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class GitHubUpdateSourceTest {
    @get:Rule
    val folder = TemporaryFolder()

    private val apkBytes = ByteArray(200_000) { (it % 251).toByte() }
    private val releaseUrl = "https://github.com/lich13/ZTERouterBar/releases/download/v1.4.0/ZTERouterBar_1.4.0_arm64-v8a.apk"
    private val cdnUrl = "https://release-assets.githubusercontent.com/apk"

    @Test
    fun trustsOnlyGitHubHttpsOrigins() {
        assertTrue(GitHubUpdateSource.isTrustedUpdateUrl(URL(releaseUrl)))
        assertTrue(GitHubUpdateSource.isTrustedUpdateUrl(URL(cdnUrl)))
        listOf(
            "http://github.com/a",
            "https://github.com:8443/a",
            "https://user@github.com/a",
            "https://github.com.example.invalid/a",
            "https://evilgithubusercontent.com/a"
        ).forEach { assertFalse(it, GitHubUpdateSource.isTrustedUpdateUrl(URL(it))) }
    }

    @Test
    fun selectsNewestPublishedReleaseByNumericVersion() {
        val json = releases(
            release("1.4.0"),
            release("1.10.0", prerelease = true),
            release("1.3.10"),
            release("1.5.0", draft = true)
        )
        val selected = GitHubUpdateSource.selectNewer(json, "1.3.9")
        assertEquals("1.4.0", selected?.version)
        assertEquals(releaseUrl, selected?.apkUrl)
        assertEquals("1.3.10", GitHubUpdateSource.selectNewer(releases(release("1.3.10")), "1.3.9")?.version)
        assertNull(GitHubUpdateSource.selectNewer(json, "1.4.0"))
    }

    @Test
    fun rejectsReleaseWithoutTrustedVerifiableApk() {
        fun rejection(change: JSONObject.() -> Unit): String {
            val item = release("1.4.0")
            item.getJSONArray("assets").getJSONObject(0).change()
            return failureOf { GitHubUpdateSource.selectNewer(releases(item), "1.3.9") }
        }
        assertTrue(rejection { put("name", "other.apk") }.contains("尚未提供"))
        assertTrue(rejection { put("browser_download_url", "https://example.invalid/a.apk") }.contains("不受信任"))
        assertTrue(rejection { put("size", 0) }.contains("大小"))
        assertTrue(rejection { put("digest", JSONObject.NULL) }.contains("SHA-256"))
    }

    @Test
    fun downloadFollowsTrustedRedirectVerifiesAndReusesCachedApk() = runBlocking {
        val opened = mutableListOf<String>()
        val source = source { url ->
            opened += url.toString()
            if (url.host == "github.com") FakeConnection(url, 302, location = cdnUrl) else FakeConnection(url, 200, apkBytes)
        }
        File(folder.root, "ZTERouterBar_1.3.9_arm64-v8a.apk").writeText("old")
        var reported = 0L

        val apk = source.download(appRelease()) { reported = it }
        assertArrayEquals(apkBytes, apk.readBytes())
        assertEquals(apkBytes.size.toLong(), reported)
        assertEquals(listOf(releaseUrl, cdnUrl), opened)
        assertEquals(listOf(apk.name), folder.root.list()?.toList())

        source.download(appRelease()) {}
        assertEquals(2, opened.size)

        apk.writeText("corrupted")
        assertArrayEquals(apkBytes, source.download(appRelease()) {}.readBytes())
        assertEquals(4, opened.size)
    }

    @Test
    fun rejectsBadDownloadsAndLeavesNoFileBehind() {
        fun rejection(connection: (URL) -> HttpURLConnection): String {
            val message = failureOf { runBlocking { source(connection).download(appRelease()) {} } }
            assertEquals(emptyList<String>(), folder.root.list()?.toList())
            return message
        }
        assertTrue(rejection { FakeConnection(it, 200, ByteArray(apkBytes.size)) }.contains("SHA-256"))
        assertTrue(rejection { FakeConnection(it, 200, apkBytes.copyOf(10)) }.contains("不完整"))
        assertTrue(rejection { FakeConnection(it, 200, apkBytes + 1) }.contains("大小"))
        assertTrue(rejection { FakeConnection(it, 404) }.contains("404"))
        assertTrue(rejection { FakeConnection(it, 302, location = "https://example.invalid/a.apk") }.contains("不受信任"))
        assertTrue(rejection { FakeConnection(it, 302, location = releaseUrl) }.contains("跳转次数"))
    }

    @Test
    fun checkReportsServiceFailures() {
        fun rejection(connection: (URL) -> HttpURLConnection): String =
            failureOf { runBlocking { source(connection).findNewer("1.3.9") } }
        assertTrue(rejection { FakeConnection(it, 403) }.contains("403"))
        assertTrue(rejection { FakeConnection(it, 200, "<html>".toByteArray()) }.contains("格式"))
        assertTrue(rejection { throw IOException("offline") }.contains("无法连接"))
    }

    @Test(timeout = 10_000)
    fun cancellingDownloadClosesTheBlockedConnection() = runBlocking {
        val stalled = StalledConnection(URL(cdnUrl))
        val download = async(Dispatchers.Default) { source { stalled }.download(appRelease()) {} }
        stalled.reading.await()
        download.cancel()
        try {
            download.await()
            fail("download should be cancelled")
        } catch (_: CancellationException) {
        }
        download.join()
        assertEquals(emptyList<String>(), folder.root.list()?.toList())
    }

    private fun source(connection: (URL) -> HttpURLConnection) = GitHubUpdateSource(folder.root, connection)

    private fun appRelease() =
        AppRelease("1.4.0", releaseUrl.substringAfterLast('/'), releaseUrl, apkBytes.size.toLong(), sha256(apkBytes))

    private fun failureOf(block: () -> Unit): String {
        try {
            block()
        } catch (failure: AppUpdateException) {
            return failure.message
        }
        throw AssertionError("expected AppUpdateException")
    }

    private fun sha256(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    private fun releases(vararg items: JSONObject): String = JSONArray(items.toList()).toString()

    private fun release(version: String, draft: Boolean = false, prerelease: Boolean = false): JSONObject {
        val apkName = "ZTERouterBar_${version}_arm64-v8a.apk"
        return JSONObject()
            .put("tag_name", "v$version")
            .put("draft", draft)
            .put("prerelease", prerelease)
            .put(
                "assets",
                JSONArray().put(
                    JSONObject()
                        .put("name", apkName)
                        .put("size", apkBytes.size)
                        .put("digest", "sha256:${sha256(apkBytes)}")
                        .put(
                            "browser_download_url",
                            "https://github.com/lich13/ZTERouterBar/releases/download/v$version/$apkName"
                        )
                )
            )
    }

    private open class FakeConnection(
        url: URL,
        private val status: Int,
        private val body: ByteArray = ByteArray(0),
        private val location: String? = null
    ) : HttpURLConnection(url) {
        override fun connect() = Unit
        override fun disconnect() = Unit
        override fun usingProxy() = false
        override fun getResponseCode() = status
        override fun getHeaderField(name: String?): String? = location.takeIf { name == "Location" }
        override fun getInputStream(): InputStream = ByteArrayInputStream(body)
    }

    private class StalledConnection(url: URL) : FakeConnection(url, 200) {
        val reading = CountDownLatch(1)
        private val closed = CountDownLatch(1)

        override fun disconnect() = closed.countDown()
        override fun getInputStream(): InputStream = object : InputStream() {
            override fun read(): Int {
                reading.countDown()
                closed.await()
                throw IOException("socket closed")
            }

            override fun read(target: ByteArray, offset: Int, length: Int): Int = read()
        }
    }
}
