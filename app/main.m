// Starts a Java virtual machine inside an iOS app, runs Probe and shows what it says.
// Everything Java and the VM print goes to a file, so a crash still leaves its last words for the next launch.
#import <UIKit/UIKit.h>
#include <fcntl.h>
#include <jni.h>
#include <pthread.h>
#include <unistd.h>

static NSString *Documents(void) {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}
static NSString *LogPath(void) { return [Documents() stringByAppendingPathComponent:@"prueba-java.txt"]; }

static void *RunJava(void *unused) {
    @autoreleasepool {
        int file = open(LogPath().fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0644);
        dup2(file, STDOUT_FILENO);
        dup2(file, STDERR_FILENO);
        setvbuf(stdout, NULL, _IONBF, 0);

        NSString *bundle = NSBundle.mainBundle.bundlePath;
        NSArray<NSString *> *flags = @[
            [@"-Djava.class.path=" stringByAppendingString:[bundle stringByAppendingPathComponent:@"probe.jar"]],
            [@"-Djava.io.tmpdir=" stringByAppendingString:NSTemporaryDirectory()],
            [@"-Duser.home=" stringByAppendingString:Documents()],
            @"-Djava.awt.headless=true",
            @"-Xms16m", @"-Xmx384m", @"-Xss2m",
            @"-XX:CompressedClassSpaceSize=64m", @"-XX:ReservedCodeCacheSize=32m",
            @"-XX:+UseSerialGC", @"-XX:-UsePerfData",
        ];
        JavaVMOption options[16];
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

        jclass probe = (*env)->FindClass(env, "Probe");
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
    _start = [self button:@"Probar Java" action:@selector(start)];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[_start, [self button:@"Copiar resultado" action:@selector(copyResult)], _text]];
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

- (void)show {
    NSString *log = [NSString stringWithContentsOfFile:LogPath() encoding:NSUTF8StringEncoding error:nil];
    _text.text = log.length ? log : @"Pulsa «Probar Java». Deja la app abierta hasta que salga FIN.";
}

- (void)start {
    _start.enabled = NO;
    [_start setTitle:@"Para repetir, cierra la app" forState:UIControlStateDisabled];
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    pthread_attr_setstacksize(&attributes, 8 * 1024 * 1024);
    pthread_t thread;
    pthread_create(&thread, &attributes, RunJava, NULL);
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
