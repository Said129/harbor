// Loads HarborJava.framework the way Harbor will, starts the server in it and shows what Launch says.
// Everything Java and the VM print goes to a file, so a crash still leaves its last words for the next launch.
#import <UIKit/UIKit.h>
#include <fcntl.h>
#include <dlfcn.h>
#include <pthread.h>
#include <unistd.h>

static NSString *Documents(void) {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}
static NSString *LogPath(void) { return [Documents() stringByAppendingPathComponent:@"prueba-java.txt"]; }

typedef int (*HarborJavaStart)(const char *, const char *, const char *, const char *, const char *);
static NSString *const Password = @"prueba";

static void *RunJava(void *unused) {
    @autoreleasepool {
        int file = open(LogPath().fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0644);
        dup2(file, STDOUT_FILENO);
        dup2(file, STDERR_FILENO);
        setvbuf(stdout, NULL, _IONBF, 0);

        printf("Arrancando Java...\n");
        NSString *bundle = NSBundle.mainBundle.bundlePath;
        NSString *framework = [bundle stringByAppendingPathComponent:@"Frameworks/HarborJava.framework/HarborJava"];
        void *library = dlopen(framework.fileSystemRepresentation, RTLD_NOW);
        HarborJavaStart start = library ? (HarborJavaStart)dlsym(library, "harbor_java_start") : NULL;
        if (!start) {
            printf("FALLO no se pudo cargar HarborJava: %s\n", dlerror());
            return NULL;
        }
        int result = start("Launch", [bundle stringByAppendingPathComponent:@"probe.jar"].fileSystemRepresentation,
            Documents().fileSystemRepresentation, NSTemporaryDirectory().fileSystemRepresentation, Password.UTF8String);
        if (result != 0) printf("FALLO Java devolvió el error %d\n", result);
    }
    return NULL;
}

@interface ProbeController : UIViewController
@end

@implementation ProbeController {
    UITextView *_text;
    UIButton *_server;
    NSString *_later;
    BOOL _started;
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
    _server = [self button:@"Probar Suwayomi" action:@selector(startServer)];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[_server, [self button:@"¿Sigue encendido?" action:@selector(ask)], [self button:@"Copiar resultado" action:@selector(copyResult)], _text]];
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
    NSString *report = log.length ? [self report:log] : @"Pulsa «Probar Suwayomi». Deja la app abierta y en pantalla hasta que salga FIN.";
    _text.text = _later ? [NSString stringWithFormat:@"%@\n\n--- después ---\n%@", report, _later] : report;
}

- (void)startServer {
    _server.enabled = NO;
    _started = YES;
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

// For after leaving the app or locking the phone: does the server still answer, and how soon?
- (void)ask {
    if (!_started) {
        [self append:@"La app se había cerrado: el servidor se apagó con ella. Pulsa «Probar Suwayomi» y repite."];
        return;
    }
    [self askSince:NSDate.date tries:20];
}

- (void)askSince:(NSDate *)begin tries:(int)tries {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"http://127.0.0.1:4567/api/v1/settings/about"]];
    request.timeoutInterval = 5;
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    NSString *account = [[[@"harbor:" stringByAppendingString:Password] dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
    [request setValue:[@"Basic " stringByAppendingString:account] forHTTPHeaderField:@"Authorization"];
    __weak typeof(self) weak = self;
    [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!error) {
                [weak append:[NSString stringWithFormat:@"BIEN  contesta (%ld) en %.2f s", (long)((NSHTTPURLResponse *)response).statusCode, -begin.timeIntervalSinceNow]];
            } else if (tries > 1) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{ [weak askSince:begin tries:tries - 1]; });
            } else {
                [weak append:[@"FALLO el servidor no contesta: " stringByAppendingString:error.localizedDescription]];
            }
        });
    }] resume];
}

- (void)append:(NSString *)line {
    _later = _later ? [_later stringByAppendingFormat:@"\n%@", line] : line;
    [self show];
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
