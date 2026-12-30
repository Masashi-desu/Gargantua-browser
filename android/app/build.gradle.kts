import java.security.MessageDigest
import org.gradle.api.artifacts.component.ModuleComponentIdentifier

plugins {
    id("com.android.application")
}

val architectures = providers.gradleProperty("architectures").orElse("arm64-v8a,x86_64").get().split(",")
val geckoVersion = "162.0.20261218144139"
val geckoSha256 = "bff8e5bab1b3715a1adf1daeb32821398580d239e8f1be2a79839d1ebb587a62"
val ndk = "29.0.14206865"
val nativeRoot = layout.buildDirectory.dir("rust/jniLibs")

android {
    namespace = "org.gargantua.browser"
    compileSdk { version = release(37) { minorApiLevel = 2 } }
    buildToolsVersion = "37.0.0"
    ndkVersion = ndk

    buildFeatures { buildConfig = true }
    defaultConfig {
        buildConfigField("String", "GECKO_VERSION", "\"$geckoVersion\"")
        applicationId = "org.gargantua.browser"
        minSdk = 26
        targetSdk = 37
        versionCode = 1
        versionName = "0.1.0"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        ndk { abiFilters.addAll(architectures) }
    }
    buildTypes {
        release { isMinifyEnabled = false }
    }
    sourceSets["main"].jniLibs.directories.add(nativeRoot.get().asFile.absolutePath)
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    packaging { jniLibs.useLegacyPackaging = false }
}

// Verify the actual engine selected by each runtime classpath before packaging.
androidComponents.onVariants { variant ->
    val engine = variant.runtimeConfiguration.incoming.artifactView {
        componentFilter { id ->
            id is ModuleComponentIdentifier && id.group == "org.mozilla.geckoview" && id.module == "geckoview"
        }
    }.files
    val expected = geckoSha256
    val artifactName = "geckoview-$geckoVersion.aar"
    val name = variant.name.replaceFirstChar { it.uppercase() }
    val verify = tasks.register("verify${name}GeckoView") {
        inputs.files(engine)
        inputs.property("sha256", expected)
        doLast {
            val archive = engine.singleFile
            check(archive.name == artifactName) { "Expected $artifactName, got ${archive.name}" }
            val hash = MessageDigest.getInstance("SHA-256")
            archive.inputStream().buffered().use { stream ->
                val buffer = ByteArray(128 * 1024)
                while (true) {
                    val count = stream.read(buffer)
                    if (count < 0) break
                    hash.update(buffer, 0, count)
                }
            }
            val actual = hash.digest().joinToString("") { "%02x".format(it) }
            check(actual == expected) { "Unexpected SHA-256 for $artifactName ($actual)" }
        }
    }
    variant.lifecycleTasks.registerPreBuild(verify)
}

val sdk = androidComponents.sdkComponents.sdkDirectory
val buildCore = tasks.register<Exec>("buildCore") {
    val root = rootProject.projectDir.parentFile
    inputs.files(fileTree(root.resolve("core")), root.resolve("Cargo.toml"), root.resolve("Cargo.lock"),
                 file("src/main/cpp/core_jni.c"), file("../scripts/build-rust.sh"))
    inputs.property("abis", architectures)
    inputs.property("ndk", ndk)
    outputs.dir(nativeRoot)
    commandLine("sh", file("../scripts/build-rust.sh"), sdk.get().dir("ndk/$ndk").asFile,
                nativeRoot.get().asFile, *architectures.toTypedArray())
}
tasks.named("preBuild") { dependsOn(buildCore) }

// The test APK uses messages issued by the desktop runtime. The shipping
// Android runtime cannot create PCs or grant itself a registration.
abstract class SyncFixtures : Exec() {
    @get:OutputDirectory abstract val outputDirectory: DirectoryProperty
}

androidComponents.onVariants { variant ->
    variant.deviceTests.values.forEach { test ->
        val name = test.name.replaceFirstChar { it.uppercase() }
        val fixtures = tasks.register<SyncFixtures>("build${name}SyncFixtures") {
            val root = rootProject.projectDir.parentFile
            workingDir(root)
            inputs.files(fileTree(root.resolve("core")), root.resolve("Cargo.toml"), root.resolve("Cargo.lock"))
            environment("PATH", System.getProperty("user.home") + "/.cargo/bin:" + System.getenv("PATH"))
            commandLine("cargo", "run", "--locked", "--quiet", "-p", "gargantua-runtime",
                        "--example", "mobile_sync_fixture", "--")
            argumentProviders.add { listOf(outputDirectory.get().asFile.absolutePath) }
        }
        test.sources.assets?.addGeneratedSourceDirectory(fixtures, SyncFixtures::outputDirectory)
    }
}

dependencies {
    implementation("androidx.activity:activity-ktx:1.13.1")
    implementation("androidx.camera:camera-camera2:1.7.0")
    implementation("androidx.camera:camera-lifecycle:1.7.0")
    implementation("androidx.camera:camera-view:1.7.0")
    implementation("com.google.zxing:core:3.6.0")
    implementation("androidx.lifecycle:lifecycle-viewmodel-ktx:2.11.1")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.11.0")
    implementation("com.squareup.okhttp3:okhttp:5.5.1")
    implementation("org.mozilla.geckoview:geckoview:$geckoVersion")
    androidTestImplementation("androidx.test:runner:1.7.0")
    androidTestImplementation("androidx.test.ext:junit:1.3.0")
}
