package com.example.videovault

import android.app.Activity
import android.content.Intent
import android.os.Bundle

/// Принимает videovault://receive и передаёт в MainActivity, не создавая вторую копию приложения.
class LinkActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val main = packageManager.getLaunchIntentForPackage(packageName)
        if (main != null) {
            main.data = intent?.data
            main.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            startActivity(main)
        }
        finish()
    }
}
