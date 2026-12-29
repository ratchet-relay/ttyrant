// Writes one asset catalog with an app icon for each system:
//   merge-icon-catalogs <layered.car> <framed.car> <out.car>
// macOS 26 and later take the layered icon, and macOS 15 the pictures of the framed one. actool
// cannot do this: it always makes the pictures for macOS 15 from the layered icon.
// It uses CoreUI, a private framework, and only Tools/make-icon.sh runs it. No build does.
#import <Foundation/Foundation.h>
#import <dlfcn.h>

typedef struct { uint16_t identifier, value; } Token;
typedef struct { uint32_t tag, version, count; uint32_t identifiers[]; } KeyFormat;

@interface RenditionKey : NSObject
- (const Token *)keyList;
@end

@interface Storage : NSObject
- (id)initWithPath:(NSString *)path;
- (NSArray<RenditionKey *> *)allAssetKeys;
- (NSData *)assetForKey:(NSData *)key;
- (const KeyFormat *)keyFormat;
- (NSData *)keyFormatData;
- (NSArray<NSString *> *)allRenditionNames;
- (const Token *)renditionKeyForName:(const char *)name hotSpot:(CGPoint *)spot;
- (NSDictionary<NSString *, NSNumber *> *)appearances;
- (uint32_t)schemaVersion;
- (uint32_t)storageVersion;
- (uint32_t)distilledInCoreUIVersion;
- (const char *)versionString;
- (NSString *)authoringTool;
- (NSString *)deploymentPlatformString;
- (NSString *)deploymentPlatformVersion;
- (int)keySemantics;
- (uint32_t)colorSpaceID;
- (NSUUID *)uuid;
- (id)catalogGlobalData;

- (void)setKeyFormatData:(NSData *)data;
- (void)setRenditionKey:(const Token *)key hotSpot:(CGPoint)spot forName:(const char *)name;
- (void)setAppearanceIdentifier:(uint16_t)identifier forName:(NSString *)name;
- (void)setSchemaVersion:(uint32_t)version;
- (void)setStorageVersion:(uint32_t)version;
- (void)setDistilledInCoreUIVersion:(uint32_t)version;
- (void)setVersionString:(const char *)version;
- (void)setAuthoringTool:(NSString *)tool;
- (void)setDeploymentPlatform:(NSString *)platform;
- (void)setDeploymentPlatformVersion:(NSString *)version;
- (void)setKeySemantics:(int)semantics;
- (void)setColorSpaceID:(uint32_t)space;
- (void)setUuid:(NSUUID *)uuid;
- (void)setCatalogGlobalData:(id)data;
- (void)setRenditionCount:(uint32_t)count;
- (BOOL)setAsset:(NSData *)asset forKey:(NSData *)key;
- (BOOL)writeToDiskAndCompact:(BOOL)compact;
@end

static int value(RenditionKey *key, int identifier) {
    for (const Token *token = key.keyList; token->identifier; token++)
        if (token->identifier == identifier) return token->value;
    return 0;
}

/// A key as the catalog stores it: the values in the order of its key format.
static NSData *stored(RenditionKey *key, const KeyFormat *format) {
    NSMutableData *data = [NSMutableData dataWithLength:format->count * sizeof(uint16_t)];
    uint16_t *values = data.mutableBytes;
    for (uint32_t i = 0; i < format->count; i++) values[i] = value(key, format->identifiers[i]);
    return data;
}

/// Whether an entry belongs to an icon made of pictures: the pictures (part 220), the list of
/// their sizes (218), and the sheet the small ones are packed in (181 of element 9).
static BOOL isPicture(RenditionKey *key) {
    int element = value(key, 1), part = value(key, 2);
    return part == 220 || part == 218 || (part == 181 && element == 9);
}

int main(int count, char **arguments) {
    @autoreleasepool {
        if (count != 4) { fprintf(stderr, "usage: merge-icon-catalogs layered.car framed.car out.car\n"); return 2; }
        dlopen("/System/Library/PrivateFrameworks/CoreUI.framework/CoreUI", RTLD_NOW);
        Class reader = NSClassFromString(@"CUICommonAssetStorage");
        Class writer = NSClassFromString(@"CUIMutableCommonAssetStorage");
        unlink(arguments[3]);
        Storage *layered = [[reader alloc] initWithPath:@(arguments[1])];
        Storage *framed = [[reader alloc] initWithPath:@(arguments[2])];
        Storage *out = [[writer alloc] initWithPath:@(arguments[3])];
        if (!layered || !framed || !out) { fprintf(stderr, "cannot open the catalogs\n"); return 1; }

        out.keyFormatData = layered.keyFormatData;
        out.schemaVersion = layered.schemaVersion;
        out.storageVersion = layered.storageVersion;
        out.distilledInCoreUIVersion = layered.distilledInCoreUIVersion;
        out.versionString = layered.versionString;
        out.authoringTool = layered.authoringTool;
        [out setDeploymentPlatform:layered.deploymentPlatformString];
        out.deploymentPlatformVersion = layered.deploymentPlatformVersion;
        out.keySemantics = layered.keySemantics;
        out.colorSpaceID = layered.colorSpaceID;
        out.uuid = layered.uuid;
        out.catalogGlobalData = layered.catalogGlobalData;
        [layered.appearances enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSNumber *identifier, BOOL *stop) {
            [out setAppearanceIdentifier:identifier.unsignedShortValue forName:name];
        }];
        for (NSString *name in layered.allRenditionNames) {
            CGPoint spot = {0, 0};
            const Token *key = [layered renditionKeyForName:name.UTF8String hotSpot:&spot];
            if (key) [out setRenditionKey:key hotSpot:spot forName:name.UTF8String];
        }

        // Both catalogs name the icon AppIcon, which gives it the same identifier in each.
        uint32_t layers = 0, pictures = 0;
        for (RenditionKey *key in layered.allAssetKeys) {
            if (isPicture(key)) continue;
            NSData *place = stored(key, layered.keyFormat);
            [out setAsset:[layered assetForKey:place] forKey:place];
            layers++;
        }
        for (RenditionKey *key in framed.allAssetKeys) {
            if (!isPicture(key)) continue;
            [out setAsset:[framed assetForKey:stored(key, framed.keyFormat)] forKey:stored(key, layered.keyFormat)];
            pictures++;
        }
        out.renditionCount = layers + pictures;
        if (!layers || !pictures || ![out writeToDiskAndCompact:YES]) { fprintf(stderr, "nothing written\n"); return 1; }
        printf("%u entries for macOS 26 and later, %u for macOS 15\n", layers, pictures);
    }
    return 0;
}
