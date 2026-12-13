#import <Foundation/Foundation.h>

// Called only in the isolated spot reader process.
NSDictionary<NSString *, id> * _Nonnull ASReadSpectroKit(BOOL measure, NSString * _Nullable displayType);
