#import "AFLocalization.h"
static NSArray *AFLanguages(void){return @[@"en",@"fr",@"zh-Hans",@"it"];}
NSInteger AFLanguageIndex(void){
    NSString *chosen=[[NSUserDefaults standardUserDefaults] stringForKey:@"AfterFin.Language"];
    if(chosen.length){NSUInteger i=[AFLanguages() indexOfObject:chosen];if(i!=NSNotFound)return i;}
    NSString *system=[NSLocale preferredLanguages].firstObject.lowercaseString;
    if([system hasPrefix:@"fr"])return 1;if([system hasPrefix:@"zh"])return 2;if([system hasPrefix:@"it"])return 3;return 0;
}
void AFSetLanguage(NSInteger index){if(index>=0&&index<(NSInteger)AFLanguages().count){[[NSUserDefaults standardUserDefaults] setObject:AFLanguages()[index] forKey:@"AfterFin.Language"];[[NSUserDefaults standardUserDefaults] synchronize];}}
NSString *AFText(NSString *key){
    if(!key)return @"";
    NSString *code=AFLanguages()[AFLanguageIndex()];
    NSString *p=[[NSBundle mainBundle] pathForResource:code ofType:@"lproj"];
    NSBundle *b=p?[NSBundle bundleWithPath:p]:nil;
    return b?[b localizedStringForKey:key value:key table:nil]:key;
}
