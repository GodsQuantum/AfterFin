#import "AFTransport.h"
#import <Security/Security.h>
static NSInteger AFPort(NSURL *u){return u.port?u.port.integerValue:([u.scheme.lowercaseString isEqual:@"https"]?443:80);}
BOOL AFSameOrigin(NSURL *a,NSURL *b){
    return a.host.length&&b.host.length&&!a.user&&!a.password&&!b.user&&!b.password&&
        [@[@"https",@"http"] containsObject:a.scheme.lowercaseString]&&
        [a.scheme.lowercaseString isEqual:b.scheme.lowercaseString]&&
        [a.host.lowercaseString isEqual:b.host.lowercaseString]&&AFPort(a)==AFPort(b);
}
NSURLCredential *AFCheckedCredential(NSURLAuthenticationChallenge *challenge,NSURL *origin){
    NSURLProtectionSpace *space=challenge.protectionSpace;
    if(![origin.scheme.lowercaseString isEqual:@"https"]||![space.authenticationMethod isEqual:NSURLAuthenticationMethodServerTrust]||
       ![space.host.lowercaseString isEqual:origin.host.lowercaseString]||space.port!=AFPort(origin)||challenge.previousFailureCount||!space.serverTrust)return nil;
    SecTrustRef platform=space.serverTrust;SecTrustResultType result=kSecTrustResultInvalid;
    if(SecTrustEvaluate(platform,&result)==errSecSuccess&&(result==kSecTrustResultProceed||result==kSecTrustResultUnspecified))
        return [NSURLCredential credentialForTrust:platform];
    NSMutableArray *anchors=[NSMutableArray array];
    for(NSString *name in @[@"gts-root-r4",@"isrg-root-x1"]){
        NSString *path=[[NSBundle mainBundle] pathForResource:name ofType:@"der" inDirectory:@"certificates"];
        NSData *bytes=path?[NSData dataWithContentsOfFile:path]:nil;
        SecCertificateRef cert=bytes?SecCertificateCreateWithData(NULL,(__bridge CFDataRef)bytes):NULL;
        if(cert){[anchors addObject:(__bridge id)cert];CFRelease(cert);}
    }
    if(!anchors.count)return nil;
    NSMutableArray *chain=[NSMutableArray array];
    for(CFIndex i=0;i<SecTrustGetCertificateCount(platform);i++){
        SecCertificateRef c=SecTrustGetCertificateAtIndex(platform,i);if(c)[chain addObject:(__bridge id)c];
    }
    SecPolicyRef policy=SecPolicyCreateSSL(true,(__bridge CFStringRef)origin.host);
    SecTrustRef checked=NULL;NSURLCredential *credential=nil;
    if(chain.count&&policy&&SecTrustCreateWithCertificates((__bridge CFArrayRef)chain,policy,&checked)==errSecSuccess&&checked){
        if(SecTrustSetAnchorCertificates(checked,(__bridge CFArrayRef)anchors)==errSecSuccess&&
           SecTrustSetAnchorCertificatesOnly(checked,true)==errSecSuccess&&
           SecTrustEvaluate(checked,&result)==errSecSuccess&&
           (result==kSecTrustResultProceed||result==kSecTrustResultUnspecified))credential=[NSURLCredential credentialForTrust:checked];
    }
    if(checked)CFRelease(checked);if(policy)CFRelease(policy);return credential;
}
@interface AFSessionDelegate:NSObject<NSURLSessionTaskDelegate>
@end
@implementation AFSessionDelegate
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition,NSURLCredential *))done{
    (void)session;
    if(![challenge.protectionSpace.authenticationMethod isEqual:NSURLAuthenticationMethodServerTrust]){done(NSURLSessionAuthChallengePerformDefaultHandling,nil);return;}
    NSURLCredential *credential=AFCheckedCredential(challenge,task.originalRequest.URL);
    done(credential?NSURLSessionAuthChallengeUseCredential:NSURLSessionAuthChallengeCancelAuthenticationChallenge,credential);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))done{
    (void)session;(void)response;done(AFSameOrigin(task.originalRequest.URL,request.URL)?request:nil);
}
@end
NSURLSession *AFSession(void){
    static NSURLSession *session;static dispatch_once_t once;
    dispatch_once(&once,^{
        NSURLSessionConfiguration *c=[NSURLSessionConfiguration ephemeralSessionConfiguration];c.HTTPShouldSetCookies=NO;c.URLCache=nil;c.HTTPMaximumConnectionsPerHost=3;
        session=[NSURLSession sessionWithConfiguration:c delegate:[AFSessionDelegate new] delegateQueue:nil];
    });return session;
}
@implementation AFPlaybackTrust {
    NSURL *_origin;
}
- (instancetype)initWithOrigin:(NSURL *)origin{if((self=[super init]))_origin=origin;return self;}
- (BOOL)resourceLoader:(AVAssetResourceLoader *)loader shouldWaitForResponseToAuthenticationChallenge:(NSURLAuthenticationChallenge *)challenge{
    (void)loader;
    if(![challenge.protectionSpace.authenticationMethod isEqual:NSURLAuthenticationMethodServerTrust])return NO;
    NSURLCredential *credential=AFCheckedCredential(challenge,_origin);
    if(credential)[challenge.sender useCredential:credential forAuthenticationChallenge:challenge];
    else [challenge.sender cancelAuthenticationChallenge:challenge];
    return YES;
}
@end
