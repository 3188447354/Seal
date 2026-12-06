#import <UIKit/UIKit.h>
#import <libkern/OSCacheControl.h>
#import <sys/mman.h>
#import <unistd.h>
#import <stdint.h>
#import <errno.h>
#import <string.h>

// Ordinary RW -> RX transition; a denial is a test failure, not an invitation
// to alter platform policy. Run only on the explicitly selected test device.
static NSString *ProbeJIT(void) {
#if defined(__arm64__) || defined(__aarch64__)
    const uint32_t code[] = {0x52800540u, 0xd65f03c0u};
#else
    return @"此架构未实现测试";
#endif
#if defined(__arm64__) || defined(__aarch64__)
    long size = sysconf(_SC_PAGESIZE);
    if (size <= 0) return @"无法获取页大小";
    void *memory = mmap(NULL, (size_t)size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (memory == MAP_FAILED) return [NSString stringWithFormat:@"分配失败 errno=%d", errno];
    memcpy(memory, code, sizeof(code));
    sys_icache_invalidate(memory, sizeof(code));
    if (mprotect(memory, (size_t)size, PROT_READ | PROT_EXEC) != 0) {
        int result = errno;
        munmap(memory, (size_t)size);
        return [NSString stringWithFormat:@"系统拒绝执行权限 errno=%d", result];
    }
    int value = ((int (*)(void))memory)();
    munmap(memory, (size_t)size);
    return value == 42 ? @"动态代码确实返回 42" : @"动态代码返回值错误";
#endif
}

@interface BoxNativeGuestController : UIViewController
@property(nonatomic, copy) NSString *directory;
@property(nonatomic) int32_t pluginResult;
@property(nonatomic, strong) UITextField *field;
@property(nonatomic, strong) UILabel *result;
@end

@implementation BoxNativeGuestController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    UILabel *label = [UILabel new];
    label.numberOfLines = 0;
    label.text = [NSString stringWithFormat:@"Guest 动态框架自己的原生界面\nPID: %d\n容器：%@\n插件入口返回：%d", getpid(), self.directory.lastPathComponent, self.pluginResult];
    self.field = [UITextField new];
    self.field.borderStyle = UITextBorderStyleRoundedRect;
    self.field.placeholder = @"容器内保存的数据";
    self.field.text = [NSString stringWithContentsOfFile:[self.directory stringByAppendingPathComponent:@"marker.txt"] encoding:NSUTF8StringEncoding error:nil];
    UIButton *save = [UIButton buttonWithType:UIButtonTypeSystem];
    [save setTitle:@"写入并校验当前容器" forState:UIControlStateNormal];
    [save addTarget:self action:@selector(saveMarker) forControlEvents:UIControlEventTouchUpInside];
    UIButton *jit = [UIButton buttonWithType:UIButtonTypeSystem];
    [jit setTitle:@"验证当前 Guest 进程 JIT" forState:UIControlStateNormal];
    [jit addTarget:self action:@selector(runJIT) forControlEvents:UIControlEventTouchUpInside];
    self.result = [UILabel new];
    self.result.numberOfLines = 0;
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[label, self.field, save, jit, self.result]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
        [stack.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-12]
    ]];
}
- (void)saveMarker {
    NSString *path = [self.directory stringByAppendingPathComponent:@"marker.txt"];
    NSString *marker = self.field.text ?: @"";
    NSError *error = nil;
    BOOL wrote = [marker writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&error];
    NSString *readback = wrote ? [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&error] : nil;
    self.result.text = [readback isEqualToString:marker] ? @"容器数据读写验证通过" : @"容器数据验证失败";
}
- (void)runJIT {
    self.result.text = ProbeJIT();
}
@end

__attribute__((visibility("default")))
void *BoxProbeCreateGuest(const char *directory, int32_t pluginResult) {
    if (!directory) return NULL;
    NSString *path = [NSString stringWithUTF8String:directory];
    if (!path.length) return NULL;
    BoxNativeGuestController *controller = [BoxNativeGuestController new];
    controller.directory = path;
    controller.pluginResult = pluginResult;
    return (void *)CFBridgingRetain(controller);
}
