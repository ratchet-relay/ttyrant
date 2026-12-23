// Keeps the windows of the tests out of the user's sight. SwiftUI takes clicks and the keyboard
// only in a window that is on screen, so the tests, and the app's code under them, show real ones.
// Here every window is fully transparent and lets clicks through, and the process never comes to
// the front. A window still says it takes clicks when it was asked to, as the app looks for the
// window under the mouse by that.
//
// It is Objective-C because it must be in place before the first test: the constructor below runs
// when the test bundle is loaded, which Swift has no way to do.

#import <AppKit/AppKit.h>
#import <objc/runtime.h>

static const void *ignoresMouseKey = &ignoresMouseKey;

/// Puts `block` in place of the method and gives back what was there.
static IMP replace(Class class, SEL selector, id block) {
    Method method = class_getInstanceMethod(class, selector);
    NSCAssert(method, @"%@ has no %@", class, NSStringFromSelector(selector));
    return method_setImplementation(method, imp_implementationWithBlock(block));
}

__attribute__((constructor)) static void hideWindows(void) {
    Class window = NSWindow.class;

    static void (*setAlpha)(id, SEL, CGFloat);
    setAlpha = (void *)replace(window, @selector(setAlphaValue:), ^(NSWindow *self, CGFloat alpha) {
        setAlpha(self, @selector(setAlphaValue:), 0);
    });

    static void (*setIgnoresMouse)(id, SEL, BOOL);
    setIgnoresMouse = (void *)replace(window, @selector(setIgnoresMouseEvents:), ^(NSWindow *self, BOOL ignores) {
        objc_setAssociatedObject(self, ignoresMouseKey, @(ignores), OBJC_ASSOCIATION_RETAIN);
        setIgnoresMouse(self, @selector(setIgnoresMouseEvents:), YES);
    });
    replace(window, @selector(ignoresMouseEvents), ^BOOL(NSWindow *self) {
        return [objc_getAssociatedObject(self, ignoresMouseKey) boolValue];
    });

    SEL initializer = @selector(initWithContentRect:styleMask:backing:defer:);
    static id (*initialize)(id, SEL, NSRect, NSWindowStyleMask, NSBackingStoreType, BOOL);
    initialize = (void *)replace(
        window, initializer, ^id(NSWindow *self, NSRect rect, NSWindowStyleMask style, NSBackingStoreType backing, BOOL defer) {
            NSWindow *made = initialize(self, initializer, rect, style, backing, defer);
            setAlpha(made, @selector(setAlphaValue:), 0);
            setIgnoresMouse(made, @selector(setIgnoresMouseEvents:), YES);
            return made;
        });

    replace(NSApplication.class, @selector(activateIgnoringOtherApps:), ^(NSApplication *self, BOOL others) {});
    replace(NSApplication.class, @selector(activate), ^(NSApplication *self) {});
}
