// HarborJava: a Java virtual machine and the JDK's natives in one framework, which an app loads with dlopen.
// java.home is this framework's lib folder. A process can only ever create one VM.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <jni.h>
#include <mach/mach.h>
#include <signal.h>
#include <unistd.h>

// The memory iOS counts against the app, for a class that wants to report it.
static jlong Footprint(JNIEnv *env, jclass cls) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS ? (jlong)info.phys_footprint : 0;
}

// Starts Java and calls mainClass.run(home, work, password). Blocks until run returns, so call it on a thread of its
// own with 8 MB of stack. Returns 0, a JNI error, -100 without the class, -101 if run threw, -102 when called twice.
__attribute__((visibility("default")))
int harbor_java_start(const char *mainClass, const char *extraClassPath, const char *work, const char *temporary, const char *password) {
    static int started;
    if (__atomic_exchange_n(&started, 1, __ATOMIC_SEQ_CST)) return -102;
    @autoreleasepool {
        Dl_info here;
        if (!dladdr((const void *)&harbor_java_start, &here)) return -103;
        NSString *home = [@(here.dli_fname) stringByDeletingLastPathComponent];
        NSString *classPath = [NSString stringWithFormat:@"%@/harbor.jar:%@/Suwayomi-Server.jar", home, home];
        if (extraClassPath && *extraClassPath) classPath = [classPath stringByAppendingFormat:@":%s", extraClassPath];
        // The server writes some files next to wherever it is: give it a folder that can be written.
        chdir(work);
        NSArray<NSString *> *flags = @[
            [@"-Djava.class.path=" stringByAppendingString:classPath],
            @"-Dfile.encoding=UTF-8", @"-Dstdout.encoding=UTF-8", @"-Dstderr.encoding=UTF-8",
            @"--enable-native-access=ALL-UNNAMED", @"--sun-misc-unsafe-memory-access=allow",
            [NSString stringWithFormat:@"-Djava.io.tmpdir=%s", temporary],
            [NSString stringWithFormat:@"-Duser.home=%s", work],
            @"-Djava.awt.headless=true",
            // Leave the app's own signals alone.
            @"-Xrs",
            @"-Xms16m", @"-Xmx384m", @"-Xss2m",
            @"-XX:CompressedClassSpaceSize=128m", @"-XX:ReservedCodeCacheSize=32m",
            @"-XX:+UseSerialGC", @"-XX:-UsePerfData",
        ];
        JavaVMOption options[24];
        for (NSUInteger i = 0; i < flags.count; i++) options[i] = (JavaVMOption){ strdup(flags[i].UTF8String), NULL };
        JavaVMInitArgs args = { JNI_VERSION_21, (jint)flags.count, options, JNI_TRUE };

        JavaVM *vm = NULL;
        JNIEnv *env = NULL;
        jint result = JNI_CreateJavaVM(&vm, (void **)&env, &args);
        if (result != JNI_OK) return result;
        // iOS sends SIGPIPE when it has taken a suspended app's sockets away. The error the call returns is enough.
        signal(SIGPIPE, SIG_IGN);

        int status = 0;
        jclass type = (*env)->FindClass(env, mainClass);
        jmethodID run = type ? (*env)->GetStaticMethodID(env, type, "run", "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)V") : NULL;
        if (run) {
            JNINativeMethod footprint = { "footprint", "()J", (void *)Footprint };
            if ((*env)->RegisterNatives(env, type, &footprint, 1) != JNI_OK) (*env)->ExceptionClear(env);
            (*env)->CallStaticVoidMethod(env, type, run, (*env)->NewStringUTF(env, home.UTF8String),
                (*env)->NewStringUTF(env, work), (*env)->NewStringUTF(env, password));
            if ((*env)->ExceptionCheck(env)) status = -101;
        } else {
            status = -100;
        }
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionDescribe(env);
        // The VM stays alive with the server's threads.
        (*vm)->DetachCurrentThread(vm);
        return status;
    }
}
