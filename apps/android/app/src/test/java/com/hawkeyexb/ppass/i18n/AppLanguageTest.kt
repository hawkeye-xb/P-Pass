package com.hawkeyexb.ppass.i18n

import android.content.Context
import android.content.res.Configuration
import android.content.res.Resources
import android.os.LocaleList
import android.text.format.DateFormat
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.activeLocaleOf
import com.hawkeyexb.ppass.scopeSinceDate
import com.hawkeyexb.ppass.ui.SettingsLayout
import io.mockk.every
import io.mockk.mockk
import io.mockk.mockkStatic
import io.mockk.unmockkStatic
import java.io.DataInputStream
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId
import java.util.Locale
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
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

    @Test
    fun scope_since_date_formats_with_explicit_locale_even_when_default_locale_differs() {
        val prevDefault = Locale.getDefault()
        val prevDisplay = Locale.getDefault(Locale.Category.DISPLAY)
        val prevFormat = Locale.getDefault(Locale.Category.FORMAT)
        mockkStatic(DateFormat::class)
        try {
            Locale.setDefault(Locale.SIMPLIFIED_CHINESE)
            every { DateFormat.getBestDateTimePattern(any(), "MMMd") } answers {
                val loc = firstArg<Locale>()
                if (loc.language == "zh") "M月d日" else "MMM d"
            }

            val dateSec = LocalDate.of(2026, 10, 29)
                .atTime(LocalTime.NOON)
                .atZone(ZoneId.systemDefault())
                .toEpochSecond()
            val hanRegex = Regex("[\\u4e00-\\u9fff]")

            val enFormatted = scopeSinceDate(sinceSec = dateSec, nowMs = dateSec * 1000L, locale = Locale.ENGLISH)
            assertEquals("Oct 29", enFormatted)
            assertFalse("英文日期不应含汉字：$enFormatted", hanRegex.containsMatchIn(enFormatted))

            val zhFormatted = scopeSinceDate(sinceSec = dateSec, nowMs = dateSec * 1000L, locale = Locale.SIMPLIFIED_CHINESE)
            assertEquals("10月29日", zhFormatted)

            assertEquals("Oct 29", scopeSinceDate(sinceSec = null, nowMs = dateSec * 1000L, locale = Locale.ENGLISH))
            assertEquals("10月29日", scopeSinceDate(sinceSec = null, nowMs = dateSec * 1000L, locale = Locale.SIMPLIFIED_CHINESE))

            val localeListEn = mockk<LocaleList> {
                every { isEmpty } returns false
                every { get(0) } returns Locale.ENGLISH
            }
            val configEn = mockk<Configuration>()
            every { configEn.locales } returns localeListEn
            val resEn = mockk<Resources> {
                every { configuration } returns configEn
            }
            val ctxEn = mockk<Context> {
                every { resources } returns resEn
            }
            assertEquals(Locale.ENGLISH, activeLocaleOf(ctxEn))

            val localeListEmpty = mockk<LocaleList> {
                every { isEmpty } returns true
            }
            val configEmpty = mockk<Configuration>()
            every { configEmpty.locales } returns localeListEmpty
            val resEmpty = mockk<Resources> {
                every { configuration } returns configEmpty
            }
            val ctxEmpty = mockk<Context> {
                every { resources } returns resEmpty
            }
            assertEquals(Locale.SIMPLIFIED_CHINESE, activeLocaleOf(ctxEmpty))
        } finally {
            unmockkStatic(DateFormat::class)
            Locale.setDefault(prevDefault)
            Locale.setDefault(Locale.Category.DISPLAY, prevDisplay)
            Locale.setDefault(Locale.Category.FORMAT, prevFormat)
        }
    }

    @Test
    fun source_card_compiled_bytecode_has_no_hardcoded_cjk_default() {
        val cls = Class.forName("com.hawkeyexb.ppass.ui.components.SourceCardsKt")
        assertTrue(cls.declaredMethods.any { it.name == "SourceCard" })

        val classBytes = cls.classLoader
            ?.getResourceAsStream("com/hawkeyexb/ppass/ui/components/SourceCardsKt.class")
            ?.use { it.readBytes() }
            ?: error("SourceCardsKt.class not found on test classpath")

        val utf8Pool = readJvmConstantPoolUtf8Strings(classBytes)
        assertTrue(utf8Pool.isNotEmpty())
        assertTrue(utf8Pool.contains("SourceCard"))

        val hanRegex = Regex("[\\u4e00-\\u9fff]")
        val cjkLiterals = utf8Pool.filter { hanRegex.containsMatchIn(it) }
        assertTrue("SourceCardsKt 不得含硬编码中文默认参数，实际：$cjkLiterals", cjkLiterals.isEmpty())
    }

    private fun readJvmConstantPoolUtf8Strings(bytecode: ByteArray): List<String> {
        val dis = DataInputStream(bytecode.inputStream())
        assertEquals(0xCAFEBABE.toInt(), dis.readInt())
        dis.readUnsignedShort() // minor_version
        dis.readUnsignedShort() // major_version
        val cpCount = dis.readUnsignedShort()
        val utf8 = mutableListOf<String>()
        var idx = 1
        while (idx < cpCount) {
            when (val tag = dis.readUnsignedByte()) {
                1 -> utf8 += dis.readUTF()
                3, 4, 9, 10, 11, 12, 17, 18 -> dis.skipBytes(4)
                5, 6 -> {
                    dis.skipBytes(8)
                    idx++
                }
                7, 8, 16, 19, 20 -> dis.skipBytes(2)
                15 -> dis.skipBytes(3)
                else -> error("Unknown JVM constant pool tag: $tag")
            }
            idx++
        }
        return utf8
    }
}
