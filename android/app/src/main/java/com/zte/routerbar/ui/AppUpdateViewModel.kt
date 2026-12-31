package com.zte.routerbar.ui

import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelProvider.AndroidViewModelFactory.Companion.APPLICATION_KEY
import androidx.lifecycle.createSavedStateHandle
import androidx.lifecycle.viewModelScope
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import com.zte.routerbar.BuildConfig
import com.zte.routerbar.core.AppUpdateException
import com.zte.routerbar.core.AppUpdateSource
import com.zte.routerbar.core.GitHubUpdateSource
import com.zte.routerbar.data.AndroidApkInstaller
import com.zte.routerbar.data.ApkInstaller
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

enum class AppUpdatePhase { IDLE, CHECKING, DOWNLOADING, UP_TO_DATE, PERMISSION_REQUIRED, INSTALLING, ERROR }

data class AppUpdateUiState(
    val currentVersion: String,
    val phase: AppUpdatePhase = AppUpdatePhase.IDLE,
    val message: String = "",
    val downloadedBytes: Long = 0L,
    val totalBytes: Long = 0L
) {
    val isInProgress: Boolean
        get() = phase == AppUpdatePhase.CHECKING || phase == AppUpdatePhase.DOWNLOADING
}

class AppUpdateViewModel(
    private val currentVersion: String,
    private val source: AppUpdateSource,
    private val installer: ApkInstaller,
    private val savedState: SavedStateHandle,
    private val externalScope: CoroutineScope? = null
) : ViewModel() {
    // Granting the install permission can make Android kill the process, so that wait lives in saved state.
    private val _uiState = MutableStateFlow(
        if (savedState.get<Boolean>(AWAITING_PERMISSION) == true) {
            AppUpdateUiState(currentVersion, AppUpdatePhase.PERMISSION_REQUIRED, PERMISSION_MESSAGE)
        } else {
            AppUpdateUiState(currentVersion)
        }
    )
    val uiState: StateFlow<AppUpdateUiState> = _uiState.asStateFlow()

    private val resumed = MutableStateFlow(false)
    private var job: Job? = null

    /** Also continues after the permission is granted: the verified APK is still cached, so nothing downloads twice. */
    fun start() {
        if (_uiState.value.isInProgress) return
        savedState[AWAITING_PERMISSION] = false
        publish(AppUpdatePhase.CHECKING, "正在检查新版本…")
        val previous = job
        job = (externalScope ?: viewModelScope).launch {
            previous?.cancelAndJoin()
            try {
                updateIfNewer()
            } catch (failure: AppUpdateException) {
                currentCoroutineContext().ensureActive()
                publish(AppUpdatePhase.ERROR, failure.message)
            }
        }
    }

    fun cancel() {
        job?.cancel()
        savedState[AWAITING_PERMISSION] = false
        publish(AppUpdatePhase.IDLE, "已取消更新")
    }

    fun setResumed(active: Boolean) {
        resumed.value = active
        if (!active) return
        when (_uiState.value.phase) {
            AppUpdatePhase.PERMISSION_REQUIRED -> if (installer.canInstall()) start()
            // A successful install replaces this process, so coming back means the installer was dismissed.
            AppUpdatePhase.INSTALLING -> publish(AppUpdatePhase.IDLE)
            else -> Unit
        }
    }

    private suspend fun updateIfNewer() {
        val release = source.findNewer(currentVersion)
        if (release == null) {
            publish(AppUpdatePhase.UP_TO_DATE, "当前版本 $currentVersion 已是最新")
            return
        }
        publish(AppUpdatePhase.DOWNLOADING, "正在下载 v${release.version}…", totalBytes = release.apkSize)
        val apk = source.download(release) { bytes -> _uiState.update { it.copy(downloadedBytes = bytes) } }
        // Android blocks activity launches from the background, so wait until the user is back.
        resumed.first { it }
        install(apk, release.version)
    }

    private fun install(apk: File, version: String) {
        try {
            if (installer.canInstall()) {
                publish(AppUpdatePhase.INSTALLING, "v$version 已校验，正在调起系统安装器…")
                installer.install(apk)
            } else {
                installer.openPermissionSettings()
                savedState[AWAITING_PERMISSION] = true
                publish(AppUpdatePhase.PERMISSION_REQUIRED, PERMISSION_MESSAGE)
            }
        } catch (_: Exception) {
            throw AppUpdateException("无法调起系统安装器")
        }
    }

    private fun publish(phase: AppUpdatePhase, message: String = "", totalBytes: Long = 0L) {
        _uiState.value = AppUpdateUiState(currentVersion, phase, message, totalBytes = totalBytes)
    }

    companion object {
        private const val AWAITING_PERMISSION = "awaitingInstallPermission"
        private const val PERMISSION_MESSAGE = "请开启「允许安装未知应用」权限，返回后将自动继续安装"

        val Factory: ViewModelProvider.Factory = viewModelFactory {
            initializer {
                val app = checkNotNull(this[APPLICATION_KEY])
                AppUpdateViewModel(
                    currentVersion = BuildConfig.VERSION_NAME,
                    source = GitHubUpdateSource(File(app.cacheDir, "updates")),
                    installer = AndroidApkInstaller(app),
                    savedState = createSavedStateHandle()
                )
            }
        }
    }
}
