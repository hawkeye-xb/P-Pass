package com.hawkeyexb.ppass.i18n

import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.ui.SettingsLayout
import java.util.Locale
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class AppLanguageTest {

    @Test
    fun parse_tag_handles_system_zh_en_and_unknown_fallback() {
        assertEquals(AppLanguage.SYSTEM, AppLanguage.parseTag(null))
        assertEquals(AppLanguage.SYSTEM, AppLanguage.parseTag(""))
        assertEquals(AppLanguage.SYSTEM, AppLanguage.parseTag("   "))
        assertEquals(AppLanguage.SYSTEM, AppLanguage.parseTag("system"))
        assertEquals(AppLanguage.SYSTEM, AppLanguage.parseTag("fr-FR"))
        assertEquals(AppLanguage.SYSTEM, AppLanguage.parseTag("garbage"))

        assertEquals(AppLanguage.ZH, AppLanguage.parseTag("zh"))
        assertEquals(AppLanguage.ZH, AppLanguage.parseTag("zh-CN"))
        assertEquals(AppLanguage.ZH, AppLanguage.parseTag("zh_Hans_CN"))

        assertEquals(AppLanguage.EN, AppLanguage.parseTag("en"))
        assertEquals(AppLanguage.EN, AppLanguage.parseTag("en-US"))
        assertEquals(AppLanguage.EN, AppLanguage.parseTag("en_GB"))
    }

    @Test
    fun storage_value_and_resolve_locale_follow_preference() {
        assertNull(AppLanguage.SYSTEM.storageValue())
        assertEquals("zh", AppLanguage.ZH.storageValue())
        assertEquals("en", AppLanguage.EN.storageValue())

        val sysJa = Locale.JAPAN
        assertEquals(sysJa, AppLanguage.SYSTEM.resolveLocale(sysJa))
        assertEquals("zh", AppLanguage.ZH.resolveLocale(sysJa).language)
        assertEquals("en", AppLanguage.EN.resolveLocale(sysJa).language)

        assertEquals(R.string.language_system, AppLanguage.SYSTEM.labelRes)
        assertEquals(R.string.language_zh, AppLanguage.ZH.labelRes)
        assertEquals(R.string.language_en, AppLanguage.EN.labelRes)
    }

    @Test
    fun preference_roundtrip_clears_on_system_and_persists_explicit_choice() {
        var stored: String? = null
        val store = AppLanguageStore(
            readRaw = { stored },
            writeRaw = { stored = it },
            clearRaw = { stored = null },
        )

        assertEquals(AppLanguage.SYSTEM, store.load())

        store.save(AppLanguage.EN)
        assertEquals("en", stored)
        assertEquals(AppLanguage.EN, store.load())

        store.save(AppLanguage.ZH)
        assertEquals("zh", stored)
        assertEquals(AppLanguage.ZH, store.load())

        store.save(AppLanguage.SYSTEM)
        assertNull(stored)
        assertEquals(AppLanguage.SYSTEM, store.load())

        stored = "unexpected-value"
        assertEquals(AppLanguage.SYSTEM, store.load())
    }

    @Test
    fun settings_layout_places_language_between_cache_and_version() {
        val withCache = SettingsLayout.moreRowIds(hasCache = true, hasUpdate = true)
        assertEquals(
            listOf(
                SettingsLayout.SettingsRowId.STORAGE_COMPUTER,
                SettingsLayout.SettingsRowId.PREVIEW_CACHE,
                SettingsLayout.SettingsRowId.LANGUAGE,
                SettingsLayout.SettingsRowId.VERSION,
                SettingsLayout.SettingsRowId.ABOUT,
                SettingsLayout.SettingsRowId.CHECK_UPDATE,
            ),
            withCache,
        )

        val withoutCache = SettingsLayout.moreRowIds(hasCache = false, hasUpdate = false)
        assertEquals(
            listOf(
                SettingsLayout.SettingsRowId.STORAGE_COMPUTER,
                SettingsLayout.SettingsRowId.LANGUAGE,
                SettingsLayout.SettingsRowId.VERSION,
                SettingsLayout.SettingsRowId.ABOUT,
            ),
            withoutCache,
        )
    }

    @Test
    fun language_entries_order_matches_system_zh_en() {
        assertEquals(
            listOf(AppLanguage.SYSTEM, AppLanguage.ZH, AppLanguage.EN),
            AppLanguage.entries,
        )
    }
}
