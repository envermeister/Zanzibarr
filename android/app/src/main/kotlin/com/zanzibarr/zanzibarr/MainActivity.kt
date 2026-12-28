package com.zanzibarr.zanzibarr

import android.content.Intent
import android.content.pm.ResolveInfo
import android.net.Uri
import android.os.Build
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterShellArgs
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    @Suppress("DEPRECATION")
    override fun getFlutterShellArgs(): FlutterShellArgs =
        super.getFlutterShellArgs().apply {
            // Shield's Impeller/Vulkan + ImageReader path can composite black
            // video while audio continues (media-kit#1200). Keep the fallback
            // scoped to NVIDIA Shield; mpv's own Vulkan/DV pipeline is unchanged.
            if (Build.MANUFACTURER.equals("NVIDIA", ignoreCase = true) &&
                Build.MODEL.contains("SHIELD", ignoreCase = true)
            ) {
                remove(FlutterShellArgs.ARG_ENABLE_IMPELLER)
                add(FlutterShellArgs.ARG_DISABLE_IMPELLER)
            }
        }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // OTA güncelleme: indirilen APK'nın sistem yükleyicisiyle kurulması.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "zanzibarr/updater")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "installApk" -> {
                        val path = call.argument<String>("path")
                        if (path == null) {
                            result.error("bad_args", "path eksik", null)
                            return@setMethodCallHandler
                        }
                        try {
                            val file = File(path)
                            val uri = FileProvider.getUriForFile(
                                this,
                                "$packageName.fileprovider",
                                file,
                            )
                            val intent = Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(uri, "application/vnd.android.package-archive")
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            }
                            startActivity(intent)
                            result.success(null)
                        } catch (e: Exception) {
                            result.error("install_failed", e.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "zanzibarr/external_player")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "listExternalPlayers" -> {
                        val apps = queryExternalPlayers().map { player ->
                            mapOf(
                                "label" to player.loadLabel(packageManager).toString(),
                                "packageName" to player.activityInfo.packageName,
                            )
                        }
                        result.success(apps)
                    }
                    "openExternalPlayer" -> {
                        val rawUrl = call.argument<String>("url")
                        val uri = rawUrl?.let { Uri.parse(it) }
                        if (uri == null || uri.scheme != "http" || uri.host != "127.0.0.1") {
                            result.error("bad_args", "Only loopback video streams are allowed", null)
                            return@setMethodCallHandler
                        }
                        val targetPackage = call.argument<String>("packageName").orEmpty()
                        try {
                            val intent = Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(uri, "video/*")
                            }
                            if (targetPackage.isNotEmpty()) {
                                val stillAvailable = queryExternalPlayers().any {
                                    it.activityInfo.packageName == targetPackage
                                }
                                if (!stillAvailable) {
                                    result.error(
                                        "player_unavailable",
                                        "The selected external player is no longer available",
                                        null,
                                    )
                                    return@setMethodCallHandler
                                }
                                // A saved preference targets only this verified package;
                                // arbitrary components are never accepted.
                                intent.setPackage(targetPackage)
                                startActivity(intent)
                            } else {
                                startActivity(Intent.createChooser(intent, "Open video with"))
                            }
                            result.success(true)
                        } catch (_: Exception) {
                            result.error("open_failed", "No external video player is available", null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun queryExternalPlayers(): List<ResolveInfo> {
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(Uri.parse("http://127.0.0.1"), "video/*")
        }
        return packageManager.queryIntentActivities(intent, 0)
            .distinctBy { it.activityInfo.packageName }
            .sortedBy { it.loadLabel(packageManager).toString().lowercase() }
    }
}
