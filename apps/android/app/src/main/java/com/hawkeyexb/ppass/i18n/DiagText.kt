package com.hawkeyexb.ppass.i18n

import android.content.Context
import org.json.JSONObject
import java.util.Locale

/**
 * Resolves diag msg_keys from bundled `assets/i18n/` (`en.json` + `zh.json`, drift-checked by [I18nDriftTest]).
 */
object DiagText {

    /**
     * Pure resolver — no Android dependencies, directly testable on the JVM.
     * Returns null when the key is unknown (caller falls back to its generic
     * copy, never crashes on a new server-side key).
     */
    fun resolveFromJson(dictJson: String, msgKey: String, vars: Map<String, String> = emptyMap()): String? {
        val dict = JSONObject(dictJson)
        val raw = dict.optString(msgKey)
        if (raw.isEmpty()) return null
        var s = raw
        for ((k, v) in vars) s = s.replace("{$k}", v)
        return s
    }

    /** Resolve against the bundled dictionary for the current locale. */
    fun resolve(context: Context, msgKey: String, vars: Map<String, String> = emptyMap()): String? {
        val lang = Locale.getDefault().language
        val name = if (lang.startsWith("zh")) "i18n/zh.json" else "i18n/en.json"
        val raw = context.assets.open(name).bufferedReader().use { it.readText() }
        return resolveFromJson(raw, msgKey, vars)
    }
}
