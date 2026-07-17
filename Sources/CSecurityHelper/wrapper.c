#include "wrapper.h"
#include <string.h>
#include <stdlib.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static OSStatus g_last_auth_error = errAuthorizationSuccess;

AuthorizationRef singtray_auth_create(void) {
    AuthorizationRef auth = NULL;
    OSStatus status = AuthorizationCreate(
        NULL,
        kAuthorizationEmptyEnvironment,
        kAuthorizationFlagDefaults,
        &auth
    );
    if (status != errAuthorizationSuccess) {
        g_last_auth_error = status;
        return NULL;
    }

    // Pre-authorize system.privilege.admin so that subsequent
    // AuthorizationExecuteWithPrivileges calls reuse the cached credential.
    AuthorizationItem item = { "system.privilege.admin", 0, NULL, 0 };
    AuthorizationRights rights = { 1, &item };
    AuthorizationFlags flags = kAuthorizationFlagInteractionAllowed
                             | kAuthorizationFlagExtendRights
                             | kAuthorizationFlagPreAuthorize;

    status = AuthorizationCopyRights(auth, &rights,
                                     kAuthorizationEmptyEnvironment, flags, NULL);
    if (status != errAuthorizationSuccess) {
        g_last_auth_error = status;
        AuthorizationFree(auth, kAuthorizationFlagDefaults);
        return NULL;
    }

    g_last_auth_error = errAuthorizationSuccess;
    return auth;
}

void singtray_auth_free(AuthorizationRef auth) {
    if (auth) {
        AuthorizationFree(auth, kAuthorizationFlagDestroyRights);
    }
}

OSStatus singtray_auth_last_error(void) {
    return g_last_auth_error;
}

int singtray_auth_exec(
    AuthorizationRef auth,
    const char *command,
    FILE **outputPipe
) {
    if (!auth || !command) return -1;

    char *args[] = { "-c", (char *)command, NULL };

    FILE *commPipe = NULL;
    OSStatus status = AuthorizationExecuteWithPrivileges(
        auth,
        "/bin/sh",
        0,
        args,
        &commPipe
    );

    if (outputPipe) {
        *outputPipe = commPipe;
    } else if (commPipe) {
        fclose(commPipe);
    }

    return (int)status;
}

#pragma clang diagnostic pop
