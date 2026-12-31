package com.zte.routerbar.ui

import androidx.lifecycle.SavedStateHandle
import com.zte.routerbar.core.AppRelease
import com.zte.routerbar.core.AppUpdateException
import com.zte.routerbar.core.AppUpdateSource
import com.zte.routerbar.data.ApkInstaller
import java.io.File
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class AppUpdateViewModelTest {
    private val apk = File("update.apk")
    private val release = AppRelease("1.4.0", apk.name, "https://example.invalid/update.apk", 100L, "")

    @Test
    fun downloadsThenWaitsForForegroundBeforeInstalling() = runTest {
        val source = FakeSource(release)
        val installer = FakeInstaller(permitted = true)
        val vm = viewModel(source, installer)
        vm.setResumed(true)

        vm.start()
        vm.start()
        runCurrent()
        assertEquals(AppUpdatePhase.DOWNLOADING, vm.uiState.value.phase)
        assertEquals(40L, vm.uiState.value.downloadedBytes)
        assertEquals(1, source.checks)

        vm.setResumed(false)
        source.finished.complete(apk)
        runCurrent()
        assertTrue(installer.installed.isEmpty())

        vm.setResumed(true)
        runCurrent()
        assertEquals(listOf(apk), installer.installed)
        assertEquals(AppUpdatePhase.INSTALLING, vm.uiState.value.phase)

        // Coming back with the old version still running means the installer was dismissed.
        vm.setResumed(false)
        vm.setResumed(true)
        assertEquals(AppUpdatePhase.IDLE, vm.uiState.value.phase)
    }

    @Test
    fun continuesAfterPermissionIsGrantedEvenInANewProcess() = runTest {
        val savedState = SavedStateHandle()
        val installer = FakeInstaller(permitted = false)
        val source = FakeSource(release).apply { finished.complete(apk) }
        val vm = viewModel(source, installer, savedState)
        vm.setResumed(true)
        vm.start()
        runCurrent()
        assertEquals(AppUpdatePhase.PERMISSION_REQUIRED, vm.uiState.value.phase)
        assertEquals(1, installer.settingsOpened)

        vm.setResumed(false)
        vm.setResumed(true)
        runCurrent()
        assertEquals(AppUpdatePhase.PERMISSION_REQUIRED, vm.uiState.value.phase)
        assertTrue(installer.installed.isEmpty())

        installer.permitted = true
        val restarted = viewModel(source, installer, savedState)
        assertEquals(AppUpdatePhase.PERMISSION_REQUIRED, restarted.uiState.value.phase)
        restarted.setResumed(true)
        runCurrent()
        assertEquals(listOf(apk), installer.installed)

        // The continuation is one-shot.
        restarted.setResumed(false)
        restarted.setResumed(true)
        runCurrent()
        assertEquals(1, installer.installed.size)
    }

    @Test
    fun cancelStopsTheRunAndFailuresAllowRetry() = runTest {
        val source = FakeSource(release)
        val installer = FakeInstaller(permitted = true)
        val vm = viewModel(source, installer)
        vm.setResumed(true)
        vm.start()
        runCurrent()
        vm.cancel()
        source.finished.complete(apk)
        runCurrent()
        assertEquals(AppUpdatePhase.IDLE, vm.uiState.value.phase)
        assertTrue(installer.installed.isEmpty())

        source.failure = AppUpdateException("无法连接 GitHub 版本服务")
        vm.start()
        runCurrent()
        assertEquals(AppUpdatePhase.ERROR, vm.uiState.value.phase)
        assertEquals("无法连接 GitHub 版本服务", vm.uiState.value.message)

        source.failure = null
        source.release = null
        vm.start()
        runCurrent()
        assertEquals(AppUpdatePhase.UP_TO_DATE, vm.uiState.value.phase)
    }

    private fun TestScope.viewModel(
        source: AppUpdateSource,
        installer: ApkInstaller,
        savedState: SavedStateHandle = SavedStateHandle()
    ) = AppUpdateViewModel("1.3.9", source, installer, savedState, externalScope = backgroundScope)

    private class FakeSource(var release: AppRelease?) : AppUpdateSource {
        val finished = CompletableDeferred<File>()
        var failure: AppUpdateException? = null
        var checks = 0

        override suspend fun findNewer(currentVersion: String): AppRelease? {
            checks += 1
            failure?.let { throw it }
            return release
        }

        override suspend fun download(release: AppRelease, onProgress: (Long) -> Unit): File {
            onProgress(40L)
            return finished.await()
        }
    }

    private class FakeInstaller(var permitted: Boolean) : ApkInstaller {
        val installed = mutableListOf<File>()
        var settingsOpened = 0

        override fun canInstall() = permitted
        override fun openPermissionSettings() {
            settingsOpened += 1
        }

        override fun install(apk: File) {
            installed += apk
        }
    }
}
