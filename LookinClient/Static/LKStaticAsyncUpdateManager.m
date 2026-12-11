//
//  LKStaticAsyncUpdateManager.m
//  Lookin
//
//  Created by Li Kai on 2019/2/19.
//  https://lookin.work
//

#import "LKStaticAsyncUpdateManager.h"
#import "LookinDisplayItem.h"
#import "LKAppsManager.h"
#import "LKStaticHierarchyDataSource.h"
#import "LookinDisplayItemDetail.h"
#import "LKPreferenceManager.h"
#import "LKProgressIndicatorView.h"
#import "LookinHierarchyInfo.h"
#import "LookinStaticAsyncUpdateTask.h"
#import "LKNavigationManager.h"
#import "LKPerformanceReporter.h"
#import "LookinDisplayItem+LookinClient.h"
#import "LKPreferenceManager.h"
#import "LKVersionComparer.h"
#import "LKReloadSingleItemUpdateTaskMaker.h"
#import "LKReloadItemAndChildrenUpdateTaskMaker.h"

@interface LKDetailUpdateRequest : NSObject

@property(nonatomic, copy) NSArray<LookinStaticAsyncUpdateTasksPackage *> *packages;
@property(nonatomic, strong) LKInspectableApp *app;
@property(nonatomic, strong) RACSerialDisposable *subscription;
/// 已经收到回复的 task 的数量（但受限于目前的设计，无法知道具体是哪些 task 收到了回复）
/// detail 有 failureCode 时，也仍然会被算到 finishedTasksCount 里面
@property(nonatomic, assign) NSInteger finishedTasksCount;
@property(nonatomic, assign) NSInteger tasksTotalCount;
@property(nonatomic, assign) NSInteger failedTasksCount;

@end

@implementation LKDetailUpdateRequest

- (BOOL)queryIfContainsTask:(LookinStaticAsyncUpdateTask *)task {
    for (LookinStaticAsyncUpdateTasksPackage *pack in self.packages) {
        if ([pack.tasks containsObject:task]) {
            return YES;
        }
    }
    return NO;
}

- (void)removeTaskWithItem:(LookinDisplayItem *)item {
    for (LookinStaticAsyncUpdateTasksPackage *pack in self.packages) {
        pack.tasks = [pack.tasks lookin_filter:^BOOL(LookinStaticAsyncUpdateTask *task) {
            if (task.oid == item.layerObject.oid) {
                return NO;
            } else {
                return YES;
            }
        }];
    }
}

- (NSInteger)tasksTotalCount {
    NSInteger count = 0;
    for (LookinStaticAsyncUpdateTasksPackage *pack in self.packages) {
        count += pack.tasks.count;
    }
    return count;
}

@end

@interface LKStaticAsyncUpdateManager ()

/// 已经成功收到了所有回复的 request
@property(nonatomic, strong) NSMutableArray<LKDetailUpdateRequest *> *succeededRequests;
/// 已经发送出去、尚未结束的 request
@property(nonatomic, strong) LKDetailUpdateRequest *ongoingRequest;
/// 用于判断延迟展示的错误是否仍属于当前这次更新。
@property(nonatomic, assign) NSUInteger requestGeneration;

@end

@implementation LKStaticAsyncUpdateManager

+ (instancetype)sharedInstance {
    static dispatch_once_t onceToken;
    static LKStaticAsyncUpdateManager *instance = nil;
    dispatch_once(&onceToken,^{
        instance = [[super allocWithZone:NULL] init];
    });
    return instance;
}

+ (id)allocWithZone:(struct _NSZone *)zone{
    return [self sharedInstance];
}

- (instancetype)init {
    if (self = [super init]) {
        self.succeededRequests = [NSMutableArray array];
        _modifyingUpdateProgressSignal = [RACSubject subject];
        _modifyingUpdateErrorSignal = [RACSubject subject];
        
        @weakify(self);
        [[self dataSource].willReloadHierarchyInfo subscribeNext:^(id  _Nullable x) {
            @strongify(self);
            [self endUpdating];
            [self.succeededRequests removeAllObjects];
        }];
        [[RACObserve([LKAppsManager sharedInstance], inspectingApp) skip:1] subscribeNext:^(LKInspectableApp *app) {
            @strongify(self);
            // 设备切换或断开时，取消原设备的请求及其更新记录。
            [self endUpdating];
            [self.succeededRequests removeAllObjects];
        }];
    }
    return self;
}

- (void)updateAll {
    NSAssert(!LKPreferenceManager.mainManager.fastMode.currentBOOLValue, @"");
    
    LKInspectableApp *app = [LKAppsManager sharedInstance].inspectingApp;
    if (!app || !self.dataSource.flatItems.count) {
        return;
    }
    [self endUpdating];
    
    NSArray<LookinStaticAsyncUpdateTask *> *newTasks = [self makeMaximumTasks];
    if (newTasks.count == 0) {
        return;
    }
    [self sendTasks:newTasks completion:nil];
}

- (void)endUpdating {
    self.requestGeneration++;
    LKDetailUpdateRequest *request = self.ongoingRequest;
    if (!request) {
        return;
    }
    NSLog(@"AsyncUpdate - endUpdating");
    // 先清除当前状态并取消订阅，防止同步或迟到的 completed 回调修改新请求。
    self.ongoingRequest = nil;
    [request.subscription dispose];
    // 取消实际发起请求的设备，当前 inspectingApp 可能已经改变。
    [request.app cancelHierarchyDetailFetching];
    [self notifyTasksCountToDelegate];
}

- (NSArray<LookinStaticAsyncUpdateTask *> *)makeMaximumTasks {
    // tasks 里的元素顺序很重要：index 更小的 task 会优先被拉取回来展示。所以我们优先把用户可见的图层加进来，这样用户体验更好
    NSMutableArray<LookinStaticAsyncUpdateTask *> *tasks = [(NSArray<LookinDisplayItem *> *)self.dataSource.displayingFlatItems lookin_map:^id(NSUInteger idx, LookinDisplayItem *item) {
        if (item.isUserCustom) {
            return nil;
        }
        if (item.doNotFetchScreenshotReason == LookinFetchScreenshotPermitted) {
            if (item.isExpandable && item.isExpanded) {
                return [self _taskFromDisplayItem:item type:LookinStaticAsyncUpdateTaskTypeSoloScreenshot];
            } else {
                return [self _taskFromDisplayItem:item type:LookinStaticAsyncUpdateTaskTypeGroupScreenshot];
            }
        } else {
            return [self _taskFromDisplayItem:item type:LookinStaticAsyncUpdateTaskTypeNoScreenshot];
        }
    }].mutableCopy;
    
    [self.dataSource.flatItems enumerateObjectsUsingBlock:^(LookinDisplayItem * _Nonnull item, NSUInteger idx, BOOL * _Nonnull stop) {
        if (item.isUserCustom) {
            return;
        }
        if (item.doNotFetchScreenshotReason == LookinFetchScreenshotPermitted) {
            LookinStaticAsyncUpdateTask *task = [self _taskFromDisplayItem:item type:LookinStaticAsyncUpdateTaskTypeGroupScreenshot];
            if (![tasks containsObject:task]) {
                [tasks addObject:task];
            }
            
            if (item.isExpandable) {
                LookinStaticAsyncUpdateTask *task2 = [self _taskFromDisplayItem:item type:LookinStaticAsyncUpdateTaskTypeSoloScreenshot];
                if (![tasks containsObject:task2]) {
                    [tasks addObject:task2];
                }
            }
        } else {
            LookinStaticAsyncUpdateTask *task = [self _taskFromDisplayItem:item type:LookinStaticAsyncUpdateTaskTypeNoScreenshot];
            if (![tasks containsObject:task]) {
                [tasks addObject:task];
            }
        }
    }];    
    return tasks.copy;
}

- (NSArray<LookinStaticAsyncUpdateTasksPackage *> *)_makePackagesFromTasks:(NSArray<LookinStaticAsyncUpdateTask *> *)tasks {
    NSMutableArray<LookinStaticAsyncUpdateTasksPackage *> *packages = [NSMutableArray array];
    NSMutableArray<LookinStaticAsyncUpdateTask *> *bufferTasks = [NSMutableArray array];
    
    __block NSUInteger packageTotalArea = 0;
    NSUInteger packageMaxArea = 2000000;
    NSUInteger packageMaxTasksCount = 100;
    [tasks enumerateObjectsUsingBlock:^(LookinStaticAsyncUpdateTask * _Nonnull task, NSUInteger idx, BOOL * _Nonnull stop) {
        CGFloat currentArea = task.frameSize.width * task.frameSize.height;
        if ((packageTotalArea + currentArea > packageMaxArea) || bufferTasks.count >= packageMaxTasksCount) {
            if (bufferTasks.count > 0) {
                packageTotalArea = 0;
                LookinStaticAsyncUpdateTasksPackage *package = [LookinStaticAsyncUpdateTasksPackage new];
                package.tasks = bufferTasks;
                [packages addObject:package];
                [bufferTasks removeAllObjects];
            }
        }
        
        packageTotalArea += currentArea;
        [bufferTasks addObject:task];
    }];
    
    if (bufferTasks.count) {
        LookinStaticAsyncUpdateTasksPackage *package = [LookinStaticAsyncUpdateTasksPackage new];
        package.tasks = bufferTasks;
        [packages addObject:package];
    }
    return packages.copy;
}

- (LookinStaticAsyncUpdateTask *)_taskFromDisplayItem:(LookinDisplayItem *)item type:(LookinStaticAsyncUpdateTaskType)type {
    LookinStaticAsyncUpdateTask *task = [LookinStaticAsyncUpdateTask new];
    task.oid = item.layerObject.oid;
    task.frameSize = item.frame.size;
    task.taskType = type;
    task.clientReadableVersion = [LKHelper lookinReadableVersion];
    return task;
}

- (void)updateAfterModifyingDisplayItem:(LookinDisplayItem *)displayItem {
    LKInspectableApp *app = [LKAppsManager sharedInstance].inspectingApp;
    if (!app) {
        return;
    }
    if (!displayItem) {
        NSAssert(NO, @"");
        return;
    }
    
    NSMutableArray<LookinStaticAsyncUpdateTask *> *tasks = [NSMutableArray array];
    [displayItem enumerateSelfAndAncestors:^(LookinDisplayItem *item, BOOL *stop) {
        if (item.doNotFetchScreenshotReason != LookinFetchScreenshotPermitted) {
            return;
        }
        if (item == displayItem && item.subitems.count) {
            LookinStaticAsyncUpdateTask *task = [self _taskFromDisplayItem:item type:LookinStaticAsyncUpdateTaskTypeSoloScreenshot];
            [tasks addObject:task];
        }
        LookinStaticAsyncUpdateTask *task2 = [self _taskFromDisplayItem:item type:LookinStaticAsyncUpdateTaskTypeGroupScreenshot];
        [tasks addObject:task2];
    }];
    
    [self.modifyingUpdateProgressSignal sendNext:[RACTwoTuple tupleWithObjectsFromArray:@[@0, @0]]];
    
    @weakify(self);
    NSUInteger screenshotsTotalCount = tasks.count;
    __block NSUInteger receivedScreenshotsCount = 0;
    [[app fetchModificationPatchWithTasks:tasks] subscribeNext:^(LookinDisplayItemDetail *detail) {
        @strongify(self);
        [[LKStaticHierarchyDataSource sharedInstance] modifyWithDisplayItemDetail:detail];
        
        if (detail.groupScreenshot) {
            receivedScreenshotsCount++;
        }
        if (detail.soloScreenshot) {
            receivedScreenshotsCount++;
        }
        [self.modifyingUpdateProgressSignal sendNext:[RACTwoTuple tupleWithObjectsFromArray:@[@(receivedScreenshotsCount), @(screenshotsTotalCount)]]];
        
    } error:^(NSError * _Nullable error) {
        @strongify(self);
        NSAssert(NO, @"");
        [self.modifyingUpdateProgressSignal sendError:error];
        
    } completed:^{
        @strongify(self);
        NSAssert(screenshotsTotalCount == screenshotsTotalCount, @"");
        [self.modifyingUpdateProgressSignal sendNext:[RACTwoTuple tupleWithObjectsFromArray:@[@(screenshotsTotalCount), @(screenshotsTotalCount)]]];
    }];
}

- (LKStaticHierarchyDataSource *)dataSource {
    return [LKStaticHierarchyDataSource sharedInstance];
}

- (NSArray<LookinStaticAsyncUpdateTask *> *)makeMinimumTasksForItems:(NSArray<LookinDisplayItem *> *)items {
    NSArray<LookinStaticAsyncUpdateTask *> *tasks = [items lookin_map:^id(NSUInteger idx, LookinDisplayItem *item) {
        if (item.isUserCustom) {
            return nil;
        }
        if (item.appropriateScreenshot != nil) {
            // 已经有图像了，无需再拉取（而且既然有图像了，那么 attrs 必然也有了）
            return nil;
        }
        
        LookinStaticAsyncUpdateTask *newTask = nil;
        if (item.doNotFetchScreenshotReason == LookinFetchScreenshotPermitted) {
            // 该图层应该有图像（但是现在没有），所以应该拉取图像
            if (item.isExpandable && item.isExpanded) {
                newTask = [self _taskFromDisplayItem:item type:LookinStaticAsyncUpdateTaskTypeSoloScreenshot];
            } else {
                newTask = [self _taskFromDisplayItem:item type:LookinStaticAsyncUpdateTaskTypeGroupScreenshot];
            }
        } else {
            // 该图层确实不应该有图像
            if (item.attributesGroupList.count > 0) {
                // 有 attr 了，说明已经拉取过了，无需再次拉取
                return nil;
            } else {
                // 拉取 attr
                newTask = [self _taskFromDisplayItem:item type:LookinStaticAsyncUpdateTaskTypeNoScreenshot];
            }
        }
        if (!newTask) {
            return nil;
        }
        
        /// Client 1.0.7 & Server 1.2.7 开始支持 attrRequest 这个参数
        if (item.attributesGroupList.count == 0) {
            newTask.attrRequest = LookinDetailUpdateTaskAttrRequest_Need;
        } else {
            newTask.attrRequest = LookinDetailUpdateTaskAttrRequest_NotNeed;
        }
        
        for (LKDetailUpdateRequest *req in self.succeededRequests) {
            if ([req queryIfContainsTask:newTask]) {
                // 该 task 已经请求成功过，不再重复请求
                return nil;
            }
        }
        return newTask;
    }];
    return tasks;
}

- (void)updateForDisplayingItems {
    NSAssert(LKPreferenceManager.mainManager.fastMode.currentValue, @"");

    LKInspectableApp *app = [LKAppsManager sharedInstance].inspectingApp;
    if (!app) {
        return;
    }
    NSArray *items = [LKStaticHierarchyDataSource sharedInstance].displayingFlatItems;
    if (items.count == 0) {
        return;
    }
    NSArray<LookinStaticAsyncUpdateTask *> *newTasks = [self makeMinimumTasksForItems:items];
    if (newTasks.count == 0) {
        return;
    }
    [self sendTasks:newTasks completion:nil];
}

- (void)sendTasks:(NSArray<LookinStaticAsyncUpdateTask *> *)newTasks completion:(void (^)(void))completionBlock {
    LKInspectableApp *app = [LKAppsManager sharedInstance].inspectingApp;
    if (!app || newTasks.count == 0) {
        return;
    }
    // 相同请求不能并发，因此必须先把之前的请求先取消掉
    [self endUpdating];
    
    NSArray<LookinStaticAsyncUpdateTasksPackage *> *packages = [self _makePackagesFromTasks:newTasks];
    LKDetailUpdateRequest *request = [LKDetailUpdateRequest new];
    request.packages = packages;
    request.app = app;
    request.subscription = [RACSerialDisposable new];
    self.ongoingRequest = request;
    NSUInteger generation = self.requestGeneration;

    [self notifyTasksCountToDelegate];
    if (self.ongoingRequest != request) {
        return;
    }
    NSLog(@"AsyncUpdate - Will send %@ tasks.", @(newTasks.count));

    @weakify(self);
    request.subscription.disposable = [[app fetchHierarchyDetailWithTaskPackages:packages] subscribeNext:^(NSArray<LookinDisplayItemDetail *> *details) {
        @strongify(self);
        // 每个回调只处理自己发起的请求。更新图层时也可能同步触发另一次请求。
        for (LookinDisplayItemDetail *detail in details) {
            if (self.ongoingRequest != request) {
                return;
            }
            if (detail.failureCode == -1) {
                request.failedTasksCount += 1;
            } else {
                [self.dataSource modifyWithDisplayItemDetail:detail];
            }
            request.finishedTasksCount += 1;
        }
        if (self.ongoingRequest == request) {
            [self notifyTasksCountToDelegate];
        }
    } error:^(NSError * _Nullable error) {
        @strongify(self);
        if (self.ongoingRequest != request) {
            return;
        }
        self.ongoingRequest = nil;
        [request.subscription dispose];
        [self notifyTasksCountToDelegate];

        if ([error.domain isEqualToString:LookinErrorDomain] && error.code == LookinErrCode_Discard) {
            return;
        }
        NSString *msgTitle = NSLocalizedString(@"Request timeout, layer data transmission failed.", nil);
        NSString *msgDetail = NSLocalizedString(@"Perhaps your iOS app is paused with breakpoint in Xcode, blocked by other tasks in main thread, or moved to background state.\nToo large screenshots may also lead to this error.", nil);
        error = LookinErrorMake(msgTitle, msgDetail);
        [[RACScheduler mainThreadScheduler] afterDelay:1 schedule:^{
            // 视图可能尚未初始化，延迟显示错误，但设备或快照改变后丢弃旧提示。
            if (self.requestGeneration == generation) {
                [self.delegate detailUpdateReceivedError:error];
            }
        }];
    } completed:^{
        @strongify(self);
        if (self.ongoingRequest != request) {
            return;
        }
        BOOL finished = request.finishedTasksCount >= request.tasksTotalCount;
        if (finished) {
            [self.succeededRequests addObject:request];
        }
        // 在通知 UI 之前结束本次请求，避免重入时错误地清除新请求。
        self.ongoingRequest = nil;
        [request.subscription dispose];
        [self notifyTasksCountToDelegate];
        if (self.requestGeneration != generation || !finished) {
            return;
        }
        if (request.failedTasksCount > 0) {
            NSError *error = LookinErrorMake(NSLocalizedString(@"Some layer data failed to transmit.", nil), NSLocalizedString(@"It may be due to changes in the layer structure within the iOS app. You can try reloading the entire structure in Lookin.", nil));
            [self.delegate detailUpdateReceivedError:error];
        }
        if (self.requestGeneration == generation) {
            [LKPerformanceReporter.sharedInstance didComplete];
            if (completionBlock) {
                completionBlock();
            }
        }
    }];
}

- (void)notifyTasksCountToDelegate {
    NSUInteger totalCount = 0;

    for (LookinStaticAsyncUpdateTasksPackage *pack in self.ongoingRequest.packages) {
        totalCount += pack.tasks.count;
    }
    NSUInteger finishedCount = self.ongoingRequest.finishedTasksCount;

    NSLog(@"AsyncUpdate - notify delagate: %@/%@", @(finishedCount), @(totalCount));
    [self.delegate detailUpdateTasksTotalCount:totalCount finishedCount:finishedCount];
}

- (void)reloadSingleDisplayItem:(LookinDisplayItem *)item {
    NSArray *tasks = [LKReloadSingleItemUpdateTaskMaker makeWithItem:item];
    if (tasks.count == 0) {
        return;
    }
    [self sendTasks:tasks completion:nil];
}

- (void)reloadDisplayItemAndChildren:(LookinDisplayItem *)rootItem {
    // 先更新 rootItem 的 basis + attr + subitems
    NSArray *tasks = [LKReloadItemAndChildrenUpdateTaskMaker makeWithItem:rootItem];
    if (tasks.count == 0) {
        return;
    }
    [rootItem enumerateSelfAndChildren:^(LookinDisplayItem * _Nonnull item) {
        // 把 screenshots 以及完成的任务记录都删掉，因为稍后我们要重新拉取
        // 虽然待会儿返回的新 children 是新的 displayItem 实例，但新的 displayItem 实例的 oid 很可能没有变化，而 task 的 equal 是根据 oid 来计算的
        item.soloScreenshot = nil;
        item.groupScreenshot = nil;
        [self.succeededRequests enumerateObjectsUsingBlock:^(LKDetailUpdateRequest * _Nonnull req, NSUInteger idx, BOOL * _Nonnull stop) {
            [req removeTaskWithItem:item];
        }];
    }];
    
    [self sendTasks:tasks completion:^{
        // 更新 rootItem 以及 children 的图层详情
        [self updateAfterReloadingItemAndChildren:rootItem];
    }];
}

- (void)updateAfterReloadingItemAndChildren:(LookinDisplayItem *)rootItem {
    // 拉取 rootItem 以及 children 的 screenshots + attr
    if (LKPreferenceManager.mainManager.fastMode.currentBOOLValue) {
        [self updateForDisplayingItems];
    } else {
        NSMutableArray<LookinStaticAsyncUpdateTask *> *tasks = [NSMutableArray array];
        [rootItem enumerateSelfAndChildren:^(LookinDisplayItem * _Nonnull item) {
            if (item.isUserCustom) {
                return;
            }
            if (item.doNotFetchScreenshotReason == LookinFetchScreenshotPermitted) {
                [tasks addObject:[self _taskFromDisplayItem:item type:LookinStaticAsyncUpdateTaskTypeGroupScreenshot]];
                if (item.isExpandable) {
                    [tasks addObject:[self _taskFromDisplayItem:item type:LookinStaticAsyncUpdateTaskTypeSoloScreenshot]];
                }
            } else {
                [tasks addObject:[self _taskFromDisplayItem:item type:LookinStaticAsyncUpdateTaskTypeNoScreenshot]];
            }
        }];
        [self sendTasks:tasks completion:nil];
    }
}

- (BOOL)isUpdating {
    return self.ongoingRequest != nil;
}

@end
