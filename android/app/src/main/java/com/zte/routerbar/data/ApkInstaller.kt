package com.zte.routerbar.data

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import androidx.core.content.FileProvider
import java.io.File

interface ApkInstaller {
    fun canInstall(): Boolean
    fun openPermissionSettings()
    fun install(apk: File)
}

class AndroidApkInstaller(context: Context) : ApkInstaller {
    private val appContext = context.applicationContext

    override fun canInstall(): Boolean = appContext.packageManager.canRequestPackageInstalls()

    override fun openPermissionSettings() {
        try {
            start(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${appContext.packageName}")))
        } catch (_: ActivityNotFoundException) {
            start(Intent(Settings.ACTION_SECURITY_SETTINGS))
        }
    }

    override fun install(apk: File) {
        val uri = FileProvider.getUriForFile(appContext, "${appContext.packageName}.fileprovider", apk)
        start(
            Intent(Intent.ACTION_VIEW)
                .setDataAndType(uri, "application/vnd.android.package-archive")
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        )
    }

    private fun start(intent: Intent) {
        appContext.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }
}
