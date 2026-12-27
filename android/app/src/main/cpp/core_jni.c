#include <jni.h>
#include "gargantua_core.h"

static void fail(JNIEnv *env, const char *reason) {
    if (!(*env)->ExceptionCheck(env)) {
        jclass error = (*env)->FindClass(env, "java/lang/IllegalStateException");
        if (error) (*env)->ThrowNew(env, error, reason);
    }
}

JNIEXPORT jlong JNICALL
Java_org_gargantua_browser_CoreBridge_open(JNIEnv *env, jobject self, jbyteArray path) {
    (void)self;
    if (!path || ga_core_abi_version() != GA_CORE_ABI_VERSION ||
        ga_core_buffer_size() != sizeof(ga_core_buffer)) {
        fail(env, "Incompatible Gargantua Core");
        return 0;
    }
    jsize length = (*env)->GetArrayLength(env, path);
    jbyte *bytes = (*env)->GetByteArrayElements(env, path, NULL);
    if (!bytes) return 0;
    ga_core_handle handle = 0;
    int status = ga_core_open(GA_CORE_ABI_VERSION, (const uint8_t *)bytes, (size_t)length, &handle);
    (*env)->ReleaseByteArrayElements(env, path, bytes, JNI_ABORT);
    if (status != GA_CORE_OK) fail(env, "Unable to open the browser data store");
    return (jlong)handle;
}

JNIEXPORT jbyteArray JNICALL
Java_org_gargantua_browser_CoreBridge_exchange(JNIEnv *env, jobject self, jlong handle, jbyteArray frame) {
    (void)self;
    if (!frame) { fail(env, "Missing request"); return NULL; }
    jsize length = (*env)->GetArrayLength(env, frame);
    if (length <= 0 || (size_t)length > GA_CORE_MAX_FRAME) {
        fail(env, "Request exceeds frame limit");
        return NULL;
    }
    jbyte *bytes = (*env)->GetByteArrayElements(env, frame, NULL);
    if (!bytes) return NULL;
    uint64_t ticket = 0;
    int status = ga_core_submit((uint64_t)handle, (const uint8_t *)bytes, (size_t)length, &ticket);
    (*env)->ReleaseByteArrayElements(env, frame, bytes, JNI_ABORT);
    if (status != GA_CORE_OK) { fail(env, "Core request rejected"); return NULL; }
    ga_core_buffer result = {0};
    status = ga_core_drain((uint64_t)handle, 32000, &result);
    if (status != GA_CORE_OK) {
        if (status == GA_CORE_EMPTY) ga_core_abandon((uint64_t)handle, ticket);
        fail(env, "Core did not reply");
        return NULL;
    }
    jbyteArray output = NULL;
    if (result.ticket == ticket && result.bytes && result.length <= GA_CORE_MAX_FRAME) {
        output = (*env)->NewByteArray(env, (jsize)result.length);
        if (output) (*env)->SetByteArrayRegion(env, output, 0, (jsize)result.length, (const jbyte *)result.bytes);
    } else {
        fail(env, "Mismatched Core response");
    }
    ga_core_release(result.token);
    return output;
}

JNIEXPORT void JNICALL
Java_org_gargantua_browser_CoreBridge_close(JNIEnv *env, jobject self, jlong handle) {
    (void)self;
    if (ga_core_close((uint64_t)handle) != GA_CORE_OK) fail(env, "Core handle closed");
}
