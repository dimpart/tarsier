#import <UserNotifications/UserNotifications.h>

#import <dim_flutter/DimFlutterPlugin.h>

#import "GeneratedPluginRegistrant.h"

#import "AppDelegate.h"

static NSString * const kVompCallCategory = @"VOMP_INCOMING_CALL";
static NSString * const kVompCallAcceptAction = @"VOMP_ACCEPT";
static NSString * const kVompCallRejectAction = @"VOMP_REJECT";
static NSString * const kVompActDial = @"dial";

@interface AppDelegate () <UNUserNotificationCenterDelegate>

@end

@implementation AppDelegate

- (void)registerVompCallCategory {
    UNNotificationAction *accept = [UNNotificationAction actionWithIdentifier:kVompCallAcceptAction
                                                                         title:@"Accept"
                                                                       options:UNNotificationActionOptionForeground];
    UNNotificationAction *reject = [UNNotificationAction actionWithIdentifier:kVompCallRejectAction
                                                                         title:@"Reject"
                                                                       options:UNNotificationActionOptionDestructive];
    UNNotificationCategory *category = [UNNotificationCategory categoryWithIdentifier:kVompCallCategory
                                                                              actions:@[accept, reject]
                                                                    intentIdentifiers:@[]
                                                                              options:UNNotificationCategoryOptionNone];
    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    [center setNotificationCategories:[NSSet setWithObject:category]];
}

- (BOOL)isVompCallNotification:(NSDictionary *)userInfo {
    id category = userInfo[@"aps"][@"category"];
    if ([category isKindOfClass:[NSString class]] && [category isEqualToString:kVompCallCategory]) {
        return YES;
    }
    id act = userInfo[@"act"];
    id meeting = userInfo[@"meeting"];
    return [act isKindOfClass:[NSString class]]
        && [act isEqualToString:kVompActDial]
        && [meeting isKindOfClass:[NSString class]]
        && [meeting length] > 0;
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    [self registerVompCallCategory];

    FlutterViewController* controller;
    controller = (FlutterViewController*)[self.window rootViewController];
    
    // init method channels with flutter
    DIMChannelManager *manager = [DIMChannelManager sharedInstance];
    [manager initChannels:controller.binaryMessenger];
    
    // query device token
    DIMPushNotificationController *apns = [DIMPushNotificationController sharedInstance];
    [apns application:application didFinishLaunchingWithOptions:launchOptions];
    // receive notification responses and background updates in this delegate
    [UNUserNotificationCenter currentNotificationCenter].delegate = self;
    
    [GeneratedPluginRegistrant registerWithRegistry:self];
    // Override point for customization after application launch.
    return [super application:application didFinishLaunchingWithOptions:launchOptions];
}

- (void)application:(UIApplication *)application didFailToRegisterForRemoteNotificationsWithError:(NSError *)error {
    NSLog(@"APNs didFailToRegisterForRemoteNotificationsWithError: %@", error);
    DIMPushNotificationController *apns = [DIMPushNotificationController sharedInstance];
    [apns application:application didFailToRegisterForRemoteNotificationsWithError:error];
    [super application:application didFailToRegisterForRemoteNotificationsWithError:error];
}

- (void)application:(UIApplication *)application didRegisterForRemoteNotificationsWithDeviceToken:(NSData *)deviceToken {
    NSLog(@"APNs didRegisterForRemoteNotificationsWithDeviceToken: %@", deviceToken);
    DIMPushNotificationController *apns = [DIMPushNotificationController sharedInstance];
    [apns application:application didRegisterForRemoteNotificationsWithDeviceToken:deviceToken];
    [super application:application didRegisterForRemoteNotificationsWithDeviceToken:deviceToken];
}

- (void)applicationDidBecomeActive:(UIApplication *)application {
    NSLog(@"APNs applicationDidBecomeActive");
    [super applicationDidBecomeActive:application];
    
    // query device token
    DIMPushNotificationController *apns = [DIMPushNotificationController sharedInstance];
    [apns applicationDidBecomeActive:application];
}

- (void)applicationWillResignActive:(UIApplication *)application {
    NSLog(@"APNs applicationWillResignActive");
    DIMPushNotificationController *apns = [DIMPushNotificationController sharedInstance];
    [apns applicationWillResignActive:application];
    [super applicationWillResignActive:application];
}

#pragma mark - Remote notifications

- (void)application:(UIApplication *)application didReceiveRemoteNotification:(NSDictionary *)userInfo
    fetchCompletionHandler:(void (^)(UIBackgroundFetchResult))completionHandler {
    id act = userInfo[@"act"];
    id meeting = userInfo[@"meeting"];
    if (![meeting isKindOfClass:[NSString class]] || [meeting length] == 0
            || ![act isKindOfClass:[NSString class]]) {
        // Not a VoMP push: keep the original delegate behavior.
        [super application:application didReceiveRemoteNotification:userInfo fetchCompletionHandler:completionHandler];
        return;
    }
    if (![act isEqualToString:kVompActDial]) {
        // A terminal VoMP signaling (cancel / accepted on another device /
        // reject / timeout / ...): remove the delivered incoming-call alert.
        NSLog(@"VoMP: remove call notification for meeting: %@, act: %@", meeting, act);
        UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
        [center getDeliveredNotificationsWithCompletionHandler:^(NSArray<UNNotification *> *notifications) {
            NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
            for (UNNotification *item in notifications) {
                id itemMeeting = item.request.content.userInfo[@"meeting"];
                if ([itemMeeting isKindOfClass:[NSString class]] && [itemMeeting isEqualToString:meeting]) {
                    [identifiers addObject:item.request.identifier];
                }
            }
            if (identifiers.count > 0) {
                [center removeDeliveredNotificationsWithIdentifiers:identifiers];
            }
            completionHandler(UIBackgroundFetchResultNewData);
        }];
        return;
    }
    completionHandler(UIBackgroundFetchResultNoData);
}

#pragma mark - UNUserNotificationCenterDelegate

- (void)userNotificationCenter:(UNUserNotificationCenter *)center willPresentNotification:(UNNotification *)notification withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
    NSDictionary *userInfo = notification.request.content.userInfo;
    if ([self isVompCallNotification:userInfo]) {
        // The in-app call window and ringer handle a live VoMP dial while
        // the app is in the foreground; suppress the duplicate alert.
        NSLog(@"VoMP: suppress foreground call notification: %@", userInfo);
        completionHandler(0);
        return;
    }
    DIMPushNotificationController *apns = [DIMPushNotificationController sharedInstance];
    [apns userNotificationCenter:center willPresentNotification:notification withCompletionHandler:completionHandler];
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center didReceiveNotificationResponse:(UNNotificationResponse *)response withCompletionHandler:(void (^)(void))completionHandler {
    NSDictionary *userInfo = response.notification.request.content.userInfo;
    NSString *action = response.actionIdentifier;
    if ([self isVompCallNotification:userInfo]) {
        if ([action isEqualToString:kVompCallRejectAction]) {
            // Dismiss only: do not open the UI and do not send 'reject'.
            // The caller ends by the 45s ringing timeout.
            NSLog(@"VoMP: incoming call rejected from notification: %@", userInfo);
        } else if ([action isEqualToString:kVompCallAcceptAction]) {
            // The foreground action opens the app; the offline dial arrives
            // after login and the CallController shows the call window.
            NSLog(@"VoMP: incoming call accepted from notification: %@", userInfo);
        } else {
            NSLog(@"VoMP: incoming call notification opened: %@, action: %@", userInfo, action);
        }
        completionHandler();
        return;
    }
    completionHandler();
}

@end