import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.example.videovault"
    compileSdk = 37
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        isCoreLibraryDesugaringEnabled = true
    }

    // ── Подпись релиза ──────────────────────────────────────────────────────
    // Ключ подписи НЕ должен лежать в репозитории: он публичный, а Android принимает
    // любой APK с тем же ключом как обновление VideoVault (со всеми его данными).
    // Ключ берётся из android/key.properties (локально, в .gitignore) или из переменных
    // окружения (секреты GitHub Actions). Подробности и порядок смены ключа — SECURITY.md.
    //   key.properties: storeFile, storePassword, keyAlias, keyPassword
    //   окружение:      VV_KEYSTORE_FILE, VV_KEYSTORE_PASSWORD, VV_KEY_ALIAS, VV_KEY_PASSWORD
    val keyProps = Properties()
    val keyPropsFile = rootProject.file("key.properties")
    if (keyPropsFile.exists()) {
        keyPropsFile.inputStream().use { keyProps.load(it) }
    }
    fun signingValue(prop: String, env: String): String? =
        keyProps.getProperty(prop) ?: System.getenv(env)

    val releaseStorePath = signingValue("storeFile", "VV_KEYSTORE_FILE")
    // ПЕРЕХОДНЫЙ старый ключ из репозитория — только пока не выполнена смена ключа
    // (SECURITY.md), чтобы сборки продолжали обновляться поверх установленных.
    // После смены: удалить этот файл из репозитория и блок "legacyPublic" ниже.
    val legacyStore = file("../keystore/videovault.keystore")

    signingConfigs {
        if (releaseStorePath != null) {
            create("release") {
                storeFile = file(releaseStorePath)
                storePassword = signingValue("storePassword", "VV_KEYSTORE_PASSWORD")
                    ?: error("Не задан пароль хранилища ключа (VV_KEYSTORE_PASSWORD / storePassword)")
                keyAlias = signingValue("keyAlias", "VV_KEY_ALIAS")
                    ?: error("Не задан алиас ключа (VV_KEY_ALIAS / keyAlias)")
                keyPassword = signingValue("keyPassword", "VV_KEY_PASSWORD")
                    ?: error("Не задан пароль ключа (VV_KEY_PASSWORD / keyPassword)")
            }
        }
        if (legacyStore.exists()) {
            create("legacyPublic") {
                storeFile = legacyStore
                storePassword = "videovault123"
                keyAlias = "videovault"
                keyPassword = "videovault123"
            }
        }
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.example.videovault"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        // youtubedl-android (yt-dlp на телефоне) требует minSdk 24+
        minSdk = maxOf(flutter.minSdkVersion, 24)
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        multiDexEnabled = true

        // Только arm64: нативные библиотеки Python+ffmpeg из youtubedl-android
        // весят десятки МБ на каждую архитектуру. Все современные телефоны — arm64.
        // Если понадобится 32-битный ARM или эмулятор x86 — добавить сюда.
        ndk {
            abiFilters += listOf("arm64-v8a")
        }
    }

    // youtubedl-android распаковывает свои .so (python, ffmpeg) на диск и запускает
    // их как процессы — для этого нативные библиотеки не должны храниться сжатыми в APK.
    packaging {
        jniLibs {
            useLegacyPackaging = true
        }
    }

    buildTypes {
        release {
            // Приоритет: свой ключ (секреты/key.properties) → переходный старый открытый
            // ключ (с предупреждением) → обычный debug-ключ (чтобы работал flutter run --release).
            signingConfig = when {
                releaseStorePath != null -> signingConfigs.getByName("release")
                legacyStore.exists() -> {
                    logger.warn(
                        "ВНИМАНИЕ: релиз подписан СТАРЫМ ОТКРЫТЫМ ключом из репозитория. " +
                            "Задайте свой ключ — см. SECURITY.md."
                    )
                    signingConfigs.getByName("legacyPublic")
                }
                else -> signingConfigs.getByName("debug")
            }
            // R8 (минификация/обфускация) выключен: с ним youtubedl-android падал при
            // инициализации (ExceptionInInitializerError, классы вида "y6.e"). Размер
            // APK немного вырастет. Вернуть минификацию можно, когда будет ясно,
            // какие классы нужно сохранить (правила — в proguard-rules.pro).
            isMinifyEnabled = false
            isShrinkResources = false
            proguardFiles("proguard-rules.pro")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.3")

    // FileProvider для установки обновления (UpdateFileProvider.kt)
    implementation("androidx.core:core:1.13.1")
    // MediaSession + MediaStyle: кнопки в уведомлении, экран блокировки, кнопки наушников
    implementation("androidx.media:media:1.7.0")

    // yt-dlp + Python + ffmpeg прямо на телефоне (опция «На телефоне»).
    // Версия плавающая в пределах 0.17.x, чтобы не упереться в несуществующий
    // точный номер. Если Gradle не находит артефакт — посмотреть актуальную
    // версию на Maven Central (io.github.junkfood02.youtubedl-android) и
    // поменять здесь; когда всё заработает — зафиксировать точную версию.
    val ytdlpVersion = "0.17.+"
    implementation("io.github.junkfood02.youtubedl-android:library:$ytdlpVersion")
    implementation("io.github.junkfood02.youtubedl-android:ffmpeg:$ytdlpVersion")
}