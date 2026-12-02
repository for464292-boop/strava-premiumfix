/*
 * StravaPremiumFix.dylib (arm64e, focused)
 *
 * Android ReVanced's Strava patch hooks SubscriptionDetailResponse.getSubscribed.
 * The iOS 490 app has:
 *   query SubscriptionDetailQuery { me { subscriptionDetail { subscribed ... } } }
 *
 * This build hooks EMBURLSessionNewDelegateProxy's ObjC data delegate and
 * replaces the JSON bytes "subscribed":false / "isSubscribed":false with
 * "subscribed":true  (and the isSubscribed variant) in place, without using
 * NSString/CFString (which crashed on the Swift Data pointer).
 *
 * It also rewrites "isLocked":true to "isLocked":false (variable length) so
 * the Workout tab's strength/series cards are not shown behind a padlock.
 *
 * The SubscriptionKit gate experiment (isSubscribed -> YES) is present in the
 * source but DISABLED in this build: MSHookFunction on the arm64 main binary
 * crashed the Workout screen.  It will be replaced by a direct, validated
 * byte patch in a later build.
 *
 * It installs the hook at launch if the class exists, otherwise it polls for
 * the Embrace proxy class for up to 10 seconds.
 *
 * It also disables the "Hi, I'm Dell / Luvian Channel" popup that the
 * third-party StravaPatch dylib shows on launch/foreground.  The popup is
 * drawn by the C++ function
 *   showCustomNotification(NSString *, NSString *, UIImage *)
 * exported (mangled) by StravaPatch; we hook it to a no-op.  If the binary
 * was already patched on disk (its first instruction is `ret`), we leave it
 * alone.
 *
 * No sounds and no vibrations are used anywhere in this build.
 */

#include <pthread.h>
#include <unistd.h>
#include <string.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>

typedef unsigned long size_t;
typedef unsigned long NSUInteger;
typedef signed char BOOL;

typedef void *id;
typedef void *SEL;
typedef void *Method;
typedef void *Class;
typedef void (*IMP)(void);

#define NULL ((void *)0)

extern id     objc_getClass(const char *name);
extern SEL    sel_registerName(const char *name);
extern Method class_getInstanceMethod(Class cls, SEL name);
extern IMP    method_getImplementation(Method method);
extern id     objc_msgSend(id self, SEL op, ...);
extern void   MSHookMessageEx(Class cls, SEL sel, IMP imp, IMP *result);
extern void   MSHookFunction(void *symbol, void *replace, void **result);
static void (*original_did_receive_data)(id, SEL, id, id, id);

static id rewrite_data(id data)
{
    static const char *patterns[] = {
        "\"subscribed\":false",
        "\"isSubscribed\":false",
        "\"subscribed\": false",
        "\"isSubscribed\": false",
        NULL
    };
    id mutable;
    unsigned char *bytes;
    NSUInteger length;
    int changed = 0;
    int p;

    if (data == NULL) {
        return NULL;
    }
    mutable = objc_msgSend(data, sel_registerName("mutableCopy"));
    if (mutable == NULL) {
        return NULL;
    }
    bytes = (unsigned char *)objc_msgSend(mutable, sel_registerName("mutableBytes"));
    length = (NSUInteger)objc_msgSend(mutable, sel_registerName("length"));
    if (bytes == NULL || length < 6) {
        objc_msgSend(mutable, sel_registerName("release"));
        return NULL;
    }

    for (p = 0; patterns[p] != NULL; p++) {
        size_t plen = strlen(patterns[p]);
        NSUInteger i;

        if (plen < 5) {
            continue;
        }
        for (i = 0; i + plen <= length; i++) {
            if (memcmp(bytes + i, patterns[p], plen) == 0) {
                memcpy(bytes + i + plen - 5, "true ", 5);
                changed = 1;
            }
        }
    }

    if (!changed) {
        objc_msgSend(mutable, sel_registerName("release"));
        return NULL;
    }
    return mutable;
}

static id rewrite_locked(id data)
{
    static const char *from_compact = "\"isLocked\":true";
    static const char *to_compact   = "\"isLocked\":false";
    static const char *from_spaced  = "\"isLocked\": true";
    static const char *to_spaced    = "\"isLocked\": false";
    unsigned char *bytes;
    NSUInteger length;
    NSUInteger i;
    NSUInteger count = 0;
    size_t n1 = strlen(from_compact);
    size_t n2 = strlen(from_spaced);
    id out;
    unsigned char *dst;
    NSUInteger j;

    if (data == NULL) {
        return NULL;
    }
    bytes = (unsigned char *)objc_msgSend(data, sel_registerName("bytes"));
    length = (NSUInteger)objc_msgSend(data, sel_registerName("length"));
    if (bytes == NULL || length < n1) {
        return NULL;
    }

    for (i = 0; i + n1 <= length; ) {
        if (memcmp(bytes + i, from_compact, n1) == 0) {
            count++;
            i += n1;
        } else if (i + n2 <= length && memcmp(bytes + i, from_spaced, n2) == 0) {
            count++;
            i += n2;
        } else {
            i++;
        }
    }
    if (count == 0) {
        return NULL;
    }

    out = objc_msgSend(objc_getClass("NSMutableData"),
                       sel_registerName("alloc"));
    out = objc_msgSend(out, sel_registerName("initWithLength:"), length + count);
    if (out == NULL) {
        return NULL;
    }
    dst = (unsigned char *)objc_msgSend(out, sel_registerName("mutableBytes"));
    if (dst == NULL) {
        objc_msgSend(out, sel_registerName("release"));
        return NULL;
    }

    i = 0;
    j = 0;
    while (i < length) {
        if (i + n1 <= length && memcmp(bytes + i, from_compact, n1) == 0) {
            memcpy(dst + j, to_compact, n1 + 1);
            j += n1 + 1;
            i += n1;
        } else if (i + n2 <= length && memcmp(bytes + i, from_spaced, n2) == 0) {
            memcpy(dst + j, to_spaced, n2 + 1);
            j += n2 + 1;
            i += n2;
        } else {
            dst[j++] = bytes[i++];
        }
    }
    return out;
}

static void hooked_did_receive_data(id self, SEL command, id session, id task, id data)
{
    id fixed = rewrite_data(data);
    id locked;
    id result;

    if (fixed != NULL) {
        locked = rewrite_locked(fixed);
        result = (locked != NULL) ? locked : fixed;
    } else {
        locked = rewrite_locked(data);
        result = (locked != NULL) ? locked : data;
    }

    if (original_did_receive_data != NULL) {
        original_did_receive_data(self, command, session, task, result);
    }
    /*
     * Deliberately do NOT release fixed/locked here.  The Embrace proxy may
     * hand the data to another thread/queue; releasing right after the call
     * caused a use-after-free crash on the Workout screen.  The leak is one
     * object per rewritten response, which is acceptable.
     */
    (void)locked;
    (void)fixed;
}

static void install_hook(Class cls)
{
    SEL selector;
    Method method;
    IMP pre;
    IMP trampoline = NULL;

    if (cls == NULL) {
        return;
    }
    selector = sel_registerName("URLSession:dataTask:didReceiveData:");
    if (selector == NULL) {
        return;
    }
    method = class_getInstanceMethod((Class)cls, selector);
    if (method == NULL) {
        return;
    }
    pre = method_getImplementation(method);
    MSHookMessageEx((Class)cls, selector, (IMP)hooked_did_receive_data, &trampoline);
    if (trampoline != NULL) {
        original_did_receive_data = (void (*)(id, SEL, id, id, id))trampoline;
    } else {
        original_did_receive_data = (void (*)(id, SEL, id, id, id))pre;
    }
}

static void noop_void(id self, SEL command)
{
    (void)self;
    (void)command;
}

static volatile int dell_installed;
static volatile int popup_disabled;

static void noop_notification(id title, id subtitle, id image)
{
    (void)title;
    (void)subtitle;
    (void)image;
}

/*
 * Subscription gate.
 *
 * The Workout/Offline paywalls do not read the JSON booleans directly: the UI
 * asks SubscriptionKit.SubscriptionStatusManager / SubscriptionStatusFeatureGate,
 * which build a bitfield from the status response and cache it.  Hooking the
 * cached answer is more reliable than rewriting JSON.
 *
 * The class methods are exposed to ObjC; their IMP is also the function used by
 * the Swift protocol witness table, so MSHookFunction on the IMP intercepts
 * both paths.
 */
static BOOL always_yes_swift(void)
{
    return 1;
}

static BOOL always_no_swift(void)
{
    return 0;
}

static BOOL always_yes_objc(id self, SEL command)
{
    (void)self;
    (void)command;
    return 1;
}

static BOOL always_no_objc(id self, SEL command)
{
    (void)self;
    (void)command;
    return 0;
}

static volatile int subscription_hooks_installed;

static void install_subscription_hooks(void)
{
    Class manager;
    Method method;
    unsigned char *base;
    unsigned int i;

    if (subscription_hooks_installed) {
        return;
    }
    manager = (Class)objc_getClass("_TtC15SubscriptionKit25SubscriptionStatusManager");
    if (manager != NULL) {
        method = class_getInstanceMethod(manager, sel_registerName("isSubscribed"));
        if (method != NULL) {
            MSHookFunction((void *)method_getImplementation(method),
                           (void *)always_yes_objc, NULL);
        }
        method = class_getInstanceMethod(manager, sel_registerName("isTrialEligible"));
        if (method != NULL) {
            MSHookFunction((void *)method_getImplementation(method),
                           (void *)always_no_objc, NULL);
        }
        method = class_getInstanceMethod(manager, sel_registerName("statusIsNil"));
        if (method != NULL) {
            MSHookFunction((void *)method_getImplementation(method),
                           (void *)always_no_objc, NULL);
        }
    }

    /*
     * Swift direct calls to SubscriptionStatusFeatureGate.isSubscribed() do not
     * go through the ObjC method list, so patch the Swift implementation too.
     * Offsets are for Strava 490.0.0 (arm64 main binary, base 0x100000000):
     *   0x3ecef80 isSubscribed, 0x3ecf02c isTrialEligible, 0x3ecf0d8 isInTrial
     * The first instruction (stp x20, x19, [sp, #-0x20]!) is checked first so
     * a different app build is left untouched instead of corrupting code.
     */
    base = NULL;
    for (i = 0; i < _dyld_image_count(); i++) {
        const char *image = _dyld_get_image_name(i);
        if (image != NULL && strstr(image, "/Strava.app/Strava") != NULL) {
            base = (unsigned char *)_dyld_get_image_header(i);
            break;
        }
    }
    if (base == NULL) {
        base = (unsigned char *)_dyld_get_image_header(0);
    }
    if (base != NULL) {
        static const unsigned long offsets[] = {
            0x03ecef80UL, 0x03ecf02cUL, 0x03ecf0d8UL
        };
        static void *replacements[] = {
            (void *)always_yes_swift, (void *)always_no_swift,
            (void *)always_no_swift
        };
        const unsigned int prologue = 0xa9be4ff4u; /* stp x20,x19,[sp,#-0x20]! */

        for (i = 0; i < sizeof(offsets) / sizeof(offsets[0]); i++) {
            unsigned int *code = (unsigned int *)(base + offsets[i]);
            if (code[0] == prologue) {
                MSHookFunction((void *)code, replacements[i], NULL);
            }
        }
    }
    subscription_hooks_installed = 1;
}

/*
 * StravaPatch exports a global symbol:
 *   __Z22showCustomNotificationP8NSStringS0_P7UIImage
 * (C name without the Mach-O leading underscore).  Patching it is the only
 * reliable way to stop the popup: it is the function that actually builds
 * and presents the "Hi, I'm Dell" card, whatever code path triggers it.
 */
static void install_popup_silencer(void)
{
    unsigned int i;
    unsigned int count;

    if (popup_disabled) {
        return;
    }
    count = _dyld_image_count();
    for (i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        void *handle;
        void *symbol;

        if (name == NULL || strstr(name, "StravaPatch") == NULL) {
            continue;
        }
        handle = dlopen(name, RTLD_LAZY);
        if (handle == NULL) {
            continue;
        }
        symbol = dlsym(handle, "_Z22showCustomNotificationP8NSStringS0_P7UIImage");
        if (symbol != NULL) {
            unsigned int first = *(unsigned int *)symbol;

            if (first == 0xd65f03c0u) {
                /* Already binary-patched to `ret`. */
                popup_disabled = 1;
            } else {
                MSHookFunction(symbol, (void *)noop_notification, NULL);
                popup_disabled = 1;
            }
        }
        dlclose(handle);
        if (popup_disabled) {
            break;
        }
    }
}

static void install_dell_silencer(void)
{
    Class cls;

    if (dell_installed) {
        return;
    }
    cls = (Class)objc_getClass("NotificationHelper");
    if (cls == NULL) {
        return;
    }
    MSHookMessageEx(cls, sel_registerName("openMynameisDell"), (IMP)noop_void, NULL);
    MSHookMessageEx(cls, sel_registerName("openChannel"), (IMP)noop_void, NULL);
    dell_installed = 1;
}

static void *poll_for_dell(void *argument)
{
    int i;
    (void)argument;

    for (i = 0; i < 100; i++) {
        install_dell_silencer();
        install_popup_silencer();
        if (dell_installed && popup_disabled) {
            break;
        }
        usleep(100000);
    }
    return NULL;
}

static void *poll_for_proxy(void *argument)
{
    int i;
    (void)argument;

    for (i = 0; i < 100; i++) {
        Class cls;
        install_dell_silencer();
        cls = (Class)objc_getClass("EMBURLSessionNewDelegateProxy");
        if (cls != NULL) {
            install_hook(cls);
            break;
        }
        usleep(100000);
    }
    return NULL;
}

volatile int strava_premium_focused_loaded;

__attribute__((constructor)) static void premium_init(void)
{
    Class cls;
    pthread_t thread;
    pthread_t dell_thread;

    strava_premium_focused_loaded = 1;

    install_dell_silencer();
    install_popup_silencer();
    if ((!dell_installed || !popup_disabled) &&
        pthread_create(&dell_thread, NULL, poll_for_dell, NULL) == 0) {
        pthread_detach(dell_thread);
    }

    cls = (Class)objc_getClass("EMBURLSessionNewDelegateProxy");
    if (cls != NULL) {
        install_hook(cls);
    } else if (pthread_create(&thread, NULL, poll_for_proxy, NULL) == 0) {
        pthread_detach(thread);
    }
}
