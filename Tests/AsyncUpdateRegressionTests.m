#import <Foundation/Foundation.h>
#import "RACSubject.h"
#import "RACDisposable.h"
#import "LKConnectionManager.h"
#import "Lookin_PTChannel.h"
#import "LKAppsManager.h"
#import "LKStaticAsyncUpdateManager.h"
#import "LKStaticHierarchyDataSource.h"
#import "LookinStaticAsyncUpdateTask.h"
#import "LookinDisplayItemDetail.h"

// 使用真实的更新管理器，仅用可控的 signal 替代设备响应。
@interface LKStaticAsyncUpdateManager (RegressionTests)
- (void)sendTasks:(NSArray<LookinStaticAsyncUpdateTask *> *)tasks completion:(void (^)(void))completion;
@end

@interface TestInspectableApp : LKInspectableApp
@property(nonatomic, strong) NSMutableArray<RACSubject *> *requests;
@property(nonatomic) NSUInteger cancelCount;
@end

@implementation TestInspectableApp
- (instancetype)init {
    if (self = [super init]) {
        _requests = [NSMutableArray array];
    }
    return self;
}
- (RACSignal *)fetchHierarchyDetailWithTaskPackages:(NSArray *)packages {
    RACSubject *request = [RACSubject subject];
    [self.requests addObject:request];
    return request;
}
- (void)cancelHierarchyDetailFetching {
    self.cancelCount++;
    // 模拟取消时仍处于 Ping 阶段，旧请求没有同步发出 completed。
}
@end

@interface TestProgressDelegate : NSObject <LKStaticAsyncUpdateManagerDelegate>
@property(nonatomic) NSUInteger total;
@property(nonatomic) NSUInteger finished;
@property(nonatomic) NSUInteger errors;
@end

@implementation TestProgressDelegate
- (void)detailUpdateTasksTotalCount:(NSUInteger)totalCount finishedCount:(NSUInteger)finishedCount {
    self.total = totalCount;
    self.finished = finishedCount;
}
- (void)detailUpdateReceivedError:(NSError *)error {
    self.errors++;
}
@end

static void Check(BOOL condition, NSString *message) {
    if (!condition) {
        [NSException raise:@"RegressionFailure" format:@"%@", message];
    }
}

// 不建立真实连接，只记录正常的发送操作与发送完成回调。
@interface TestChannel : Lookin_PTChannel
@property(nonatomic, strong) NSMutableArray<NSNumber *> *tags;
@property(nonatomic, strong) NSMutableArray *sendCallbacks;
@end

@implementation TestChannel
- (instancetype)init {
    if (self = [super init]) {
        _tags = [NSMutableArray array];
        _sendCallbacks = [NSMutableArray array];
    }
    return self;
}
- (BOOL)isConnected { return YES; }
- (void)sendFrameOfType:(uint32_t)type tag:(uint32_t)tag withPayload:(dispatch_data_t)payload callback:(void (^)(NSError *))callback {
    [self.tags addObject:@(tag)];
    if (callback) {
        [self.sendCallbacks addObject:[callback copy]];
    }
}
@end

static void RunMainLoop(NSTimeInterval duration) {
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:duration]];
}

static void CheckConnectionLifecycle(void) {
    LKConnectionManager *connection = [LKConnectionManager sharedInstance];
    TestChannel *channel = [TestChannel new];
    __block NSUInteger errors = 0;
    void (^onError)(NSError *) = ^(NSError *error) { errors++; };
    RACDisposable *first = [[connection requestWithType:LookinRequestTypeApp data:nil channel:channel] subscribeError:onError];
    RACDisposable *second = [[connection requestWithType:LookinRequestTypeApp data:nil channel:channel] subscribeError:onError];
    RunMainLoop(0.1);
    Check(channel.tags.count == 2 && ![channel.tags[0] isEqual:channel.tags[1]], @"Concurrent pings shared a tag");
    Check([[channel valueForKey:@"activeRequests"] count] == 2, @"Requests were not registered before write callbacks");
    [first dispose];
    Check([[channel valueForKey:@"activeRequests"] count] == 1, @"Disposing a pending Ping did not remove it");
    void (^lateSendCallback)(NSError *) = channel.sendCallbacks[0];
    lateSendCallback(nil);
    Check([[channel valueForKey:@"activeRequests"] count] == 1, @"Late write callback resurrected a cancelled request");
    RunMainLoop(0.6);
    Check(errors == 1 && [[channel valueForKey:@"activeRequests"] count] == 0, @"Timeout did not terminate the remaining request exactly once");
    [second dispose];
}

static void Start(LKStaticAsyncUpdateManager *manager, void (^completion)(void)) {
    LookinStaticAsyncUpdateTask *task = [LookinStaticAsyncUpdateTask new];
    task.oid = 1;
    [manager sendTasks:@[task] completion:completion];
}

int main(void) {
    @autoreleasepool {
        @try {
            LKStaticAsyncUpdateManager *manager = [LKStaticAsyncUpdateManager sharedInstance];
            LKAppsManager *apps = [LKAppsManager sharedInstance];
            TestProgressDelegate *delegate = [TestProgressDelegate new];
            manager.delegate = delegate;
            TestInspectableApp *firstApp = [TestInspectableApp new];
            apps.inspectingApp = firstApp;
            __block NSUInteger completions = 0;
            void (^completed)(void) = ^{ completions++; };

            // 旧请求在新请求启动之后结束，不能清空新请求，也不能触发后续更新。
            Start(manager, completed);
            Start(manager, completed);
            LookinDisplayItemDetail *lateDetail = [LookinDisplayItemDetail new];
            lateDetail.failureCode = -1;
            [firstApp.requests[0] sendNext:@[lateDetail]];
            [firstApp.requests[0] sendCompleted];
            Check(manager.isUpdating && delegate.total == 1 && delegate.finished == 0,
                  @"A late completion cleared the current request");
            Check(completions == 0, @"Cancelled request executed its completion callback");

            // 用户主动取消，然后迟到的结果或 completed 不应修改任何状态。
            [manager endUpdating];
            Check(!manager.isUpdating && delegate.total == 0, @"Cancellation did not clear progress");
            [firstApp.requests[1] sendCompleted];
            Check(completions == 0, @"Cancelled request completed after cancellation");

            // 新请求成功的终止逻辑只能执行一次。
            Start(manager, completed);
            LookinDisplayItemDetail *detail = [LookinDisplayItemDetail new];
            detail.failureCode = -1;
            [firstApp.requests[2] sendNext:@[detail]];
            Check(delegate.finished == 1, @"Current request progress was not updated");
            [firstApp.requests[2] sendCompleted];
            [firstApp.requests[2] sendCompleted];
            Check(!manager.isUpdating && completions == 1, @"Current request did not complete exactly once");
            Check(delegate.errors == 1, @"Current request failure was not reported");

            // 新的快照和设备都必须取消旧请求，即使它还没有收到任何响应。
            Start(manager, completed);
            [[LKStaticHierarchyDataSource sharedInstance].willReloadHierarchyInfo sendNext:nil];
            Check(!manager.isUpdating, @"Reload did not cancel old detail request");
            Start(manager, completed);
            TestInspectableApp *secondApp = [TestInspectableApp new];
            NSUInteger previousCancels = firstApp.cancelCount;
            apps.inspectingApp = secondApp;
            Check(!manager.isUpdating && firstApp.cancelCount == previousCancels + 1 && secondApp.cancelCount == 0,
                  @"Switch cancelled the wrong device's request");
            Start(manager, completed);
            [firstApp.requests[4] sendError:[NSError errorWithDomain:@"Test" code:1 userInfo:nil]];
            Check(manager.isUpdating && delegate.total == 1, @"Old device error cleared the current request");
            [secondApp.requests[0] sendError:[NSError errorWithDomain:LookinErrorDomain code:LookinErrCode_Timeout userInfo:nil]];
            Check(!manager.isUpdating && delegate.total == 0, @"Timeout did not clear the current request");
            Start(manager, completed);
            RunMainLoop(1.1);
            Check(delegate.errors == 1 && manager.isUpdating, @"Old timeout was presented during a new request");
            apps.inspectingApp = nil;
            Check(!manager.isUpdating && secondApp.cancelCount == 1, @"Disconnect did not cancel details");

            CheckConnectionLifecycle();
            NSLog(@"Async update regression tests passed");
            return 0;
        } @catch (NSException *exception) {
            NSLog(@"%@", exception);
            return 1;
        }
    }
}
