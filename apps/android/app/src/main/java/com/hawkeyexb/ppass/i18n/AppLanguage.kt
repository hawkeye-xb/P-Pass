package com.hawkeyexb.ppass.i18n

import android.app.Activity
import android.app.Application
import android.app.LocaleManager
import android.content.Context
import android.content.res.Configuration
import android.content.res.Resources
import android.os.Build
import android.os.LocaleList
import com.hawkeyexb.ppass.R
import java.util.Locale

enum class AppLanguage(val tag: String, val labelRes: Int) {
    SYSTEM("system", R.string.language_system),
    ZH("zh", R.string.language_zh),
    EN("en", R.string.language_en);

    fun storageValue(): String? = when (this) {
        SYSTEM -> null
        ZH -> "zh"
        EN -> "en"
    }

    fun resolveLocale(systemLocale: Locale): Locale = when (this) {
        SYSTEM -> systemLocale
        ZH -> Locale.SIMPLIFIED_CHINESE
        EN -> Locale.ENGLISH
    }

    companion object {
        fun parseTag(raw: String?): AppLanguage {
            val norm = raw?.trim()?.lowercase().orEmpty()
            return when {
                norm.isEmpty() || norm == "system" -> SYSTEM
                norm == "zh" || norm.startsWith("zh-") || norm.startsWith("zh_") -> ZH
                norm == "en" || norm.startsWith("en-") || norm.startsWith("en_") -> EN
                else -> SYSTEM
            }
        }
    }
}

internal class AppLanguageStore(
    private val readRaw: () -> String?,
    private val writeRaw: (String) -> Unit,
    private val clearRaw: () -> Unit,
) {
    fun load(): AppLanguage = AppLanguage.parseTag(readRaw())

    fun save(language: AppLanguage) {
        val value = language.storageValue()
        if (value == null) clearRaw() else writeRaw(value)
    }
}

object AppLanguagePrefs {
    private const val PREFS_NAME = "ppass_language"
    private const val KEY_LANGUAGE = "app_language"

    private fun legacyStore(context: Context): AppLanguageStore {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return AppLanguageStore(
            readRaw = { prefs.getString(KEY_LANGUAGE, null) },
            writeRaw = { value -> prefs.edit().putString(KEY_LANGUAGE, value).apply() },
            clearRaw = { prefs.edit().remove(KEY_LANGUAGE).apply() },
        )
    }

    fun current(context: Context): AppLanguage {
        if (Build.VERSION.SDK_INT >= 33) {
            val lm = context.getSystemService(LocaleManager::class.java)
            val locales = lm?.applicationLocales
            if (locales == null || locales.isEmpty) return AppLanguage.SYSTEM
            return AppLanguage.parseTag(locales[0]?.toLanguageTag())
        }
        return legacyStore(context).load()
    }

    fun setLanguage(context: Context, language: AppLanguage, activity: Activity? = context as? Activity) {
        if (Build.VERSION.SDK_INT >= 33) {
            val lm = context.getSystemService(LocaleManager::class.java)
            if (lm != null) {
                lm.applicationLocales = if (language == AppLanguage.SYSTEM) {
                    LocaleList.getEmptyLocaleList()
                } else {
                    LocaleList.forLanguageTags(language.tag)
                }
            }
            return
        }
        legacyStore(context).save(language)
        val target = language.resolveLocale(systemLocale(context))
        Locale.setDefault(target)
        applyConfiguration(context.applicationContext.resources, target)
        activity?.recreate()
    }

    fun wrapBaseContext(newBase: Context): Context {
        if (Build.VERSION.SDK_INT >= 33) return newBase
        val pref = legacyStore(newBase).load()
        val target = pref.resolveLocale(systemLocale(newBase))
        Locale.setDefault(target)
        val config = Configuration(newBase.resources.configuration)
        config.setLocale(target)
        config.setLocales(LocaleList(target))
        return newBase.createConfigurationContext(config)
    }

    fun applyOnCreate(activity: Activity) {
        if (Build.VERSION.SDK_INT >= 33) return
        val pref = legacyStore(activity).load()
        val target = pref.resolveLocale(systemLocale(activity))
        Locale.setDefault(target)
        applyConfiguration(activity.resources, target)
    }

    fun applyOnApplicationCreate(application: Application) {
        if (Build.VERSION.SDK_INT >= 33) return
        val pref = legacyStore(application).load()
        val target = pref.resolveLocale(systemLocale(application))
        Locale.setDefault(target)
        applyConfiguration(application.resources, target)
    }

    private fun systemLocale(context: Context): Locale {
        val systemLocales = Resources.getSystem().configuration.locales
        if (!systemLocales.isEmpty) return systemLocales[0]
        val contextLocales = context.resources.configuration.locales
        if (!contextLocales.isEmpty) return contextLocales[0]
        return Locale.getDefault()
    }

    @Suppress("DEPRECATION")
    private fun applyConfiguration(resources: Resources, target: Locale) {
        val config = Configuration(resources.configuration)
        config.setLocale(target)
        config.setLocales(LocaleList(target))
        resources.updateConfiguration(config, resources.displayMetrics)
    }
}
