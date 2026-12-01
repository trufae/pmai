pluginManagement {
    repositories {
        google()
        mavenCentral {
            providers.environmentVariable("PMAI_MAVEN_CENTRAL_URL").orNull?.let { setUrl(it) }
        }
        gradlePluginPortal()
    }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral {
            providers.environmentVariable("PMAI_MAVEN_CENTRAL_URL").orNull?.let { setUrl(it) }
        }
        maven("https://raw.githubusercontent.com/rustls/rustls-platform-verifier/maven-archive/android-release-support/maven/")
    }
}
rootProject.name = "PocketMaiKotlin"
include(":app", ":bridge")
