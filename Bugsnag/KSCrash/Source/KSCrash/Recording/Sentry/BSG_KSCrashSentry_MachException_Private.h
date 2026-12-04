//
//  BSG_KSCrashSentry_MachException_Private.h
//  Bugsnag
//
//  Copyright © 2026 Bugsnag Inc. All rights reserved.
//

#ifndef BSG_KSCrashSentry_MachException_Private_h
#define BSG_KSCrashSentry_MachException_Private_h

#include "BSGDefines.h"

#if BSG_HAVE_MACH_EXCEPTIONS

#include <mach/mach.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/** A mach exception message (according to ux_exception.c, xnu-1699.22.81).
 */
#pragma pack(4)
typedef struct {
    /** Mach header. */
    mach_msg_header_t header;

    // Start of the kernel processed data.

    /** Basic message body data. */
    mach_msg_body_t body;

    /** The thread that raised the exception. */
    mach_msg_port_descriptor_t thread;

    /** The task that raised the exception. */
    mach_msg_port_descriptor_t task;

    // End of the kernel processed data.

    /** Network Data Representation. */
    NDR_record_t NDR;

    /** The exception that was raised. */
    exception_type_t exception;

    /** The number of codes. */
    mach_msg_type_number_t codeCount;

    /** Exception code and subcode. */
    // ux_exception.c defines this as mach_exception_data_t for some reason.
    // But it's not actually a pointer; it's an embedded array.
    // On 32-bit systems, only the lower 32 bits of the code and subcode
    // are valid.
    mach_exception_data_type_t code[0];

    /** Padding to avoid RCV_TOO_LARGE. */
    char padding[512];
} MachExceptionMessage;
#pragma pack()

/** A mach reply message (according to ux_exception.c, xnu-1699.22.81).
 */
#pragma pack(4)
typedef struct {
    /** Mach header. */
    mach_msg_header_t header;

    /** Network Data Representation. */
    NDR_record_t NDR;

    /** Return code. */
    kern_return_t returnCode;
} MachReplyMessage;
#pragma pack()

/** What happened to one received exception message. */
typedef enum {
    /** mach_msg() failed; nothing was received. */
    BSGMachReceiveFailed,
    /** The message must not be recorded. It was answered "not handled" and
     * its port rights were released; the caller must not touch it again. */
    BSGMachReceivePassedThrough,
    /** The message should be recorded as a crash. No reply has been sent. */
    BSGMachReceiveShouldRecord,
} BSGMachReceiveResult;

/** Whether a received exception should be recorded as a crash.
 *
 * Every exception type except EXC_GUARD is recorded. An EXC_GUARD is recorded
 * only when it carries a code and isFatalGuard() says the kernel terminates
 * the process after delivering it; any other guard can be delivered while the
 * app keeps running, so recording it would produce a false crash report and
 * leave the app without crash handlers.
 *
 * @param isFatalGuard bsg_ksmachguardIsFatal in production.
 */
bool bsg_ksmachexc_i_shouldRecordException(exception_type_t exception,
                                           mach_msg_type_number_t codeCount,
                                           int64_t code,
                                           bool (*isFatalGuard)(int64_t code));

/** Receive one exception message on port into message. A message that must not
 * be recorded is answered "not handled" and released before returning.
 *
 * @param isFatalGuard bsg_ksmachguardIsFatal in production.
 */
BSGMachReceiveResult bsg_ksmachexc_i_receiveOne(mach_port_t port,
                                                MachExceptionMessage *message,
                                                bool (*isFatalGuard)(int64_t code));

#ifdef __cplusplus
}
#endif

#endif // BSG_HAVE_MACH_EXCEPTIONS

#endif // BSG_KSCrashSentry_MachException_Private_h
