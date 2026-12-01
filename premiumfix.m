/*
 * StravaPremiumFix.dylib (v3)
 *
 * Two layers:
 *
 * 1. Network layer (from v2)
 *    Hooks -[NSURLSession dataTaskWithRequest:completionHandler:] with
 *    CydiaSubstrate MSHookMessageEx and rewrites GraphQL/subscription
 *    responses ("isSubscribed":false -> true, expiresAt -> far future).
 *
 * 2. Model layer (new in v3)
 *    Strava caches the athlete premium state in ObjC model properties such as
 *    isPremium / isSubscribed / premium / premiumExpirationDate, and reads
 *    them from Core Data after a relaunch without hitting the network again.
 *    v3 walks the ObjC class list, finds classes that directly implement
 *    those getters (with the correct return type) and hooks them:
 *        BOOL   -> YES
 *        NSDate -> 2099-12-31
 *        double -> 4102444800.0
 *        NSString -> "2099-12-31T23:59:59Z" / "annual"
 *
 * Sounds:
 *   1005 at load
 *   1103 once if at least one premium getter was found and hooked
 *   1104 on the first network response rewrite
 */

typedef unsigned long size_t;
typedef unsigned long NSUInteger;
typedef signed char BOOL;
typedef struct objc_object *id;
typedef struct objc_selector *SEL;
typedef struct objc_method *Method;
typedef struct objc_class *Class;
typedef void (*IMP)(void);
@class NSException;
typedef unsigned long long dispatch_time_t;

#define NULL ((void *)0)
#define NSUTF8StringEncoding 4
#define SOUND_LOAD 1005
#define SOUND_GATES 1102
#define SOUND_DEFAULTS 1105
#define SOUND_APOLLO 1106
#define SOUND_GETTERS 1103
#define SOUND_REWRITE 1104
#define FAR_FUTURE 4102444800.0

extern id   objc_getClass(const char *name);
extern SEL  sel_registerName(const char *name);
extern id   objc_msgSend(id self, SEL op, ...);
extern int  objc_getClassList(Class *buffer, int bufferCount);
extern Class object_getClass(id object);
extern Method class_getInstanceMethod(Class cls, SEL name);
extern Method *class_copyMethodList(Class cls, unsigned int *outCount);
extern SEL  method_getName(Method method);
extern const char *method_getTypeEncoding(Method method);
extern IMP  method_getImplementation(Method method);
extern const char *sel_getName(SEL sel);
extern int  sel_isEqual(SEL a, SEL b);
extern int  strcmp(const char *a, const char *b);
extern char *strstr(const char *haystack, const char *needle);
extern void MSHookMessageEx(Class cls, SEL sel, IMP imp, IMP *result);
extern void MSHookFunction(void *symbol, void *replace, void **result);
extern void AudioServicesPlaySystemSound(unsigned int sound_id);
extern void *malloc(size_t size);
extern void free(void *pointer);
extern dispatch_time_t dispatch_time(dispatch_time_t when, long long delta);
extern void *dispatch_get_main_queue(void);
extern void  dispatch_after_f(dispatch_time_t when, void *queue, void *context,
                              void (*work)(void *));

#define DISPATCH_TIME_NOW 0ULL
#define NSEC_PER_SEC      1000000000ULL

typedef void (^CompletionBlock)(id data, id response, id error);

static IMP original_imp;
static IMP original_url_imp;
static volatile int rewrote_once;
static volatile unsigned int gates_hooked, gate_calls;
static volatile unsigned int getters_hooked, getter_calls;
static volatile unsigned int network_wraps, rewrites;
static void *hooked_imps[128];
static int hooked_imp_count;

static int imp_already_hooked(void *imp)
{
    int i;
    for (i = 0; i < hooked_imp_count; i++) {
        if (hooked_imps[i] == imp) {
            return 1;
        }
    }
    if (hooked_imp_count < 128) {
        hooked_imps[hooked_imp_count++] = imp;
    }
    return 0;
}

extern id NSURLSessionClass __asm__("_OBJC_CLASS_$_NSURLSession");

/* ------------------------------------------------------------------ */
/* Small ObjC helpers                                                  */
/* ------------------------------------------------------------------ */

static id nsstr(const char *text)
{
    return objc_msgSend((id)objc_getClass("NSString"),
                        sel_registerName("stringWithUTF8String:"), text);
}

static int str_contains(id string, const char *needle)
{
    id n;
    id result;

    if (string == NULL) {
        return 0;
    }
    n = nsstr(needle);
    if (n == NULL) {
        return 0;
    }
    result = objc_msgSend(string, sel_registerName("containsString:"), n);
    return result != NULL;
}

static id replace_all(id string, const char *from, const char *to)
{
    id a = nsstr(from);
    id b = nsstr(to);

    if (string == NULL || a == NULL || b == NULL) {
        return string;
    }
    return objc_msgSend(string,
                        sel_registerName("stringByReplacingOccurrencesOfString:withString:"),
                        a, b);
}

/* ------------------------------------------------------------------ */
/* Network layer                                                       */
/* ------------------------------------------------------------------ */

static int request_is_subscription(id request)
{
    id url;
    id url_string;
    id body;
    id body_string;

    if (request == NULL) {
        return 0;
    }

    url = objc_msgSend(request, sel_registerName("URL"));
    url_string = url != NULL ? objc_msgSend(url, sel_registerName("absoluteString")) : NULL;
    if (str_contains(url_string, "graphql") || str_contains(url_string, "subscription")) {
        return 1;
    }

    body = objc_msgSend(request, sel_registerName("HTTPBody"));
    if (body != NULL) {
        id allocated = objc_msgSend((id)objc_getClass("NSString"), sel_registerName("alloc"));
        body_string = objc_msgSend(allocated, sel_registerName("initWithData:encoding:"),
                                   body, (NSUInteger)NSUTF8StringEncoding);
        if (str_contains(body_string, "SubscriptionStatusQuery") ||
            str_contains(body_string, "subscriptionStatus")) {
            return 1;
        }
    }
    return 0;
}

static id rewrite_response_data(id data)
{
    id string;
    id replaced;
    id result;

    if (data == NULL) {
        return NULL;
    }

    string = objc_msgSend(objc_msgSend((id)objc_getClass("NSString"), sel_registerName("alloc")),
                          sel_registerName("initWithData:encoding:"),
                          data, (NSUInteger)NSUTF8StringEncoding);
    if (string == NULL) {
        return NULL;
    }

    if (!str_contains(string, "isSubscribed") && !str_contains(string, "subscribed")) {
        return NULL;
    }

    replaced = string;
    replaced = replace_all(replaced, "\"isSubscribed\":false", "\"isSubscribed\":true");
    replaced = replace_all(replaced, "\"isSubscribed\": false", "\"isSubscribed\": true");
    replaced = replace_all(replaced, "\"isSubscribed\" :false", "\"isSubscribed\" :true");
    replaced = replace_all(replaced, "\"isSubscribed\" : false", "\"isSubscribed\" : true");
    replaced = replace_all(replaced, "\"subscribed\":false", "\"subscribed\":true");
    replaced = replace_all(replaced, "\"subscribed\": false", "\"subscribed\": true");
    replaced = replace_all(replaced, "\"expiresAt\":null", "\"expiresAt\":\"2099-12-31T23:59:59Z\"");
    replaced = replace_all(replaced, "\"expires_at\":null", "\"expires_at\":4102444799");
    replaced = replace_all(replaced, "\"status\":\"free\"", "\"status\":\"active\"");
    replaced = replace_all(replaced, "\"status\":\"inactive\"", "\"status\":\"active\"");
    replaced = replace_all(replaced, "\"status\":\"expired\"", "\"status\":\"active\"");
    replaced = replace_all(replaced, "\"subStatus\":\"free\"", "\"subStatus\":\"active\"");

    if (replaced == string) {
        return NULL;
    }

    result = objc_msgSend(replaced, sel_registerName("dataUsingEncoding:"),
                          (NSUInteger)NSUTF8StringEncoding);

    if (result != NULL && !rewrote_once) {
        rewrote_once = 1;
        AudioServicesPlaySystemSound(SOUND_REWRITE);
    }
    if (result != NULL) {
        rewrites++;
    }
    return result;
}

static id hooked_dataTask(id self, SEL command, id request, CompletionBlock completion)
{
    typedef id (*OriginalFn)(id, SEL, id, CompletionBlock);
    OriginalFn original = (OriginalFn)original_imp;

    if (original == NULL) {
        return NULL;
    }

    CompletionBlock wrapped = ^(id data, id response, id error) {
        id new_data = rewrite_response_data(data);
        if (completion != NULL) {
            completion(new_data != NULL ? new_data : data, response, error);
        }
    };

    network_wraps++;
    return original(self, command, request, wrapped);
}

static id hooked_dataTaskURL(id self, SEL command, id url, CompletionBlock completion)
{
    typedef id (*OriginalFn)(id, SEL, id, CompletionBlock);
    OriginalFn original = (OriginalFn)original_url_imp;

    if (original == NULL) {
        return NULL;
    }

    CompletionBlock wrapped = ^(id data, id response, id error) {
        id new_data = rewrite_response_data(data);
        if (completion != NULL) {
            completion(new_data != NULL ? new_data : data, response, error);
        }
    };

    network_wraps++;
    return original(self, command, url, wrapped);
}

/* ------------------------------------------------------------------ */
/* Model layer: hook premium getters on any ObjC class that implements  */
/* them directly.                                                       */
/* ------------------------------------------------------------------ */

static BOOL hook_getter_bool(id self, SEL command)
{
    (void)self;
    (void)command;
    getter_calls++;
    return 1;
}

static BOOL hook_gate_bool(id self, SEL command)
{
    (void)self;
    (void)command;
    gate_calls++;
    return 1;
}

static BOOL hook_no_bool(id self, SEL command)
{
    (void)self;
    (void)command;
    gate_calls++;
    return 0;
}

static double hook_double(id self, SEL command)
{
    (void)self;
    (void)command;
    return FAR_FUTURE;
}

static id hook_future_date(id self, SEL command)
{
    (void)self;
    (void)command;
    return objc_msgSend((id)objc_getClass("NSDate"),
                        sel_registerName("dateWithTimeIntervalSince1970:"),
                        FAR_FUTURE);
}

static id hook_past_date(id self, SEL command)
{
    (void)self;
    (void)command;
    return objc_msgSend((id)objc_getClass("NSDate"),
                        sel_registerName("dateWithTimeIntervalSince1970:"),
                        1420070400.0);
}

static id hook_future_string(id self, SEL command)
{
    (void)self;
    (void)command;
    return nsstr("2099-12-31T23:59:59Z");
}

static id hook_plan_string(id self, SEL command)
{
    (void)self;
    (void)command;
    return nsstr("annual");
}

struct hook_spec {
    const char *selector;
    char return_kind;   /* 'b' bool, 'd' double, '@' object (date/string) */
    IMP replacement;
};

static const struct hook_spec hook_specs[] = {
    { "isPremium",                              'b', (IMP)hook_getter_bool },
    { "isSubscribed",                           'b', (IMP)hook_getter_bool },
    { "premium",                                'b', (IMP)hook_getter_bool },
    { "hasPremium",                             'b', (IMP)hook_getter_bool },
    { "hasSubscription",                        'b', (IMP)hook_getter_bool },
    { "isMonthlyPremiumSubscriber",             'b', (IMP)hook_getter_bool },
    { "monthlyPremiumSubcriber",                'b', (IMP)hook_getter_bool },
    { "isPremiumFeature",                       'b', (IMP)hook_getter_bool },
    { "premiumExpirationDate",                  '@', (IMP)hook_future_date },
    { "subscriptionExpirationDate",             '@', (IMP)hook_future_date },
    { "premiumStartDate",                       '@', (IMP)hook_past_date },
    { "subscriptionExpirationDateIA5String",    '@', (IMP)hook_future_string },
    { "premiumPlan",                            '@', (IMP)hook_plan_string },
    { "premiumExpirationTimeIntervalSince1970", 'd', (IMP)hook_double },
};

static int spec_matches(const struct hook_spec *spec, const char *encoding)
{
    char first;

    if (encoding == NULL || encoding[0] == '\0') {
        return 0;
    }
    first = encoding[0];

    if (spec->return_kind == 'b') {
        return first == 'B' || first == 'c';
    }
    if (spec->return_kind == 'd') {
        return first == 'd';
    }
    return first == '@';
}

static void install_premium_getters(void)
{
    int class_count;
    Class *classes;
    int i;
    int hooked = 0;

    class_count = objc_getClassList(NULL, 0);
    if (class_count <= 0) {
        return;
    }

    classes = (Class *)malloc((size_t)class_count * sizeof(Class));
    if (classes == NULL) {
        return;
    }
    class_count = objc_getClassList(classes, class_count);
    if (class_count <= 0) {
        free(classes);
        return;
    }

    for (i = 0; i < class_count; i++) {
        Class cls = classes[i];
        unsigned int method_count = 0;
        Method *methods;
        unsigned int m;
        size_t s;

        if (cls == NULL) {
            continue;
        }
        methods = class_copyMethodList(cls, &method_count);
        if (methods == NULL) {
            continue;
        }

        for (m = 0; m < method_count; m++) {
            SEL name = method_getName(methods[m]);
            const char *encoding = method_getTypeEncoding(methods[m]);

            for (s = 0; s < sizeof(hook_specs) / sizeof(hook_specs[0]); s++) {
                const struct hook_spec *spec = &hook_specs[s];
                if (sel_isEqual(name, sel_registerName(spec->selector)) &&
                    spec_matches(spec, encoding)) {
                    {
                        void *imp = (void *)method_getImplementation(methods[m]);
                        if (!imp_already_hooked(imp)) {
                            MSHookFunction(imp, (void *)spec->replacement, NULL);
                        }
                    }
                    hooked++;
                    break;
                }
            }
        }
        free(methods);
    }
    free(classes);

    if (hooked > 0) {
        getters_hooked = (unsigned int)hooked;
        AudioServicesPlaySystemSound(SOUND_GETTERS);
    }
}

/* ------------------------------------------------------------------ */
/* SubscriptionKit feature gates                                       */
/* ------------------------------------------------------------------ */

static int is_denied_selector(const char *name)
{
    static const char *denied[] = {
        "isEqual:", "isKindOfClass:", "isMemberOfClass:",
        "conformsToProtocol:", "respondsToSelector:", "isProxy",
        NULL
    };
    int i;

    if (name == NULL) {
        return 1;
    }
    for (i = 0; denied[i] != NULL; i++) {
        if (strcmp(name, denied[i]) == 0) {
            return 1;
        }
    }
    return 0;
}

static void hook_bool_methods_of_class(const char *class_name, int *count)
{
    Class cls;
    unsigned int method_count = 0;
    Method *methods;
    unsigned int m;

    cls = (Class)objc_getClass(class_name);
    if (cls == NULL) {
        return;
    }

    methods = class_copyMethodList(cls, &method_count);
    if (methods == NULL) {
        return;
    }

    for (m = 0; m < method_count; m++) {
        SEL name = method_getName(methods[m]);
        const char *encoding = method_getTypeEncoding(methods[m]);
        const char *selector = sel_getName(name);

        if (encoding == NULL || (encoding[0] != 'B' && encoding[0] != 'c')) {
            continue;
        }
        if (is_denied_selector(selector)) {
            continue;
        }
        {
            void *imp = (void *)method_getImplementation(methods[m]);
            if (!imp_already_hooked(imp)) {
                MSHookFunction(imp, (void *)hook_gate_bool, NULL);
            }
        }
        (*count)++;
    }
    free(methods);
}

static void hook_named_bool(Class cls, const char *selector_name, int value, int *count)
{
    SEL selector;
    Method method;
    const char *encoding;
    void *imp;

    if (cls == NULL) {
        return;
    }
    selector = sel_registerName(selector_name);
    if (selector == NULL) {
        return;
    }
    method = class_getInstanceMethod(cls, selector);
    if (method == NULL) {
        return;
    }
    encoding = method_getTypeEncoding(method);
    if (encoding == NULL || (encoding[0] != 'B' && encoding[0] != 'c')) {
        return;
    }
    imp = (void *)method_getImplementation(method);
    if (imp_already_hooked(imp)) {
        return;
    }
    MSHookFunction(imp, value ? (void *)hook_gate_bool : (void *)hook_no_bool, NULL);
    (*count)++;
}

static void install_subscription_gates(void)
{
    int hooked = 0;

    hook_bool_methods_of_class(
        "_TtC15SubscriptionKit29SubscriptionStatusFeatureGate", &hooked);
    hook_bool_methods_of_class(
        "_TtC15SubscriptionKit25SubscriptionStatusManager", &hooked);

    if (hooked > 0) {
        gates_hooked = (unsigned int)hooked;
        AudioServicesPlaySystemSound(SOUND_GATES);
    }
}

/* ------------------------------------------------------------------ */
/* JSON layer: fix subscription fields before the app parses them      */
/* ------------------------------------------------------------------ */

static id (*original_json_object)(id, SEL, id, unsigned long, id *);
static volatile int json_changed_once;

static int key_is(id key, const char *text)
{
    const char *utf8;

    if (key == NULL) {
        return 0;
    }
    utf8 = (const char *)objc_msgSend(key, sel_registerName("UTF8String"));
    if (utf8 == NULL) {
        return 0;
    }
    return strcmp(utf8, text) == 0;
}

static id json_fix(id object)
{
    Class dictionary_class = (Class)objc_getClass("NSDictionary");
    Class array_class = (Class)objc_getClass("NSArray");
    Class number_class = (Class)objc_getClass("NSNumber");

    if (object == NULL) {
        return NULL;
    }

    if (dictionary_class != NULL &&
        objc_msgSend(object, sel_registerName("isKindOfClass:"), dictionary_class) != NULL) {
        id mutable = objc_msgSend(object, sel_registerName("mutableCopy"));
        id keys;
        unsigned long count;
        unsigned long i;

        if (mutable == NULL) {
            return object;
        }
        keys = objc_msgSend(mutable, sel_registerName("allKeys"));
        count = keys != NULL ? (unsigned long)objc_msgSend(keys, sel_registerName("count")) : 0;
        {
            id probe = objc_msgSend(mutable, sel_registerName("objectForKey:"), nsstr("isSubscribed"));
            int has_subscription = probe != NULL;
            if (!has_subscription) {
                probe = objc_msgSend(mutable, sel_registerName("objectForKey:"), nsstr("subscribed"));
                has_subscription = probe != NULL;
            }

        for (i = 0; i < count; i++) {
            id key = objc_msgSend(keys, sel_registerName("objectAtIndex:"), i);
            id value = objc_msgSend(mutable, sel_registerName("objectForKey:"), key);

            if (has_subscription &&
                (key_is(key, "isSubscribed") || key_is(key, "subscribed"))) {
                id yes = objc_msgSend((id)number_class, sel_registerName("numberWithBool:"), 1);
                if (yes != NULL) {
                    objc_msgSend(mutable, sel_registerName("setObject:forKey:"), yes, key);
                    json_changed_once = 1;
                }
                continue;
            }
            if (has_subscription && key_is(key, "expiresAt")) {
                id date = nsstr("2099-12-31T23:59:59Z");
                if (date != NULL) {
                    objc_msgSend(mutable, sel_registerName("setObject:forKey:"), date, key);
                    json_changed_once = 1;
                }
                continue;
            }
            if (has_subscription && key_is(key, "expires_at")) {
                id stamp = objc_msgSend((id)number_class, sel_registerName("numberWithLongLong:"),
                                        (long long)4102444799LL);
                if (stamp != NULL) {
                    objc_msgSend(mutable, sel_registerName("setObject:forKey:"), stamp, key);
                    json_changed_once = 1;
                }
                continue;
            }
            {
                id fixed = json_fix(value);
                if (fixed != NULL && fixed != value) {
                    objc_msgSend(mutable, sel_registerName("setObject:forKey:"), fixed, key);
                }
            }
        }
        }
        return mutable;
    }

    if (array_class != NULL &&
        objc_msgSend(object, sel_registerName("isKindOfClass:"), array_class) != NULL) {
        id mutable = objc_msgSend(object, sel_registerName("mutableCopy"));
        unsigned long count;
        unsigned long i;

        if (mutable == NULL) {
            return object;
        }
        count = (unsigned long)objc_msgSend(mutable, sel_registerName("count"));
        for (i = 0; i < count; i++) {
            id value = objc_msgSend(mutable, sel_registerName("objectAtIndex:"), i);
            id fixed = json_fix(value);
            if (fixed != NULL && fixed != value) {
                objc_msgSend(mutable, sel_registerName("replaceObjectAtIndex:withObject:"), i, fixed);
            }
        }
        return mutable;
    }

    return object;
}

static id hooked_json_object(id self, SEL command, id data,
                             unsigned long options, id *error)
{
    id object = original_json_object(self, command, data, options, error);
    id fixed;

    if (object == NULL) {
        return NULL;
    }
    fixed = json_fix(object);
    if (json_changed_once && !rewrote_once) {
        rewrote_once = 1;
        AudioServicesPlaySystemSound(SOUND_REWRITE);
    }
    return fixed != NULL ? fixed : object;
}

static void install_json_hook(void)
{
    Class cls;
    Class meta;

    cls = (Class)objc_getClass("NSJSONSerialization");
    if (cls == NULL) {
        return;
    }
    meta = object_getClass((id)cls);
    if (meta == NULL) {
        return;
    }
    MSHookMessageEx(meta,
                    sel_registerName("JSONObjectWithData:options:error:"),
                    (IMP)hooked_json_object,
                    (IMP *)&original_json_object);
}


/* ------------------------------------------------------------------ */
/* UserDefaults layer: premium flags persisted on disk                 */
/* ------------------------------------------------------------------ */

static BOOL   (*original_bool_for_key)(id, SEL, id);
static double (*original_double_for_key)(id, SEL, id);
static long   (*original_integer_for_key)(id, SEL, id);

static int key_contains(id key, const char *needle)
{
    const char *utf8;

    if (key == NULL) {
        return 0;
    }
    utf8 = (const char *)objc_msgSend(key, sel_registerName("UTF8String"));
    if (utf8 == NULL) {
        return 0;
    }
    return strstr(utf8, needle) != NULL;
}

static int is_premium_key(id key)
{
    return key_contains(key, "premium") ||
           key_contains(key, "subscrib") ||
           key_contains(key, "summit");
}

static BOOL hooked_bool_for_key(id self, SEL command, id key)
{
    if (is_premium_key(key)) {
        return 1;
    }
    return original_bool_for_key(self, command, key);
}

static double hooked_double_for_key(id self, SEL command, id key)
{
    if (is_premium_key(key) && key_contains(key, "xpir")) {
        return FAR_FUTURE;
    }
    return original_double_for_key(self, command, key);
}

static long hooked_integer_for_key(id self, SEL command, id key)
{
    if (is_premium_key(key) && key_contains(key, "xpir")) {
        return 4102444799L;
    }
    return original_integer_for_key(self, command, key);
}

static void install_userdefaults_hooks(void)
{
    Class cls = (Class)objc_getClass("NSUserDefaults");
    int hooked = 0;

    if (cls == NULL) {
        return;
    }
    MSHookMessageEx(cls, sel_registerName("boolForKey:"),
                    (IMP)hooked_bool_for_key, (IMP *)&original_bool_for_key);
    hooked++;
    MSHookMessageEx(cls, sel_registerName("doubleForKey:"),
                    (IMP)hooked_double_for_key, (IMP *)&original_double_for_key);
    hooked++;
    MSHookMessageEx(cls, sel_registerName("integerForKey:"),
                    (IMP)hooked_integer_for_key, (IMP *)&original_integer_for_key);
    hooked++;

    if (hooked > 0) {
        AudioServicesPlaySystemSound(SOUND_DEFAULTS);
    }
}


/* ------------------------------------------------------------------ */
/* Apollo delegate layer: GraphQL responses arrive via didReceiveData  */
/* ------------------------------------------------------------------ */

static void (*original_did_receive_data)(id, SEL, id, id, id);
static IMP  prehook_did_receive_data;

static void hooked_did_receive_data(id self, SEL command, id session, id task, id data)
{
    void (*original)(id, SEL, id, id, id) = original_did_receive_data;
    id fixed = NULL;
    unsigned long length;

    if (original == NULL) {
        original = (void (*)(id, SEL, id, id, id))prehook_did_receive_data;
    }
    if (original == NULL) {
        return;
    }
    if (data != NULL) {
        length = (unsigned long)objc_msgSend(data, sel_registerName("length"));
        if (length > 0 && length <= (4UL * 1024UL * 1024UL)) {
            fixed = rewrite_response_data(data);
        }
    }
    original(self, command, session, task, fixed != NULL ? fixed : data);
}

static void install_apollo_delegate_hook(void)
{
    Class cls = (Class)objc_getClass("_TtC6Apollo16URLSessionClient");
    SEL selector;
    Method method;
    void *trampoline = NULL;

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
    prehook_did_receive_data = method_getImplementation(method);
    MSHookMessageEx(cls, selector, (IMP)hooked_did_receive_data, &trampoline);
    if (trampoline != NULL) {
        original_did_receive_data = (void (*)(id, SEL, id, id, id))trampoline;
    } else {
        original_did_receive_data = (void (*)(id, SEL, id, id, id))prehook_did_receive_data;
    }
    AudioServicesPlaySystemSound(SOUND_APOLLO);
}

/* ------------------------------------------------------------------ */
/* Constructor                                                         */
/* ------------------------------------------------------------------ */

__attribute__((constructor)) static void premium_fix_init(void)
{
    Class cls;
    SEL selector;

    AudioServicesPlaySystemSound(SOUND_LOAD);

    /* Model getters first: premium then survives even without a network
     * request after relaunch. */
    install_premium_getters();

    /* SubscriptionKit gates: these decide whether premium features are
     * enabled, independently of the stored Athlete flags. */
    install_subscription_gates();
    install_userdefaults_hooks();
    install_json_hook();
    install_apollo_delegate_hook();

    /* Network layer, to keep the server data consistent too. */
    cls = (Class)NSURLSessionClass;
    if (cls != NULL) {
        selector = sel_registerName("dataTaskWithRequest:completionHandler:");
        if (selector != NULL) {
            MSHookMessageEx(cls, selector, (IMP)hooked_dataTask, &original_imp);
        }
        selector = sel_registerName("dataTaskWithURL:completionHandler:");
        if (selector != NULL) {
            MSHookMessageEx(cls, selector, (IMP)hooked_dataTaskURL, &original_url_imp);
        }
    }


}
