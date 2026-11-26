#import "AFLocalization.h"
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <netinet/in.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import "NFDownloadManager.h"
#import "NFDownloadsController.h"
#import "AFTransport.h"
#import <CommonCrypto/CommonDigest.h>

static NSString *NFServer;
static NSString *NFToken;
static NSString *NFUser;
static NSString *NFAccountName;
static NSCache *NFImageCache;

/*
 * Cache poster condivisa. Su 512 MB di RAM serve un limite
 * (costo = byte decodificati); NSCache si svuota anche da sola
 * sotto pressione, il memory warning lo fa subito.
 */
static NSCache *NFSharedImageCache(void) {
    if (!NFImageCache) {
        NFImageCache = [[NSCache alloc] init];
        NFImageCache.totalCostLimit = 24 * 1024 * 1024;

        [[NSNotificationCenter defaultCenter]
            addObserverForName:
                UIApplicationDidReceiveMemoryWarningNotification
            object:nil queue:[NSOperationQueue mainQueue]
            usingBlock:^(NSNotification *note) {
                [NFImageCache removeAllObjects];
            }];
    }
    return NFImageCache;
}

static NSUInteger NFImageCost(UIImage *image) {
    return (NSUInteger)(image.size.width * image.scale *
                        image.size.height * image.scale * 4);
}

/*
 * Scelta sottotitoli quando l'utente non ne indica una per il
 * singolo item: -1 = disattivati (default), nil = decide Jellyfin.
 * Una traccia specifica non si ricorda: gli indici cambiano tra file.
 */
static NSString * const NFSubtitleModeKey = @"NineFin.SubtitleMode";

static NSNumber *NFDefaultSubtitleChoice(void) {
    NSNumber *mode=[[NSUserDefaults standardUserDefaults] objectForKey:NFSubtitleModeKey];
    return !mode || mode.integerValue==-2 ? nil : @(-1);
}

static NSInteger NFStreamingBitrate(void) {
    NSInteger b = [[NSUserDefaults standardUserDefaults]
        integerForKey:@"NineFin.StreamingBitrate"];

    return (b==800000||b==1500000||b==2500000||b==4000000||b==6000000||b==8000000)?b:4000000;
}


static NSInteger AFPlaybackMode(void){
    NSNumber *v=[[NSUserDefaults standardUserDefaults] objectForKey:@"AfterFin.PlaybackMode"];
    NSInteger m=v?v.integerValue:1;return m>=0&&m<=3?m:1;
}
static NSString *AFModeTitle(NSInteger mode){
    switch(mode){
        case 0:return AFText(@"Automatic playback");
        case 2:return AFText(@"Direct play");
        case 3:return AFText(@"Remux (direct stream)");
        default:return AFText(@"Compatible H.264");
    }
}
static NSDictionary *AFCodecLimit(NSString *property,NSString *value){
    return @{@"Condition":@"LessThanEqual",@"Property":property,@"Value":value,@"IsRequired":@NO};
}
static NSDictionary *AFDeviceProfile(NSInteger mode,BOOL subtitles){
    NSMutableArray *sub=[NSMutableArray array];
    if(subtitles)for(NSString *format in @[@"srt",@"subrip",@"ass",@"ssa",@"pgs",@"pgssub",@"dvdsub",@"dvbsub",@"vtt",@"webvtt",@"mov_text",@"smi",@"ttml"])
        [sub addObject:@{@"Format":format,@"Method":@"Encode"}];
    return @{@"Name":@"AfterFin iOS 9 (ARMv7)",
        @"MaxStreamingBitrate":@(NFStreamingBitrate()),@"MaxStaticBitrate":@(NFStreamingBitrate()),
        @"DirectPlayProfiles":mode==1?@[]:@[
            @{@"Container":@"mp4,m4v,mov",@"Type":@"Video",@"VideoCodec":@"h264",@"AudioCodec":@"aac"},
            @{@"Container":@"mp3,m4a,aac",@"Type":@"Audio",@"AudioCodec":@"mp3,aac"}],
        @"TranscodingProfiles":@[
            @{@"Container":@"ts",@"Type":@"Video",@"VideoCodec":@"h264",@"AudioCodec":@"aac",@"Protocol":@"hls",@"Context":@"Streaming",@"MaxAudioChannels":@"2"},
            @{@"Container":@"mp3",@"Type":@"Audio",@"AudioCodec":@"mp3",@"Protocol":@"http",@"Context":@"Streaming"}],
        @"CodecProfiles":@[
            @{@"Type":@"Video",@"Codec":@"h264",@"Conditions":@[
                AFCodecLimit(@"VideoLevel",@"31"),AFCodecLimit(@"Width",@"1280"),AFCodecLimit(@"Height",@"720"),AFCodecLimit(@"VideoFramerate",@"30"),AFCodecLimit(@"VideoBitDepth",@"8")]},
            @{@"Type":@"Audio",@"Codec":@"aac",@"Conditions":@[AFCodecLimit(@"AudioChannels",@"2")]}],
        @"SubtitleProfiles":sub};
}

static BOOL NFHomeRailEnabled(NSInteger kind) {
    if (kind < 0 || kind > 3) return NO;

    NSString *key = [NSString stringWithFormat:
        @"NineFin.Home.%ld", (long)kind];

    id value = [[NSUserDefaults standardUserDefaults]
        objectForKey:key];

    // Home compatta alla prima installazione.
    return value ? [value boolValue] : (kind < 2);
}

static OSStatus NFSessionSaveStatus = errSecSuccess;


static UIColor *NFBG(void) {
    return [UIColor colorWithRed:0.035 green:0.055 blue:0.078 alpha:1];
}
static UIColor *NFPanel(void) {
    return [UIColor colorWithRed:0.075 green:0.105 blue:0.145 alpha:1];
}
static UIColor *NFAccent(void) {
    return [UIColor colorWithRed:0.40 green:0.86 blue:0.80 alpha:1];
}
static UIColor *NFSecondary(void) {
    return [UIColor colorWithRed:0.63 green:0.69 blue:0.76 alpha:1];
}


typedef void (^NFResult)(id result, NSError *error);

static BOOL NFNetworkRouteAvailable(void) {
    struct sockaddr_in zeroAddress;
    memset(&zeroAddress, 0, sizeof(zeroAddress));

    zeroAddress.sin_len =
        sizeof(zeroAddress);

    zeroAddress.sin_family =
        AF_INET;

    SCNetworkReachabilityRef reachability =
        SCNetworkReachabilityCreateWithAddress(
            NULL,
            (const struct sockaddr *)&zeroAddress);

    if (!reachability)
        return NO;

    SCNetworkReachabilityFlags flags = 0;

    BOOL gotFlags =
        SCNetworkReachabilityGetFlags(
            reachability,
            &flags);

    CFRelease(reachability);

    if (!gotFlags)
        return NO;

    BOOL reachable =
        (flags &
         kSCNetworkReachabilityFlagsReachable)
            != 0;

    BOOL connectionRequired =
        (flags &
         kSCNetworkReachabilityFlagsConnectionRequired)
            != 0;

    return reachable && !connectionRequired;
}


static NSString *NFDevice(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSString *v = [d stringForKey:@"NineFinDeviceId"];
    if (!v.length) {
        v = [[NSUUID UUID] UUIDString];
        [d setObject:v forKey:@"NineFinDeviceId"];
        [d synchronize];
    }
    return v;
}


static NSString *NFCleanServer(NSString *value) {
    NSString *url = [value
        stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];

    while ([url hasSuffix:@"/"])
        url = [url substringToIndex:url.length - 1];

    return url;
}

static NSArray *NFServerList(void) {
    id stored = [[NSUserDefaults standardUserDefaults]
        objectForKey:@"NineFin.Servers"];

    if (![stored isKindOfClass:[NSArray class]])
        return @[];

    NSMutableArray *servers = [NSMutableArray array];

    for (id entry in stored) {
        if ([entry isKindOfClass:[NSString class]] &&
            [entry length] &&
            ![servers containsObject:entry])
            [servers addObject:entry];
    }
    return servers;
}

static void NFRememberServer(NSString *value) {
    NSString *server = NFCleanServer(value);
    NSURL *url = [NSURL URLWithString:server];

    if (!url.host.length ||
        !([url.scheme.lowercaseString isEqualToString:@"http"] ||
          [url.scheme.lowercaseString isEqualToString:@"https"]))
        return;

    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSMutableArray *servers = [NFServerList() mutableCopy];

    if (![servers containsObject:server]) {
        [servers addObject:server];
        [d setObject:servers forKey:@"NineFin.Servers"];
    }

    if (![d stringForKey:@"NineFin.DefaultServer"])
        [d setObject:server forKey:@"NineFin.DefaultServer"];

    [d synchronize];
}

static NSDictionary *NFKeychainQueryForAccount(NSString *account) {
    return @{
        (__bridge id)kSecClass:
            (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService:
            @"com.godsquantum.afterfin.session",
        (__bridge id)kSecAttrAccount: account ?: @""
    };
}

static NSDictionary *NFReadSession(NSString *account) {
    if (!account.length) return nil;

    NSMutableDictionary *query =
        [NFKeychainQueryForAccount(account) mutableCopy];

    query[(__bridge id)kSecReturnData] = @YES;
    query[(__bridge id)kSecMatchLimit] =
        (__bridge id)kSecMatchLimitOne;

    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching(
        (__bridge CFDictionaryRef)query, &result);

    if (status != errSecSuccess || !result)
        return nil;

    NSData *data = CFBridgingRelease(result);

    id session = [NSJSONSerialization
        JSONObjectWithData:data options:0 error:NULL];

    return [session isKindOfClass:[NSDictionary class]]
        ? session : nil;
}


static NSString *NFCredentialsAccount(NSString *server){return [NFCleanServer(server) stringByAppendingString:@"|credentials"];}
static NSString *NFProfileKey(NSString *server,NSString *user){
    if(!server.length||!user.length)return nil;
    return [NSString stringWithFormat:@"profile|%@|%@",NFCleanServer(server),user];
}
static NSArray *NFProfiles(void){
    id raw=[[NSUserDefaults standardUserDefaults] objectForKey:@"AfterFin.Profiles.v1"];
    NSMutableArray *result=[NSMutableArray array];NSMutableSet *keys=[NSMutableSet set];
    if([raw isKindOfClass:[NSArray class]])for(id p in raw){
        if(![p isKindOfClass:[NSDictionary class]])continue;
        NSString *server=p[@"server"],*user=p[@"user"];
        if(![server isKindOfClass:[NSString class]]||![user isKindOfClass:[NSString class]]||!user.length)continue;
        NSURL *u=[NSURL URLWithString:server];
        if(!u.host.length||u.user||u.password||![@[@"http",@"https"] containsObject:u.scheme.lowercaseString])continue;
        NSString *key=NFProfileKey(server,user);if([keys containsObject:key])continue;
        [keys addObject:key];[result addObject:@{@"server":server,@"user":user,@"name":[p[@"name"] isKindOfClass:[NSString class]]?p[@"name"]:@"",@"key":key}];
    }
    return result;
}
static NSDictionary *NFProfileSession(NSString *server,NSString *user){
    NSDictionary *v=NFReadSession(NFProfileKey(server,user));
    if([v[@"server"] isEqual:server]&&[v[@"user"] isEqual:user]&&[v[@"token"] isKindOfClass:[NSString class]]&&[v[@"token"] length])return v;
    v=NFReadSession(server);
    return [v[@"server"] isEqual:server]&&[v[@"user"] isEqual:user]&&[v[@"token"] isKindOfClass:[NSString class]]&&[v[@"token"] length]?v:nil;
}
static NSDictionary *NFLoginCredentials(NSString *server){
    NSDictionary *old=NFReadSession(NFCredentialsAccount(server));
    return [old[@"username"] isKindOfClass:[NSString class]]?@{@"username":old[@"username"]}:nil;
}
static void NFRememberProfile(NSString *server,NSString *user,NSString *name){
    NSString *key=NFProfileKey(server,user);if(!key)return;
    NSMutableArray *profiles=[NFProfiles() mutableCopy];
    NSUInteger index=[profiles indexOfObjectPassingTest:^BOOL(NSDictionary *p,NSUInteger idx,BOOL *stop){(void)idx;(void)stop;return [p[@"key"] isEqual:key];}];
    NSDictionary *entry=@{@"server":server,@"user":user,@"name":name?:@"",@"key":key};
    if(index==NSNotFound)[profiles addObject:entry];else profiles[index]=entry;
    NSUserDefaults *d=[NSUserDefaults standardUserDefaults];[d setObject:profiles forKey:@"AfterFin.Profiles.v1"];
    [d setObject:key forKey:@"AfterFin.ActiveProfile"];[d setObject:server forKey:@"NineFin.Server"];[d synchronize];
}
static void NFSave(void){
    if(!NFServer.length||!NFToken.length||!NFUser.length)return;
    NFServer=NFCleanServer(NFServer);NFRememberServer(NFServer);
    NSString *key=NFProfileKey(NFServer,NFUser);
    NSDictionary *session=@{@"server":NFServer,@"user":NFUser,@"token":NFToken,@"name":NFAccountName?:@""};
    NSData *data=[NSJSONSerialization dataWithJSONObject:session options:0 error:NULL];if(!data)return;
    NSMutableDictionary *query=[NFKeychainQueryForAccount(key) mutableCopy];
    NSDictionary *attrs=@{(__bridge id)kSecValueData:data,(__bridge id)kSecAttrAccessible:(__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly};
    OSStatus status=SecItemUpdate((__bridge CFDictionaryRef)query,(__bridge CFDictionaryRef)attrs);
    if(status==errSecItemNotFound){[query addEntriesFromDictionary:attrs];status=SecItemAdd((__bridge CFDictionaryRef)query,NULL);}
    NFSessionSaveStatus=status;
    if(status==errSecSuccess&&!([NFReadSession(key)[@"token"] isEqual:NFToken]))NFSessionSaveStatus=errSecDecode;
    if(NFSessionSaveStatus==errSecSuccess){
        NFRememberProfile(NFServer,NFUser,NFAccountName);
        /* Legacy token is retained for rollback; logout removes only the matching owner. */
        SecItemDelete((__bridge CFDictionaryRef)NFKeychainQueryForAccount(NFCredentialsAccount(NFServer)));
    }
}
static BOOL NFActivateProfile(NSDictionary *profile){
    NSDictionary *v=NFProfileSession(profile[@"server"],profile[@"user"]);if(!v)return NO;
    NFServer=[v[@"server"] copy];NFUser=[v[@"user"] copy];NFToken=[v[@"token"] copy];
    NFAccountName=[profile[@"name"] length]?[profile[@"name"] copy]:[v[@"name"] copy];
    NFRememberProfile(NFServer,NFUser,NFAccountName);return YES;
}
static void NFActivateServer(NSString *value){
    NSString *server=NFCleanServer(value),*active=[[NSUserDefaults standardUserDefaults] stringForKey:@"AfterFin.ActiveProfile"];
    for(NSDictionary *p in NFProfiles())if([p[@"server"] isEqual:server]&&[p[@"key"] isEqual:active]&&NFActivateProfile(p))return;
    for(NSDictionary *p in NFProfiles())if([p[@"server"] isEqual:server]&&NFActivateProfile(p))return;
    NFServer=server;NFToken=nil;NFUser=nil;NFAccountName=nil;
    NSDictionary *v=NFReadSession(server);
    if([v[@"token"] isKindOfClass:[NSString class]]&&[v[@"user"] isKindOfClass:[NSString class]]&&[v[@"token"] length]&&[v[@"user"] length]){
        NFToken=v[@"token"];NFUser=v[@"user"];NFAccountName=NFLoginCredentials(server)[@"username"]?:@"";
        NFSave();
    }
    if(server.length)[[NSUserDefaults standardUserDefaults] setObject:server forKey:@"NineFin.Server"];
}
static void NFRestore(void){
    NSUserDefaults *d=[NSUserDefaults standardUserDefaults];NSString *active=[d stringForKey:@"AfterFin.ActiveProfile"];
    for(NSDictionary *p in NFProfiles())if([p[@"key"] isEqual:active]&&NFActivateProfile(p))return;
    if(!NFServerList().count){
        NSDictionary *old=NFReadSession(@"jellyfin");
        if([old[@"server"] isKindOfClass:[NSString class]]&&[old[@"token"] isKindOfClass:[NSString class]]&&[old[@"user"] isKindOfClass:[NSString class]]){
            NFServer=old[@"server"];NFToken=old[@"token"];NFUser=old[@"user"];NFAccountName=@"";
            NFSave();if(NFSessionSaveStatus==errSecSuccess)SecItemDelete((__bridge CFDictionaryRef)NFKeychainQueryForAccount(@"jellyfin"));return;
        }
    }
    NSArray *servers=NFServerList();NSString *selected=[d stringForKey:@"NineFin.DefaultServer"];
    if(![servers containsObject:selected])selected=servers.firstObject;if(selected.length)NFActivateServer(selected);
}
static void NFLogout(void){
    NSString *key=NFProfileKey(NFServer,NFUser);
    if(key){
        SecItemDelete((__bridge CFDictionaryRef)NFKeychainQueryForAccount(key));
        NSDictionary *old=NFReadSession(NFServer);if([old[@"user"] isEqual:NFUser])SecItemDelete((__bridge CFDictionaryRef)NFKeychainQueryForAccount(NFServer));
        NSMutableArray *profiles=[NFProfiles() mutableCopy];NSIndexSet *matches=[profiles indexesOfObjectsPassingTest:^BOOL(NSDictionary *p,NSUInteger idx,BOOL *stop){(void)idx;(void)stop;return [p[@"key"] isEqual:key];}];
        [profiles removeObjectsAtIndexes:matches];NSUserDefaults *d=[NSUserDefaults standardUserDefaults];
        [d setObject:profiles forKey:@"AfterFin.Profiles.v1"];[d removeObjectForKey:@"AfterFin.ActiveProfile"];[d synchronize];
    }
    NFToken=nil;NFUser=nil;NFAccountName=nil;
}
static void NFLogoutForgettingCredentials(void){NFLogout();}
static BOOL NFDownloadBelongsToActiveProfile(NSDictionary *meta){
    return NFServer.length&&NFUser.length&&[meta[@"server"] isEqual:NFServer]&&[meta[@"user"] isEqual:NFUser];
}
BOOL AFDownloadVisible(NSString *filename){
    if(!filename.length)return NO;
    NSDictionary *meta=[[NSUserDefaults standardUserDefaults] dictionaryForKey:[@"NineFin.DownloadMeta." stringByAppendingString:filename]];
    return NFDownloadBelongsToActiveProfile(meta);
}
static NSString *NFScopeDownloadKey(NSString *legacy,NSString *itemId){
    if(!NFServer.length||!NFUser.length||!itemId.length)return @"";
    NSDictionary *defaults=[[NSUserDefaults standardUserDefaults] dictionaryRepresentation];
    NSString *prefix=[NSString stringWithFormat:@"NineFin.DownloadMeta.%@.",legacy];
    for(NSString *key in defaults)if([key hasPrefix:prefix]&&[defaults[key] isKindOfClass:[NSDictionary class]]&&NFDownloadBelongsToActiveProfile(defaults[key])&&[defaults[key][@"itemId"] isEqual:itemId])return legacy;
    NSData *data=[NFProfileKey(NFServer,NFUser) dataUsingEncoding:NSUTF8StringEncoding];unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes,(CC_LONG)data.length,digest);NSMutableString *hash=[NSMutableString string];for(int i=0;i<16;i++)[hash appendFormat:@"%02x",digest[i]];
    return [NSString stringWithFormat:@"af_%@__%@",hash,itemId];
}

static NSURL *NFURL(NSString *path) {
    if ([path hasPrefix:@"media:"])
        path = [path substringFromIndex:6];

    if ([path hasPrefix:@"http://"] ||
        [path hasPrefix:@"https://"])
        return [NSURL URLWithString:path];

    NSString *base = NFServer ?: @"";
    while ([base hasSuffix:@"/"])
        base = [base substringToIndex:base.length - 1];

    if (![path hasPrefix:@"/"])
        path = [@"/" stringByAppendingString:path];

    return [NSURL URLWithString:
        [base stringByAppendingString:path]];
}

/*
 * Header MediaBrowser unico per richieste normali e job persistiti.
 * Versione letta dal bundle, nome dispositivo dal modello reale.
 */
static NSString *NFAuthorizationValue(NSString *token) {
    static NSString *prefix = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *version = [[NSBundle mainBundle]
            objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        UIDevice *device = [UIDevice currentDevice];
        NSString *name = [NSString stringWithFormat:@"%@ iOS %@",
            device.model ?: @"iOS", device.systemVersion ?: @"9"];
        name = [name stringByReplacingOccurrencesOfString:@"\""
            withString:@""];
        prefix = [NSString stringWithFormat:
            @"MediaBrowser Client=\"AfterFin\", "
             "Device=\"%@\", DeviceId=\"%@\", Version=\"%@\"",
            name, NFDevice(), version.length ? version : @"0"];
    });

    if (!token.length) return prefix;
    return [prefix stringByAppendingFormat:@", Token=\"%@\"", token];
}

static void NFHeaders(NSMutableURLRequest *r) {
    [r setValue:NFAuthorizationValue(NFToken)
        forHTTPHeaderField:@"Authorization"];
    [r setValue:@"application/json"
        forHTTPHeaderField:@"Accept"];
}


#pragma mark - Persistent download authentication

/*
 * Ricostruisce una richiesta di download dopo un relaunch.
 *
 * Nessun token viene letto dal manifest.
 * Il token arriva esclusivamente dal Keychain del
 * server a cui appartiene il job.
 *
 * La funzione è predisposta per la futura FIFO logica.
 */
static NSMutableURLRequest * __attribute__((unused))
NFRequestForPersistedDownloadJob(
    NSDictionary *job) {

    if (![job isKindOfClass:[NSDictionary class]])
        return nil;

    NSString *requestURL =
        job[@"requestURL"];

    NSString *storageKey =
        job[@"itemId"];

    if (![requestURL isKindOfClass:[NSString class]] ||
        !requestURL.length ||
        ![storageKey isKindOfClass:[NSString class]] ||
        !storageKey.length) {

        return nil;
    }

    NSURLComponents *components =
        [NSURLComponents
            componentsWithString:requestURL];

    NSURL *url =
        components.URL;

    if (!url || !components.host.length)
        return nil;

    NSString *scheme =
        components.scheme.lowercaseString;

    if (!([scheme isEqualToString:@"http"] ||
          [scheme isEqualToString:@"https"]))
        return nil;

    /*
     * Un job di download non deve incorporare
     * credenziali, query o fragment.
     */
    if (components.user.length ||
        components.password.length ||
        components.percentEncodedQuery.length ||
        components.percentEncodedFragment.length) {

        return nil;
    }

    /*
     * Cerchiamo il server esatto tra quelli
     * configurati in NineFin.
     */
    NSString *matchedServer = nil;
    NSString *matchedItemId = nil;

    for (NSString *savedServer in NFServerList()) {

        if (![savedServer
                isKindOfClass:[NSString class]])
            continue;

        NSString *base =
            NFCleanServer(savedServer);

        while ([base hasSuffix:@"/"]) {
            base =
                [base substringToIndex:
                    base.length - 1];
        }

        NSString *prefix =
            [base stringByAppendingString:
                @"/Items/"];

        if (![requestURL hasPrefix:prefix])
            continue;

        NSString *tail =
            [requestURL substringFromIndex:
                prefix.length];

        NSArray *parts =
            [tail componentsSeparatedByString:@"/"];

        if (parts.count != 2 ||
            ![parts[1] isEqualToString:@"Download"])
            continue;

        NSString *jellyfinItemId =
            parts[0];

        if (!jellyfinItemId.length)
            continue;

        matchedServer = base;
        matchedItemId = jellyfinItemId;
        break;
    }

    if (!matchedServer.length ||
        !matchedItemId.length) {

        NSLog(
            @"NineFin persistent job: server/item mismatch");

        return nil;
    }

    /*
     * Non usiamo NFToken globale:
     * un altro server potrebbe essere selezionato.
     */
    NSString *filename=job[@"filename"];
    if(![filename isKindOfClass:[NSString class]]||!filename.length)return nil;
    NSDictionary *meta=[[NSUserDefaults standardUserDefaults] dictionaryForKey:[@"NineFin.DownloadMeta." stringByAppendingString:filename]];
    if(![meta[@"server"] isEqual:matchedServer]||![meta[@"itemId"] isEqual:matchedItemId]||![meta[@"user"] isKindOfClass:[NSString class]])return nil;
    NSDictionary *session=NFProfileSession(matchedServer,meta[@"user"]);

    NSString *token =
        session[@"token"];

    if (![token isKindOfClass:[NSString class]] ||
        !token.length) {

        NSLog(
            @"NineFin persistent job: "
             "Keychain session unavailable");

        return nil;
    }

    /*
     * Stesso formato MediaBrowser utilizzato
     * dalle richieste normali di NineFin.
     */
    NSString *authorization = NFAuthorizationValue(token);

    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:url];

    request.HTTPMethod = @"GET";
    request.timeoutInterval = 60.0;
    request.cachePolicy =
        NSURLRequestReloadIgnoringLocalCacheData;

    [request setValue:authorization
        forHTTPHeaderField:@"Authorization"];

    [request setValue:
        @"video/*,audio/*,application/octet-stream,*/*"
        forHTTPHeaderField:@"Accept"];

    /*
     * Non logghiamo mai Authorization o il token.
     */
    NSLog(
        @"NineFin persistent job: "
         "authenticated request ready");

    return request;
}


static void NFRequest(NSString *path, NSString *method,
                      NSDictionary *body, NFResult completion) {
    /*
     * Copia locale: un 401 concorrente può azzerare NFToken
     * sul main thread mentre questa callback gira in background.
     */
    NSString *requestToken = [NFToken copy];
    NSString *requestServer=[NFServer copy],*requestUser=[NFUser copy];
    if(!AFSameOrigin(NFURL(path),[NSURL URLWithString:requestServer])){
        if(completion)completion(nil,[NSError errorWithDomain:@"AfterFin.Origin" code:400 userInfo:@{NSLocalizedDescriptionKey:@"Invalid server origin"}]);return;
    }

    NSMutableURLRequest *r =
        [NSMutableURLRequest requestWithURL:NFURL(path)];

    r.HTTPMethod = method;
    r.timeoutInterval = 25;
    NFHeaders(r);

    if (body) {
        r.HTTPBody = [NSJSONSerialization
            dataWithJSONObject:body options:0 error:NULL];
        [r setValue:@"application/json"
            forHTTPHeaderField:@"Content-Type"];
    }

    [[AFSession()
        dataTaskWithRequest:r
        completionHandler:^(NSData *data, NSURLResponse *response,
                            NSError *networkError) {

        NSHTTPURLResponse *http =
            (NSHTTPURLResponse *)response;

        NSInteger status = http.statusCode;
        NSError *error = networkError;
        id result = nil;

        if (!error && status >= 400) {
            NSString *details = data.length
                ? [[NSString alloc] initWithData:data
                    encoding:NSUTF8StringEncoding]
                : @"";

            if (!details) details = @"";

            if (requestToken.length) {
                details = [details
                    stringByReplacingOccurrencesOfString:requestToken
                    withString:@"[REDACTED]"];
            }

            if (details.length > 350)
                details = [details substringToIndex:350];

            NSString *endpoint =
                [[path componentsSeparatedByString:@"?"]
                    firstObject];

            NSString *message = [NSString stringWithFormat:
                @"%@ %@\nHTTP %ld\n%@",
                method, endpoint, (long)status, details];

            error = [NSError errorWithDomain:@"NineFin.HTTP"
                code:status
                userInfo:@{
                    NSLocalizedDescriptionKey: message
                }];
        }

        if (!error && data.length) {
            result = [NSJSONSerialization
                JSONObjectWithData:data options:0 error:&error];
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            if(![(NFServer?:@"") isEqual:(requestServer?:@"")]||![(NFUser?:@"") isEqual:(requestUser?:@"")]||![(NFToken?:@"") isEqual:(requestToken?:@"")]){
                if(completion)completion(nil,[NSError errorWithDomain:@"AfterFin.ProfileChanged" code:499 userInfo:@{NSLocalizedDescriptionKey:@"Profile changed"}]);return;
            }
            if (completion) completion(result, error);
        });
    }] resume];
}


static NSArray * __attribute__((unused))
NFPendingOfflineSyncEntries(void) {

    NSDictionary *all =
        [[NSUserDefaults standardUserDefaults]
            dictionaryRepresentation];

    NSMutableArray *entries =
        [NSMutableArray array];

    NSString *prefix =
        @"NineFin.DownloadMeta.";

    for (NSString *key in all) {

        if (![key hasPrefix:prefix])
            continue;

        id value = all[key];

        if (![value isKindOfClass:
                [NSDictionary class]])
            continue;

        NSDictionary *meta =
            (NSDictionary *)value;

        if (![meta[@"offlineDirty"] boolValue])
            continue;

        [entries addObject:@{
            @"key": key,
            @"meta": meta
        }];
    }

    return entries;
}


static void __attribute__((unused))
NFClearOfflinePending(NSString *key, id syncedUpdatedAt) {

    if (!key.length)
        return;

    NSUserDefaults *defaults =
        [NSUserDefaults standardUserDefaults];

    NSDictionary *old =
        [defaults dictionaryForKey:key];

    if (![old isKindOfClass:
            [NSDictionary class]])
        return;

    /*
     * Una riproduzione offline ha aggiornato il record mentre la
     * richiesta era in volo: resta pending per il giro successivo.
     */
    id current = old[@"offlineUpdatedAt"];
    if (current && syncedUpdatedAt &&
        ![current isEqual:syncedUpdatedAt]) {
        NSLog(@"NineFin offline sync: newer local progress kept");
        return;
    }

    // File già eliminato: il record serviva solo per la sync.
    if ([old[@"orphaned"] boolValue]) {
        [defaults removeObjectForKey:key];
        [defaults synchronize];
        return;
    }

    NSMutableDictionary *meta =
        [old mutableCopy];


    [meta removeObjectForKey:
        @"offlineDirty"];

    [meta removeObjectForKey:
        @"offlinePositionTicks"];

    [meta removeObjectForKey:
        @"offlinePlayed"];

    [meta removeObjectForKey:
        @"offlineUpdatedAt"];

    [defaults setObject:meta
        forKey:key];

    [defaults synchronize];
}



static void __attribute__((unused))
NFOfflineSyncOne(
    NSDictionary *entry,
    void (^completion)(BOOL synced, BOOL resolved)) {

    if (![entry isKindOfClass:
            [NSDictionary class]]) {

        if (completion)
            completion(NO, NO);

        return;
    }


    NSString *key =
        entry[@"key"];

    NSDictionary *meta =
        entry[@"meta"];

    if (![key isKindOfClass:
            [NSString class]] ||
        ![meta isKindOfClass:
            [NSDictionary class]]) {

        if (completion)
            completion(NO, NO);

        return;
    }


    NSString *itemId =
        meta[@"itemId"];

    NSString *server =
        meta[@"server"];

    NSString *user =
        meta[@"user"];


    /*
     * Sicurezza:
     * un pending viene sincronizzato SOLO
     * con lo stesso server e lo stesso utente
     * che hanno creato il download.
     *
     * I download legacy privi di "user"
     * restano pending e non vengono spediti
     * sull'account sbagliato.
     */
    BOOL sameServer =
        [server isKindOfClass:
            [NSString class]] &&
        server.length &&
        [server isEqualToString:NFServer];

    BOOL sameUser=[user isKindOfClass:[NSString class]]&&[user isEqualToString:NFUser];

    if (!itemId.length ||
        !sameServer ||
        !sameUser) {

        NSLog(
            @"NineFin offline sync skipped: "
             @"identity mismatch for %@",
            itemId ?: @"<no item>");

        if (completion)
            completion(NO, NO);

        return;
    }


    long long localTicks =
        [meta[@"offlinePositionTicks"]
            longLongValue];

    BOOL localPlayed =
        [meta[@"offlinePlayed"]
            boolValue];


    /*
     * Prima leggiamo lo stato corrente
     * dell'item dal server.
     */
    NSString *itemPath =
        [NSString stringWithFormat:
            @"/Users/%@/Items/%@",
            NFUser,
            itemId];

    NFRequest(
        itemPath,
        @"GET",
        nil,
        ^(id result, NSError *error) {

        if (error ||
            ![result isKindOfClass:
                [NSDictionary class]]) {

            NSLog(
                @"NineFin offline sync GET failed "
                 @"for %@: %@",
                itemId,
                error);

            if (completion)
                completion(NO, NO);

            return;
        }


        NSDictionary *userData = nil;

        id rawUserData =
            result[@"UserData"];

        if ([rawUserData isKindOfClass:
                [NSDictionary class]]) {

            userData =
                (NSDictionary *)rawUserData;

        } else {

            userData = @{};
        }


        BOOL serverPlayed =
            [userData[@"Played"]
                boolValue];

        long long serverTicks =
            [userData[@"PlaybackPositionTicks"]
                longLongValue];


        NSLog(
            @"NineFin offline sync %@: "
             @"local=%lld server=%lld "
             @"localPlayed=%d serverPlayed=%d",
            itemId,
            localTicks,
            serverTicks,
            localPlayed,
            serverPlayed);


        /*
         * Server già completato:
         * il pending non serve più.
         */
        if (serverPlayed) {

            NFClearOfflinePending(key, meta[@"offlineUpdatedAt"]);

            if (completion)
                completion(NO, YES);

            return;
        }


        /*
         * Fine naturale avvenuta offline.
         */
        if (localPlayed) {

            NSString *playedPath =
                [NSString stringWithFormat:
                    @"/UserPlayedItems/%@",
                    itemId];

            NFRequest(
                playedPath,
                @"POST",
                nil,
                ^(id playedResult,
                  NSError *playedError) {

                (void)playedResult;

                if (!playedError) {

                    NSLog(
                        @"NineFin offline sync %@: "
                         @"marked played",
                        itemId);

                    NFClearOfflinePending(key, meta[@"offlineUpdatedAt"]);

                    if (completion)
                        completion(YES, NO);

                    return;
                }


                /*
                 * Stesso fallback legacy
                 * già usato dal player NineFin.
                 */
                if (playedError.code == 404) {

                    NSString *legacyPath =
                        [NSString stringWithFormat:
                            @"/Users/%@/PlayedItems/%@",
                            NFUser,
                            itemId];

                    NFRequest(
                        legacyPath,
                        @"POST",
                        nil,
                        ^(id legacyResult,
                          NSError *legacyError) {

                        (void)legacyResult;

                        if (!legacyError) {

                            NSLog(
                                @"NineFin offline sync %@: "
                                 @"marked played legacy",
                                itemId);

                            NFClearOfflinePending(key, meta[@"offlineUpdatedAt"]);

                            if (completion)
                                completion(YES, NO);

                        } else {

                            NSLog(
                                @"NineFin offline sync "
                                 @"legacy MarkPlayed "
                                 @"failed for %@: %@",
                                itemId,
                                legacyError);

                            if (completion)
                                completion(NO, NO);
                        }
                    });

                    return;
                }


                NSLog(
                    @"NineFin offline sync "
                     @"MarkPlayed failed for %@: %@",
                    itemId,
                    playedError);

                if (completion)
                    completion(NO, NO);
            });

            return;
        }


        /*
         * Nessun progresso valido da spedire.
         */
        if (localTicks <= 0) {

            NFClearOfflinePending(key, meta[@"offlineUpdatedAt"]);

            if (completion)
                completion(NO, YES);

            return;
        }


        /*
         * Regola fondamentale:
         * MAI riportare Jellyfin indietro.
         */
        if (serverTicks >= localTicks) {

            NSLog(
                @"NineFin offline sync %@: "
                 @"server already ahead",
                itemId);

            NFClearOfflinePending(key, meta[@"offlineUpdatedAt"]);

            if (completion)
                completion(NO, YES);

            return;
        }


        /*
         * Il progresso offline è più avanti.
         *
         * Usiamo lo stesso endpoint Stopped
         * già utilizzato dal player normale.
         */
        NSDictionary *body = @{
            @"ItemId": itemId,
            @"PositionTicks": @(localTicks),
            @"Failed": @NO
        };

        NFRequest(
            @"/Sessions/Playing/Stopped",
            @"POST",
            body,
            ^(id stopResult,
              NSError *stopError) {

            (void)stopResult;

            if (stopError) {

                NSLog(
                    @"NineFin offline sync "
                     @"Stopped failed for %@: %@",
                    itemId,
                    stopError);

                if (completion)
                    completion(NO, NO);

                return;
            }


            NSLog(
                @"NineFin offline sync %@: "
                 @"position uploaded",
                itemId);

            NFClearOfflinePending(key, meta[@"offlineUpdatedAt"]);

            if (completion)
                completion(YES, NO);
        });
    });
}



static BOOL NFOfflineSyncRunning = NO;

/*
 * Completion di chi ha chiesto una sync mentre un'altra era
 * già in corso: vengono chiamate con il risultato di quella.
 */
static NSMutableArray *NFOfflineSyncWaiters = nil;


static void NFOfflineSyncNext(
    NSArray *entries,
    NSUInteger index,
    NSInteger synced,
    NSInteger resolved,
    NSInteger pending,
    void (^completion)(
        NSInteger synced,
        NSInteger resolved,
        NSInteger pending));


static void NFOfflineSyncNext(
    NSArray *entries,
    NSUInteger index,
    NSInteger synced,
    NSInteger resolved,
    NSInteger pending,
    void (^completion)(
        NSInteger synced,
        NSInteger resolved,
        NSInteger pending)) {

    if (index >= entries.count) {

        NFOfflineSyncRunning = NO;

        NSLog(
            @"NineFin offline sync complete: "
             @"%ld synced, %ld resolved, %ld pending",
            (long)synced,
            (long)resolved,
            (long)pending);

        if (completion) {
            completion(
                synced,
                resolved,
                pending);
        }

        NSArray *waiters = [NFOfflineSyncWaiters copy];
        [NFOfflineSyncWaiters removeAllObjects];

        for (void (^waiter)(NSInteger, NSInteger, NSInteger)
                in waiters) {
            waiter(synced, resolved, pending);
        }

        return;
    }


    NSDictionary *entry =
        entries[index];


    NFOfflineSyncOne(
        entry,
        ^(BOOL didSync,
          BOOL didResolve) {

            NSInteger nextSynced =
                synced +
                (didSync ? 1 : 0);

            NSInteger nextResolved =
                resolved +
                (didResolve ? 1 : 0);

            /*
             * Se nessuna delle due condizioni
             * è vera, il record resta pending:
             * errore di rete, server/account
             * non corrispondente, ecc.
             */
            NSInteger nextPending =
                pending +
                ((!didSync &&
                  !didResolve)
                    ? 1
                    : 0);

            NFOfflineSyncNext(
                entries,
                index + 1,
                nextSynced,
                nextResolved,
                nextPending,
                completion);
        });
}


static void __attribute__((unused))
NFRunOfflineSyncQueue(
    void (^completion)(
        NSInteger synced,
        NSInteger resolved,
        NSInteger pending)) {

    if (NFOfflineSyncRunning) {

        NSLog(
            @"NineFin offline sync: "
             @"already running");

        if (completion) {
            if (!NFOfflineSyncWaiters)
                NFOfflineSyncWaiters = [NSMutableArray array];
            [NFOfflineSyncWaiters addObject:[completion copy]];
        }

        return;
    }


    if (!NFServer.length ||
        !NFToken.length ||
        !NFUser.length) {

        NSLog(
            @"NineFin offline sync: "
             @"no active authenticated session");

        /*
         * Senza sessione non c'è nulla da sincronizzare adesso:
         * si chiude come "riconciliato" così Scaricati porta al
         * login. I record restano pending e vengono inviati dalla
         * sync automatica della Home dopo l'accesso.
         */
        if (completion) {
            completion(0, 0, 0);
        }

        return;
    }



    NSArray *entries =
        NFPendingOfflineSyncEntries();

    if (!entries.count) {

        NSLog(
            @"NineFin offline sync: "
             @"nothing pending");

        if (completion) {
            completion(0, 0, 0);
        }

        return;
    }


    NFOfflineSyncRunning = YES;

    NSLog(
        @"NineFin offline sync starting: "
         @"%lu pending",
        (unsigned long)entries.count);


    NFOfflineSyncNext(
        entries,
        0,
        0,
        0,
        0,
        completion);
}



static void NFShowOfflineSyncToast(
    UIViewController *vc,
    NSInteger synced) {

    if (!vc || synced <= 0)
        return;

    dispatch_async(
        dispatch_get_main_queue(), ^{

        if (!vc.view.window)
            return;

        UIView *old =
            [vc.view viewWithTag:9072];

        [old removeFromSuperview];

        CGFloat width =
            MIN(CGRectGetWidth(vc.view.bounds) - 32.0,
                430.0);

        UILabel *toast =
            [[UILabel alloc]
                initWithFrame:CGRectMake(
                    (CGRectGetWidth(vc.view.bounds) -
                        width) / 2.0,
                    14.0,
                    width,
                    44.0)];

        toast.tag = 9072;

        toast.text =
            synced == 1
                ? AFText(@"✓ Offline sincronizzato · 1 progresso aggiornato")
                : [NSString stringWithFormat:
                    AFText(@"✓ Offline sincronizzato · %ld progressi aggiornati"),
                    (long)synced];

        toast.textAlignment =
            NSTextAlignmentCenter;

        toast.textColor =
            [UIColor whiteColor];

        toast.font =
            [UIFont boldSystemFontOfSize:13.0];

        toast.backgroundColor =
            [UIColor colorWithWhite:0.08
                              alpha:0.94];

        toast.layer.cornerRadius = 9.0;
        toast.clipsToBounds = YES;
        toast.alpha = 0.0;

        [vc.view addSubview:toast];

        [UIView animateWithDuration:0.20
            animations:^{
                toast.alpha = 1.0;
            }];

        dispatch_after(
            dispatch_time(
                DISPATCH_TIME_NOW,
                (int64_t)(2.4 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{

            [UIView animateWithDuration:0.25
                animations:^{
                    toast.alpha = 0.0;
                }
                completion:^(BOOL finished) {
                    (void)finished;
                    [toast removeFromSuperview];
                }];
        });
    });
}


static void NFAlert(UIViewController *vc,
                    NSString *title, NSString *message) {
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:title
        message:message
        preferredStyle:UIAlertControllerStyleAlert];

    [a addAction:[UIAlertAction actionWithTitle:@"OK"
        style:UIAlertActionStyleDefault handler:nil]];

    [vc presentViewController:a animated:YES completion:nil];
}

typedef void (^NFBackgroundSessionCompletion)();

@interface NFAppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
- (void)showLogin;
- (void)showLibrary;
- (void)showProfilesFrom:(UIViewController *)host;
- (void)nfDownloadManagerCompleted:
    (NSNotification *)notification;

- (void)nfSeasonBatchFinished:
    (NSNotification *)notification;

- (void)nfDeliverSeasonSummaryInfo:
    (NSDictionary *)info;

- (void)nfReplaySeasonSummaries;

- (void)nfRetryDownloadQueue:
    (NSNotification *)notification;
@end

@interface NFServersController : UITableViewController
@end

@interface NFDrawerController : UIViewController
    <UITableViewDelegate, UITableViewDataSource>
@property (weak, nonatomic) UIViewController *host;
@end

@interface NFLoginController : UIViewController <UITextFieldDelegate>
@property (strong, nonatomic) UITextField *serverField;
@property (strong, nonatomic) UITextField *userField;
@property (strong, nonatomic) UITextField *passwordField;
@property (strong, nonatomic) UIButton *loginButton;
@property (strong, nonatomic) UIImageView *brandMark;
@property (strong, nonatomic) UILabel *heading;
@property (strong, nonatomic) UILabel *subheading;
@property (strong, nonatomic) UIButton *languageButton;
@end


@interface NFTrackedPlayerController : AVPlayerViewController
@property (copy, nonatomic) NSString *itemId;
@property (copy, nonatomic) NSString *mediaSourceId;
@property (copy, nonatomic) NSString *playSessionId;
@property (assign, nonatomic) long long resumeTicks;
@property (strong, nonatomic) AVPlayerItem *resumeItem;
@property (assign, nonatomic) BOOL observingResume;
@property (assign, nonatomic) BOOL resumeAttempted;
@property (assign, nonatomic) BOOL resumeCompleted;
@property (strong, nonatomic) id progressObserver;
@property (assign, nonatomic) BOOL didStart;
@property (assign, nonatomic) BOOL didStop;
@property (assign, nonatomic) BOOL observingPlaybackEnd;
@property (copy, nonatomic) NSString *playMethod;
@property (strong, nonatomic) AFPlaybackTrust *playbackTrust;
@property (strong, nonatomic) AVPlayerItem *observedStatusItem;
@property (assign, nonatomic) BOOL playbackErrorShown;
// File locale riprodotto: se il server non risponde la posizione
// finisce nella coda di sync offline invece di andare persa.
@property (copy, nonatomic) NSURL *localFileURL;

- (void)stopResumeObservation;
- (void)stopPlaybackEndObservation;
- (void)markItemPlayed;
@end

@interface NFLibraryController : UITableViewController
@property (copy, nonatomic) NSString *parentId;
@property (strong, nonatomic) NSArray *items;
// Paginazione della cartella: 0 = nessuna pagina successiva nota.
@property (assign, nonatomic) NSInteger pagedTotal;
@property (assign, nonatomic) BOOL loadingPage;
@property (assign, nonatomic) NSUInteger pageGeneration;
- (instancetype)initWithParent:(NSString *)parent title:(NSString *)title;
- (void)reloadItems;
- (void)playItem:(NSDictionary *)item;
- (void)playItem:(NSDictionary *)item
            audio:(NSNumber *)audio
         subtitle:(NSNumber *)subtitle
         sourceId:(NSString *)sourceId;
- (void)nfNegotiateItem:(NSDictionary *)item audio:(NSNumber *)audio subtitle:(NSNumber *)subtitle sourceId:(NSString *)sourceId mode:(NSInteger)mode retry:(BOOL)retry;
@end



@interface NFChoiceController : UITableViewController
@property (strong, nonatomic) NSArray *entries;
@property (strong, nonatomic) NSNumber *current;
@property (copy, nonatomic) void (^picked)(NSNumber *);
@end

@implementation NFChoiceController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.backgroundColor = NFBG();
    self.tableView.separatorColor = NFPanel();
    self.tableView.rowHeight = 53;
}

- (NSInteger)tableView:(UITableView *)table
 numberOfRowsInSection:(NSInteger)section {
    return self.entries.count;
}

- (UITableViewCell *)tableView:(UITableView *)table
        cellForRowAtIndexPath:(NSIndexPath *)path {

    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault
        reuseIdentifier:nil];

    NSDictionary *entry = self.entries[path.row];

    cell.backgroundColor = NFPanel();
    cell.textLabel.textColor = [UIColor whiteColor];
    cell.textLabel.numberOfLines = 2;
    cell.textLabel.font = [UIFont systemFontOfSize:17];
    cell.textLabel.text = entry[@"title"];
    cell.tintColor = NFAccent();

    if ([entry[@"value"] isEqual:self.current])
        cell.accessoryType =
            UITableViewCellAccessoryCheckmark;

    return cell;
}

- (void)tableView:(UITableView *)table
 didSelectRowAtIndexPath:(NSIndexPath *)path {

    NSNumber *value =
        self.entries[path.row][@"value"];

    if (self.picked)
        self.picked(value);

    [self.navigationController
        popViewControllerAnimated:YES];
}

@end

@interface NFDetailsController : UITableViewController
@property (strong, nonatomic) NSDictionary *item;
@property (strong, nonatomic) NSArray *seasons;
@property (strong, nonatomic) NSArray *episodes;
@property (copy, nonatomic) NSString *seasonId;
@property (weak, nonatomic) NFLibraryController *playerOwner;
@property (assign, nonatomic) NSUInteger episodeGeneration;
@property (assign, nonatomic) BOOL appeared;
@property (assign, nonatomic) CGFloat headerWidth;
@property (assign, nonatomic) BOOL nfFavoriteBusy;
@property (copy, nonatomic) NSString *nfSourceId;
@property (strong, nonatomic) NSArray *nfStreams;
@property (strong, nonatomic) NSNumber *nfAudio;
@property (strong, nonatomic) NSNumber *nfSubtitle;
@property (copy, nonatomic) NSString *nfDownloadExtension;
@property (assign, nonatomic) NSInteger nfDownloadPercent;
@property (strong, nonatomic) UIButton *nfDownloadButton;
@property (strong, nonatomic) UIProgressView *nfDownloadProgressView;

- (instancetype)initWithItem:(NSDictionary *)item
                       owner:(NFLibraryController *)owner;
@end

@implementation NFLoginController

- (UITextField *)field:(NSString *)placeholder
                    y:(CGFloat)y {
    CGFloat w = self.view.bounds.size.width - 32;

    UITextField *f = [[UITextField alloc]
        initWithFrame:CGRectMake(16, y, w, 42)];

    f.backgroundColor = NFPanel();
    f.textColor = [UIColor whiteColor];
    f.tintColor = NFAccent();
    f.attributedPlaceholder = [[NSAttributedString alloc]
        initWithString:placeholder
        attributes:@{
            NSForegroundColorAttributeName: NFSecondary()
        }];
    f.borderStyle = UITextBorderStyleNone;
    f.layer.cornerRadius=10;f.layer.borderWidth=1;f.layer.borderColor=[NFSecondary() colorWithAlphaComponent:.25].CGColor;
    UIView *pad=[[UIView alloc]initWithFrame:CGRectMake(0,0,14,1)];f.leftView=pad;f.leftViewMode=UITextFieldViewModeAlways;
    f.font=[UIFont systemFontOfSize:17];
    f.autocapitalizationType =
        UITextAutocapitalizationTypeNone;
    f.autocorrectionType =
        UITextAutocorrectionTypeNo;
    f.delegate = self;

    [self.view addSubview:f];
    return f;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"AfterFin";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc]
            initWithTitle:@"Server"
            style:UIBarButtonItemStylePlain
            target:self action:@selector(openServers)];
    self.view.backgroundColor = NFBG();

    UILabel *heading = [[UILabel alloc]
        initWithFrame:CGRectMake(16, 45,
            self.view.bounds.size.width - 32, 42)];

    heading.text = AFText(@"Connetti Jellyfin");
    heading.font = [UIFont boldSystemFontOfSize:24];
    heading.textColor = [UIColor whiteColor];
    heading.textAlignment = NSTextAlignmentCenter;
    heading.autoresizingMask =
        UIViewAutoresizingFlexibleWidth;
    self.heading=heading;[self.view addSubview:heading];
    self.brandMark=[[UIImageView alloc]initWithImage:[UIImage imageNamed:@"Icon-76@2x.png"]];
    self.brandMark.contentMode=UIViewContentModeScaleAspectFit;
    self.brandMark.layer.cornerRadius=18;self.brandMark.clipsToBounds=YES;[self.view addSubview:self.brandMark];
    self.subheading=[[UILabel alloc]init];self.subheading.text=AFText(@"Your Jellyfin library, on classic iOS.");
    self.subheading.textColor=NFSecondary();self.subheading.font=[UIFont systemFontOfSize:16];self.subheading.textAlignment=NSTextAlignmentCenter;self.subheading.numberOfLines=2;[self.view addSubview:self.subheading];
    self.languageButton=[UIButton buttonWithType:UIButtonTypeSystem];self.languageButton.tintColor=NFAccent();
    [self.languageButton setTitle:AFText(@"Interface language") forState:UIControlStateNormal];
    [self.languageButton addTarget:self action:@selector(loginLanguage) forControlEvents:UIControlEventTouchUpInside];[self.view addSubview:self.languageButton];

    self.serverField = [self field:AFText(@"URL del server") y:108];
    self.userField = [self field:AFText(@"Utente") y:159];
    self.passwordField = [self field:AFText(@"Password") y:210];

    self.serverField.keyboardType = UIKeyboardTypeURL;
    self.serverField.returnKeyType = UIReturnKeyNext;
    self.userField.returnKeyType = UIReturnKeyNext;
    self.passwordField.returnKeyType = UIReturnKeyGo;
    self.passwordField.secureTextEntry = YES;

    self.serverField.text = NFServer ?: @"";
    if(NFProfiles().count)self.navigationItem.rightBarButtonItem=[[UIBarButtonItem alloc]initWithTitle:AFText(@"Profiles") style:UIBarButtonItemStylePlain target:self action:@selector(openProfiles)];

    NSDictionary *saved = NFLoginCredentials(NFServer);
    if (saved) {
        self.userField.text = saved[@"username"];
        self.passwordField.text = @"";
    }

    [self.serverField addTarget:self
        action:@selector(serverAddressChanged)
        forControlEvents:UIControlEventEditingChanged];

    self.loginButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.loginButton.frame =
        CGRectMake(16, 268,
            self.view.bounds.size.width - 32, 46);

    self.loginButton.autoresizingMask =
        UIViewAutoresizingFlexibleWidth;

    self.loginButton.backgroundColor = NFAccent();
    self.loginButton.layer.cornerRadius = 8;
    [self.loginButton setTitleColor:NFBG()
                          forState:UIControlStateNormal];
    [self.loginButton setTitle:AFText(@"Accedi")
                     forState:UIControlStateNormal];
    [self.loginButton addTarget:self
        action:@selector(login)
        forControlEvents:UIControlEventTouchUpInside];

    self.loginButton.titleLabel.font=[UIFont boldSystemFontOfSize:17];
    [self.view addSubview:self.loginButton];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];CGFloat w=self.view.bounds.size.width,h=self.view.bounds.size.height;
    CGFloat form=MIN(450,w-40),x=(w-form)/2;
    CGFloat top=MAX(12,MIN(92,(h-420)/2));
    BOOL compact=h<480;CGFloat mark=compact?48:88;
    self.brandMark.frame=CGRectMake((w-mark)/2,top,mark,mark);
    self.heading.frame=CGRectMake(x,top+mark+6,form,34);
    self.subheading.frame=CGRectMake(x,top+mark+40,form,36);
    CGFloat y=top+mark+82;
    self.serverField.frame=CGRectMake(x,y,form,48);
    self.userField.frame=CGRectMake(x,y+56,form,48);
    self.passwordField.frame=CGRectMake(x,y+112,form,48);
    self.loginButton.frame=CGRectMake(x,y+172,form,48);
    self.languageButton.frame=CGRectMake(x,y+225,form,40);
}
- (void)loginLanguage {
    UIAlertController *a=[UIAlertController alertControllerWithTitle:AFText(@"Interface language") message:nil preferredStyle:UIAlertControllerStyleAlert];
    NSArray *names=@[@"English",@"Français",@"简体中文",@"Italiano"];
    for(NSInteger i=0;i<(NSInteger)names.count;i++){
        [a addAction:[UIAlertAction actionWithTitle:names[i] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action){
            (void)action;AFSetLanguage(i);[(NFAppDelegate *)[UIApplication sharedApplication].delegate showLogin];
        }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:AFText(@"Annulla") style:UIAlertActionStyleCancel handler:nil]];[self presentViewController:a animated:YES completion:nil];
}

- (void)serverAddressChanged {
    self.userField.text = @"";
    self.passwordField.text = @"";
}

- (BOOL)textFieldShouldReturn:(UITextField *)field {
    if (field == self.serverField)
        [self.userField becomeFirstResponder];
    else if (field == self.userField)
        [self.passwordField becomeFirstResponder];
    else
        [self login];
    return YES;
}

- (void)openServers {
    NFServersController *vc = [[NFServersController alloc]
        initWithStyle:UITableViewStyleGrouped];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)openProfiles {[(NFAppDelegate *)[UIApplication sharedApplication].delegate showProfilesFrom:self];}
- (void)login {
    [self.view endEditing:YES];

    NSString *server = [self.serverField.text
        stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];

    NSURL *url = [NSURL URLWithString:server];

    if (!([url.scheme.lowercaseString isEqualToString:@"http"] ||
          [url.scheme.lowercaseString isEqualToString:@"https"]) ||
        !url.host.length) {
        NFAlert(self, AFText(@"Indirizzo non valido"),
            AFText(@"Inserisci http:// oppure https:// seguito "
             "dall'indirizzo del server Jellyfin."));
        return;
    }

    if (!self.userField.text.length) {
        NFAlert(self, AFText(@"Utente mancante"),
            AFText(@"Inserisci il nome utente Jellyfin."));
        return;
    }

    NFServer = server;
    NFToken = nil;
    NFUser = nil;

    self.loginButton.enabled = NO;
    [self.loginButton setTitle:AFText(@"Connessione...")
                     forState:UIControlStateNormal];

    NSDictionary *credentials = @{
        @"Username": self.userField.text ?: @"",
        @"Pw": self.passwordField.text ?: @""
    };

    NFRequest(@"/Users/AuthenticateByName", @"POST",
              credentials, ^(id result, NSError *error) {

        self.loginButton.enabled = YES;
        [self.loginButton setTitle:AFText(@"Accedi")
                         forState:UIControlStateNormal];

        NSDictionary *user = [result isKindOfClass:
            [NSDictionary class]] ? result[@"User"] : nil;

        NSString *token = result[@"AccessToken"];
        NSString *userId = user[@"Id"];

        if (error || !token.length || !userId.length) {
            NFAlert(self, AFText(@"Accesso fallito"),
                error.localizedDescription ?:
                    AFText(@"Risposta di autenticazione non valida."));
            return;
        }

        NFToken=token;NFUser=userId;NFAccountName=[user[@"Name"] isKindOfClass:[NSString class]]?user[@"Name"]:self.userField.text;
        NFSave();
        BOOL saved=NFSessionSaveStatus==errSecSuccess&&[NFReadSession(NFProfileKey(NFServer,NFUser))[@"token"] isEqual:NFToken];
        self.passwordField.text=@"";
        NFAppDelegate *app=(NFAppDelegate *)[UIApplication sharedApplication].delegate;[app showLibrary];
        if(!saved)dispatch_async(dispatch_get_main_queue(),^{NFAlert(app.window.rootViewController,AFText(@"Profile not saved"),AFText(@"The session could not be saved in Keychain."));});

    });
}

@end

@implementation NFLibraryController

- (instancetype)initWithParent:(NSString *)parent
                          title:(NSString *)title {
    self = [super initWithStyle:UITableViewStylePlain];
    if (self) {
        _parentId = [parent copy];
        self.title = title;
        self.items = @[];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = 68;
    self.tableView.backgroundColor = NFBG();
    self.tableView.separatorColor = NFPanel();
    self.tableView.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    self.tableView.tableFooterView = [[UIView alloc] init];

    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
            target:self action:@selector(reloadItems)];

    if (!self.parentId) {
        self.navigationItem.leftBarButtonItem =
            [[UIBarButtonItem alloc]
                initWithTitle:AFText(@"Esci")
                style:UIBarButtonItemStylePlain
                target:self action:@selector(logout)];
    }

    [self reloadItems];
}

- (void)logout {
    NFRequest(@"/Sessions/Logout", @"POST",
              nil, ^(id result, NSError *error) {});
    NFLogoutForgettingCredentials();
    [(NFAppDelegate *)[UIApplication sharedApplication].delegate
        showLogin];
}

static const NSInteger NFLibraryPageSize = 100;

- (void)reloadItems {
    self.pageGeneration++;
    self.pagedTotal = 0;
    self.loadingPage = NO;
    [self loadItemsFromIndex:0];
}

- (void)loadMoreItemsIfNeeded:(NSInteger)row {
    if (!self.parentId || self.loadingPage) return;
    if ((NSInteger)self.items.count >= self.pagedTotal) return;
    if (row < (NSInteger)self.items.count - 20) return;

    [self loadItemsFromIndex:self.items.count];
}

- (void)loadItemsFromIndex:(NSUInteger)startIndex {
    NSString *path;

    if (!self.parentId) {
        path = [NSString stringWithFormat:
            @"/Users/%@/Views", NFUser];
    } else {
        path = [NSString stringWithFormat:
            @"/Users/%@/Items?ParentId=%@"
             "&SortBy=SortName&StartIndex=%lu&Limit=%ld"
             "&Fields=Overview,UserData",
            NFUser, self.parentId,
            (unsigned long)startIndex, (long)NFLibraryPageSize];
    }

    NSUInteger generation = self.pageGeneration;
    self.loadingPage = YES;

    NFRequest(path, @"GET", nil,
              ^(id result, NSError *error) {

        // Risposta di un caricamento superato da un refresh.
        if (generation != self.pageGeneration) return;
        self.loadingPage = NO;

        if (error) {
            if (error.code == 401) {
                NFLogout();
                [(NFAppDelegate *)
                    [UIApplication sharedApplication].delegate
                    showLogin];
                return;
            }
            NFAlert(self, AFText(@"Errore catalogo"),
                error.localizedDescription);
            return;
        }

        NSArray *received = result[@"Items"];
        if (![received isKindOfClass:[NSArray class]])
            received = @[];

        self.items = startIndex > 0
            ? [self.items arrayByAddingObjectsFromArray:received]
            : received;

        NSNumber *total = result[@"TotalRecordCount"];
        self.pagedTotal =
            (self.parentId &&
             [total isKindOfClass:[NSNumber class]] &&
             received.count > 0)
            ? total.integerValue : 0;

        [self.tableView reloadData];
    });
}

- (void)tableView:(UITableView *)tableView
  willDisplayCell:(UITableViewCell *)cell
forRowAtIndexPath:(NSIndexPath *)indexPath {
    [self loadMoreItemsIfNeeded:indexPath.row];
}


- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return self.items.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
        cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *reuse = @"NFItem";
    UITableViewCell *cell =
        [tableView dequeueReusableCellWithIdentifier:reuse];

    if (!cell) {
        cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleSubtitle
            reuseIdentifier:reuse];
    }

    NSDictionary *item = self.items[indexPath.row];
    NSString *itemId = item[@"Id"];
    NSString *type = item[@"Type"] ?: AFText(@"Contenuto");

    cell.backgroundColor = NFBG();
    cell.textLabel.textColor = [UIColor whiteColor];
    cell.detailTextLabel.textColor = NFSecondary();
    cell.tintColor = NFAccent();

    cell.textLabel.text = item[@"Name"] ?: AFText(@"Senza titolo");

    NSNumber *year = item[@"ProductionYear"];
    cell.detailTextLabel.text = year
        ? [NSString stringWithFormat:@"%@ · %@", type, year]
        : type;

    cell.accessoryType =
        UITableViewCellAccessoryDisclosureIndicator;

    cell.imageView.image = nil;
    cell.accessibilityIdentifier = itemId;

    // Chiave per dimensione: le miniature da 120 px non devono
    // finire nella scheda dettagli (260 px) e viceversa.
    NSString *cacheKey = [NSString stringWithFormat:@"%@|%@|%@@120",NFServer?:@"",NFUser?:@"",itemId];
    cell.accessibilityIdentifier=cacheKey;

    UIImage *cached = itemId.length
        ? [NFSharedImageCache() objectForKey:cacheKey] : nil;
    if (cached) {
        cell.imageView.image = cached;
        return cell;
    }

    if (!itemId.length) return cell;

    NSString *path = [NSString stringWithFormat:
        @"/Items/%@/Images/Primary?maxHeight=120&quality=70",
        itemId];

    NSMutableURLRequest *r =
        [NSMutableURLRequest requestWithURL:NFURL(path)];
    NFHeaders(r);

    __weak UITableViewCell *weakCell = cell;

    [[AFSession()
        dataTaskWithRequest:r
        completionHandler:^(NSData *data, NSURLResponse *response,
                            NSError *error) {
        if (error || !data.length) return;

        NSHTTPURLResponse *http =
            (NSHTTPURLResponse *)response;
        if (http.statusCode != 200) return;

        UIImage *image = [UIImage imageWithData:data];
        if (!image) return;

        [NFSharedImageCache() setObject:image forKey:cacheKey
            cost:NFImageCost(image)];

        dispatch_async(dispatch_get_main_queue(), ^{
            UITableViewCell *target = weakCell;
            if ([target.accessibilityIdentifier
                    isEqualToString:cacheKey]) {
                target.imageView.image = image;
                [target setNeedsLayout];
            }
        });
    }] resume];

    return cell;
}

- (void)tableView:(UITableView *)tableView
 didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    NSDictionary *item = self.items[indexPath.row];
    NSString *type = item[@"Type"] ?: @"";
    NSString *itemId = item[@"Id"];

    if (!itemId.length) return;

    BOOL playable =
        [@[@"Movie", @"Episode", @"Video", @"Trailer", @"Audio"]
            containsObject:type];

    if ([@[@"Movie", @"Series", @"Episode",
           @"Video", @"Trailer"] containsObject:type]) {

        NFDetailsController *details =
            [[NFDetailsController alloc]
                initWithItem:item owner:self];

        [self.navigationController
            pushViewController:details animated:YES];
        return;
    }

    if (!playable) {
        NFLibraryController *next =
            [[NFLibraryController alloc]
                initWithParent:itemId
                title:item[@"Name"] ?: AFText(@"Contenuti")];

        [self.navigationController
            pushViewController:next animated:YES];
        return;
    }

    [self playItem:item];
}

- (void)playItem:(NSDictionary *)item {
    [self playItem:item audio:nil subtitle:nil sourceId:nil];
}
- (void)playItem:(NSDictionary *)item audio:(NSNumber *)audio subtitle:(NSNumber *)subtitle sourceId:(NSString *)sourceId {
    [self nfNegotiateItem:item audio:audio subtitle:subtitle?:NFDefaultSubtitleChoice() sourceId:sourceId mode:AFPlaybackMode() retry:NO];
}
- (void)nfNegotiateItem:(NSDictionary *)item audio:(NSNumber *)audio subtitle:(NSNumber *)subtitle sourceId:(NSString *)sourceId mode:(NSInteger)mode retry:(BOOL)retry {
    NSString *itemId=item[@"Id"];
    if(![itemId isKindOfClass:[NSString class]]||!itemId.length||!NFUser.length||!NFToken.length)return;
    BOOL wantsSubtitles=!subtitle||subtitle.integerValue>=0;
    BOOL explicitSubtitle=subtitle&&subtitle.integerValue>=0;
    // In direct play or remux-only mode, explicit burn-in requires re-encoding.
    if(explicitSubtitle&&(mode==2||mode==3)){
        NFAlert(self,AFText(@"Sottotitoli"),AFText(@"Choose Compatible H.264 or Automatic to burn subtitles."));return;
    }
    if(audio&&audio.integerValue>=0&&mode==2){NFAlert(self,AFText(@"Errore riproduzione"),AFText(@"Choose Automatic or Compatible H.264 to select an audio track."));return;}
    BOOL direct=(mode==0||mode==2)&&!explicitSubtitle&&(!audio||audio.integerValue<0);
    BOOL remux=(mode==0||mode==3)&&!explicitSubtitle;
    BOOL transcode=(mode==0||mode==1);
    NSMutableDictionary *body=[@{@"DeviceProfile":AFDeviceProfile(mode,wantsSubtitles),@"UserId":NFUser,
        @"EnableDirectPlay":direct?@YES:@NO,@"EnableDirectStream":remux?@YES:@NO,@"EnableTranscoding":transcode?@YES:@NO,
        @"AllowVideoStreamCopy":remux?@YES:@NO,@"AllowAudioStreamCopy":remux?@YES:@NO,
        @"MaxStreamingBitrate":@(NFStreamingBitrate()),@"MaxAudioChannels":@2,
        @"AlwaysBurnInSubtitleWhenTranscoding":wantsSubtitles?@YES:@NO} mutableCopy];
    if(sourceId.length){body[@"MediaSourceId"]=sourceId;if(audio)body[@"AudioStreamIndex"]=audio;if(subtitle)body[@"SubtitleStreamIndex"]=subtitle;}
    else if(subtitle.integerValue==-1)body[@"SubtitleStreamIndex"]=@(-1);
    NSString *path=[NSString stringWithFormat:@"/Items/%@/PlaybackInfo?UserId=%@",itemId,NFUser];
    NSString *requestServer=[NFServer copy],*requestUser=[NFUser copy],*requestToken=[NFToken copy];
    __weak NFLibraryController *weak=self;
    NFRequest(path,@"POST",body,^(id result,NSError *error){
        NFLibraryController *vc=weak;if(!vc||![NFServer isEqual:requestServer]||![NFUser isEqual:requestUser]||![NFToken isEqual:requestToken])return;
        if(error){NFAlert(vc,AFText(@"Errore riproduzione"),error.localizedDescription);return;}
        if(![result isKindOfClass:[NSDictionary class]]){NFAlert(vc,AFText(@"Errore riproduzione"),AFText(@"Invalid playback response."));return;}
        NSArray *sources=result[@"MediaSources"];NSDictionary *source=nil;
        if([sources isKindOfClass:[NSArray class]])for(id candidate in sources){
            if(![candidate isKindOfClass:[NSDictionary class]])continue;
            if(!sourceId.length||[candidate[@"Id"] isEqual:sourceId]){source=candidate;break;}
        }
        NSString *sid=[source[@"Id"] isKindOfClass:[NSString class]]?source[@"Id"]:nil;
        if(!sid.length){
            NSString *reason=[result[@"ErrorCode"] isKindOfClass:[NSString class]]?result[@"ErrorCode"]:AFText(@"Jellyfin non ha restituito sorgenti multimediali.");
            NFAlert(vc,AFText(@"Nessuna sorgente"),reason);return;
        }
        NSNumber *defaultSub=[source[@"DefaultSubtitleStreamIndex"] isKindOfClass:[NSNumber class]]?source[@"DefaultSubtitleStreamIndex"]:nil;
        NSNumber *selected=subtitle?:defaultSub;
        // Bind the track to its actual source. Do not mutate Jellyfin's URL
        // parameters: negotiate again, once, when the server resolves a source.
        if(!retry&&((!sourceId.length&&(audio||subtitle))||(!subtitle&&selected&&selected.integerValue>=0&&mode==0))){
            [vc nfNegotiateItem:item audio:audio subtitle:selected sourceId:sid mode:(!subtitle&&selected.integerValue>=0&&mode==0)?1:mode retry:YES];return;
        }
        if(selected&&selected.integerValue>=0){
            BOOL found=NO;NSArray *tracks=[source[@"MediaStreams"] isKindOfClass:[NSArray class]]?source[@"MediaStreams"]:@[];for(id track in tracks)if([track isKindOfClass:[NSDictionary class]]&&[track[@"Type"] isEqual:@"Subtitle"]&&[track[@"Index"] isEqual:selected]){found=YES;break;}
            if(!found){NFAlert(vc,AFText(@"Sottotitoli"),AFText(@"Tracce non caricate"));return;}
        }
        NSString *method=nil;NSString *stream=nil;
        if(direct&&(!selected||selected.integerValue<0)&&[source[@"SupportsDirectPlay"] boolValue]){
            NSString *kind=[item[@"MediaType"] isEqual:@"Audio"]?@"Audio":@"Videos";
            NSURLComponents *c=[NSURLComponents componentsWithURL:NFURL([NSString stringWithFormat:@"/%@/%@/stream",kind,itemId]) resolvingAgainstBaseURL:NO];
            c.queryItems=@[[NSURLQueryItem queryItemWithName:@"Static" value:@"true"],[NSURLQueryItem queryItemWithName:@"MediaSourceId" value:sid]];
            stream=c.URL.absoluteString;method=@"DirectPlay";
        }else{
            NSString *url=[source[@"TranscodingUrl"] isKindOfClass:[NSString class]]?source[@"TranscodingUrl"]:nil;
            if(mode==2||(mode==3&&(![source[@"SupportsDirectStream"] boolValue]||!url.length))){
                NFAlert(vc,AFText(@"Errore riproduzione"),AFText(@"This file needs Compatible H.264 or Automatic playback."));return;
            }
            if(!url.length){NFAlert(vc,AFText(@"Transcodifica non disponibile"),AFText(@"Jellyfin did not return a compatible stream. Check playback permissions and server logs."));return;}
            stream=url;method=mode==3?@"DirectStream":@"Transcode";
        }
        NSURL *url=NFURL(stream),*origin=[NSURL URLWithString:requestServer];
        if(!AFSameOrigin(url,origin)){NFAlert(vc,AFText(@"URL non valido"),AFText(@"Il server ha restituito uno stream su un host differente."));return;}
        NSURLComponents *components=[NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
        NSMutableArray *queries=[components.queryItems mutableCopy]?:[NSMutableArray array];
        BOOL hasKey=NO;for(NSURLQueryItem *q in queries)if([@[@"apikey",@"api_key"] containsObject:q.name.lowercaseString]){hasKey=YES;break;}
        if(!hasKey)[queries addObject:[NSURLQueryItem queryItemWithName:@"api_key" value:requestToken]];
        components.queryItems=queries;
        NSLog(@"AfterFin playback negotiated: mode=%ld method=%@ subtitles=%@ source=%@",(long)mode,method,selected?:@"auto",sid.length?@"resolved":@"missing");
        NFTrackedPlayerController *playerVC=[[NFTrackedPlayerController alloc]init];
        playerVC.playMethod=method;playerVC.itemId=itemId;playerVC.mediaSourceId=sid;
        playerVC.playSessionId=[result[@"PlaySessionId"] isKindOfClass:[NSString class]]?result[@"PlaySessionId"]:nil;
        NSDictionary *data=[item[@"UserData"] isKindOfClass:[NSDictionary class]]?item[@"UserData"]:nil;
        playerVC.resumeTicks=MAX(0,[data[@"PlaybackPositionTicks"] longLongValue]);
        AVURLAsset *asset=[AVURLAsset URLAssetWithURL:components.URL options:nil];
        playerVC.playbackTrust=[[AFPlaybackTrust alloc]initWithOrigin:origin];
        [asset.resourceLoader setDelegate:playerVC.playbackTrust queue:dispatch_get_main_queue()];
        playerVC.player=[AVPlayer playerWithPlayerItem:[AVPlayerItem playerItemWithAsset:asset]];
        UIViewController *presenter=vc.navigationController.topViewController?:vc;
        if(!presenter.view.window||presenter.presentedViewController)return;
        [presenter presentViewController:playerVC animated:YES completion:^{[playerVC.player play];}];
    });
}

@end


static void *NFResumeContext = &NFResumeContext;
static void *AFStatusContext = &AFStatusContext;

@implementation NFTrackedPlayerController

- (NSNumber *)positionTicks {
    Float64 seconds = CMTimeGetSeconds(self.player.currentTime);

    if (!isfinite(seconds) || seconds < 0)
        seconds = 0;

    if (self.resumeTicks > 0 && !self.resumeCompleted)
        return @(self.resumeTicks);

    long long ticks = (long long)(seconds * 10000000.0);

    return @(ticks);
}

- (void)report:(NSString *)endpoint
          completion:(void (^)(void))completion {
    if (!self.itemId.length) return;

    NSMutableDictionary *body = [@{
        @"ItemId": self.itemId,
        @"PositionTicks": [self positionTicks]
    } mutableCopy];

    if (self.mediaSourceId.length)
        body[@"MediaSourceId"] = self.mediaSourceId;

    if (self.playSessionId.length)
        body[@"PlaySessionId"] = self.playSessionId;

    if ([endpoint hasSuffix:@"/Stopped"]) {
        body[@"Failed"] = @NO;
    } else {
        body[@"PlayMethod"] =
            self.playMethod.length
                ? self.playMethod
                : @"Transcode";

        body[@"CanSeek"] = @YES;
        // Booleano JSON vero: @(a == b) produce 1/0 e Jellyfin 12
        // rifiuta l'intero report con HTTP 400.
        body[@"IsPaused"] = self.player.rate == 0 ? @YES : @NO;
        body[@"IsMuted"] = @NO;
    }

    NSURL *localFileURL = self.localFileURL;
    double seconds = CMTimeGetSeconds(self.player.currentTime);

    NFRequest(endpoint, @"POST", body,
        ^(id result, NSError *error) {
            if (error) {
                // localizedDescription contiene la risposta del
                // server con il token già oscurato da NFRequest.
                NSLog(@"NineFin playback report failed: %@ (%ld) %@",
                    endpoint, (long)error.code,
                    error.localizedDescription);


                if (localFileURL)
                    [NFDownloadsController
                        recordOfflinePosition:seconds
                        forFileURL:localFileURL];
            }

            if (completion)
                completion();
        });
}

- (void)report:(NSString *)endpoint {
    [self report:endpoint completion:nil];
}


/*
 * Fine naturale della riproduzione.
 */
- (void)markItemPlayed {
    NSString *itemId = [self.itemId copy];
    NSString *user = [NFUser copy];

    if (!itemId.length)
        return;

    NSString *path = [NSString stringWithFormat:
        @"/UserPlayedItems/%@", itemId];

    NFRequest(path, @"POST", nil,
        ^(id result, NSError *error) {

        if (!error) {
            NSLog(@"NineFin playback completed: %@ marked played",
                itemId);
            return;
        }

        /*
         * Fallback legacy per server più vecchi.
         */
        if (error.code == 404 && user.length) {
            NSString *legacy = [NSString stringWithFormat:
                @"/Users/%@/PlayedItems/%@", user, itemId];

            NFRequest(legacy, @"POST", nil,
                ^(id legacyResult, NSError *legacyError) {
                    if (legacyError) {
                        NSLog(
                            @"NineFin MarkPlayed legacy failed: %@",
                            legacyError);
                    } else {
                        NSLog(
                            @"NineFin playback completed "
                            @"using legacy MarkPlayed");
                    }
                });

            return;
        }

        NSLog(@"NineFin MarkPlayed failed: %@", error);
    });
}


- (void)stopPlaybackEndObservation {
    if (!self.observingPlaybackEnd)
        return;

    [[NSNotificationCenter defaultCenter]
        removeObserver:self
        name:AVPlayerItemDidPlayToEndTimeNotification
        object:nil];

    self.observingPlaybackEnd = NO;
}


- (void)playbackDidEnd:(NSNotification *)notification {
    if (self.didStop)
        return;

    if (notification.object != self.player.currentItem)
        return;

    NSLog(@"NineFin: playback reached natural end");

    /*
     * Impedisce a viewWillDisappear di inviare
     * un secondo Stopped.
     */
    self.didStop = YES;

    [self stopResumeObservation];
    [self stopPlaybackEndObservation];

    if (self.progressObserver) {
        [self.player removeTimeObserver:self.progressObserver];
        self.progressObserver = nil;
    }

    /*
     * Prima Stopped, poi MarkPlayed.
     */
    [self report:@"/Sessions/Playing/Stopped"
        completion:^{
            [self markItemPlayed];
        }];
}


- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if(!self.observedStatusItem&&self.player.currentItem){
        self.observedStatusItem=self.player.currentItem;
        [self.observedStatusItem addObserver:self forKeyPath:@"status" options:NSKeyValueObservingOptionInitial|NSKeyValueObservingOptionNew context:AFStatusContext];
    }

    if (!self.observingPlaybackEnd &&
        self.player.currentItem) {

        [[NSNotificationCenter defaultCenter]
            addObserver:self
            selector:@selector(playbackDidEnd:)
            name:AVPlayerItemDidPlayToEndTimeNotification
            object:self.player.currentItem];

        self.observingPlaybackEnd = YES;
    }

    if (self.resumeTicks > 0 &&
        !self.observingResume &&
        !self.resumeAttempted &&
        self.player.currentItem) {
        self.resumeItem = self.player.currentItem;
        self.observingResume = YES;
        [self.resumeItem addObserver:self
            forKeyPath:@"status"
            options:(NSKeyValueObservingOptionInitial |
                     NSKeyValueObservingOptionNew)
            context:NFResumeContext];
    }

    if (self.didStart) return;
    self.didStart = YES;

    [self report:@"/Sessions/Playing"];

    __weak NFTrackedPlayerController *weakSelf = self;

    self.progressObserver =
        [self.player addPeriodicTimeObserverForInterval:
            CMTimeMake(10, 1)
            queue:dispatch_get_main_queue()
            usingBlock:^(CMTime time) {
                NFTrackedPlayerController *strongSelf = weakSelf;
                if (!strongSelf || strongSelf.didStop) return;

                // Anche in pausa: IsPaused=YES tiene viva la
                // sessione lato Jellyfin.
                [strongSelf
                    report:@"/Sessions/Playing/Progress"];
            }];

    [[NSNotificationCenter defaultCenter]
        addObserver:self
        selector:@selector(nfDidEnterBackground:)
        name:UIApplicationDidEnterBackgroundNotification
        object:nil];
}

/*
 * In background iOS mette in pausa il video: aggiorniamo subito
 * posizione e stato, nel caso l'app venga poi terminata.
 */
- (void)nfDidEnterBackground:(NSNotification *)note {
    if (!self.didStart || self.didStop) return;
    [self report:@"/Sessions/Playing/Progress"];
}


- (void)stopResumeObservation {
    if(self.observedStatusItem){[self.observedStatusItem removeObserver:self forKeyPath:@"status" context:AFStatusContext];self.observedStatusItem=nil;}
    if (self.observingResume && self.resumeItem) {
        [self.resumeItem removeObserver:self
            forKeyPath:@"status" context:NFResumeContext];
        self.observingResume = NO;
    }
    self.resumeItem = nil;
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                       ofObject:(id)object
                         change:(NSDictionary *)change
                        context:(void *)context {
    if(context==AFStatusContext){
        if(self.observedStatusItem.status==AVPlayerItemStatusFailed&&!self.playbackErrorShown){
            self.playbackErrorShown=YES;
            NSError *e=self.observedStatusItem.error;
            AVPlayerItemErrorLogEvent *event=self.observedStatusItem.errorLog.events.lastObject;
            NSString *detail=[NSString stringWithFormat:@"%@ (%ld) · %@ %ld",e.domain?:@"AVPlayer",(long)e.code,event.errorDomain?:@"HTTP",(long)event.errorStatusCode];
            NSLog(@"AfterFin player failed: %@",detail);
            __weak NFTrackedPlayerController *weak=self;
            dispatch_async(dispatch_get_main_queue(),^{
                NFTrackedPlayerController *vc=weak;if(vc&&vc.view.window&&!vc.presentedViewController)NFAlert(vc,AFText(@"Errore riproduzione"),[detail stringByAppendingFormat:@"\n%@",AFText(@"Try Compatible H.264 and check the HTTPS certificate.")]);
            });
        }return;
    }
    if (context != NFResumeContext) {
        [super observeValueForKeyPath:keyPath
            ofObject:object change:change context:context];
        return;
    }

    if (self.resumeAttempted ||
        self.resumeItem.status != AVPlayerItemStatusReadyToPlay)
        return;

    self.resumeAttempted = YES;

    NSTimeInterval seconds =
        (NSTimeInterval)self.resumeTicks / 10000000.0;

    if (seconds <= 0 || !isfinite(seconds)) {
        self.resumeCompleted = YES;
        return;
    }

    Float64 duration =
        CMTimeGetSeconds(self.resumeItem.duration);

    if (isfinite(duration) && duration > 10)
        seconds = MIN(seconds, duration - 5);

    CMTime target = CMTimeMakeWithSeconds(seconds, 600);
    NSLog(@"NineFin resume: %.2f s", seconds);

    __weak NFTrackedPlayerController *weakSelf = self;

    [self.player seekToTime:target
           toleranceBefore:kCMTimeZero
            toleranceAfter:kCMTimeZero
         completionHandler:^(BOOL finished) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NFTrackedPlayerController *vc = weakSelf;
            if (!vc) return;
            vc.resumeCompleted = YES;
            NSLog(@"NineFin resume: %@",
                finished ? @"OK" : @"seek interrotto");
        });
    }];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];

    [self stopResumeObservation];
    [self stopPlaybackEndObservation];

    if (!self.didStart || self.didStop) return;
    self.didStop = YES;

    [[NSNotificationCenter defaultCenter]
        removeObserver:self
        name:UIApplicationDidEnterBackgroundNotification
        object:nil];

    if (self.progressObserver) {
        [self.player
            removeTimeObserver:self.progressObserver];
        self.progressObserver = nil;
    }

    [self report:@"/Sessions/Playing/Stopped"];
    [self.player pause];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self stopResumeObservation];
    [self stopPlaybackEndObservation];

    if (self.progressObserver && self.player) {
        [self.player removeTimeObserver:self.progressObserver];
        self.progressObserver = nil;
    }
}

@end


static void NFPoster(NSString *itemId, UIImageView *view) {
    if (!itemId.length) return;

    view.accessibilityIdentifier = itemId;

    NSString *cacheKey = [NSString stringWithFormat:@"%@|%@|%@@260",NFServer?:@"",NFUser?:@"",itemId];
    view.accessibilityIdentifier=cacheKey;

    UIImage *cached = [NFSharedImageCache() objectForKey:cacheKey];
    if (cached) {
        view.image = cached;
        return;
    }

    NSString *path = [NSString stringWithFormat:
        @"/Items/%@/Images/Primary?maxHeight=260&quality=75",
        itemId];

    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:NFURL(path)];
    request.timeoutInterval = 15;
    NFHeaders(request);

    __weak UIImageView *weakView = view;

    [[AFSession()
        dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response,
                            NSError *error) {
            if (error || !data.length) return;

            if ([(NSHTTPURLResponse *)response statusCode] != 200)
                return;

            UIImage *image = [UIImage imageWithData:data];
            if (!image) return;

            [NFSharedImageCache() setObject:image forKey:cacheKey
                cost:NFImageCost(image)];

            dispatch_async(dispatch_get_main_queue(), ^{
                UIImageView *target = weakView;
                if ([target.accessibilityIdentifier
                        isEqualToString:cacheKey]) {
                    target.image = image;
                }
            });
        }] resume];
}


static NSString *NFDownloadMetadataKey(
    NSString *filename) {

    return [@"NineFin.DownloadMeta."
        stringByAppendingString:
            filename ?: @""];
}


static NSURL *NFDownloadArtworkURL(
    NSString *filename) {

    NSURL *documents =
        [[[NSFileManager defaultManager]
            URLsForDirectory:NSDocumentDirectory
            inDomains:NSUserDomainMask] firstObject];

    NSURL *directory =
        [documents URLByAppendingPathComponent:
            @"NineFinDownloadArtwork"
            isDirectory:YES];

    [[NSFileManager defaultManager]
        createDirectoryAtURL:directory
        withIntermediateDirectories:YES
        attributes:nil
        error:NULL];

    // Copertine rigenerabili: fuori dal backup come i video.
    [directory setResourceValue:@YES
        forKey:NSURLIsExcludedFromBackupKey error:NULL];

    NSString *base =
        [filename stringByDeletingPathExtension];


    return [directory URLByAppendingPathComponent:
        [base stringByAppendingPathExtension:@"jpg"]];
}



static NSString * const NFDownloadNotificationAskedKey =
    @"NineFin.DownloadNotificationsAsked";


static void __attribute__((unused))
NFEnsureDownloadNotificationPermission(void) {

    NSUserDefaults *defaults =
        [NSUserDefaults standardUserDefaults];

    if ([defaults boolForKey:
            NFDownloadNotificationAskedKey]) {
        return;
    }

    /*
     * Segniamo subito la richiesta:
     * iOS mostrerà il prompt solo questa volta.
     */
    [defaults setBool:YES
        forKey:NFDownloadNotificationAskedKey];

    [defaults synchronize];


    UIUserNotificationType types =
        UIUserNotificationTypeAlert |
        UIUserNotificationTypeSound;

    UIUserNotificationSettings *settings =
        [UIUserNotificationSettings
            settingsForTypes:types
            categories:nil];

    [[UIApplication sharedApplication]
        registerUserNotificationSettings:
            settings];

    NSLog(
        @"NineFin download notifications: "
         @"permission requested");
}


static void __attribute__((unused))
NFShowDownloadToast(NSString *message) {

    if (!message.length)
        return;

    dispatch_async(
        dispatch_get_main_queue(), ^{

        UIApplication *app =
            [UIApplication sharedApplication];

        UIWindow *window =
            app.keyWindow;

        if (!window)
            window = [app.windows firstObject];

        if (!window)
            return;


        UIView *old =
            [window viewWithTag:9073];

        [old removeFromSuperview];


        CGFloat maxWidth =
            CGRectGetWidth(window.bounds) - 32.0;

        CGFloat width =
            MIN(maxWidth, 470.0);


        UILabel *toast =
            [[UILabel alloc]
                initWithFrame:CGRectMake(
                    (CGRectGetWidth(window.bounds) -
                        width) / 2.0,
                    32.0,
                    width,
                    48.0)];

        toast.tag = 9073;

        toast.text =
            message;

        toast.textAlignment =
            NSTextAlignmentCenter;

        toast.textColor =
            [UIColor whiteColor];

        toast.font =
            [UIFont boldSystemFontOfSize:13.0];

        toast.backgroundColor =
            [UIColor colorWithWhite:0.08
                              alpha:0.95];

        toast.layer.cornerRadius =
            9.0;

        toast.clipsToBounds =
            YES;

        toast.alpha =
            0.0;

        [window addSubview:toast];


        [UIView animateWithDuration:0.20
            animations:^{
                toast.alpha = 1.0;
            }];


        dispatch_after(
            dispatch_time(
                DISPATCH_TIME_NOW,
                (int64_t)(2.5 *
                    NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{

            [UIView animateWithDuration:0.25
                animations:^{
                    toast.alpha = 0.0;
                }
                completion:^(BOOL finished) {
                    (void)finished;
                    [toast removeFromSuperview];
                }];
        });
    });
}


static void __attribute__((unused))
NFNotifyDownloadCompleted(NSString *title) {

    NSString *safeTitle =
        ([title isKindOfClass:[NSString class]] &&
         title.length)
            ? title
            : AFText(@"Contenuto");

    NSString *message =
        [NSString stringWithFormat:
            AFText(@"Download completato: %@"),
            safeTitle];


    dispatch_async(
        dispatch_get_main_queue(), ^{

        UIApplication *app =
            [UIApplication sharedApplication];


        /*
         * Se NineFin è visibile evitiamo una
         * notifica di sistema ridondante.
         */
        /*
         * Active o Inactive:
         * NineFin è visibile oppure sta tornando
         * in foreground. In entrambi i casi
         * evitiamo notifiche di sistema fantasma.
         */
        if (app.applicationState !=
                UIApplicationStateBackground) {

            NFShowDownloadToast(message);
            return;
        }


        /*
         * Solo vero background:
         * notifica locale iOS.
         */
        UILocalNotification *notification =
            [[UILocalNotification alloc] init];

        notification.alertBody =
            message;

        notification.alertAction =
            AFText(@"Apri NineFin");

        notification.hasAction =
            YES;

        notification.soundName =
            UILocalNotificationDefaultSoundName;

        notification.userInfo = @{
            @"ninefin": @"download-complete"
        };

        /*
         * Con una background NSURLSession che prosegue
         * immediatamente con il prossimo elemento della FIFO,
         * NineFin può restare sveglia in background per tutto
         * il batch.
         *
         * Affidiamo quindi la consegna a SpringBoard con una
         * vera local notification schedulata, invece di
         * presentarla sincronicamente durante il wake corrente.
         */
        notification.fireDate =
            [NSDate dateWithTimeIntervalSinceNow:1.0];

        [app scheduleLocalNotification:
            notification];


        NSLog(
            @"NineFin download notification scheduled: %@",
            safeTitle);
    });
}



/*
 * Una sola notifica locale per batch.
 *
 * Foreground: toast.
 * Background/inactive: UILocalNotification.
 *
 * Da chiamare sul main thread.
 */
static BOOL NFNotifySeasonBatchSummary(
    NSString *message,
    NSString *batchID) {

    if (!message.length || !batchID.length)
        return NO;

    UIApplication *app =
        [UIApplication sharedApplication];

    if (app.applicationState == UIApplicationStateActive) {

        UIWindow *window =
            app.keyWindow ?: [app.windows firstObject];

        if (!window)
            return NO;

        NFShowDownloadToast(message);
        return YES;
    }

    /*
     * Se una consegna è stata programmata prima
     * di un'interruzione, non la programmiamo due volte.
     */
    for (UILocalNotification *existing
         in [app scheduledLocalNotifications]) {

        if ([existing.userInfo[@"ninefinSeasonBatchID"]
                isEqualToString:batchID]) {
            return YES;
        }
    }

    UILocalNotification *notification =
        [[UILocalNotification alloc] init];

    notification.alertBody = message;
    notification.alertAction = AFText(@"Apri NineFin");
    notification.hasAction = YES;
    notification.soundName =
        UILocalNotificationDefaultSoundName;

    notification.userInfo = @{
        @"ninefin": @"season-summary",
        @"ninefinSeasonBatchID": batchID
    };

    notification.fireDate =
        [NSDate dateWithTimeIntervalSinceNow:1.0];

    [app scheduleLocalNotification:notification];

    NSLog(
        @"NineFin season summary notification scheduled");

    return YES;
}


static void NFSaveDownloadMetadata(
    NSDictionary *item,
    NSString *storageKey,
    NSString *extension) {

    if (!storageKey.length)
        return;

    NSString *filename =
        [NSString stringWithFormat:
            @"%@.%@",
            storageKey,
            extension.length ? extension : @"media"];

    NSMutableDictionary *meta =
        [NSMutableDictionary dictionary];

    NSString *title = item[@"Name"];
    NSString *type = item[@"Type"];
    NSString *series = item[@"SeriesName"];

    if ([title isKindOfClass:[NSString class]])
        meta[@"title"] = title;

    if ([type isKindOfClass:[NSString class]])
        meta[@"type"] = type;

    if ([series isKindOfClass:[NSString class]])
        meta[@"series"] = series;

    // Solo NSNumber/NSString: un NSNull farebbe fallire NSUserDefaults.
    if ([item[@"ParentIndexNumber"] isKindOfClass:[NSNumber class]])
        meta[@"season"] = item[@"ParentIndexNumber"];

    if ([item[@"IndexNumber"] isKindOfClass:[NSNumber class]])
        meta[@"episode"] = item[@"IndexNumber"];

    if ([item[@"RunTimeTicks"] isKindOfClass:[NSNumber class]])
        meta[@"runtimeTicks"] = item[@"RunTimeTicks"];

    if ([item[@"Id"] isKindOfClass:[NSString class]])
        meta[@"itemId"] = item[@"Id"];

    if (NFServer.length)
        meta[@"server"] = NFServer;

    if (NFUser.length)
        meta[@"user"] = NFUser;

    /*
     * Riscaricando un file non perdiamo progresso o "visto"
     * ancora da sincronizzare con Jellyfin.
     */
    NSDictionary *old = [[NSUserDefaults standardUserDefaults]
        dictionaryForKey:NFDownloadMetadataKey(filename)];

    if ([old[@"offlineDirty"] boolValue]) {
        for (NSString *k in @[@"offlineDirty",
                              @"offlinePositionTicks",
                              @"offlinePlayed",
                              @"offlineUpdatedAt"]) {
            if (old[k]) meta[k] = old[k];
        }
    }

    [[NSUserDefaults standardUserDefaults]
        setObject:meta
        forKey:NFDownloadMetadataKey(filename)];


    [[NSUserDefaults standardUserDefaults]
        synchronize];
}


static void NFCacheDownloadArtwork(
    NSString *itemId,
    NSString *storageKey,
    NSString *extension) {

    if (!itemId.length || !storageKey.length)
        return;

    NSString *filename =
        [NSString stringWithFormat:
            @"%@.%@",
            storageKey,
            extension.length ? extension : @"media"];

    NSString *path =
        [NSString stringWithFormat:
            @"/Items/%@/Images/Primary?"
             "maxHeight=260&quality=75",
            itemId];

    NSMutableURLRequest *request =
        [NSMutableURLRequest
            requestWithURL:NFURL(path)];

    request.timeoutInterval = 15;

    NFHeaders(request);

    [[AFSession()
        dataTaskWithRequest:request
        completionHandler:^(
            NSData *data,
            NSURLResponse *response,
            NSError *error) {

            if (error || !data.length)
                return;

            NSHTTPURLResponse *http =
                (NSHTTPURLResponse *)response;

            if (http.statusCode != 200)
                return;

            UIImage *image =
                [UIImage imageWithData:data];

            if (!image)
                return;

            NSData *jpeg =
                UIImageJPEGRepresentation(
                    image, 0.78);

            if (!jpeg.length)
                return;

            NSURL *destination =
                NFDownloadArtworkURL(filename);

            [jpeg writeToURL:destination
                options:NSDataWritingAtomic
                error:NULL];
        }] resume];
}





#pragma mark - Generic offline download helpers

/*
 * Genera la stessa chiave locale usata dal dettaglio,
 * ma per un NSDictionary arbitrario.
 *
 * Serve per poter accodare gli episodi di una stagione
 * senza creare un NFDetailsController per ciascuno.
 */
static NSString * __attribute__((unused))
NFDownloadStorageKeyForItem(NSDictionary *item) {

    NSString *itemId =
        item[@"Id"];

    if (![itemId isKindOfClass:[NSString class]] ||
        !itemId.length) {

        return @"";
    }


    NSString *server =
        NFServer.length
            ? NFServer
            : @"server";


    NSString *raw =
        [NSString stringWithFormat:
            @"%@__%@",
            server,
            itemId];


    NSMutableString *safe =
        [NSMutableString string];


    NSCharacterSet *allowed =
        [NSCharacterSet
            alphanumericCharacterSet];


    BOOL previousUnderscore =
        NO;


    for (NSUInteger i = 0;
         i < raw.length;
         i++) {

        unichar c =
            [raw characterAtIndex:i];

        if ([allowed
                characterIsMember:c]) {

            [safe appendFormat:@"%C", c];

            previousUnderscore =
                NO;

        } else if (!previousUnderscore) {

            [safe appendString:@"_"];

            previousUnderscore =
                YES;
        }
    }


    while ([safe hasSuffix:@"_"] &&
           safe.length) {

        [safe deleteCharactersInRange:
            NSMakeRange(
                safe.length - 1,
                1)];
    }


    /*
     * Stesso limite già usato dal download singolo.
     */
    if (safe.length > 180) {

        NSString *head =
            [safe substringToIndex:95];

        NSString *tail =
            [safe substringFromIndex:
                safe.length - 80];

        safe =
            [[NSString stringWithFormat:
                @"%@_%@",
                head,
                tail]
                mutableCopy];
    }


    return NFScopeDownloadKey(safe,itemId);
}


/*
 * Ricava l'estensione dell'originale.
 *
 * preferredExtension viene usata dal dettaglio singolo,
 * che può averla già appresa da PlaybackInfo.
 *
 * Per il batch stagione passeremo nil e useremo
 * direttamente Container dell'episodio.
 */
static NSString * __attribute__((unused))
NFDownloadExtensionForItem(
    NSDictionary *item,
    NSString *preferredExtension) {

    NSString *container =
        preferredExtension;


    if (![container
            isKindOfClass:[NSString class]] ||
        !container.length) {

        container =
            item[@"Container"];
    }


    if (![container
            isKindOfClass:[NSString class]] ||
        !container.length) {

        return @"media";
    }


    NSString *first =
        [[container
            componentsSeparatedByString:@","]
            firstObject];


    first =
        [first
            stringByTrimmingCharactersInSet:
                [NSCharacterSet
                    whitespaceAndNewlineCharacterSet]];


    return first.length
        ? first.lowercaseString
        : @"media";
}


/*
 * Accoda il file originale di un item Jellyfin
 * usando tutta l'infrastruttura già esistente:
 *
 * - metadata offline
 * - artwork
 * - Authorization
 * - FIFO
 * - background NSURLSession
 * - taskDescription persistente
 * - notifica di completamento
 */
static BOOL __attribute__((unused))
NFEnqueueOriginalDownloadForItem(
    NSDictionary *item,
    NSString *preferredExtension,
    NFDownloadProgressBlock progress,
    NFDownloadCompletionBlock completion) {

    if (![item
            isKindOfClass:[NSDictionary class]]) {

        return NO;
    }


    NSString *itemId =
        item[@"Id"];


    if (![itemId
            isKindOfClass:[NSString class]] ||
        !itemId.length) {

        return NO;
    }


    NSString *storageKey =
        NFDownloadStorageKeyForItem(
            item);


    if (!storageKey.length)
        return NO;


    NSString *extension =
        NFDownloadExtensionForItem(
            item,
            preferredExtension);


    NFDownloadManager *downloads =
        [NFDownloadManager
            sharedManager];


    /*
     * Questo helper è idempotente:
     * non duplica un file già locale né un task
     * già presente nella FIFO.
     */
    if ([downloads
            isDownloadingItemId:
                storageKey]) {

        return NO;
    }


    if ([downloads
            isDownloadedItemId:
                storageKey
            fileExtension:
                extension]) {

        return NO;
    }


    NFSaveDownloadMetadata(
        item,
        storageKey,
        extension);


    NFCacheDownloadArtwork(
        itemId,
        storageKey,
        extension);


    NSString *path =
        [NSString stringWithFormat:
            @"/Items/%@/Download",
            itemId];


    NSURL *url =
        NFURL(path);


    if (!url) {

        NSError *error =
            [NSError
                errorWithDomain:
                    @"com.godsquantum.afterfin.download"
                code:4
                userInfo:@{
                    NSLocalizedDescriptionKey:
                        AFText(@"URL Jellyfin non valida.")
                }];


        if (completion) {

            dispatch_async(
                dispatch_get_main_queue(), ^{

                completion(
                    nil,
                    error);
            });
        }

        return NO;
    }


    NSMutableURLRequest *request =
        [NSMutableURLRequest
            requestWithURL:url];


    request.HTTPMethod =
        @"GET";

    request.timeoutInterval =
        60.0;


    NFHeaders(request);


    [request
        setValue:
            @"video/*,audio/*,"
             "application/octet-stream,*/*"
        forHTTPHeaderField:
            @"Accept"];


    NSString *title =
        item[@"Name"];


    if (![title
            isKindOfClass:[NSString class]] ||
        !title.length) {

        title =
            AFText(@"Contenuto");
    }


    /*
     * Il flag NSUserDefaults impedisce che
     * venga richiesto più volte.
     */
    NFEnsureDownloadNotificationPermission();


    return [downloads
        enqueueDownloadWithRequest:
            request
        itemId:
            storageKey
        fileExtension:
            extension
        displayTitle:
            title
        progress:
            progress
        completion:
            completion];
}


/*
 * Target debole per NSTimer (il timer trattiene il target):
 * la Home può essere deallocata anche con il timer attivo.
 * I timer a blocchi esistono solo da iOS 10.
 */
@interface NFWeakTimerTarget : NSObject
@property (weak, nonatomic) id target;
@property (assign, nonatomic) SEL selector;
@end

@implementation NFWeakTimerTarget
- (void)fire:(NSTimer *)timer {
    id target = self.target;
    if (!target) {
        [timer invalidate];
        return;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    [target performSelector:self.selector withObject:timer];
#pragma clang diagnostic pop
}
@end


@interface NFHomeController : NFLibraryController
@property (strong, nonatomic) NSArray *resumeItems;
@property (strong, nonatomic) NSArray *nextItems;
@property (strong, nonatomic) NSArray *recentMovies;
@property (strong, nonatomic) NSArray *recentSeries;
@property (strong, nonatomic) NSTimer *refreshTimer;
@property (assign, nonatomic) NSUInteger refreshGeneration;
@property (assign, nonatomic) BOOL hasAppeared;
- (void)renderResume;
- (void)fetchResume:(NSString *)path
          fallback:(BOOL)fallback
        generation:(NSUInteger)generation
            server:(NSString *)server
              user:(NSString *)user;
@end



@implementation NFHomeController

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"AfterFin";

    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc]
            initWithTitle:@"☰"
            style:UIBarButtonItemStylePlain
            target:self action:@selector(openDrawer)];

    UIBarButtonItem *servers = [[UIBarButtonItem alloc]
        initWithTitle:NFAccountName.length?NFAccountName:AFText(@"Profiles")
        style:UIBarButtonItemStylePlain
        target:self action:@selector(openProfiles)];

    UIBarButtonItem *refresh =
        self.navigationItem.rightBarButtonItem;

    self.navigationItem.rightBarButtonItems =
        refresh ? @[refresh, servers] : @[servers];

    [[NSNotificationCenter defaultCenter]
        addObserver:self
        selector:@selector(NFHomeAutoRefresh:)
        name:UIApplicationDidBecomeActiveNotification
        object:nil];

    [self renderResume];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];

    /*
     * Prova a riconciliare eventuali
     * progressi registrati offline.
     */
    __weak NFHomeController *weakSelf = self;

    NFRunOfflineSyncQueue(
        ^(NSInteger synced,
          NSInteger resolved,
          NSInteger pending) {

        (void)resolved;
        (void)pending;

        if (synced <= 0)
            return;

        NFHomeController *vc =
            weakSelf;

        if (!vc)
            return;

        NFShowOfflineSyncToast(
            vc,
            synced);
    });

    if (!self.refreshTimer) {
        NFWeakTimerTarget *proxy = [[NFWeakTimerTarget alloc] init];
        proxy.target = self;
        proxy.selector = @selector(NFHomeAutoRefresh:);

        self.refreshTimer =
            [NSTimer scheduledTimerWithTimeInterval:60.0
            target:proxy
            selector:@selector(fire:)
            userInfo:nil repeats:YES];
    }


    if (self.hasAppeared)
        [self reloadItems];

    self.hasAppeared = YES;
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
}

- (void)dealloc {
    [self.refreshTimer invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)NFHomeAutoRefresh:(id)sender {
    if (!self.isViewLoaded || !self.view.window)
        return;

    if (self.navigationController.topViewController != self)
        return;

    if (self.presentedViewController)
        return;

    __weak NFHomeController *weakSelf = self;

    NFRunOfflineSyncQueue(
        ^(NSInteger synced,
          NSInteger resolved,
          NSInteger pending) {

        (void)resolved;
        (void)pending;

        if (synced <= 0)
            return;

        NFHomeController *vc =
            weakSelf;

        if (!vc)
            return;

        NFShowOfflineSyncToast(
            vc,
            synced);
    });

    [self reloadItems];
}

- (BOOL)validGeneration:(NSUInteger)generation
                server:(NSString *)server
                  user:(NSString *)user {
    return generation == self.refreshGeneration &&
           [NFServer isEqualToString:server] &&
           [NFUser isEqualToString:user];
}

- (NSArray *)extractItems:(id)result {
    if ([result isKindOfClass:[NSArray class]])
        return result;

    if ([result isKindOfClass:[NSDictionary class]]) {
        id items = result[@"Items"];
        if ([items isKindOfClass:[NSArray class]])
            return items;
    }
    return @[];
}

- (void)reloadItems {
    if (!NFServer.length || !NFUser.length) return;

    NSUInteger generation = ++self.refreshGeneration;
    NSString *server = [NFServer copy];
    NSString *user = [NFUser copy];

    // Librerie principali.
    NSString *views = [NSString stringWithFormat:
        @"/Users/%@/Views", user];

    NFRequest(views, @"GET", nil, ^(id result, NSError *error) {
        if (![self validGeneration:generation
                            server:server user:user]) return;

        if (error) {
            if (error.code == 401) {
                NFLogout();
                [(NFAppDelegate *)
                    [UIApplication sharedApplication].delegate
                    showLogin];
            } else {
                NSLog(@"NineFin Views: %@", error);
            }
            return;
        }

        self.items = [self extractItems:result];
        [self.tableView reloadData];
    });

    // Continua a guardare.
    NSString *resume = [NSString stringWithFormat:
        @"/Users/%@/Items/Resume?"
         "Limit=12&MediaTypes=Video&EnableUserData=true",
        user];

    if (NFHomeRailEnabled(0)) {
        [self fetchResume:resume fallback:YES
            generation:generation server:server user:user];
    } else {
        self.resumeItems = @[];
    }

    // Prossimo episodio.
    NSString *next = [NSString stringWithFormat:
        @"/Shows/NextUp?UserId=%@&Limit=12"
         "&EnableUserData=true&ImageTypeLimit=1",
        user];

    if (NFHomeRailEnabled(1)) {
        [self fetchRail:next kind:1 generation:generation
                 server:server user:user];
    } else {
        self.nextItems = @[];
    }

    // Film aggiunti recentemente.
    NSString *movies = [NSString stringWithFormat:
        @"/Users/%@/Items/Latest?"
         "Limit=12&IncludeItemTypes=Movie&EnableUserData=true",
        user];

    if (NFHomeRailEnabled(2)) {
        [self fetchRail:movies kind:2 generation:generation
                 server:server user:user];
    } else {
        self.recentMovies = @[];
    }

    // Serie aggiunte recentemente.
    NSString *series = [NSString stringWithFormat:
        @"/Users/%@/Items/Latest?"
         "Limit=12&IncludeItemTypes=Series&EnableUserData=true",
        user];

    if (NFHomeRailEnabled(3)) {
        [self fetchRail:series kind:3 generation:generation
                 server:server user:user];
    } else {
        self.recentSeries = @[];
    }
}

- (void)fetchResume:(NSString *)path
          fallback:(BOOL)fallback
        generation:(NSUInteger)generation
            server:(NSString *)server
              user:(NSString *)user {

    NFRequest(path, @"GET", nil,
        ^(id result, NSError *error) {

        if (![self validGeneration:generation
                            server:server user:user]) return;

        if (error && error.code == 404 && fallback) {
            NSString *alternate = [NSString stringWithFormat:
                @"/UserItems/Resume?UserId=%@"
                 "&Limit=12&MediaTypes=Video"
                 "&EnableUserData=true", user];

            [self fetchResume:alternate fallback:NO
                generation:generation server:server user:user];
            return;
        }

        if (error) {
            NSLog(@"NineFin Resume: %@", error);
            return;
        }

        NSArray *items = [self extractItems:result];

        NSMutableArray *filtered =
            [NSMutableArray arrayWithCapacity:items.count];

        for (NSDictionary *item in items) {
            NSDictionary *userData =
                [item[@"UserData"]
                    isKindOfClass:[NSDictionary class]]
                    ? item[@"UserData"] : nil;

            id playedValue = userData[@"Played"];
            id positionValue =
                userData[@"PlaybackPositionTicks"];

            BOOL played =
                [playedValue respondsToSelector:
                    @selector(boolValue)]
                    ? [playedValue boolValue]
                    : NO;

            long long position =
                [positionValue respondsToSelector:
                    @selector(longLongValue)]
                    ? [positionValue longLongValue]
                    : 0;

            /*
             * Item già visto e senza posizione:
             * non deve apparire in Continua a guardare.
             */
            if (played && position <= 0) {
                NSLog(
                    @"NineFin Resume: filtered zombie item %@",
                    item[@"Id"] ?: @"unknown");
                continue;
            }

            [filtered addObject:item];
        }

        // Dati identici: niente ricostruzione dell'header.
        if ([filtered isEqualToArray:self.resumeItems]) return;

        self.resumeItems = filtered;
        [self renderResume];
    });
}

- (void)fetchRail:(NSString *)path
             kind:(NSInteger)kind
       generation:(NSUInteger)generation
           server:(NSString *)server
             user:(NSString *)user {

    NFRequest(path, @"GET", nil,
        ^(id result, NSError *error) {

        if (![self validGeneration:generation
                            server:server user:user]) return;

        if (error) {
            NSLog(@"NineFin Home rail %ld: %@",
                (long)kind, error);
            return;
        }

        NSArray *items = [self extractItems:result];

        // Fallback per i server che non restituiscono
        // le serie tramite l'endpoint Latest.
        if (kind == 3 && !items.count &&
            [path containsString:@"/Items/Latest"]) {
            NSString *alternate = [NSString stringWithFormat:
                @"/Users/%@/Items?Recursive=true"
                 "&IncludeItemTypes=Series"
                 "&SortBy=DateCreated&SortOrder=Descending"
                 "&Limit=12", user];

            [self fetchRail:alternate kind:kind
                generation:generation server:server user:user];
            return;
        }

        NSArray *previous =
            kind == 1 ? self.nextItems :
            kind == 2 ? self.recentMovies :
            kind == 3 ? self.recentSeries : nil;

        // Dati identici: niente ricostruzione dell'header.
        if (previous && [previous isEqualToArray:items]) return;

        switch (kind) {
            case 1: self.nextItems = items; break;
            case 2: self.recentMovies = items; break;
            case 3: self.recentSeries = items; break;
            default: return;
        }

        [self renderResume];
    });
}

- (CGFloat)addRail:(NSArray *)items
             title:(NSString *)title
              kind:(NSInteger)kind
            header:(UIView *)header
                 y:(CGFloat)y {

    // Mostriamo sempre Continua a guardare;
    // le altre sezioni vuote vengono nascoste.
    if (!NFHomeRailEnabled(kind)) return y;
    if (!items.count && kind != 0) return y;

    CGFloat width = header.bounds.size.width;

    UILabel *heading = [[UILabel alloc]
        initWithFrame:CGRectMake(16, y, width - 32, 28)];

    heading.text = title;
    heading.textColor = [UIColor whiteColor];
    heading.font = [UIFont boldSystemFontOfSize:19];
    heading.autoresizingMask =
        UIViewAutoresizingFlexibleWidth;

    [header addSubview:heading];

    UIScrollView *scroll = [[UIScrollView alloc]
        initWithFrame:CGRectMake(0, y + 34, width, 200)];

    scroll.showsHorizontalScrollIndicator = NO;
    scroll.backgroundColor = NFBG();
    scroll.autoresizingMask =
        UIViewAutoresizingFlexibleWidth;

    [header addSubview:scroll];

    if (!items.count) {
        UILabel *empty = [[UILabel alloc]
            initWithFrame:CGRectMake(16, 20, width - 32, 35)];
        empty.text = AFText(@"Nessun contenuto da riprendere");
        empty.font = [UIFont systemFontOfSize:14];
        empty.textColor = NFSecondary();
        [scroll addSubview:empty];
    }

    NSUInteger count = MIN((NSUInteger)12, items.count);

    for (NSUInteger i = 0; i < count; i++) {
        NSDictionary *item = items[i];
        CGFloat x = 16 + i * 136;

        UIButton *card =
            [UIButton buttonWithType:UIButtonTypeCustom];

        card.frame = CGRectMake(x, 0, 122, 196);
        card.backgroundColor = NFPanel();
        card.layer.cornerRadius = 7;
        card.clipsToBounds = YES;
        card.tag = kind * 1000 + i;

        [card addTarget:self action:@selector(openRailItem:)
            forControlEvents:UIControlEventTouchUpInside];

        UIImageView *poster = [[UIImageView alloc]
            initWithFrame:CGRectMake(0, 0, 122, 150)];

        poster.backgroundColor = NFPanel();
        poster.contentMode = UIViewContentModeScaleAspectFill;
        poster.clipsToBounds = YES;
        [card addSubview:poster];

        NSString *itemId = item[@"Id"];
        NFPoster(itemId, poster);

        // Barra di avanzamento solo per i contenuti
        // che possiedono una posizione di visione.
        double position =
            [item[@"UserData"][@"PlaybackPositionTicks"]
                doubleValue];
        double duration = [item[@"RunTimeTicks"] doubleValue];

        if (position > 0 && duration > 0) {
            CGFloat fraction = (CGFloat)MAX(
                0.0, MIN(1.0, position / duration));

            UIView *track = [[UIView alloc]
                initWithFrame:CGRectMake(0, 146, 122, 4)];
            track.backgroundColor =
                [UIColor colorWithWhite:0.30 alpha:1];

            UIView *fill = [[UIView alloc]
                initWithFrame:CGRectMake(0, 0,
                    122 * fraction, 4)];
            fill.backgroundColor = NFAccent();

            [track addSubview:fill];
            [card addSubview:track];
        }

        NSString *name = item[@"Name"] ?: AFText(@"Contenuto");

        if ([item[@"Type"] isEqualToString:@"Episode"] &&
            [item[@"SeriesName"] isKindOfClass:[NSString class]]) {
            name = [NSString stringWithFormat:@"%@ · %@",
                item[@"SeriesName"], name];
        }

        UILabel *label = [[UILabel alloc]
            initWithFrame:CGRectMake(6, 155, 110, 36)];

        label.text = name;
        label.textColor = [UIColor whiteColor];
        label.font = [UIFont systemFontOfSize:12];
        label.numberOfLines = 2;

        [card addSubview:label];
        [scroll addSubview:card];
    }

    scroll.contentSize = CGSizeMake(
        MAX(width, 16 + count * 136), 200);

    return y + 245;
}

- (void)renderResume {
    CGFloat width = self.tableView.bounds.size.width;
    CGFloat previousOffset = self.tableView.contentOffset.y;

    UIView *header = [[UIView alloc]
        initWithFrame:CGRectMake(0, 0, width, 1)];

    header.backgroundColor = NFBG();
    header.autoresizingMask =
        UIViewAutoresizingFlexibleWidth;

    CGFloat y = 12;

    y = [self addRail:self.resumeItems ?: @[]
               title:AFText(@"Continua a guardare")
                kind:0 header:header y:y];

    y = [self addRail:self.nextItems ?: @[]
               title:AFText(@"Prossimo")
                kind:1 header:header y:y];

    y = [self addRail:self.recentMovies ?: @[]
               title:AFText(@"Film recenti")
                kind:2 header:header y:y];

    y = [self addRail:self.recentSeries ?: @[]
               title:AFText(@"Serie recenti")
                kind:3 header:header y:y];

    header.frame = CGRectMake(0, 0, width, y + 8);

    self.tableView.tableHeaderView = header;

    // Evita di riportare in cima la dashboard
    // a ogni aggiornamento automatico.
    if (previousOffset > 0 && self.tableView.window) {
        CGFloat maximum = MAX(0,
            self.tableView.contentSize.height -
            self.tableView.bounds.size.height);

        self.tableView.contentOffset =
            CGPointMake(0, MIN(previousOffset, maximum));
    }
}

- (void)openRailItem:(UIButton *)button {
    NSInteger kind = button.tag / 1000;
    NSUInteger index = (NSUInteger)(button.tag % 1000);

    NSArray *items = nil;
    switch (kind) {
        case 0: items = self.resumeItems; break;
        case 1: items = self.nextItems; break;
        case 2: items = self.recentMovies; break;
        case 3: items = self.recentSeries; break;
        default: return;
    }

    if (index >= items.count) return;

    NSDictionary *item = items[index];
    NSString *type = item[@"Type"] ?: @"";

    // NineFin 0.5.1:
    // Gli episodi selezionati dalla Home
    // devono partire immediatamente.
    if ([type isEqualToString:@"Episode"] ||
        (kind == 0 &&
         [@[@"Movie", @"Video", @"Trailer"]
             containsObject:type])) {
        [self playItem:item];
        return;
    }

    if ([@[@"Movie", @"Series", @"Episode",
           @"Video", @"Trailer"] containsObject:type]) {

        NFDetailsController *details =
            [[NFDetailsController alloc]
                initWithItem:item owner:self];

        [self.navigationController
            pushViewController:details animated:YES];
        return;
    }

    if ([type isEqualToString:@"Audio"]) {
        [self playItem:item];
        return;
    }

    NSString *itemId = item[@"Id"];
    if (!itemId.length) return;

    NFLibraryController *next =
        [[NFLibraryController alloc]
            initWithParent:itemId
            title:item[@"Name"] ?: AFText(@"Contenuti")];

    [self.navigationController
        pushViewController:next animated:YES];
}

- (void)openProfiles {[(NFAppDelegate *)[UIApplication sharedApplication].delegate showProfilesFrom:self];}
- (void)openServers {
    NFServersController *vc = [[NFServersController alloc]
        initWithStyle:UITableViewStyleGrouped];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)openDrawer {
    NFDrawerController *drawer =
        [[NFDrawerController alloc] init];

    drawer.host = self;
    drawer.modalPresentationStyle =
        UIModalPresentationOverFullScreen;
    drawer.modalTransitionStyle =
        UIModalTransitionStyleCrossDissolve;

    [self presentViewController:drawer
        animated:YES completion:nil];
}

- (NSString *)tableView:(UITableView *)tableView
 titleForHeaderInSection:(NSInteger)section {
    return AFText(@"LE TUE LIBRERIE");
}

- (void)tableView:(UITableView *)tableView
 willDisplayHeaderView:(UIView *)view
 forSection:(NSInteger)section {
    UITableViewHeaderFooterView *header =
        (UITableViewHeaderFooterView *)view;
    header.contentView.backgroundColor = NFBG();
    header.textLabel.textColor = NFSecondary();
}

@end



#pragma mark - Server salvati

@implementation NFServersController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Server";
    self.tableView.backgroundColor = NFBG();
    self.tableView.separatorColor = NFPanel();
    self.tableView.tableFooterView = [[UIView alloc] init];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)table {
    return 4;
}

- (NSInteger)tableView:(UITableView *)table
 numberOfRowsInSection:(NSInteger)section {
    if (section == 0 || section == 3) return 1;
    return NFServerList().count;
}

- (NSString *)tableView:(UITableView *)table
 titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return AFText(@"SERVER ATTIVO");
        case 1: return AFText(@"CAMBIA SERVER");
        case 2: return AFText(@"PREDEFINITO ALL'AVVIO");
        default: return AFText(@"GESTIONE");
    }
}

- (void)tableView:(UITableView *)table
 willDisplayHeaderView:(UIView *)view
 forSection:(NSInteger)section {
    if ([view isKindOfClass:[UITableViewHeaderFooterView class]]) {
        UITableViewHeaderFooterView *header =
            (UITableViewHeaderFooterView *)view;
        header.contentView.backgroundColor = NFBG();
        header.textLabel.textColor = NFSecondary();
    }
}

- (UITableViewCell *)tableView:(UITableView *)table
 cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleSubtitle
        reuseIdentifier:nil];

    cell.backgroundColor = NFPanel();
    cell.textLabel.textColor = [UIColor whiteColor];
    cell.detailTextLabel.textColor = NFSecondary();
    cell.tintColor = NFAccent();
    cell.textLabel.adjustsFontSizeToFitWidth = YES;
    cell.textLabel.minimumScaleFactor = 0.65;

    NSArray *servers = NFServerList();
    NSString *selected = [[NSUserDefaults standardUserDefaults]
        stringForKey:@"NineFin.DefaultServer"];

    if (path.section == 0) {
        cell.textLabel.text = NFServer ?: AFText(@"Nessuno");
        cell.detailTextLabel.text =
            NFToken.length ? AFText(@"Sessione salvata") : AFText(@"Accesso richiesto");
    } else if (path.section == 3) {
        cell.textLabel.text = AFText(@"＋ Aggiungi server");
        cell.textLabel.textColor = NFAccent();
    } else if (path.row < servers.count) {
        NSString *url = servers[path.row];
        cell.textLabel.text = url;

        BOOL checked = path.section == 1
            ? [url isEqualToString:NFServer]
            : [url isEqualToString:selected];

        cell.accessoryType = checked
            ? UITableViewCellAccessoryCheckmark
            : UITableViewCellAccessoryNone;
    }

    return cell;
}

- (void)tableView:(UITableView *)table
 didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];

    NSArray *servers = NFServerList();
    NFAppDelegate *app =
        (NFAppDelegate *)[UIApplication sharedApplication].delegate;

    if (path.section == 1 && path.row < servers.count) {
        if(NFOfflineSyncRunning){NFAlert(self,AFText(@"Profiles"),AFText(@"Offline sync is running. Try again shortly."));return;}
        NFActivateServer(servers[path.row]);

        if (NFToken.length && NFUser.length)
            [app showLibrary];
        else
            [app showLogin];

        return;
    }

    if (path.section == 2 && path.row < servers.count) {
        [[NSUserDefaults standardUserDefaults]
            setObject:servers[path.row]
            forKey:@"NineFin.DefaultServer"];

        [self.tableView reloadData];
        return;
    }

    if (path.section != 3) return;

    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:AFText(@"Aggiungi server")
        message:AFText(@"Inserisci l'URL completo di Jellyfin.")
        preferredStyle:UIAlertControllerStyleAlert];

    [alert addTextFieldWithConfigurationHandler:
        ^(UITextField *field) {
            field.placeholder = @"https://jellyfin.example.com";
            field.keyboardType = UIKeyboardTypeURL;
            field.autocapitalizationType =
                UITextAutocapitalizationTypeNone;
            field.autocorrectionType =
                UITextAutocorrectionTypeNo;
        }];

    [alert addAction:[UIAlertAction
        actionWithTitle:AFText(@"Annulla")
        style:UIAlertActionStyleCancel handler:nil]];

    [alert addAction:[UIAlertAction
        actionWithTitle:AFText(@"Salva e accedi")
        style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            NSString *url =
                NFCleanServer(alert.textFields.firstObject.text);

            NSURL *parsed = [NSURL URLWithString:url];

            if (!parsed.host.length ||
                !([parsed.scheme.lowercaseString
                    isEqualToString:@"http"] ||
                  [parsed.scheme.lowercaseString
                    isEqualToString:@"https"])) {
                NFAlert(self, AFText(@"URL non valido"),
                    AFText(@"Utilizza http:// oppure https://."));
                return;
            }

            if(NFOfflineSyncRunning){NFAlert(self,AFText(@"Profiles"),AFText(@"Offline sync is running. Try again shortly."));return;}
            NFRememberServer(url);
            NFActivateServer(url);

            if (NFToken.length && NFUser.length)
                [app showLibrary];
            else
                [app showLogin];
        }]];

    [self presentViewController:alert animated:YES completion:nil];
}

@end

#pragma mark - Menu laterale


@interface NFHomeSectionsController : UITableViewController
@end

@implementation NFHomeSectionsController

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = AFText(@"Personalizza home");
    self.tableView.backgroundColor = NFBG();
    self.tableView.separatorColor = NFPanel();
    self.tableView.tableFooterView = [[UIView alloc] init];
    self.tableView.rowHeight = 58;
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return 4;
}

- (NSString *)tableView:(UITableView *)tableView
 titleForHeaderInSection:(NSInteger)section {
    return AFText(@"SEZIONI DELLA DASHBOARD");
}

- (void)tableView:(UITableView *)tableView
 willDisplayHeaderView:(UIView *)view
 forSection:(NSInteger)section {
    if (![view isKindOfClass:
            [UITableViewHeaderFooterView class]]) return;

    UITableViewHeaderFooterView *header =
        (UITableViewHeaderFooterView *)view;

    header.contentView.backgroundColor = NFBG();
    header.textLabel.textColor = NFSecondary();
}

- (UITableViewCell *)tableView:(UITableView *)tableView
        cellForRowAtIndexPath:(NSIndexPath *)path {

    NSArray *titles = @[
        AFText(@"Continua a guardare"),
        AFText(@"Prossimo"),
        AFText(@"Film recenti"),
        AFText(@"Serie recenti")
    ];

    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault
        reuseIdentifier:nil];

    cell.backgroundColor = NFPanel();
    cell.textLabel.textColor = [UIColor whiteColor];
    cell.textLabel.font = [UIFont systemFontOfSize:16];
    cell.textLabel.text = titles[path.row];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.tag = path.row;
    toggle.onTintColor = NFAccent();
    toggle.on = NFHomeRailEnabled(path.row);

    [toggle addTarget:self
        action:@selector(sectionChanged:)
        forControlEvents:UIControlEventValueChanged];

    cell.accessoryView = toggle;
    return cell;
}

- (void)sectionChanged:(UISwitch *)toggle {
    NSString *key = [NSString stringWithFormat:
        @"NineFin.Home.%ld", (long)toggle.tag];

    NSUserDefaults *defaults =
        [NSUserDefaults standardUserDefaults];

    [defaults setBool:toggle.on forKey:key];
    [defaults synchronize];
}

@end


@interface NFDiscoveryController : NFLibraryController <UISearchBarDelegate>
@property (assign, nonatomic) BOOL favoritesOnly;
@property (strong, nonatomic) UISearchBar *nfSearchBar;
@property (assign, nonatomic) NSUInteger requestVersion;
@property (assign, nonatomic) BOOL hasOpened;
- (instancetype)initWithFavorites:(BOOL)favorites;
@end

@implementation NFDiscoveryController

- (instancetype)initWithFavorites:(BOOL)favorites {
    self = [super initWithParent:@"__discovery__"
                           title:favorites ? AFText(@"Preferiti") : AFText(@"Ricerca")];
    if (self) self.favoritesOnly = favorites;
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    if (!self.favoritesOnly) {
        self.nfSearchBar = [[UISearchBar alloc]
            initWithFrame:CGRectMake(
                0, 0, self.view.bounds.size.width, 52)];

        self.nfSearchBar.delegate = self;
        self.nfSearchBar.placeholder = AFText(@"Cerca film, serie, episodi");
        self.nfSearchBar.barStyle = UIBarStyleBlack;
        self.nfSearchBar.barTintColor = NFPanel();
        self.nfSearchBar.tintColor = NFAccent();

        self.tableView.tableHeaderView = self.nfSearchBar;
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];

    if (self.hasOpened && self.favoritesOnly)
        [self reloadItems];

    self.hasOpened = YES;
}

- (void)dealloc {
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
}

- (void)searchBar:(UISearchBar *)searchBar
    textDidChange:(NSString *)text {

    [NSObject cancelPreviousPerformRequestsWithTarget:self
        selector:@selector(reloadItems) object:nil];

    [self performSelector:@selector(reloadItems)
        withObject:nil afterDelay:0.40];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [NSObject cancelPreviousPerformRequestsWithTarget:self
        selector:@selector(reloadItems) object:nil];

    [searchBar resignFirstResponder];
    [self reloadItems];
}

- (void)tableView:(UITableView *)tableView
 didSelectRowAtIndexPath:(NSIndexPath *)indexPath {

    [self.nfSearchBar resignFirstResponder];

    [super tableView:tableView
        didSelectRowAtIndexPath:indexPath];
}

- (void)showEmpty:(NSString *)message {
    if (self.items.count) {
        self.tableView.backgroundView = nil;
        return;
    }

    UILabel *hint = [[UILabel alloc]
        initWithFrame:CGRectMake(
            20, 0, self.view.bounds.size.width - 40, 90)];

    hint.text = message;
    hint.textAlignment = NSTextAlignmentCenter;
    hint.textColor = NFSecondary();
    hint.numberOfLines = 3;
    hint.font = [UIFont systemFontOfSize:14];

    self.tableView.backgroundView = hint;
}

- (void)reloadItems {
    NSUInteger version = ++self.requestVersion;

    NSString *server = [NFServer copy];
    NSString *user = [NFUser copy];

    NSString *term = [self.nfSearchBar.text
        stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];

    if (!self.favoritesOnly && term.length < 2) {
        self.items = @[];
        [self.tableView reloadData];
        [self showEmpty:
            AFText(@"Digita almeno due caratteri per cercare.")];
        return;
    }

    NSURLComponents *query =
        [NSURLComponents componentsWithString:
            [NSString stringWithFormat:
                @"/Users/%@/Items", user ?: @""]];

    NSMutableArray *parameters =
        [NSMutableArray arrayWithArray:@[
            [NSURLQueryItem queryItemWithName:@"Recursive"
                value:@"true"],
            [NSURLQueryItem queryItemWithName:@"IncludeItemTypes"
                value:@"Movie,Series,Episode"],
            [NSURLQueryItem queryItemWithName:@"EnableUserData"
                value:@"true"],
            [NSURLQueryItem queryItemWithName:@"Limit"
                value:@"100"]
        ]];

    if (self.favoritesOnly) {
        [parameters addObject:[NSURLQueryItem
            queryItemWithName:@"Filters"
            value:@"IsFavorite"]];

        [parameters addObject:[NSURLQueryItem
            queryItemWithName:@"SortBy"
            value:@"SortName"]];
    } else {
        [parameters addObject:[NSURLQueryItem
            queryItemWithName:@"SearchTerm" value:term]];
    }

    query.queryItems = parameters;

    __weak NFDiscoveryController *weakSelf = self;

    NFRequest(query.string, @"GET", nil,
        ^(id result, NSError *error) {

            NFDiscoveryController *vc = weakSelf;

            if (!vc || vc.requestVersion != version ||
                ![NFServer isEqualToString:server] ||
                ![NFUser isEqualToString:user])
                return;

            if (error) {
                if (error.code == 401) {
                    NFLogout();

                    [(NFAppDelegate *)
                        [UIApplication sharedApplication].delegate
                        showLogin];
                } else {
                    NFAlert(vc, AFText(@"Errore Jellyfin"),
                        error.localizedDescription ?:
                            AFText(@"Richiesta fallita"));
                }
                return;
            }

            NSArray *items =
                [result isKindOfClass:[NSDictionary class]]
                    ? result[@"Items"] : nil;

            vc.items =
                [items isKindOfClass:[NSArray class]]
                    ? items : @[];

            [vc.tableView reloadData];

            [vc showEmpty:vc.favoritesOnly
                ? AFText(@"Nessun preferito da mostrare.")
                : AFText(@"Nessun risultato trovato.")];
        });
}

@end

@implementation NFDrawerController

- (void)viewDidLoad {
    [super viewDidLoad];

    CGFloat width = self.view.bounds.size.width;
    CGFloat height = self.view.bounds.size.height;
    CGFloat panelWidth = MIN(310, width * 0.82);

    UIControl *shade = [[UIControl alloc]
        initWithFrame:self.view.bounds];
    shade.autoresizingMask =
        UIViewAutoresizingFlexibleWidth |
        UIViewAutoresizingFlexibleHeight;
    shade.backgroundColor =
        [UIColor colorWithWhite:0 alpha:0.65];
    [shade addTarget:self action:@selector(closeMenu)
        forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:shade];

    UIView *panel = [[UIView alloc]
        initWithFrame:CGRectMake(0, 0, panelWidth, height)];
    panel.backgroundColor = NFPanel();
    panel.autoresizingMask = UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:panel];

    UILabel *logo = [[UILabel alloc]
        initWithFrame:CGRectMake(20, 32, panelWidth - 30, 44)];
    logo.text = @"☰   AfterFin";
    logo.font = [UIFont boldSystemFontOfSize:25];
    logo.textColor = NFAccent();
    [panel addSubview:logo];

    UITableView *menu = [[UITableView alloc]
        initWithFrame:CGRectMake(0, 100,
            panelWidth, height - 100)
        style:UITableViewStylePlain];

    menu.autoresizingMask = UIViewAutoresizingFlexibleHeight;
    menu.backgroundColor = NFPanel();
    menu.separatorColor = NFBG();
    menu.tableFooterView = [[UIView alloc] init];
    menu.rowHeight = 58;
    menu.dataSource = self;
    menu.delegate = self;

    [panel addSubview:menu];
}

- (void)closeMenu {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)table
 numberOfRowsInSection:(NSInteger)section {
    return 11;
}

- (UITableViewCell *)tableView:(UITableView *)table
 cellForRowAtIndexPath:(NSIndexPath *)index {
    NSArray *titles = @[
        AFText(@"Home"),
        AFText(@"Ricerca"),
        AFText(@"Preferiti"),
        AFText(@"Scaricati"),
        AFText(@"Personalizza home"),
        AFText(@"Server e predefinito"),
        AFText(@"Aggiungi server"),
        AFText(@"Scansiona librerie"),
        AFText(@"Qualità streaming"),
        AFText(@"Disconnetti"),
        AFText(@"Interface language")
    ];

    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault
        reuseIdentifier:nil];

    cell.textLabel.text = titles[index.row];
    cell.textLabel.textColor = [UIColor whiteColor];
    cell.backgroundColor = NFPanel();

    UIView *selected = [[UIView alloc] init];
    selected.backgroundColor = NFBG();
    cell.selectedBackgroundView = selected;

    return cell;
}


- (void)tableView:(UITableView *)table
 didSelectRowAtIndexPath:(NSIndexPath *)index {

    NSInteger newSelection = index.row;

    NSInteger selection =
        newSelection > 3
            ? newSelection - 3
            : newSelection;

    UIViewController *host = self.host;

    [self dismissViewControllerAnimated:YES completion:^{
        if(newSelection==10){
            NFChoiceController *picker=[[NFChoiceController alloc]initWithStyle:UITableViewStyleGrouped];
            picker.title=AFText(@"Interface language");picker.current=@(AFLanguageIndex());
            picker.entries=@[@{@"title":@"English",@"value":@0},@{@"title":@"Français",@"value":@1},@{@"title":@"简体中文",@"value":@2},@{@"title":@"Italiano",@"value":@3}];
            picker.picked=^(NSNumber *selected){
                AFSetLanguage(selected.integerValue);
                dispatch_async(dispatch_get_main_queue(),^{
                    NFAppDelegate *app=(NFAppDelegate *)[UIApplication sharedApplication].delegate;
                    if(NFToken.length)[app showLibrary];else [app showLogin];
                });
            };
            [host.navigationController pushViewController:picker animated:YES];return;
        }
        if (selection == 0) return;

        if (newSelection == 3) {
            NFDownloadsController *downloads =
                [[NFDownloadsController alloc]
                    initWithStyle:UITableViewStylePlain];

            [host.navigationController
                pushViewController:downloads
                animated:YES];

            return;
        }

        if (newSelection == 1 || newSelection == 2) {
            NFDiscoveryController *discovery =
                [[NFDiscoveryController alloc]
                    initWithFavorites:(newSelection == 2)];

            [host.navigationController
                pushViewController:discovery animated:YES];

            return;
        }

        if (selection == 1) {
            NFHomeSectionsController *settings =
                [[NFHomeSectionsController alloc]
                    initWithStyle:UITableViewStyleGrouped];

            [host.navigationController
                pushViewController:settings animated:YES];
            return;
        }

        if (selection == 2 || selection == 3) {
            NFServersController *servers =
                [[NFServersController alloc]
                    initWithStyle:UITableViewStyleGrouped];

            [host.navigationController
                pushViewController:servers animated:YES];

            if (selection == 3) {
                [servers.tableView scrollToRowAtIndexPath:
                    [NSIndexPath indexPathForRow:0 inSection:3]
                    atScrollPosition:UITableViewScrollPositionBottom
                    animated:YES];
            }
            return;
        }

        if (selection == 4) {
            NSString *message = [NSString stringWithFormat:
                AFText(@"Vuoi avviare una nuova scansione delle "
                 @"librerie Jellyfin sul server attivo?\n\n%@"),
                NFServer ?: AFText(@"Nessun server")];

            UIAlertController *confirm = [UIAlertController
                alertControllerWithTitle:AFText(@"Scansione librerie")
                message:message
                preferredStyle:UIAlertControllerStyleAlert];

            [confirm addAction:[UIAlertAction
                actionWithTitle:AFText(@"Annulla")
                style:UIAlertActionStyleCancel handler:nil]];

            [confirm addAction:[UIAlertAction
                actionWithTitle:AFText(@"Avvia scansione")
                style:UIAlertActionStyleDestructive
                handler:^(UIAlertAction *action) {

                    NFRequest(@"/Library/Refresh", @"POST",
                        nil, ^(id result, NSError *error) {

                        if (error) {
                            NSString *detail =
                                error.localizedDescription;

                            if (error.code == 401 ||
                                error.code == 403) {
                                detail =
                                    AFText(@"Jellyfin richiede "
                                     @"un account amministratore "
                                     @"per avviare la scansione.");
                            }

                            NFAlert(host,
                                AFText(@"Scansione non avviata"),
                                detail ?: AFText(@"Errore sconosciuto"));
                            return;
                        }

                        NFAlert(host,
                            AFText(@"Richiesta accettata"),
                            AFText(@"Jellyfin ha ricevuto la richiesta "
                             @"di scansione. L'operazione "
                             @"continua sul server."));
                    });
                }]];

            [host presentViewController:confirm
                animated:YES completion:nil];
            return;
        }


        if (selection == 5) {
            NSArray *rates = @[
                @800000, @1500000, @2500000, @4000000, @6000000, @8000000
            ];

            NSArray *names = @[
                @"0,8 Mbps",
                @"1,5 Mbps",
                @"2,5 Mbps",
                @"4 Mbps", @"6 Mbps", @"8 Mbps"
            ];

            NSMutableArray *choices =
                [NSMutableArray array];

            for (NSUInteger i = 0; i < rates.count; i++) {
                [choices addObject:@{
                    @"title": names[i],
                    @"value": rates[i]
                }];
            }

            NFChoiceController *picker =
                [[NFChoiceController alloc]
                    initWithStyle:UITableViewStyleGrouped];

            picker.title = AFText(@"Qualità streaming");
            picker.entries = choices;
            picker.current = @(NFStreamingBitrate());

            picker.picked = ^(NSNumber *selected) {
                [[NSUserDefaults standardUserDefaults]
                    setInteger:selected.integerValue
                    forKey:@"NineFin.StreamingBitrate"];
            };

            [host.navigationController
                pushViewController:picker animated:YES];
            return;
        }

        if (selection == 6) {
            NFRequest(@"/Sessions/Logout", @"POST",
                nil, ^(id result, NSError *error) {});

            NFLogoutForgettingCredentials();

            [(NFAppDelegate *)
                [UIApplication sharedApplication].delegate
                showLogin];
        }
    }];
}


@end



#pragma mark - Schede dettagliate NineFin

@implementation NFDetailsController


- (void)nfLoadTracks {
    NSArray *sources = self.item[@"MediaSources"];

    if ([sources isKindOfClass:[NSArray class]] &&
        sources.count) {
        [self nfApplySources:sources];
        return;
    }

    NSString *itemId = self.item[@"Id"];
    NSString *server = [NFServer copy];
    NSString *user = [NFUser copy];

    if (!itemId.length || !user.length)
        return;

    NSString *path = [NSString stringWithFormat:
        @"/Items/%@/PlaybackInfo?UserId=%@",
        itemId, user];

    __weak NFDetailsController *weakSelf = self;

    NFRequest(path, @"GET", nil,
        ^(id result, NSError *error) {

        NFDetailsController *vc = weakSelf;

        if (!vc ||
            ![NFServer isEqualToString:server] ||
            ![NFUser isEqualToString:user])
            return;

        if (error) {
            NSLog(@"NineFin tracks: %@", error);
            [vc nfLoadTracksFromItem:itemId server:server user:user];
            return;
        }

        [vc nfApplySources:result[@"MediaSources"]];
    });
}

/*
 * Ripiego se PlaybackInfo fallisce sul server: le stesse media
 * source arrivano anche dall'item con Fields=MediaSources.
 */
- (void)nfLoadTracksFromItem:(NSString *)itemId
                      server:(NSString *)server
                        user:(NSString *)user {
    NSString *path = [NSString stringWithFormat:
        @"/Users/%@/Items/%@?Fields=MediaSources,MediaStreams",
        user, itemId];

    __weak NFDetailsController *weakSelf = self;

    NFRequest(path, @"GET", nil,
        ^(id result, NSError *error) {

        NFDetailsController *vc = weakSelf;

        if (!vc ||
            ![NFServer isEqualToString:server] ||
            ![NFUser isEqualToString:user])
            return;

        if (error || ![result isKindOfClass:[NSDictionary class]]) {
            NSLog(@"NineFin tracks fallback: %@", error);
            return;
        }

        NSLog(@"NineFin tracks: loaded from item fallback");
        [vc nfApplySources:result[@"MediaSources"]];
    });
}


- (void)nfApplySources:(NSArray *)sources {
    if (![sources isKindOfClass:[NSArray class]])
        return;

    for (id value in sources) {
        if (![value isKindOfClass:[NSDictionary class]])
            continue;

        NSDictionary *source = value;
        NSString *sid = source[@"Id"];
        NSArray *streams = source[@"MediaStreams"];

        if (![sid isKindOfClass:[NSString class]] ||
            ![streams isKindOfClass:[NSArray class]])
            continue;

        if (![sid isEqualToString:self.nfSourceId]) {
            self.nfAudio = nil;
            self.nfSubtitle = nil;
        }

        NSString *container = source[@"Container"];

        if ([container isKindOfClass:[NSString class]] &&
            container.length) {

            NSString *first =
                [[container componentsSeparatedByString:@","]
                    firstObject];

            self.nfDownloadExtension =
                first.lowercaseString;
        }

        self.nfSourceId = sid;
        self.nfStreams = streams;
        [self renderHeader];
        break;
    }
}

- (NSString *)nfTrackName:(NSDictionary *)track {
    NSString *name = track[@"DisplayTitle"];

    if (![name isKindOfClass:[NSString class]] ||
        !name.length)
        name = track[@"Language"];

    if (![name isKindOfClass:[NSString class]] ||
        !name.length)
        name = AFText(@"Sconosciuta");

    return [NSString stringWithFormat:@"%@ (#%@)",
        name, track[@"Index"] ?: @"?"];
}

- (NSString *)nfSelectionLabel:(NSNumber *)index
                          type:(NSString *)type {
    if (!index && [type isEqualToString:@"Subtitle"])
        index = NFDefaultSubtitleChoice();

    if (!index)
        return AFText(@"Automatica");

    if (index.integerValue == -1)
        return AFText(@"Disattivati");

    for (NSDictionary *track in self.nfStreams) {
        if ([track[@"Type"] isEqualToString:type] &&
            [track[@"Index"] isEqual:index])
            return [self nfTrackName:track];
    }

    return AFText(@"Traccia scelta");
}

- (void)nfChoose:(NSString *)type {
    if (!self.nfSourceId.length) {
        NFAlert(self, AFText(@"Tracce non caricate"),
            AFText(@"Attendi il caricamento dei dettagli."));
        return;
    }

    BOOL sub = [type isEqualToString:@"Subtitle"];

    NSMutableArray *entries =
        [NSMutableArray arrayWithObject:@{
            @"title": AFText(@"Automatica"),
            @"value": @(-2)
        }];

    if (sub) {
        [entries addObject:@{
            @"title": AFText(@"Disattivati"),
            @"value": @(-1)
        }];
    }

    for (NSDictionary *track in self.nfStreams) {
        if (![track isKindOfClass:[NSDictionary class]] ||
            ![track[@"Type"] isEqualToString:type] ||
            ![track[@"Index"] isKindOfClass:[NSNumber class]])
            continue;

        [entries addObject:@{
            @"title": [self nfTrackName:track],
            @"value": track[@"Index"]
        }];
    }

    NFChoiceController *picker =
        [[NFChoiceController alloc]
            initWithStyle:UITableViewStyleGrouped];

    picker.title = sub ? AFText(@"Sottotitoli") : @"Audio";
    picker.entries = entries;
    picker.current =
        (sub ? (self.nfSubtitle ?: NFDefaultSubtitleChoice())
             : self.nfAudio) ?: @(-2);


    __weak NFDetailsController *weakSelf = self;

    picker.picked = ^(NSNumber *number) {
        NFDetailsController *vc = weakSelf;
        if (!vc) return;

        NSNumber *chosen =
            number.integerValue == -2 ? nil : number;

        if (sub) {
            vc.nfSubtitle = chosen;

            // Disattivati/Automatica diventano il default
            // per i prossimi episodi.
            if (!chosen || chosen.integerValue == -1) {
                [[NSUserDefaults standardUserDefaults]
                    setInteger:chosen ? -1 : -2
                    forKey:NFSubtitleModeKey];
            }
        } else {
            vc.nfAudio = chosen;
        }


        [vc renderHeader];
    };

    [self.navigationController
        pushViewController:picker animated:YES];
}

- (void)nfChooseAudio {
    [self nfChoose:@"Audio"];
}

- (void)nfChooseSubtitles {
    [self nfChoose:@"Subtitle"];
}
- (void)nfChoosePlaybackMode {
    NFChoiceController *picker=[[NFChoiceController alloc]initWithStyle:UITableViewStyleGrouped];
    picker.title=AFText(@"Playback mode");picker.current=@(AFPlaybackMode());
    NSMutableArray *choices=[NSMutableArray array];
    for(NSNumber *n in @[@1,@0,@2,@3])[choices addObject:@{@"title":AFModeTitle(n.integerValue),@"value":n}];
    picker.entries=choices;__weak NFDetailsController *weak=self;
    picker.picked=^(NSNumber *n){[[NSUserDefaults standardUserDefaults] setInteger:n.integerValue forKey:@"AfterFin.PlaybackMode"];[weak renderHeader];};
    [self.navigationController pushViewController:picker animated:YES];
}


- (instancetype)initWithItem:(NSDictionary *)item
                       owner:(NFLibraryController *)owner {
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (self) {
        _item = [item copy];
        _playerOwner = owner;
        _seasons = @[];
        _episodes = @[];
        _seasonId = nil;
    }
    return self;
}

- (BOOL)isSeries {
    return [self.item[@"Type"] isEqualToString:@"Series"];
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = self.item[@"Name"] ?: AFText(@"Dettagli");

    self.tableView.backgroundColor = NFBG();
    self.tableView.separatorColor = NFPanel();
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 70;
    self.tableView.tableFooterView = [[UIView alloc] init];

    [self renderHeader];
    [self reloadDetails];

    [[NSNotificationCenter defaultCenter]
        addObserver:self
        selector:
            @selector(nfSeasonDownloadStateChanged:)
        name:
            NFDownloadManagerDidCompleteNotification
        object:nil];

    [[NSNotificationCenter defaultCenter]
        addObserver:self
        selector:
            @selector(nfSeasonDownloadStateChanged:)
        name:
            NFDownloadManagerQueueDidChangeNotification
        object:nil];

    if ([self isSeries])
        [self loadSeasons];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];

    if (self.appeared) {
        [self reloadDetails];

        if ([self isSeries] && self.seasonId.length)
            [self loadEpisodes:self.seasonId];
    }

    self.appeared = YES;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter]
        removeObserver:self];
}


- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];

    CGFloat width = self.tableView.bounds.size.width;

    if (fabs(width - self.headerWidth) > 2)
        [self renderHeader];
}

- (void)reloadDetails {
    NSString *itemId = self.item[@"Id"];
    if (!itemId.length || !NFUser.length) return;

    NSString *server = [NFServer copy];
    NSString *user = [NFUser copy];

    NSString *path = [NSString stringWithFormat:
        @"/Users/%@/Items/%@", user, itemId];

    __weak NFDetailsController *weakSelf = self;

    NFRequest(path, @"GET", nil,
        ^(id result, NSError *error) {

        NFDetailsController *vc = weakSelf;
        if (!vc) return;

        if (![NFServer isEqualToString:server] ||
            ![NFUser isEqualToString:user])
            return;

        if (error || ![result isKindOfClass:[NSDictionary class]]) {
            NSLog(@"NineFin metadata: %@", error);
            return;
        }

        vc.item = result;
        vc.title = result[@"Name"] ?: AFText(@"Dettagli");
        [vc renderHeader];
        [vc nfLoadTracks];
    });
}


- (BOOL)nfCanDownloadOriginal {
    NSString *type = self.item[@"Type"];

    if (![type isKindOfClass:[NSString class]])
        return NO;

    return [type isEqualToString:@"Movie"] ||
           [type isEqualToString:@"Episode"] ||
           [type isEqualToString:@"Video"];
}


- (NSString *)nfOriginalExtension {
    NSString *container = self.nfDownloadExtension;

    if (![container isKindOfClass:[NSString class]] ||
        !container.length) {

        container = self.item[@"Container"];
    }

    if (![container isKindOfClass:[NSString class]] ||
        !container.length) {

        return @"media";
    }

    NSString *first =
        [[container componentsSeparatedByString:@","]
            firstObject];

    first = [first
        stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];

    return first.length
        ? first.lowercaseString
        : @"media";
}


/*
 * Namespace locale per evitare collisioni fra due server Jellyfin.
 *
 * Non è un identificatore inviato al server: serve esclusivamente
 * come nome interno del download nel sandbox NineFin.
 */
- (NSString *)nfDownloadStorageKey {
    NSString *itemId = self.item[@"Id"];

    if (![itemId isKindOfClass:[NSString class]] ||
        !itemId.length)
        return @"";

    NSString *server =
        NFServer.length ? NFServer : @"server";

    NSString *raw =
        [NSString stringWithFormat:
            @"%@__%@", server, itemId];

    NSMutableString *safe =
        [NSMutableString string];

    NSCharacterSet *allowed =
        [NSCharacterSet alphanumericCharacterSet];

    BOOL previousUnderscore = NO;

    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];

        if ([allowed characterIsMember:c]) {
            [safe appendFormat:@"%C", c];
            previousUnderscore = NO;
        } else if (!previousUnderscore) {
            [safe appendString:@"_"];
            previousUnderscore = YES;
        }
    }

    while ([safe hasSuffix:@"_"] && safe.length)
        [safe deleteCharactersInRange:
            NSMakeRange(safe.length - 1, 1)];

    /*
     * Manteniamo il filename ben sotto ai limiti del filesystem.
     * Conserviamo sia l'inizio (server) sia la fine (ItemId).
     */
    if (safe.length > 180) {
        NSString *head =
            [safe substringToIndex:95];

        NSString *tail =
            [safe substringFromIndex:
                safe.length - 80];

        safe = [[NSString stringWithFormat:
            @"%@_%@", head, tail] mutableCopy];
    }

    return NFScopeDownloadKey(safe,itemId);
}


- (void)renderHeader {
    self.nfDownloadButton = nil;
    self.nfDownloadProgressView = nil;

    CGFloat width = self.tableView.bounds.size.width;
    if (width < 200)
        width = [UIScreen mainScreen].bounds.size.width;

    self.headerWidth = width;

    NSString *name = self.item[@"Name"] ?: AFText(@"Contenuto");
    NSString *overview = self.item[@"Overview"];

    if (![overview isKindOfClass:[NSString class]] ||
        !overview.length)
        overview = AFText(@"Nessuna trama disponibile.");

    UIView *header = [[UIView alloc]
        initWithFrame:CGRectMake(0, 0, width, 250)];

    header.backgroundColor = NFBG();

    UIImageView *poster = [[UIImageView alloc]
        initWithFrame:CGRectMake(16, 18, 105, 157)];

    poster.backgroundColor = NFPanel();
    poster.layer.cornerRadius = 6;
    poster.clipsToBounds = YES;
    poster.contentMode = UIViewContentModeScaleAspectFill;

    [header addSubview:poster];

    NFPoster(self.item[@"Id"], poster);

    CGFloat textX = 134;
    CGFloat textWidth = MAX(80, width - textX - 16);

    UILabel *titleLabel = [[UILabel alloc]
        initWithFrame:CGRectMake(textX, 19, textWidth, 62)];

    titleLabel.text = name;
    titleLabel.textColor = [UIColor whiteColor];
    titleLabel.font = [UIFont boldSystemFontOfSize:width>=700?25:19];
    titleLabel.numberOfLines = 3;

    [header addSubview:titleLabel];

    NSMutableArray *metadata = [NSMutableArray array];

    id year = self.item[@"ProductionYear"];
    if ([year respondsToSelector:@selector(stringValue)])
        [metadata addObject:[year stringValue]];

    double ticks = [self.item[@"RunTimeTicks"] doubleValue];

    if (ticks > 0) {
        NSInteger minutes = (NSInteger)(ticks / 600000000.0);

        [metadata addObject:[NSString
            stringWithFormat:@"%ld min", (long)minutes]];
    }

    NSArray *genres = self.item[@"Genres"];

    if ([genres isKindOfClass:[NSArray class]]) {
        NSUInteger count = MIN(2, genres.count);

        for (NSUInteger i = 0; i < count; i++) {
            if ([genres[i] isKindOfClass:[NSString class]])
                [metadata addObject:genres[i]];
        }
    }

    UILabel *metadataLabel = [[UILabel alloc]
        initWithFrame:CGRectMake(textX, 83, textWidth, 88)];

    metadataLabel.text =
        [metadata componentsJoinedByString:@"\n"];
    metadataLabel.textColor = NFSecondary();
    metadataLabel.font = [UIFont systemFontOfSize:13];
    metadataLabel.numberOfLines = 5;

    [header addSubview:metadataLabel];

    UILabel *overviewTitle = [[UILabel alloc]
        initWithFrame:CGRectMake(16, 190, width - 32, 25)];

    overviewTitle.text = AFText(@"Trama");
    overviewTitle.font = [UIFont boldSystemFontOfSize:18];
    overviewTitle.textColor = [UIColor whiteColor];

    [header addSubview:overviewTitle];

    UIFont *font = [UIFont systemFontOfSize:14];

    CGRect measured = [overview boundingRectWithSize:
        CGSizeMake(width - 32, CGFLOAT_MAX)
        options:NSStringDrawingUsesLineFragmentOrigin
        attributes:@{NSFontAttributeName: font}
        context:nil];

    CGFloat overviewHeight =
        MAX(48, MIN(380, ceil(measured.size.height) + 10));

    UILabel *description = [[UILabel alloc]
        initWithFrame:CGRectMake(
            16, 223, width - 32, overviewHeight)];

    description.text = overview;
    description.textColor = NFSecondary();
    description.font = font;
    description.numberOfLines = 0;
    description.lineBreakMode = NSLineBreakByTruncatingTail;

    [header addSubview:description];

    CGFloat bottom = CGRectGetMaxY(description.frame) + 18;

    if (![self isSeries]) {
        UIButton *play =
            [UIButton buttonWithType:UIButtonTypeSystem];

        play.frame = CGRectMake(
            16, bottom, width - 32, 46);

        play.backgroundColor = NFAccent();
        play.layer.cornerRadius = 8;

        double position =
            [self.item[@"UserData"][@"PlaybackPositionTicks"]
                doubleValue];

        BOOL offlineAvailable = NO;

        if ([self nfCanDownloadOriginal]) {
            NSString *storageKey =
                [self nfDownloadStorageKey];

            NSString *extension =
                [self nfOriginalExtension];

            if (storageKey.length) {
                offlineAvailable =
                    [[NFDownloadManager sharedManager]
                        isDownloadedItemId:storageKey
                        fileExtension:extension];
            }
        }

        NSString *label = nil;

        if (offlineAvailable) {
            label = position > 0
                ? AFText(@"▶  Riprendi offline")
                : AFText(@"▶  Riproduci offline");
        } else {
            label = position > 0
                ? AFText(@"▶  Riprendi")
                : AFText(@"▶  Riproduci");
        }

        [play setTitle:label forState:UIControlStateNormal];

        [play setTitleColor:[UIColor whiteColor]
                  forState:UIControlStateNormal];

        [play addTarget:self
            action:@selector(playPressed)
            forControlEvents:UIControlEventTouchUpInside];

        [header addSubview:play];
        bottom += 62;

        NSArray *titles = @[
            [AFText(@"Audio: ") stringByAppendingString:
                [self nfSelectionLabel:self.nfAudio
                                  type:@"Audio"]],
            [AFText(@"Sottotitoli: ") stringByAppendingString:
                [self nfSelectionLabel:self.nfSubtitle
                                  type:@"Subtitle"]],
            [NSString stringWithFormat:@"%@: %@",AFText(@"Playback mode"),AFModeTitle(AFPlaybackMode())]
        ];

        SEL selectors[] = {
            @selector(nfChooseAudio),
            @selector(nfChooseSubtitles),
            @selector(nfChoosePlaybackMode)
        };

        for (NSInteger i = 0; i < 3; i++) {
            UIButton *b =
                [UIButton buttonWithType:UIButtonTypeSystem];

            b.frame =
                CGRectMake(16, bottom, width - 32, 40);
            b.backgroundColor = NFPanel();
            b.layer.cornerRadius = 7;
            b.titleLabel.font =
                [UIFont systemFontOfSize:13];

            [b setTitle:titles[i]
                forState:UIControlStateNormal];
            [b setTitleColor:[UIColor whiteColor]
                forState:UIControlStateNormal];

            [b addTarget:self action:selectors[i]
                forControlEvents:UIControlEventTouchUpInside];

            [header addSubview:b];
            bottom += 47;
        }

        if ([self nfCanDownloadOriginal]) {
            NSString *storageKey =
                [self nfDownloadStorageKey];

            NSString *extension =
                [self nfOriginalExtension];

            NFDownloadManager *downloads =
                [NFDownloadManager sharedManager];

            BOOL downloading =
                [downloads
                    isDownloadingItemId:storageKey];

            BOOL downloaded =
                [downloads
                    isDownloadedItemId:storageKey
                    fileExtension:extension];

            double liveProgress =
                downloading
                    ? [downloads
                        progressForItemId:storageKey]
                    : 0.0;

            if (!isfinite(liveProgress) ||
                liveProgress < 0.0)
                liveProgress = 0.0;

            if (liveProgress > 1.0)
                liveProgress = 1.0;

            if (downloading) {
                self.nfDownloadPercent =
                    (NSInteger)(liveProgress * 100.0);
            }

            CGFloat downloadHeight =
                downloading ? 60.0 : 42.0;

            UIButton *download =
                [UIButton buttonWithType:
                    UIButtonTypeSystem];

            download.frame =
                CGRectMake(
                    16,
                    bottom,
                    width - 32,
                    downloadHeight);

            download.backgroundColor = NFPanel();
            download.layer.cornerRadius = 7;

            download.titleLabel.font =
                [UIFont systemFontOfSize:14];

            BOOL queued = NO;

            if (downloading &&
                storageKey.length) {

                NSArray *active =
                    [[NFDownloadManager sharedManager]
                        activeDownloads];

                for (NSDictionary *entry in active) {

                    NSString *entryItemId =
                        entry[@"itemId"];

                    if ([entryItemId
                            isKindOfClass:[NSString class]] &&
                        [entryItemId
                            isEqualToString:storageKey]) {

                        queued =
                            [entry[@"queued"] boolValue];

                        break;
                    }
                }
            }


            NSString *downloadTitle = nil;

            if (downloading) {

                if (queued) {

                    downloadTitle =
                        AFText(@"↓ In attesa · Annulla");

                } else {

                    downloadTitle =
                        [NSString stringWithFormat:
                            AFText(@"↓ Download in corso · %ld%% · Annulla"),
                            (long)self.nfDownloadPercent];

                    download.contentEdgeInsets =
                        UIEdgeInsetsMake(
                            0, 0, 14, 0);
                }

            } else if (downloaded) {
                downloadTitle =
                    AFText(@"✓ Scaricato · Tocca per eliminare");

            } else {
                downloadTitle =
                    AFText(@"↓ Scarica originale");
            }

            [download setTitle:downloadTitle
                forState:UIControlStateNormal];

            [download setTitleColor:NFAccent()
                forState:UIControlStateNormal];

            [download addTarget:self
                action:@selector(nfDownloadPressed)
                forControlEvents:
                    UIControlEventTouchUpInside];

            [header addSubview:download];

            self.nfDownloadButton = download;

            if (downloading && !queued) {
                UIProgressView *progress =
                    [[UIProgressView alloc]
                        initWithProgressViewStyle:
                            UIProgressViewStyleDefault];

                progress.frame =
                    CGRectMake(
                        12,
                        downloadHeight - 13,
                        download.bounds.size.width - 24,
                        4);

                progress.autoresizingMask =
                    UIViewAutoresizingFlexibleWidth |
                    UIViewAutoresizingFlexibleTopMargin;

                progress.progressTintColor =
                    NFAccent();

                progress.trackTintColor =
                    [UIColor colorWithWhite:
                        1.0 alpha:0.12];

                progress.progress =
                    (float)liveProgress;

                progress.userInteractionEnabled = NO;

                [download addSubview:progress];

                self.nfDownloadProgressView =
                    progress;
            }

            bottom +=
                (downloading && !queued)
                    ? 70
                    : 55;
        }
    }

    UIButton *favorite =
        [UIButton buttonWithType:UIButtonTypeSystem];

    favorite.frame =
        CGRectMake(16, bottom, width - 32, 42);

    favorite.backgroundColor = NFPanel();
    favorite.layer.cornerRadius = 7;
    favorite.titleLabel.font =
        [UIFont systemFontOfSize:15];

    BOOL active =
        [self.item[@"UserData"][@"IsFavorite"] boolValue];

    [favorite setTitle:(active
        ? AFText(@"★ Rimuovi dai preferiti")
        : AFText(@"☆ Aggiungi ai preferiti"))
        forState:UIControlStateNormal];

    [favorite setTitleColor:NFAccent()
        forState:UIControlStateNormal];

    [favorite addTarget:self
        action:@selector(nfToggleFavorite)
        forControlEvents:UIControlEventTouchUpInside];

    favorite.enabled = !self.nfFavoriteBusy;

    [header addSubview:favorite];
    bottom += 55;

    header.frame = CGRectMake(0, 0, width, bottom);
    self.tableView.tableHeaderView = header;
}


- (void)nfDownloadPressed {
    NSString *itemId = self.item[@"Id"];

    if (![itemId isKindOfClass:[NSString class]] ||
        !itemId.length)
        return;

    NSString *storageKey =
        [self nfDownloadStorageKey];

    NSString *extension =
        [self nfOriginalExtension];

    if (!storageKey.length)
        return;

    NFDownloadManager *downloads =
        [NFDownloadManager sharedManager];


    /*
     * TAP DURANTE IL DOWNLOAD = CANCEL
     */
    if ([downloads isDownloadingItemId:storageKey]) {
        [downloads cancelDownloadForItemId:storageKey];

        self.nfDownloadPercent = 0;
        [self renderHeader];
        return;
    }


    /*
     * TAP SU FILE GIA' PRESENTE = DELETE
     */
    if ([downloads
            isDownloadedItemId:storageKey
            fileExtension:extension]) {

        UIAlertController *alert =
            [UIAlertController
                alertControllerWithTitle:
                    AFText(@"Elimina download")
                message:
                    AFText(@"Vuoi eliminare la copia offline di questo contenuto?")
                preferredStyle:
                    UIAlertControllerStyleAlert];

        [alert addAction:
            [UIAlertAction
                actionWithTitle:AFText(@"Annulla")
                style:UIAlertActionStyleCancel
                handler:nil]];

        __weak NFDetailsController *weakSelf =
            self;

        [alert addAction:
            [UIAlertAction
                actionWithTitle:AFText(@"Elimina")
                style:UIAlertActionStyleDestructive
                handler:^(UIAlertAction *action) {

                    NFDetailsController *vc =
                        weakSelf;

                    if (!vc)
                        return;

                    NSError *error = nil;

                    BOOL removed =
                        [[NFDownloadManager sharedManager]
                            removeDownloadedItemId:
                                storageKey
                            fileExtension:
                                extension
                            error:&error];

                    if (!removed) {
                        NFAlert(vc,
                            AFText(@"Errore eliminazione"),
                            error.localizedDescription ?:
                                AFText(@"Impossibile eliminare il file."));
                        return;
                    }

                    vc.nfDownloadPercent = 0;
                    [vc renderHeader];
                }]];

        [self presentViewController:alert
            animated:YES
            completion:nil];

        return;
    }


    /*
     * NUOVO DOWNLOAD
     *
     * Metadata, artwork, request Jellyfin,
     * Authorization, notifiche e enqueue FIFO
     * vengono ora gestiti dall'helper generico.
     *
     * Qui rimane soltanto la UI specifica
     * del dettaglio aperto.
     */
    NSString *server =
        [NFServer copy];

    self.nfDownloadPercent = 0;

    __weak NFDetailsController *weakSelf =
        self;


    BOOL enqueued =
        NFEnqueueOriginalDownloadForItem(
            self.item,
            extension,
            ^(
                int64_t bytesWritten,
                int64_t totalBytesWritten,
                int64_t totalBytesExpectedToWrite) {

                NFDetailsController *vc =
                    weakSelf;

                if (!vc)
                    return;

                if (![NFServer
                        isEqualToString:server])
                    return;

                if (![vc.item[@"Id"]
                        isEqualToString:itemId])
                    return;

                if (totalBytesExpectedToWrite <= 0) {
                    [vc.nfDownloadButton
                        setTitle:
                            AFText(@"↓ Download in corso · Annulla")
                        forState:UIControlStateNormal];

                    return;
                }

                double fraction =
                    (double)totalBytesWritten /
                    (double)totalBytesExpectedToWrite;

                if (!isfinite(fraction) ||
                    fraction < 0.0)
                    fraction = 0.0;

                if (fraction > 1.0)
                    fraction = 1.0;

                /*
                 * Barra realmente live:
                 * segue ogni callback NSURLSession.
                 *
                 * animated:NO evita di accumulare
                 * centinaia di animazioni su hardware A5.
                 */
                vc.nfDownloadProgressView.progress =
                    (float)fraction;

                NSInteger percent =
                    (NSInteger)(fraction * 100.0);

                if (percent > 100)
                    percent = 100;

                /*
                 * Il testo cambia solo al cambio
                 * della percentuale intera.
                 */
                if (percent !=
                    vc.nfDownloadPercent) {

                    vc.nfDownloadPercent =
                        percent;

                    NSString *title =
                        [NSString stringWithFormat:
                            AFText(@"↓ Download in corso · %ld%% · Annulla"),
                            (long)percent];

                    [vc.nfDownloadButton
                        setTitle:title
                        forState:UIControlStateNormal];
                }

            },
            ^(
                NSURL *localURL,
                NSError *error) {

                /*
                 * Notifica/completion globale gestita ora
                 * da NFDownloadManager.
                 *
                 * Qui rimane soltanto la UI del dettaglio.
                 */
                NFDetailsController *vc =
                    weakSelf;

                /*
                 * Da qui in poi gestiamo soltanto
                 * l'eventuale UI del dettaglio ancora aperto.
                 */
                if (!vc)
                    return;

                BOOL sameScreen =
                    [NFServer isEqualToString:server] &&
                    [vc.item[@"Id"]
                        isEqualToString:itemId];

                if (!sameScreen)
                    return;


                vc.nfDownloadPercent = 0;

                [vc renderHeader];


                if (error) {

                    /*
                     * La cancellazione richiesta dall'utente
                     * non deve produrre un popup di errore.
                     */
                    if (error.code ==
                        NSURLErrorCancelled)
                        return;

                    NFAlert(
                        vc,
                        AFText(@"Download fallito"),
                        error.localizedDescription);

                    return;
                }


                /*
                 * Il vecchio popup di successo è stato
                 * sostituito da:
                 *
                 * - toast NineFin in foreground
                 * - notifica locale iOS in background
                 */
            });

    if (!enqueued) {
        [self renderHeader];
        return;
    }

    /*
     * Fa comparire immediatamente
     * "Download in corso".
     */
    [self renderHeader];
}


- (void)nfToggleFavorite {
    NSString *itemId = self.item[@"Id"];
    NSString *server = [NFServer copy];
    NSString *user = [NFUser copy];

    if (!itemId.length || !user.length || self.nfFavoriteBusy)
        return;

    BOOL wasFavorite =
        [self.item[@"UserData"][@"IsFavorite"] boolValue];

    BOOL target = !wasFavorite;

    NSString *path = [NSString stringWithFormat:
        @"/Users/%@/FavoriteItems/%@", user, itemId];

    self.nfFavoriteBusy = YES;

    __weak NFDetailsController *weakSelf = self;

    NFRequest(path, target ? @"POST" : @"DELETE", nil,
        ^(id result, NSError *error) {

            NFDetailsController *vc = weakSelf;
            if (!vc) return;

            vc.nfFavoriteBusy = NO;

            if (![NFServer isEqualToString:server] ||
                ![NFUser isEqualToString:user] ||
                ![vc.item[@"Id"] isEqualToString:itemId])
                return;

            if (error) {
                NFAlert(vc, AFText(@"Preferiti"),
                    error.localizedDescription);
                return;
            }

            NSMutableDictionary *updated =
                [vc.item mutableCopy];

            NSDictionary *old = vc.item[@"UserData"];

            NSMutableDictionary *data =
                [old isKindOfClass:[NSDictionary class]]
                    ? [old mutableCopy]
                    : [NSMutableDictionary dictionary];

            data[@"IsFavorite"] = @(target);
            updated[@"UserData"] = data;

            vc.item = updated;
            [vc renderHeader];
        });
}

- (void)playPressed {
    /*
     * Se esiste una copia locale completa,
     * preferiscila allo streaming.
     */
    if ((!NFNetworkRouteAvailable() || ((AFPlaybackMode()==0||AFPlaybackMode()==2)&&NFDefaultSubtitleChoice().integerValue==-1&&(!self.nfSubtitle||self.nfSubtitle.integerValue<0))) && [self nfCanDownloadOriginal]) {
        NSString *storageKey =
            [self nfDownloadStorageKey];

        NSString *extension =
            [self nfOriginalExtension];

        NFDownloadManager *downloads =
            [NFDownloadManager sharedManager];

        if (storageKey.length &&
            [downloads
                isDownloadedItemId:storageKey
                fileExtension:extension]) {

            NSURL *localURL =
                [downloads
                    localURLForItemId:storageKey
                    fileExtension:extension];

            if ([[NSFileManager defaultManager]
                    fileExistsAtPath:localURL.path]) {

                NSLog(@"NineFin offline playback: %@",
                    localURL.path);

                /*
                 * Senza rete il player tracciato perderebbe ogni
                 * report: usiamo quello di Scaricati, che salva
                 * resume locale e coda di sync.
                 */
                if (!NFNetworkRouteAvailable() || !NFToken.length) {
                    UIViewController *presenter =
                        self.navigationController
                            .topViewController ?: self;

                    [presenter
                        presentViewController:
                            [NFDownloadsController
                                offlinePlayerForFileURL:localURL]
                        animated:YES
                        completion:nil];
                    return;
                }

                NFTrackedPlayerController *playerVC =
                    [[NFTrackedPlayerController alloc]
                        init];

                NSString *itemId =
                    self.item[@"Id"];

                playerVC.itemId =
                    [itemId isKindOfClass:
                        [NSString class]]
                        ? itemId
                        : nil;

                /*
                 * Il file proviene da questa media source,
                 * ma non esiste una sessione di transcode
                 * attiva lato Jellyfin.
                 */
                playerVC.mediaSourceId =
                    self.nfSourceId;

                playerVC.playSessionId = nil;
                playerVC.playMethod = @"DirectPlay";

                NSDictionary *userData =
                    [self.item[@"UserData"]
                        isKindOfClass:
                            [NSDictionary class]]
                        ? self.item[@"UserData"]
                        : nil;

                long long resumeTicks =
                    [userData[@"PlaybackPositionTicks"]
                        longLongValue];

                if (resumeTicks < 0)
                    resumeTicks = 0;

                playerVC.resumeTicks =
                    resumeTicks;

                playerVC.localFileURL = localURL;

                playerVC.player =
                    [AVPlayer
                        playerWithURL:localURL];


                UIViewController *presenter =
                    self.navigationController
                        .topViewController ?: self;

                [presenter
                    presentViewController:playerVC
                    animated:YES
                    completion:nil];

                return;
            }
        }
    }

    /*
     * Fallback normale:
     * PlaybackInfo -> HLS transcoding.
     */
    if (!self.playerOwner) {
        NFAlert(self,
            AFText(@"Player non disponibile"),
            AFText(@"Torna alla libreria e riapri il contenuto."));
        return;
    }

    [self.playerOwner playItem:self.item
        audio:self.nfAudio
        subtitle:self.nfSubtitle
        sourceId:self.nfSourceId];
}


- (void)loadSeasons {
    NSString *seriesId = self.item[@"Id"];
    if (!seriesId.length) return;

    NSString *server = [NFServer copy];
    NSString *user = [NFUser copy];

    NSString *path = [NSString stringWithFormat:
        @"/Shows/%@/Seasons?UserId=%@"
         "&Fields=Overview,UserData",
        seriesId, user];

    __weak NFDetailsController *weakSelf = self;

    NFRequest(path, @"GET", nil,
        ^(id result, NSError *error) {

        NFDetailsController *vc = weakSelf;
        if (!vc) return;

        if (![NFServer isEqualToString:server] ||
            ![NFUser isEqualToString:user])
            return;

        if (error) {
            NFAlert(vc, AFText(@"Errore stagioni"),
                error.localizedDescription);
            return;
        }

        NSArray *items = result[@"Items"];

        vc.seasons = [items isKindOfClass:[NSArray class]]
            ? items : @[];

        [vc.tableView reloadData];

        if (vc.seasons.count) {
            NSString *selected = vc.seasonId;

            BOOL found = NO;
            for (NSDictionary *season in vc.seasons) {
                if ([season[@"Id"] isEqualToString:selected])
                    found = YES;
            }

            if (!found)
                selected = vc.seasons[0][@"Id"];

            if (selected.length) {
                vc.seasonId = selected;
                [vc loadEpisodes:selected];
            }
        }
    });
}

- (void)loadEpisodes:(NSString *)seasonId {
    if (!seasonId.length) return;

    NSUInteger generation = ++self.episodeGeneration;
    NSString *server = [NFServer copy];
    NSString *user = [NFUser copy];

    NSString *path = [NSString stringWithFormat:
        @"/Shows/%@/Episodes?"
         "UserId=%@&SeasonId=%@"
         "&Fields=Overview,UserData,Container,"
         "SeriesName,ParentIndexNumber,IndexNumber,"
         "RunTimeTicks",
        self.item[@"Id"], user, seasonId];

    __weak NFDetailsController *weakSelf = self;

    NFRequest(path, @"GET", nil,
        ^(id result, NSError *error) {

        NFDetailsController *vc = weakSelf;
        if (!vc) return;

        if (generation != vc.episodeGeneration ||
            ![vc.seasonId isEqualToString:seasonId] ||
            ![NFServer isEqualToString:server] ||
            ![NFUser isEqualToString:user])
            return;

        if (error) {
            NFAlert(vc, AFText(@"Errore episodi"),
                error.localizedDescription);
            return;
        }

        NSArray *items = result[@"Items"];

        vc.episodes = [items isKindOfClass:[NSArray class]]
            ? items : @[];

        [vc.tableView reloadData];
    });
}


#pragma mark - Season offline management

- (NSDictionary *)nfQueueEntryForStorageKey:
    (NSString *)storageKey {

    if (!storageKey.length)
        return nil;


    NSArray *active =
        [[NFDownloadManager sharedManager]
            activeDownloads];


    for (NSDictionary *entry in active) {

        NSString *entryItemId =
            entry[@"itemId"];


        if ([entryItemId
                isKindOfClass:[NSString class]] &&
            [entryItemId
                isEqualToString:storageKey]) {

            return entry;
        }
    }


    return nil;
}


- (NSDictionary *)nfSeasonDownloadSummary {

    NFDownloadManager *downloads =
        [NFDownloadManager sharedManager];

    NSInteger offline = 0;
    NSInteger active = 0;
    NSInteger queued = 0;
    NSInteger missing = 0;


    for (NSDictionary *episode in self.episodes) {

        if (![episode
                isKindOfClass:[NSDictionary class]])
            continue;


        NSString *storageKey =
            NFDownloadStorageKeyForItem(
                episode);

        NSString *extension =
            NFDownloadExtensionForItem(
                episode,
                nil);


        if (!storageKey.length)
            continue;


        if ([downloads
                isDownloadedItemId:storageKey
                fileExtension:extension]) {

            offline++;
            continue;
        }


        NSDictionary *queueEntry =
            [self
                nfQueueEntryForStorageKey:
                    storageKey];


        if (queueEntry) {

            if ([queueEntry[@"queued"]
                    boolValue]) {

                queued++;

            } else {

                active++;
            }

            continue;
        }


        missing++;
    }


    return @{
        @"offline": @(offline),
        @"active": @(active),
        @"queued": @(queued),
        @"missing": @(missing),
        @"total":
            @(offline +
              active +
              queued +
              missing)
    };
}


- (NSArray *)nfMissingEpisodes {

    NFDownloadManager *downloads =
        [NFDownloadManager sharedManager];

    NSMutableArray *result =
        [NSMutableArray array];


    for (NSDictionary *episode in self.episodes) {

        if (![episode
                isKindOfClass:[NSDictionary class]])
            continue;


        NSString *storageKey =
            NFDownloadStorageKeyForItem(
                episode);

        NSString *extension =
            NFDownloadExtensionForItem(
                episode,
                nil);


        if (!storageKey.length)
            continue;


        if ([downloads
                isDownloadedItemId:storageKey
                fileExtension:extension])
            continue;


        if ([downloads
                isDownloadingItemId:storageKey])
            continue;


        [result addObject:episode];
    }


    return result;
}


- (NSDictionary *)nfSelectedSeason {

    for (NSDictionary *season in self.seasons) {

        if ([season[@"Id"]
                isEqualToString:self.seasonId]) {

            return season;
        }
    }

    return nil;
}


- (void)nfSeasonDownloadStateChanged:
    (NSNotification *)notification {

    (void)notification;


    if (![NSThread isMainThread]) {

        __weak NFDetailsController *weakSelf =
            self;

        dispatch_async(
            dispatch_get_main_queue(), ^{

            NFDetailsController *vc =
                weakSelf;

            if (!vc ||
                ![vc isSeries])
                return;

            [vc.tableView reloadData];
        });

        return;
    }


    if (![self isSeries])
        return;


    [self.tableView reloadData];
}


- (void)nfDownloadMissingEpisodesPressed {

    if (!self.episodes.count) {

        NFAlert(
            self,
            AFText(@"Scarica stagione"),
            AFText(@"Nessun episodio disponibile."));

        return;
    }


    NSDictionary *summary =
        [self nfSeasonDownloadSummary];

    NSInteger offline =
        [summary[@"offline"] integerValue];

    NSInteger active =
        [summary[@"active"] integerValue];

    NSInteger queued =
        [summary[@"queued"] integerValue];

    NSArray *missing =
        [self nfMissingEpisodes];


    if (!missing.count) {

        if ((active + queued) > 0) {

            NFAlert(
                self,
                AFText(@"Download già in coda"),
                AFText(@"Tutti gli episodi mancanti "
                 "sono già nella coda download."));

        } else {

            NFAlert(
                self,
                AFText(@"Stagione offline"),
                AFText(@"Tutti gli episodi della stagione "
                 "sono già disponibili offline."));
        }

        return;
    }


    NSDictionary *season =
        [self nfSelectedSeason];

    NSString *seasonName =
        season[@"Name"];

    if (![seasonName
            isKindOfClass:[NSString class]] ||
        !seasonName.length) {

        seasonName =
            AFText(@"questa stagione");
    }


    NSString *message =
        [NSString stringWithFormat:
            AFText(@"%@\n\n"
             "%lu episodi verranno aggiunti alla coda.\n"
             "%ld già offline · %ld in corso · %ld già in coda"),
            seasonName,
            (unsigned long)missing.count,
            (long)offline,
            (long)active,
            (long)queued];


    UIAlertController *confirm =
        [UIAlertController
            alertControllerWithTitle:
                AFText(@"Scarica episodi mancanti")
            message:
                message
            preferredStyle:
                UIAlertControllerStyleAlert];


    [confirm addAction:
        [UIAlertAction
            actionWithTitle:AFText(@"Annulla")
            style:UIAlertActionStyleCancel
            handler:nil]];


    __weak NFDetailsController *weakSelf =
        self;


    [confirm addAction:
        [UIAlertAction
            actionWithTitle:AFText(@"Scarica")
            style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) {

                (void)action;

                NFDetailsController *vc =
                    weakSelf;

                if (!vc)
                    return;


                NFDownloadManager *downloads =
                    [NFDownloadManager sharedManager];

                NSMutableArray *plannedIDs =
                    [NSMutableArray array];

                for (NSDictionary *episode in missing) {
                    NSString *key =
                        NFDownloadStorageKeyForItem(episode);

                    if (key.length)
                        [plannedIDs addObject:key];
                }

                NSString *seriesName =
                    [vc.item[@"Name"] isKindOfClass:[NSString class]]
                        ? vc.item[@"Name"] : AFText(@"Serie");

                NSString *batchTitle =
                    [NSString stringWithFormat:
                        @"%@ - %@", seriesName, seasonName];

                NSString *batchID =
                    [downloads beginSeasonNotificationBatchWithTitle:batchTitle
                                                              itemIds:plannedIDs];

                NSMutableArray *acceptedIDs =
                    [NSMutableArray array];

                NSInteger added = 0;

                for (NSDictionary *episode in missing) {

                    BOOL enqueued =
                        NFEnqueueOriginalDownloadForItem(
                            episode,
                            nil,
                            nil,
                            nil);

                    if (enqueued) {
                        added++;

                        NSString *key =
                            NFDownloadStorageKeyForItem(episode);

                        if (key.length)
                            [acceptedIDs addObject:key];
                    }
                }

                [downloads finishSeasonNotificationBatch:batchID
                                          acceptedItemIds:acceptedIDs];

                [vc.tableView reloadData];


                NSString *resultMessage =
                    added == 1
                        ? AFText(@"1 episodio aggiunto alla coda.")
                        : [NSString stringWithFormat:
                            AFText(@"%ld episodi aggiunti alla coda."),
                            (long)added];


                NFAlert(
                    vc,
                    AFText(@"Download accodati"),
                    resultMessage);
            }]];


    [self presentViewController:
        confirm
        animated:YES
        completion:nil];
}


- (NSInteger)numberOfSectionsInTableView:(UITableView *)table {
    return [self isSeries] ? 2 : 0;
}

- (NSInteger)tableView:(UITableView *)table
 numberOfRowsInSection:(NSInteger)section {

    if (section == 0)
        return self.seasons.count;

    if (section == 1)
        return self.episodes.count
            ? self.episodes.count + 1
            : 0;

    return 0;
}

- (NSString *)tableView:(UITableView *)table
 titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? AFText(@"STAGIONI") : AFText(@"EPISODI");
}

- (void)tableView:(UITableView *)table
 willDisplayHeaderView:(UIView *)view
 forSection:(NSInteger)section {

    if (![view isKindOfClass:
            [UITableViewHeaderFooterView class]])
        return;

    UITableViewHeaderFooterView *header =
        (UITableViewHeaderFooterView *)view;

    header.contentView.backgroundColor = NFBG();
    header.textLabel.textColor = NFSecondary();
}

- (UITableViewCell *)tableView:(UITableView *)table
 cellForRowAtIndexPath:(NSIndexPath *)path {

    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleSubtitle
        reuseIdentifier:nil];

    cell.backgroundColor = NFPanel();
    cell.textLabel.textColor = [UIColor whiteColor];
    cell.detailTextLabel.textColor = NFSecondary();
    cell.textLabel.numberOfLines = 2;

    if (path.section == 0) {
        NSDictionary *season = self.seasons[path.row];

        cell.textLabel.text =
            season[@"Name"] ?: AFText(@"Stagione");

        BOOL selected =
            [season[@"Id"] isEqualToString:self.seasonId];

        cell.accessoryType = selected
            ? UITableViewCellAccessoryCheckmark
            : UITableViewCellAccessoryDisclosureIndicator;

        cell.tintColor = NFAccent();

    } else {

        /*
         * Prima riga della sezione:
         * gestione offline dell'intera stagione.
         */
        if (path.row == 0) {

            NSDictionary *summary =
                [self nfSeasonDownloadSummary];

            NSInteger offline =
                [summary[@"offline"] integerValue];

            NSInteger active =
                [summary[@"active"] integerValue];

            NSInteger queued =
                [summary[@"queued"] integerValue];

            NSInteger missing =
                [summary[@"missing"] integerValue];

            NSInteger total =
                [summary[@"total"] integerValue];


            cell.textLabel.text =
                missing > 0
                    ? AFText(@"↓ Scarica episodi mancanti")
                    : ((active + queued) > 0
                        ? AFText(@"↓ Download stagione in corso")
                        : AFText(@"✓ Stagione disponibile offline"));


            if (missing > 0) {

                cell.detailTextLabel.text =
                    [NSString stringWithFormat:
                        AFText(@"%ld/%ld offline · %ld in corso · "
                         "%ld in coda · %ld da scaricare"),
                        (long)offline,
                        (long)total,
                        (long)active,
                        (long)queued,
                        (long)missing];

                cell.textLabel.textColor =
                    NFAccent();

            } else if ((active + queued) > 0) {

                cell.detailTextLabel.text =
                    [NSString stringWithFormat:
                        AFText(@"%ld/%ld offline · %ld in corso · "
                         "%ld in coda"),
                        (long)offline,
                        (long)total,
                        (long)active,
                        (long)queued];

                cell.textLabel.textColor =
                    NFAccent();

            } else {

                cell.detailTextLabel.text =
                    [NSString stringWithFormat:
                        AFText(@"%ld/%ld episodi offline"),
                        (long)offline,
                        (long)total];
            }


            cell.accessoryType =
                UITableViewCellAccessoryNone;

            return cell;
        }


        NSDictionary *episode =
            self.episodes[path.row - 1];

        NSString *name =
            episode[@"Name"] ?: AFText(@"Episodio");

        NSNumber *number =
            episode[@"IndexNumber"];

        cell.textLabel.text =
            number
                ? [NSString stringWithFormat:
                    @"E%@ · %@", number, name]
                : name;


        NSString *storageKey =
            NFDownloadStorageKeyForItem(
                episode);

        NSString *extension =
            NFDownloadExtensionForItem(
                episode,
                nil);

        NFDownloadManager *downloads =
            [NFDownloadManager sharedManager];


        BOOL downloaded =
            storageKey.length &&
            [downloads
                isDownloadedItemId:storageKey
                fileExtension:extension];

        NSDictionary *queueEntry =
            storageKey.length
                ? [self
                    nfQueueEntryForStorageKey:
                        storageKey]
                : nil;

        BOOL downloading =
            queueEntry != nil;

        BOOL queued =
            downloading &&
            [queueEntry[@"queued"]
                boolValue];


        if (downloaded) {

            cell.detailTextLabel.text =
                AFText(@"✓ Disponibile offline");

        } else if (downloading) {

            cell.detailTextLabel.text =
                queued
                    ? AFText(@"⏳ In coda")
                    : AFText(@"↓ Download in corso");

            cell.detailTextLabel.textColor =
                NFAccent();

        } else {

            NSDictionary *data =
                episode[@"UserData"];

            if ([data[@"Played"] boolValue]) {

                cell.detailTextLabel.text =
                    AFText(@"✓ Visto");

            } else if ([data[@"PlaybackPositionTicks"]
                        longLongValue] > 0) {

                cell.detailTextLabel.text =
                    AFText(@"Da riprendere");

            } else {

                cell.detailTextLabel.text =
                    AFText(@"Tocca per i dettagli");
            }
        }


        cell.accessoryType =
            UITableViewCellAccessoryDisclosureIndicator;
    }

    return cell;
}

- (void)tableView:(UITableView *)table
 didSelectRowAtIndexPath:(NSIndexPath *)path {

    [table deselectRowAtIndexPath:path animated:YES];

    if (path.section == 0) {
        NSDictionary *season = self.seasons[path.row];
        NSString *identifier = season[@"Id"];

        if (!identifier.length) return;

        self.seasonId = identifier;
        self.episodes = @[];
        [self.tableView reloadData];
        [self loadEpisodes:identifier];
        return;
    }

    if (path.section == 1) {

        if (path.row == 0) {

            [self
                nfDownloadMissingEpisodesPressed];

            return;
        }


        NSDictionary *episode =
            self.episodes[path.row - 1];

        NFDetailsController *next =
            [[NFDetailsController alloc]
                initWithItem:episode
                owner:self.playerOwner];

        [self.navigationController
            pushViewController:next animated:YES];
    }
}

@end

@implementation NFAppDelegate

/*
 * La richiesta di retry è sicura anche se:
 *
 * - il restore non è ancora terminato;
 * - esiste già un trasferimento attivo;
 * - la FIFO è vuota.
 *
 * Il manager esegue tutti i controlli.
 */

- (void)nfDeliverSeasonSummaryInfo:
    (NSDictionary *)info {

    NSString *batchID = info[@"batchID"];
    NSString *message = info[@"message"];

    if (![batchID isKindOfClass:[NSString class]] ||
        ![message isKindOfClass:[NSString class]] ||
        !batchID.length || !message.length)
        return;

    NFDownloadManager *manager =
        [NFDownloadManager sharedManager];

    /*
     * Un evento già confermato non deve generare
     * una seconda notifica.
     */
    BOOL stillPending = NO;

    for (NSDictionary *pending
         in [manager pendingSeasonNotificationSummaries]) {

        if ([pending[@"batchID"]
                isEqualToString:batchID]) {

            stillPending = YES;
            break;
        }
    }

    if (!stillPending)
        return;

    if (NFNotifySeasonBatchSummary(message, batchID)) {

        [manager acknowledgeSeasonNotificationSummary:
            batchID];

        NSLog(
            @"NineFin season summary delivered");
    }
}


- (void)nfSeasonBatchFinished:
    (NSNotification *)notification {

    NSDictionary *info =
        [notification.userInfo copy];

    if (![NSThread isMainThread]) {

        __weak NFAppDelegate *weakSelf = self;

        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf nfDeliverSeasonSummaryInfo:info];
        });

        return;
    }

    [self nfDeliverSeasonSummaryInfo:info];
}


- (void)nfReplaySeasonSummaries {

    NSArray *pending =
        [[NFDownloadManager sharedManager]
            pendingSeasonNotificationSummaries];

    for (NSDictionary *info in pending) {
        [self nfDeliverSeasonSummaryInfo:info];
    }
}


- (void)nfRetryDownloadQueue:
    (NSNotification *)notification {

    NSLog(
        @"NineFin background retry trigger: %@",
        notification.name);

    [[NFDownloadManager sharedManager]
        retryPendingDownloads];

    if ([UIApplication sharedApplication].applicationState ==
            UIApplicationStateActive) {

        [self nfReplaySeasonSummaries];
    }
}



- (BOOL)application:(UIApplication *)application
 didFinishLaunchingWithOptions:(NSDictionary *)options {

    /*
     * Categoria Playback: senza, iOS usa SoloAmbient e i video
     * restano muti con l'interruttore silenzioso attivo.
     */
    NSError *audioError = nil;
    if (![[AVAudioSession sharedInstance]
            setCategory:AVAudioSessionCategoryPlayback
            error:&audioError]) {
        NSLog(@"NineFin audio session: %@", audioError);
    }

    /*
     * Va registrato prima che NFDownloadManager venga

     * istanziato: durante un relaunch background iOS può
     * avere già eventi pronti da consegnare.
     */
    [[NSNotificationCenter defaultCenter]
        addObserver:self
        selector:
            @selector(nfDownloadManagerCompleted:)
        name:
            NFDownloadManagerDidCompleteNotification
        object:nil];

    [[NSNotificationCenter defaultCenter]
        addObserver:self
        selector:@selector(nfSeasonBatchFinished:)
        name:NFDownloadManagerSeasonBatchDidFinishNotification
        object:nil];

    self.window = [[UIWindow alloc]
        initWithFrame:[UIScreen mainScreen].bounds];

    UINavigationBar *bar = [UINavigationBar appearance];
    bar.barTintColor = NFPanel();
    bar.tintColor = NFAccent();
    bar.barStyle = UIBarStyleBlack;
    bar.translucent = NO;
    bar.titleTextAttributes = @{
        NSForegroundColorAttributeName: [UIColor whiteColor]
    };

    [UIApplication sharedApplication].statusBarStyle =
        UIStatusBarStyleLightContent;

    NFRestore();

    /*
     * Dopo NFRestore, le sessioni salvate sono
     * recuperabili dal Keychain.
     *
     * Il manager non riceve mai il token:
     * riceve soltanto una richiesta autenticata
     * quando deve materializzare un job.
     */
    [[NFDownloadManager sharedManager]
        configurePersistedDownloadRequestBuilder:
            ^NSMutableURLRequest *(
                NSDictionary *job) {

                return
                    NFRequestForPersistedDownloadJob(
                        job);
            }];

    /*
     * Ripresa automatica quando l'app torna attiva
     * oppure iOS rende accessibili i dati protetti.
     *
     * Fondamentale per Keychain AfterFirstUnlock
     * dopo un riavvio completo del dispositivo.
     */
    [[NSNotificationCenter defaultCenter]
        addObserver:self
        selector:@selector(nfRetryDownloadQueue:)
        name:UIApplicationDidBecomeActiveNotification
        object:nil];

    [[NSNotificationCenter defaultCenter]
        addObserver:self
        selector:@selector(nfRetryDownloadQueue:)
        name:UIApplicationProtectedDataDidBecomeAvailable
        object:nil];

    BOOL hasDownloads =
        [NFDownloadManager sharedManager]
            .downloadedFiles.count > 0;

    if (!NFNetworkRouteAvailable() &&
        hasDownloads) {

        NSLog(@"NineFin startup: offline -> Scaricati");

        NFDownloadsController *downloads =
            [[NFDownloadsController alloc]
                initWithStyle:
                    UITableViewStylePlain];

        __weak NFAppDelegate *weakApp = self;

        downloads.onlineAvailableHandler =
            ^BOOL{
                return NFNetworkRouteAvailable();
            };

        downloads.syncOnlineHandler =
            ^(void (^completion)(
                NSInteger synced,
                NSInteger resolved,
                NSInteger pending)) {

                NFRunOfflineSyncQueue(
                    completion);
            };

        downloads.openOnlineHandler =
            ^{
                NFAppDelegate *app = weakApp;

                if (!app)
                    return;

                if (NFServer.length &&
                    NFToken.length &&
                    NFUser.length) {

                    [app showLibrary];

                } else {
                    [app showLogin];
                }
            };

        UINavigationController *nav =
            [[UINavigationController alloc]
                initWithRootViewController:
                    downloads];

        self.window.rootViewController = nav;
        [self.window makeKeyAndVisible];

    } else if (NFServer.length &&
               NFToken.length &&
               NFUser.length) {

        [self showLibrary];

    } else {
        [self showLogin];
    }

    [self.window makeKeyAndVisible];

    /*
     * Recupera eventuali riepiloghi completati
     * prima di una precedente interruzione.
     */
    [self nfReplaySeasonSummaries];

    return YES;
}



- (void)nfDownloadManagerCompleted:
    (NSNotification *)notification {

    if (![NSThread isMainThread]) {

        __weak NFAppDelegate *weakSelf =
            self;

        dispatch_async(
            dispatch_get_main_queue(), ^{

            NFAppDelegate *app =
                weakSelf;

            if (app) {
                [app
                    nfDownloadManagerCompleted:
                        notification];
            }
        });

        return;
    }


    NSString *title =
        notification.userInfo[@"title"];

    if (![title isKindOfClass:
            [NSString class]] ||
        !title.length) {

        title =
            AFText(@"Contenuto");
    }

    /*
     * Questa funzione decide già correttamente:
     *
     * foreground -> toast NineFin
     * background -> UILocalNotification
     */
    NFNotifyDownloadCompleted(
        title);
}


- (void)application:(UIApplication *)application
 handleEventsForBackgroundURLSession:(NSString *)identifier
 completionHandler:(NFBackgroundSessionCompletion)completionHandler {

    (void)application;

    NSLog(
        @"NineFin background: wake for session %@",
        identifier ?: @"<nil>");


    [[NFDownloadManager sharedManager]
        handleBackgroundEventsForSessionIdentifier:
            identifier
        completionHandler:
            completionHandler];
}


- (BOOL)application:(UIApplication *)application openURL:(NSURL *)url options:(NSDictionary *)options {
    (void)application;(void)options;return [url.scheme isEqual:@"afterfin"];
}
- (void)showProfilesFrom:(UIViewController *)host {
    if(NFOfflineSyncRunning){NFAlert(host,AFText(@"Profiles"),AFText(@"Offline sync is running. Try again shortly."));return;}
    if(host.presentedViewController)return;
    UIAlertController *a=[UIAlertController alertControllerWithTitle:AFText(@"Profiles") message:NFAccountName.length?NFAccountName:NFServer preferredStyle:UIAlertControllerStyleAlert];
    for(NSDictionary *p in NFProfiles()){
        if(NFToken.length&&[p[@"server"] isEqual:NFServer]&&[p[@"user"] isEqual:NFUser])continue;
        NSString *name=[p[@"name"] length]?p[@"name"]:AFText(@"Saved account");
        NSString *label=[NSString stringWithFormat:@"%@ · %@",name,[NSURL URLWithString:p[@"server"]].host?:@""];
        [a addAction:[UIAlertAction actionWithTitle:label style:UIAlertActionStyleDefault handler:^(UIAlertAction *x){
            (void)x;if(NFOfflineSyncRunning)return;
            if(NFActivateProfile(p)){[NFSharedImageCache() removeAllObjects];[self showLibrary];}
            else{NFServer=p[@"server"];NFToken=nil;NFUser=nil;NFAccountName=nil;[self showLogin];}
        }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:AFText(@"Add profile") style:UIAlertActionStyleDefault handler:^(UIAlertAction *x){
        (void)x;if(NFOfflineSyncRunning)return;
        NFToken=nil;NFUser=nil;NFAccountName=nil;[NFSharedImageCache() removeAllObjects];[self showLogin];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:AFText(@"Annulla") style:UIAlertActionStyleCancel handler:nil]];
    [host presentViewController:a animated:YES completion:nil];
}
- (void)showLogin {
    NFLoginController *login =
        [[NFLoginController alloc] init];

    UINavigationController *navigation =
        [[UINavigationController alloc]
            initWithRootViewController:login];

    self.window.rootViewController = navigation;
}

- (void)showLibrary {
    NFHomeController *library =
        [[NFHomeController alloc]
            initWithParent:nil title:@"AfterFin"];

    UINavigationController *navigation =
        [[UINavigationController alloc]
            initWithRootViewController:library];

    self.window.rootViewController = navigation;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv,
            nil, NSStringFromClass([NFAppDelegate class]));
    }
}
