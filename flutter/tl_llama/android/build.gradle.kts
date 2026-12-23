group = "org.twimshelf.tl_llama"
version = "1.0"

plugins {
    id("com.android.library")
}

android {
    namespace = "org.twimshelf.tl_llama"
    compileSdk = 36
    // the GPU backends (OpenCL on Adreno, Vulkan 1.2 elsewhere) are checked at run time; a device
    // with neither has no on-device AI (never the processor)
    defaultConfig {
        // as the app; the Vulkan backend links functions the libvulkan of older levels does not have
        minSdk = 31
        ndk { abiFilters += listOf("arm64-v8a") }
        externalNativeBuild {
            cmake {
                arguments += listOf("-DANDROID_STL=c++_shared", "-DTL_LLAMA_VULKAN=ON", "-DTL_LLAMA_OPENCL=ON")
                // a local llama.cpp checkout instead of the download: -PtlLlamaSource=/path
                (project.findProperty("tlLlamaSource") as String?)?.let { arguments += "-DTL_LLAMA_SOURCE=$it" }
            }
        }
    }
    externalNativeBuild {
        cmake {
            path = file("../../../core/engines/llama/CMakeLists.txt")
            version = "3.31.6"
            // where .cxx really is (build/cache): llama.cpp's shader step cannot take a path with spaces
            buildStagingDirectory = file(".cxx").canonicalFile
        }
    }
}
