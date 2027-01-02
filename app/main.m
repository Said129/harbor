// Starts a Java virtual machine inside an iOS app, runs Probe and shows what it says.
// Everything Java and the VM print goes to a file, so a crash still leaves its last words for the next launch.
#import <UIKit/UIKit.h>
#include <fcntl.h>
#include <jni.h>
#include <mach/mach.h>
#include <pthread.h>
#include <unistd.h>

static NSString *Documents(void) {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}
static NSString *LogPath(void) { return [Documents() stringByAppendingPathComponent:@"prueba-java.txt"]; }

// The memory iOS counts against the app.
static jlong Footprint(JNIEnv *env, jclass cls) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS ? (jlong)info.phys_footprint : 0;
}

// "Probe" tries Java itself; "Launch" starts the Suwayomi server. One of them per launch of the app.
static void *RunJava(void *name) {
    @autoreleasepool {
        int file = open(LogPath().fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0644);
        dup2(file, STDOUT_FILENO);
        dup2(file, STDERR_FILENO);
        setvbuf(stdout, NULL, _IONBF, 0);

        // The server writes some files next to wherever it is: the app's own folder is the only writable place.
        chdir(Documents().fileSystemRepresentation);
        NSString *bundle = NSBundle.mainBundle.bundlePath;
        NSArray<NSString *> *flags = @[
            [NSString stringWithFormat:@"-Djava.class.path=%@/probe.jar:%@/Suwayomi-Server.jar", bundle, bundle],
            @"-Dstdout.encoding=UTF-8", @"-Dstderr.encoding=UTF-8",
            @"--enable-native-access=ALL-UNNAMED", @"--sun-misc-unsafe-memory-access=allow",
            [@"-Djava.io.tmpdir=" stringByAppendingString:NSTemporaryDirectory()],
            [@"-Duser.home=" stringByAppendingString:Documents()],
            @"-Djava.awt.headless=true",
            @"-Xms16m", @"-Xmx384m", @"-Xss2m",
            @"-XX:CompressedClassSpaceSize=128m", @"-XX:ReservedCodeCacheSize=32m",
            @"-XX:+UseSerialGC", @"-XX:-UsePerfData",
        ];
        JavaVMOption options[24];
        for (NSUInteger i = 0; i < flags.count; i++) options[i] = (JavaVMOption){ strdup(flags[i].UTF8String), NULL };
        JavaVMInitArgs args = { JNI_VERSION_21, (jint)flags.count, options, JNI_TRUE };

        printf("Arrancando Java...\n");
        NSDate *start = NSDate.date;
        JavaVM *vm = NULL;
        JNIEnv *env = NULL;
        jint result = JNI_CreateJavaVM(&vm, (void **)&env, &args);
        if (result != JNI_OK) {
            printf("FALLO Java no arrancó (error %d)\n", result);
            return NULL;
        }
        printf("BIEN  Java arrancado: %.2f s\n", -start.timeIntervalSinceNow);

        jclass probe = (*env)->FindClass(env, (const char *)name);
        if (probe && strcmp((const char *)name, "Launch") == 0) {
            JNINativeMethod footprint = { "footprint", "()J", (void *)Footprint };
            (*env)->RegisterNatives(env, probe, &footprint, 1);
        }
        jmethodID run = probe ? (*env)->GetStaticMethodID(env, probe, "run", "(Ljava/lang/String;Ljava/lang/String;)V") : NULL;
        if (run) {
            (*env)->CallStaticVoidMethod(env, probe, run,
                (*env)->NewStringUTF(env, bundle.UTF8String), (*env)->NewStringUTF(env, Documents().UTF8String));
        }
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionDescribe(env);
        // The VM stays alive: a process can only create one.
        (*vm)->DetachCurrentThread(vm);
    }
    return NULL;
}

@interface ProbeController : UIViewController
@end

@implementation ProbeController {
    UITextView *_text;
    UIButton *_start;
    UIButton *_server;
    NSTimer *_timer;
}

- (UIButton *)button:(NSString *)title action:(SEL)action {
    UIButtonConfiguration *configuration = UIButtonConfiguration.filledButtonConfiguration;
    configuration.title = title;
    UIButton *button = [UIButton buttonWithConfiguration:configuration primaryAction:nil];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _text = [UITextView new];
    _text.editable = NO;
    _text.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    _start = [self button:@"Probar Java" action:@selector(startJava)];
    _server = [self button:@"Probar Suwayomi" action:@selector(startServer)];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[_server, _start, [self button:@"Copiar resultado" action:@selector(copyResult)], _text]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:safe.topAnchor constant:12],
        [stack.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-12],
        [stack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12],
    ]];
    [self show];
}

// The result lines and what looks like an error; until it finishes, also the last thing the server said.
- (NSString *)report:(NSString *)log {
    NSMutableArray<NSString *> *result = [NSMutableArray array], *errors = [NSMutableArray array], *tail = [NSMutableArray array];
    BOOL finished = NO;
    for (NSString *line in [log componentsSeparatedByString:@"\n"]) {
        if (line.length == 0) continue;
        NSString *shorter = line.length > 220 ? [line substringToIndex:220] : line;
        [tail addObject:shorter];
        if (tail.count > 15) [tail removeObjectAtIndex:0];
        if ([line hasPrefix:@"BIEN"] || [line hasPrefix:@"FALLO"] || [line hasPrefix:@"FIN"] || [line hasPrefix:@"· "] || [line hasPrefix:@"Java "] || [line hasPrefix:@"Arrancando"]) {
            [result addObject:line];
            if ([line hasPrefix:@"FIN"]) finished = YES;
        } else if ([line containsString:@"ERROR"] || [line containsString:@"Exception"] || [line containsString:@"Caused by"] || [line containsString:@"Error:"]) {
            if (errors.count < 25) [errors addObject:shorter];
        }
    }
    NSMutableString *report = [[result componentsJoinedByString:@"\n"] mutableCopy];
    if (errors.count) [report appendFormat:@"\n\n--- errores ---\n%@", [errors componentsJoinedByString:@"\n"]];
    if (!finished) [report appendFormat:@"\n\n--- últimas líneas ---\n%@", [tail componentsJoinedByString:@"\n"]];
    return report;
}

- (void)show {
    NSData *data = [NSData dataWithContentsOfFile:LogPath()];
    NSString *log = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding] : nil;
    _text.text = log.length ? [self report:log] : @"Pulsa «Probar Suwayomi». Deja la app abierta y en pantalla hasta que salga FIN.";
}

- (void)startJava { [self start:"Probe"]; }
- (void)startServer { [self start:"Launch"]; }

- (void)start:(const char *)name {
    _start.enabled = NO;
    _server.enabled = NO;
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    pthread_attr_setstacksize(&attributes, 8 * 1024 * 1024);
    pthread_t thread;
    pthread_create(&thread, &attributes, RunJava, (void *)name);
    pthread_attr_destroy(&attributes);
    __weak typeof(self) weak = self;
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) { [weak show]; }];
}

- (void)copyResult {
    UIPasteboard.generalPasteboard.string = _text.text;
}
@end

@interface ProbeDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation ProbeDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [ProbeController new];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(ProbeDelegate.class));
    }
}
