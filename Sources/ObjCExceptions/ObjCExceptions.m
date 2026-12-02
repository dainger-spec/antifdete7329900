#import "ObjCExceptions.h"
#include <string.h>

NSException *PBCatchException(NS_NOESCAPE void (^block)(void)) {
    @try {
        block();
        return nil;
    } @catch (NSException *exception) {
        return exception;
    }
}

static BOOL matchesType(char *actual, const char *expected) {
    BOOL matches = actual && (strcmp(actual, expected) == 0 ||
        (strcmp(expected, "@") == 0 && strncmp(actual, "@\"", 2) == 0));
    free(actual);
    return matches;
}

static BOOL matchesHeader(Method method, unsigned count, const char *result) {
    return method_getNumberOfArguments(method) == count + 2 &&
        matchesType(method_copyReturnType(method), result) &&
        matchesType(method_copyArgumentType(method, 0), @encode(id)) &&
        matchesType(method_copyArgumentType(method, 1), @encode(SEL));
}

BOOL PBMatchesSafariFactory(Method method, BOOL takesJITFlag) {
    return matchesHeader(method, 3, @encode(id)) &&
        matchesType(method_copyArgumentType(method, 2), @encode(NSUInteger)) &&
        matchesType(method_copyArgumentType(method, 3), @encode(id)) &&
        matchesType(method_copyArgumentType(method, 4), takesJITFlag ? @encode(BOOL) : @encode(id));
}

BOOL PBMatchesObjectMethod(Method method, BOOL returnsObject, unsigned objectArguments) {
    if (!matchesHeader(method, objectArguments, returnsObject ? @encode(id) : @encode(void))) return NO;
    for (unsigned i = 0; i < objectArguments; i++) {
        if (!matchesType(method_copyArgumentType(method, i + 2), @encode(id))) return NO;
    }
    return YES;
}
