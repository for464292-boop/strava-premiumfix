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
 * It installs the hook at launch if the class exists, otherwise it polls for
 * the Embrace proxy class for up to 10 seconds.
 *
 * Sounds: 1005 at load, 1106 when the proxy hook is installed.
 */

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
extern void   AudioServicesPlaySystemSound(unsigned int sound_id);
typedef unsigned long long dispatch_time_t;
extern dispatch_time_t dispatch_time(dispatch_time_t when, long long delta);
extern void *dispatch_get_main_queue(void);
extern void dispatch_after_f(dispatch_time_t when, void *queue, void *context,
                              void (*work)(void *));
#define DISPATCH_TIME_NOW 0ULL
#define NSEC_PER_MSEC 1000000ULL
extern size_t strlen(const char *s);
extern int    memcmp(const void *a, const void *b, size_t n);
extern void  *memcpy(void *dst, const void *src, size_t n);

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

static void hooked_did_receive_data(id self, SEL command, id session, id task, id data)
{
    id fixed = rewrite_data(data);

    if (original_did_receive_data != NULL) {
        original_did_receive_data(self, command, session, task,
                                  fixed != NULL ? fixed : data);
    }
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
    AudioServicesPlaySystemSound(1106);
}

static int retry_count;

static void retry_install(void *context)
{
    Class cls;
    (void)context;

    cls = (Class)objc_getClass("EMBURLSessionNewDelegateProxy");
    if (cls != NULL) {
        install_hook(cls);
        return;
    }
    retry_count++;
    if (retry_count < 20) {
        dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (long long)(500ULL * NSEC_PER_MSEC)),
                         dispatch_get_main_queue(), NULL, retry_install);
    }
}

volatile int strava_premium_focused_loaded;

__attribute__((constructor)) static void premium_init(void)
{
    Class cls;

    strava_premium_focused_loaded = 1;
    AudioServicesPlaySystemSound(1005);

    cls = (Class)objc_getClass("EMBURLSessionNewDelegateProxy");
    if (cls != NULL) {
        install_hook(cls);
    } else {
        dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (long long)(500ULL * NSEC_PER_MSEC)),
                         dispatch_get_main_queue(), NULL, retry_install);
    }
}
