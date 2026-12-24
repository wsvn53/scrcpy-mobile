//
//  ScrcpyCommon.m
//  Scrcpy Remote
//
//  Created by Ethan on 6/2/25.
//

#import "ScrcpyCommon.h"
#import <Foundation/Foundation.h>

void ScrcpyUpdateStatus(enum ScrcpyStatus status, const char *message) {
    NSMutableDictionary *userInfo = [NSMutableDictionary dictionaryWithObject:@(status) forKey:@"status"];
    
    // 如果有消息，添加到 userInfo 中，并在桥接层对纯 C / 底层回调的英文状态文案做一次本地化查表
    if (message != NULL) {
        NSString *messageString = [NSString stringWithUTF8String:message];
        if (messageString.length > 0) {
            NSString *trimmed = [messageString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            NSString *localized = [[NSBundle mainBundle] localizedStringForKey:trimmed value:trimmed table:nil];
            userInfo[@"message"] = (localized.length > 0 && ![localized isEqualToString:trimmed]) ? localized : messageString;
        }
    }
    
    [[NSNotificationCenter defaultCenter] postNotificationName:ScrcpyStatusUpdatedNotificationName 
                                                        object:nil 
                                                      userInfo:userInfo];
}

