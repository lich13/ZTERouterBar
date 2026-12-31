package com.zte.routerbar.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle

@Composable
fun ClientUpdateCard(viewModel: AppUpdateViewModel) {
    val state by viewModel.uiState.collectAsStateWithLifecycle()
    val awaitingPermission = state.phase == AppUpdatePhase.PERMISSION_REQUIRED

    Surface(
        shape = RoundedCornerShape(12.dp),
        color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.45f),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Column(modifier = Modifier.weight(1f)) {
                    Text(text = "客户端", style = MaterialTheme.typography.labelLarge)
                    Text(
                        text = "当前版本 ${state.currentVersion}",
                        style = MaterialTheme.typography.bodyMedium.tabularNums(),
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
                if (state.isInProgress || awaitingPermission) {
                    OutlinedButton(onClick = viewModel::cancel) {
                        Text(if (state.phase == AppUpdatePhase.DOWNLOADING) "取消下载" else "取消")
                    }
                } else {
                    OutlinedButton(onClick = viewModel::start) {
                        Text(if (state.phase == AppUpdatePhase.ERROR) "重试更新" else "检查更新")
                    }
                }
            }

            if (state.phase == AppUpdatePhase.DOWNLOADING) {
                val fraction = state.downloadedBytes.toFloat() / state.totalBytes
                LinearProgressIndicator(
                    progress = { fraction },
                    modifier = Modifier.fillMaxWidth()
                )
                Text(
                    text = "${Formatters.byteCount(state.downloadedBytes)} / " +
                        "${Formatters.byteCount(state.totalBytes)} (${(fraction * 100).toInt()}%)",
                    style = MaterialTheme.typography.labelSmall.tabularNums(),
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }

            if (state.message.isNotEmpty()) {
                Text(
                    text = state.message,
                    style = MaterialTheme.typography.bodySmall,
                    color = when (state.phase) {
                        AppUpdatePhase.ERROR -> MaterialTheme.colorScheme.error
                        AppUpdatePhase.UP_TO_DATE -> toneColor(MetricTone.EXCELLENT)
                        else -> MaterialTheme.colorScheme.onSurfaceVariant
                    }
                )
            }

            if (awaitingPermission) {
                Button(onClick = viewModel::start, modifier = Modifier.fillMaxWidth()) {
                    Text("授权后继续安装")
                }
            }
        }
    }
}
