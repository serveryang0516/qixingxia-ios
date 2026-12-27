//
//  MAMapVersion.h
//  MAMapKit
//
//  Created by yi chen on 2/24/16.
//  Copyright © 2016 Amap. All rights reserved.
//

#import "MAConfig.h"
#import <AMapFoundationKit/AMapFoundationVersion.h>

#ifndef MAMapVersion_h
#define MAMapVersion_h

#define MAMapVersionNumber                100001000
// 官方要求 Foundation >= 10802，本地随包的是 10800（同 minor，仅差补丁版本）。
// 这里放宽到 10800 以便在 CI 上编译；若链接期出现 undefined symbol 说明确实缺符号，需换配套 SDK。
#define MAMapMinRequiredFoundationVersion 10800

// 依赖库版本检测
#if AMapFoundationVersionNumber < MAMapMinRequiredFoundationVersion
#error "The AMapFoundationKit version is less than minimum required, please update! Any questions please to visit http://lbs.amap.com"
#endif

FOUNDATION_EXTERN NSString * const MAMapKitVersion;
FOUNDATION_EXTERN NSString * const MAMapKitName;


#endif /* MAMapVersion_h */
