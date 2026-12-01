/*
 * StravaProbeApollo.dylib (arm64e)
 * Hooks Apollo's URLSessionClient data delegate and calls the original
 * unchanged.  It does NOT touch the data.  Sounds:
 *   1005 at load
 *   1106 on the first delegate call
 * If the app opens, the hook is safe and the crash is in the data rewrite.
 */

typedef int OSStatus;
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
extern void   MSHookMessageEx(Class cls, SEL sel, IMP imp, IMP *result);
extern void   AudioServicesPlaySystemSound(unsigned int sound_id);

static void (*original_did_receive_data)(id, SEL, id, id, id);
static volatile int first_call_done;

static void hooked_did_receive_data(id self, SEL command, id session, id task, id data)
{
    if (!first_call_done) {
        first_call_done = 1;
        AudioServicesPlaySystemSound(1106);
    }
    if (original_did_receive_data != NULL) {
        original_did_receive_data(self, command, session, task, data);
    }
}

__attribute__((constructor)) static void probe_init(void)
{
    Class cls;
    SEL selector;
    Method method;
    IMP pre;
    IMP trampoline = NULL;

    AudioServicesPlaySystemSound(1005);

    cls = (Class)objc_getClass("_TtC6Apollo16URLSessionClient");
    if (cls == NULL) {
        return;
    }
    selector = sel_registerName("URLSession:dataTask:didReceiveData:");
    if (selector == NULL) {
        return;
    }
    method = class_getInstanceMethod(cls, selector);
    if (method == NULL) {
        return;
    }
    pre = method_getImplementation(method);
    MSHookMessageEx(cls, selector, (IMP)hooked_did_receive_data, &trampoline);
    if (trampoline != NULL) {
        original_did_receive_data = (void (*)(id, SEL, id, id, id))trampoline;
    } else {
        original_did_receive_data = (void (*)(id, SEL, id, id, id))pre;
    }
}
