#ifndef CSecurityHelper_h
#define CSecurityHelper_h

#include <Security/Authorization.h>
#include <stdio.h>

/// Create an AuthorizationRef. Returns NULL on failure.
/// The returned ref must be freed with singtray_auth_free.
AuthorizationRef singtray_auth_create(void);

/// Free an AuthorizationRef created by singtray_auth_create.
void singtray_auth_free(AuthorizationRef auth);

/// Returns the OSStatus from the last singtray_auth_create attempt.
/// errAuthorizationSuccess (0)            — pre-authorized and ready
/// errAuthorizationCanceled (-60005)      — user dismissed the password dialog
/// errAuthorizationDenied (-60004)        — wrong password
OSStatus singtray_auth_last_error(void);

/// Execute a command with administrator privileges using a cached AuthorizationRef.
/// Returns errAuthorizationSuccess (0) on success, or an OSStatus error code.
/// stdout output is written to *outputPipe (caller must fclose).
int singtray_auth_exec(
    AuthorizationRef auth,
    const char *command,
    FILE **outputPipe
);

#endif
