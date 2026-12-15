plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "tw.vesper.reelmouse"
    compileSdk = 35

    defaultConfig {
        applicationId = "tw.vesper.reelmouse"
        minSdk = 28          // BluetoothHidDevice 從 Android 9 開始有
        targetSdk = 35
        versionCode = 1
        versionName = "1.0"
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            // 自己用的側載 App：release 也用除錯金鑰簽，裝得上就好
            signingConfig = signingConfigs.getByName("debug")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
}
