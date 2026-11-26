#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
BOOL AFSameOrigin(NSURL *a,NSURL *b);
NSURLCredential *AFCheckedCredential(NSURLAuthenticationChallenge *challenge,NSURL *origin);
NSURLSession *AFSession(void);
@interface AFPlaybackTrust:NSObject<AVAssetResourceLoaderDelegate>
- (instancetype)initWithOrigin:(NSURL *)origin;
@end
