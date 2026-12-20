.syntax unified
.arch armv7-a
.arm

/*
 * Real ProcScheme lifecycle acceptance fixture.
 *
 * Context A creates three sequential B contexts. Each B receives A's address
 * space, reuses a dedicated mapped stack, advances a shared counter, and is
 * terminated through a non-self ForceKill. A proves each counter freezes and
 * each B's resources return to the allocator. Finally A closes every remaining
 * handle and self-terminates so its address space can be reclaimed as well.
 */

.macro DEBUG_WRITE start, finish
    mov r0, #1
    ldr r1, =\start
    ldr r2, =\finish
    sub r2, r2, r1
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    cmp r0, #0
    blt .Lwrite_failed
.endm

/* Arm and consume one ProcScheme context-creation failpoint. */
.macro EXPECT_CONTEXT_CREATE_FAILURE path, path_end, marker, marker_end
    mov r0, r10
    ldr r1, =\path
    ldr r2, =\path_end
    sub r2, r2, r1
    mov r3, #10
    ldr r7, =0x201003dc         /* SYS_DUP_INTO */
    svc #0
    cmp r0, #0
    blt .Lproc_open_failed
    mov r0, #10
    ldr r7, =0x20000006         /* SYS_CLOSE */
    svc #0
    cmp r0, #0
    blt .Lclose_failed

    mov r0, r10
    ldr r1, =new_context_path
    mov r2, #11
    mov r3, #11
    ldr r7, =0x201003dc         /* SYS_DUP_INTO */
    svc #0
    cmn r0, #12                 /* -ENOMEM: injected creation failure */
    bne .Lcreate_failpoint_unexpected
    DEBUG_WRITE \marker, \marker_end
.endm

.macro ARM_ADDRSPACE_CONFIG_FAILURE
    mov r0, r10
    ldr r1, =test_fail_addrspace_config_path
    ldr r2, =test_fail_addrspace_config_path_end
    sub r2, r2, r1
    mov r3, #10
    ldr r7, =0x201003dc         /* SYS_DUP_INTO */
    svc #0
    cmp r0, #0
    blt .Lproc_open_failed
    mov r0, #10
    ldr r7, =0x20000006         /* SYS_CLOSE */
    svc #0
    cmp r0, #0
    blt .Lclose_failed
.endm

.section .text.boot, "ax", %progbits
.global armv7_smoke_parent_entry
.type armv7_smoke_parent_entry, %function
armv7_smoke_parent_entry:
    /* Find Debug scheme root and install stdout as fd 1. */
    ldr r0, =0x7fffc000
    ldr r1, [r0]
    add r0, r0, #4
    mov r2, #0
.Ldebug_find:
    cmp r2, r1
    bhs .Lhalt
    ldrb r3, [r0]
    cmp r3, #1                  /* GlobalSchemes::Debug */
    beq .Ldebug_found
    add r0, r0, #8
    add r2, r2, #1
    b .Ldebug_find
.Ldebug_found:
    ldr r0, [r0, #4]
    ldr r1, =empty_path
    mov r2, #0
    ldr r3, =0x00020000         /* O_WRONLY */
    mov r4, #1
    ldr r7, =0x101003da         /* SYS_OPENAT_INTO2 */
    svc #0
    cmp r0, #0
    blt .Lhalt
    DEBUG_WRITE entry_message, entry_message_end

    /* Allocate A's initial userspace stack. */
    ldr r0, =0xffffffff
    ldr r1, =bootstrap_stack_map
    mov r2, #16
    ldr r7, =0x21000384         /* SYS_FMAP */
    svc #0
    cmp r0, #0
    blt .Lfmap_failed
    add r1, r0, #0x10000
    bic sp, r1, #7

    /* Verify the initial anonymous mapping is writable. */
    ldr r3, =0xa32f00d1
    ldr r4, =0x51accafe
    push {r3, r4}
    pop {r5, r6}
    cmp r3, r5
    bne .Lfmap_stack_failed
    cmp r4, r6
    bne .Lfmap_stack_failed
    DEBUG_WRITE fmap_message, fmap_message_end
    DEBUG_WRITE fmap_stack_message, fmap_stack_message_end

    /* Find kernel.proc's root capability. */
    ldr r0, =0x7fffc000
    ldr r1, [r0]
    add r0, r0, #4
    mov r2, #0
.Lproc_find:
    cmp r2, r1
    bhs .Lproc_missing
    ldrb r3, [r0]
    cmp r3, #9                  /* GlobalSchemes::Proc */
    beq .Lproc_found
    add r0, r0, #8
    add r2, r2, #1
    b .Lproc_find
.Lproc_found:
    ldr r10, [r0, #4]           /* kernel.proc root capability */

    /* Context construction must unwind every partially allocated stage. */
    EXPECT_CONTEXT_CREATE_FAILURE test_fail_context_after_init_path, test_fail_context_after_init_path_end, context_create_after_init_message, context_create_after_init_message_end
    EXPECT_CONTEXT_CREATE_FAILURE test_fail_context_after_addrspace_path, test_fail_context_after_addrspace_path_end, context_create_after_addrspace_message, context_create_after_addrspace_message_end
    EXPECT_CONTEXT_CREATE_FAILURE test_fail_context_after_registry_path, test_fail_context_after_registry_path_end, context_create_after_registry_message, context_create_after_registry_message_end
    EXPECT_CONTEXT_CREATE_FAILURE test_fail_context_handle_publish_path, test_fail_context_handle_publish_path_end, context_handle_publish_message, context_handle_publish_message_end

    /* A Proc handle created before an invalid fd-table insertion must be closed. */
    mov r0, r10
    ldr r1, =new_context_path
    mov r2, #11
    mov r3, #64                 /* The lower descriptor table has slots 0..63. */
    ldr r7, =0x201003dc         /* SYS_DUP_INTO */
    svc #0
    cmn r0, #17                 /* -EEXIST: fd 64 is outside the allocated table */
    bne .Lcreate_handle_rollback_unexpected
    DEBUG_WRITE create_handle_rollback_message, create_handle_rollback_message_end

    /* Exercise openat_into's rollback when the destination slot is invalid. */
    mov r0, r10
    ldr r1, =new_context_path
    mov r2, #11                 /* path length */
    mov r3, #0                  /* O_RDONLY */
    mov r4, #64                 /* outside the allocated lower fd table */
    ldr r7, =0x101003da         /* SYS_OPENAT_INTO2 */
    svc #0
    cmn r0, #17                 /* -EEXIST from descriptor publication */
    bne .Lcreate_openat_handle_rollback_unexpected
    DEBUG_WRITE create_openat_handle_rollback_message, create_openat_handle_rollback_message_end

    /* Keep the initial failpoint literals within ARM's PC-relative range. */
    b .Lafter_initial_failpoint_pool
    .ltorg
.Lafter_initial_failpoint_pool:

    /* Open A's cur-context handle as fd 2. */
    mov r0, r10
    ldr r1, =cur_context_path
    mov r2, #11
    mov r3, #2
    ldr r7, =0x201003dc         /* SYS_DUP_INTO */
    svc #0
    cmp r0, #0
    blt .Lproc_open_failed

    /* Obtain A's address-space handle as fd 4. */
    mov r0, #2
    ldr r1, =addrspace_path
    mov r2, #9
    mov r3, #4
    ldr r7, =0x201003dc
    svc #0
    cmp r0, #0
    blt .Lproc_open_failed

    /* Allocate one worker stack and reuse it after each B is fully destroyed. */
    ldr r0, =0xffffffff
    ldr r1, =worker_stack_map
    mov r2, #16
    ldr r7, =0x21000384         /* SYS_FMAP */
    svc #0
    cmp r0, #0
    blt .Lfmap_failed
    add r8, r0, #0x10000
    bic r8, r8, #7
    ldr r1, =worker_stack_top
    str r8, [r1]
    ldr r0, =worker_cycle_count
    mov r1, #0
    str r1, [r0]

    /*
     * Fail address-space configuration after taking a temporary Arc, then
     * reject a valid Proc handle of the wrong kind. Neither write may publish
     * AwaitingAddrSpaceChange; closing fd 5 must leave B's private address
     * space intact, and closing fd 3 must reap this never-started context.
     */
    ARM_ADDRSPACE_CONFIG_FAILURE

    mov r0, r10
    ldr r1, =new_context_path
    mov r2, #11
    mov r3, #3
    ldr r7, =0x201003dc         /* SYS_DUP_INTO */
    svc #0
    cmp r0, #0
    blt .Lproc_open_failed

    mov r0, #3
    ldr r1, =current_addrspace_path
    mov r2, #17
    mov r3, #5
    ldr r7, =0x201003dc         /* SYS_DUP_INTO */
    svc #0
    cmp r0, #0
    blt .Lproc_open_failed

    ldr r1, =worker_addrspace_config
    mov r2, #4
    str r2, [r1]
    ldr r2, =worker_stack_top
    ldr r2, [r2]
    str r2, [r1, #4]
    ldr r2, =worker_entry
    str r2, [r1, #8]

    mov r0, #5
    ldr r1, =worker_addrspace_config
    mov r2, #12
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    cmn r0, #12                 /* -ENOMEM: fail after cloning A's addrspace */
    bne .Lconfig_failpoint_unexpected
    DEBUG_WRITE config_failpoint_message, config_failpoint_message_end

    ldr r1, =invalid_addrspace_config
    mov r2, #2                  /* fd 2 is a Proc context handle, not addrspace */
    str r2, [r1]
    ldr r2, =worker_stack_top
    ldr r2, [r2]
    str r2, [r1, #4]
    ldr r2, =worker_entry
    str r2, [r1, #8]

    mov r0, #5
    ldr r1, =invalid_addrspace_config
    mov r2, #12
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    cmn r0, #9                  /* -EBADF: wrong source handle kind */
    bne .Lconfig_invalid_unexpected
    DEBUG_WRITE config_invalid_message, config_invalid_message_end

    mov r0, #5
    ldr r7, =0x20000006         /* SYS_CLOSE */
    svc #0
    cmp r0, #0
    blt .Lclose_failed
    mov r0, #3
    ldr r7, =0x20000006         /* SYS_CLOSE: last handle reaps unstarted B */
    svc #0
    cmp r0, #0
    blt .Lclose_failed
    DEBUG_WRITE config_cleanup_message, config_cleanup_message_end

    /*
     * Start a second context through the real Relibc CRT0 archive. The first
     * bootstrap process has no initial stack, so this Proc child receives an
     * explicitly constructed AAPCS32 argc/argv/envp/auxv stack.
     */
    ldr r0, =worker_stack_top
    ldr r0, [r0]
    sub r0, r0, #24
    bic r0, r0, #7
    ldr r1, =crt0_initial_sp
    str r0, [r1]

    mov r1, #1                  /* argc */
    str r1, [r0]
    ldr r1, =crt0_argv0
    str r1, [r0, #4]            /* argv[0] */
    mov r1, #0
    str r1, [r0, #8]            /* argv[1] = NULL */
    str r1, [r0, #12]           /* envp[0] = NULL */
    str r1, [r0, #16]           /* auxv[0].type = AT_NULL */
    str r1, [r0, #20]           /* auxv[0].value = 0 */

    /* Create B and point it at the archive-provided _start symbol. */
    mov r0, r10
    ldr r1, =new_context_path
    mov r2, #11
    mov r3, #3
    ldr r7, =0x201003dc         /* SYS_DUP_INTO */
    svc #0
    cmp r0, #0
    blt .Lproc_open_failed

    mov r0, #3
    ldr r1, =current_addrspace_path
    mov r2, #17
    mov r3, #5
    ldr r7, =0x201003dc
    svc #0
    cmp r0, #0
    blt .Lproc_open_failed

    ldr r1, =worker_addrspace_config
    mov r2, #4                  /* A's address-space fd */
    str r2, [r1]
    ldr r2, =crt0_initial_sp
    ldr r2, [r2]
    str r2, [r1, #4]            /* conventional AAPCS32 initial SP */
    ldr r2, =_start             /* pulled from libcrt0.a */
    str r2, [r1, #8]            /* child PC */

    mov r0, #5
    ldr r1, =worker_addrspace_config
    mov r2, #12
    ldr r7, =0x21000004         /* SYS_WRITE: stage the register switch */
    svc #0
    cmp r0, #0
    blt .Lproc_config_failed
    mov r0, #5
    ldr r7, =0x20000006         /* SYS_CLOSE commits the prepared state */
    svc #0
    cmp r0, #0
    blt .Lproc_config_failed

    mov r0, #3
    ldr r1, =start_path
    mov r2, #5
    mov r3, #6
    ldr r7, =0x201003dc         /* SYS_DUP_INTO */
    svc #0
    cmp r0, #0
    blt .Lproc_open_failed
    mov r0, #6
    ldr r1, =start_payload
    mov r2, #4
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    cmp r0, #0
    blt .Lproc_start_failed
    mov r0, #6
    ldr r7, =0x20000006         /* SYS_CLOSE */
    svc #0
    cmp r0, #0
    blt .Lproc_start_failed

    /* Wait for CRT0 -> relibc_crt0 -> test relibc_start_v1 -> main(). */
    mov r8, #0
.Lcrt0_wait:
    ldr r0, =crt0_complete
    ldr r1, [r0]
    ldr r2, =0xC370C0DE
    cmp r1, r2
    beq .Lcrt0_completed
    ldr r2, =0xBAD0C0DE
    cmp r1, r2
    beq .Lcrt0_stack_failed
    add r8, r8, #1
    ldr r2, =100000
    cmp r8, r2
    bhs .Lcrt0_timeout
    ldr r7, =158                /* SYS_YIELD */
    svc #0
    b .Lcrt0_wait

.Lcrt0_completed:
    ldr r0, =crt0_main_return
    ldr r1, [r0]
    cmp r1, #0x37
    bne .Lcrt0_stack_failed
    DEBUG_WRITE crt0_stack_message, crt0_stack_message_end

    /* ForceKill B, then prove its CRT0 loop no longer changes the heartbeat. */
    mov r0, #3
    ldr r1, =status_path
    mov r2, #6
    mov r3, #7
    ldr r7, =0x201003dc         /* SYS_DUP_INTO */
    svc #0
    cmp r0, #0
    blt .Lproc_open_failed
    mov r0, #7
    ldr r1, =force_kill_command
    mov r2, #4
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    cmp r0, #0
    blt .Lforcekill_failed

    ldr r0, =crt0_heartbeat
    ldr r9, [r0]
    mov r8, #0
.Lcrt0_freeze:
    ldr r7, =158                /* SYS_YIELD */
    svc #0
    ldr r0, =crt0_heartbeat
    ldr r1, [r0]
    cmp r1, r9
    beq .Lcrt0_stable
    mov r9, r1
    mov r8, #0
    b .Lcrt0_freeze
.Lcrt0_stable:
    add r8, r8, #1
    cmp r8, #64
    blo .Lcrt0_freeze

    mov r0, #7
    ldr r7, =0x20000006         /* SYS_CLOSE status handle */
    svc #0
    cmp r0, #0
    blt .Lclose_failed
    mov r0, #3
    ldr r7, =0x20000006         /* SYS_CLOSE final B context handle */
    svc #0
    cmp r0, #0
    blt .Lclose_failed
    DEBUG_WRITE crt0_child_reaped_message, crt0_child_reaped_message_end

    /* Pool the address-space failure test literals before the worker loop. */
    b .Lcreate_worker
    .ltorg
.Lcreate_worker:
    /* Create the next B; fd 3 is reused only after the prior B is destroyed. */
    mov r0, r10
    ldr r1, =new_context_path
    mov r2, #11
    mov r3, #3
    ldr r7, =0x201003dc
    svc #0
    cmp r0, #0
    blt .Lproc_open_failed
    DEBUG_WRITE proc_open_message, proc_open_message_end

    /* Open B's deferred current-addrspace switch handle as fd 5. */
    mov r0, #3
    ldr r1, =current_addrspace_path
    mov r2, #17
    mov r3, #5
    ldr r7, =0x201003dc
    svc #0
    cmp r0, #0
    blt .Lproc_open_failed

    /*
     * Configure B with [A.addrspace fd, B.SP, B.IP]. Closing fd 5 commits
     * the prepared address-space and register switch.
     */
    ldr r1, =worker_addrspace_config
    mov r2, #4
    str r2, [r1]
    ldr r2, =worker_stack_top
    ldr r2, [r2]
    str r2, [r1, #4]
    ldr r2, =worker_entry
    str r2, [r1, #8]
    mov r0, #5
    mov r2, #12
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    cmp r0, #0
    blt .Lproc_config_failed
    mov r0, #5
    ldr r7, =0x20000006         /* SYS_CLOSE */
    svc #0
    cmp r0, #0
    blt .Lproc_config_failed

    /* Open and write B's start handle. */
    mov r0, #3
    ldr r1, =start_path
    mov r2, #5
    mov r3, #6
    ldr r7, =0x201003dc
    svc #0
    cmp r0, #0
    blt .Lproc_open_failed
    mov r0, #6
    ldr r1, =start_payload
    mov r2, #4
    ldr r7, =0x21000004
    svc #0
    cmp r0, #0
    blt .Lproc_start_failed
    mov r0, #6
    ldr r7, =0x20000006
    svc #0
    cmp r0, #0
    blt .Lproc_start_failed

    /* Pool worker-creation literals before the wait/progress loop. */
    b .Lwait_worker
    .ltorg
.Lwait_worker:
    /* Wait for B to execute, then require a second counter observation. */
    ldr r0, =worker_counter
    ldr r1, [r0]
    cmp r1, #0
    bne .Lworker_seen
    ldr r7, =158                /* SYS_YIELD */
    svc #0
    b .Lwait_worker
.Lworker_seen:
    mov r9, r1
    mov r8, #0
.Lprove_progress:
    ldr r7, =158
    svc #0
    ldr r0, =worker_counter
    ldr r1, [r0]
    cmp r1, r9
    bhi .Lworker_progressed
    add r8, r8, #1
    cmp r8, #64
    blo .Lprove_progress
    b .Lworker_failed
.Lworker_progressed:
    mov r9, r1
    DEBUG_WRITE worker_started_message, worker_started_message_end
    DEBUG_WRITE worker_progress_message, worker_progress_message_end

    /* Open B's status handle and request non-self ForceKill. */
    mov r0, #3
    ldr r1, =status_path
    mov r2, #6
    mov r3, #7
    ldr r7, =0x201003dc
    svc #0
    cmp r0, #0
    blt .Lproc_open_failed
    mov r0, #7
    ldr r1, =force_kill_command
    mov r2, #4
    ldr r7, =0x21000004
    svc #0
    cmp r0, #0
    blt .Lforcekill_failed
    DEBUG_WRITE forcekill_requested_message, forcekill_requested_message_end

    /*
     * B yields after each increment. Its next SVC after ForceKill exits B.
     * Permit a final in-flight increment, then demand 64 consecutive yields
     * with an unchanged counter while A remains alive and executing.
     */
    mov r8, #0
.Lprove_frozen:
    ldr r7, =158
    svc #0
    ldr r0, =worker_counter
    ldr r1, [r0]
    cmp r1, r9
    beq .Lcounter_stable
    mov r9, r1
    mov r8, #0
    b .Lprove_frozen
.Lcounter_stable:
    add r8, r8, #1
    cmp r8, #64
    blo .Lprove_frozen
    DEBUG_WRITE counter_frozen_message, counter_frozen_message_end

    /* A dead context must not be restartable through a fresh start handle. */
    mov r0, #3
    ldr r1, =start_path
    mov r2, #5
    mov r3, #8
    ldr r7, =0x201003dc         /* SYS_DUP_INTO */
    svc #0
    cmp r0, #0
    blt .Lproc_open_failed
    mov r0, #8
    ldr r1, =start_payload
    mov r2, #4
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    cmn r0, #22                 /* -EINVAL: Start is one-shot */
    bne .Lrestart_unexpected
    DEBUG_WRITE restart_rejected_message, restart_rejected_message_end
    mov r0, #8
    ldr r7, =0x20000006         /* SYS_CLOSE */
    svc #0
    cmp r0, #0
    blt .Lclose_failed

    /*
     * The ordinary "status" endpoint is unprivileged: Stop must be denied
     * with EPERM, regardless of the target's lifecycle state.
     */
    mov r0, #7
    ldr r1, =stop_command
    mov r2, #4
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    cmn r0, #1                  /* -EPERM: unprivileged Stop is forbidden */
    bne .Ldead_stop_unexpected
    DEBUG_WRITE dead_stop_rejected_message, dead_stop_rejected_message_end

    /* A closed Proc handle must reject subsequent operations with EBADF. */
    mov r0, #7
    ldr r7, =0x20000006         /* SYS_CLOSE */
    svc #0
    cmp r0, #0
    blt .Lclose_failed
    mov r0, #7
    ldr r1, =stop_command
    mov r2, #4
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    cmn r0, #9                  /* -EBADF */
    bne .Lclosed_handle_unexpected
    DEBUG_WRITE closed_handle_rejected_message, closed_handle_rejected_message_end

    /* Pool literals used by the status/restart/kill checks. */
    b .Lclose_worker_context
    .ltorg
.Lclose_worker_context:

    /*
     * Close B's last owning handle. Its Context and private resources must be
     * destroyed before the next new-context cycle begins. Keep A's fd 2 and
     * address-space fd 4 alive throughout the repeated B cycles.
     */
    mov r0, #3
    ldr r7, =0x20000006         /* SYS_CLOSE */
    svc #0
    cmp r0, #0
    blt .Lclose_failed
    DEBUG_WRITE worker_ctx_closed_message, worker_ctx_closed_message_end

    ldr r0, =worker_cycle_count
    ldr r1, [r0]
    add r1, r1, #1
    str r1, [r0]
    cmp r1, #3
    blo .Lcreate_worker

    /*
     * A is now the final address-space owner. Open the self-status handle first,
     * then close the address-space and cur-context handles so exit_context can
     * take the final Arc and run AddrSpace::into_drop().
     *
     * sys_write no longer retains an extra descriptor Arc for this unpositioned
     * handle, so exit_context can close it while the ForceKill syscall unwinds.
     */
    mov r0, #2
    ldr r1, =status_path
    mov r2, #6
    mov r3, #9
    ldr r7, =0x201003dc
    svc #0
    cmp r0, #0
    blt .Lproc_open_failed

    mov r0, #4
    ldr r7, =0x20000006         /* SYS_CLOSE */
    svc #0
    cmp r0, #0
    blt .Lclose_failed
    mov r0, #2
    ldr r7, =0x20000006         /* SYS_CLOSE */
    svc #0
    cmp r0, #0
    blt .Lclose_failed
    DEBUG_WRITE context_a_handles_closed_message, context_a_handles_closed_message_end

    DEBUG_WRITE context_a_forcekill_requested_message, context_a_forcekill_requested_message_end
    mov r0, #9
    ldr r1, =force_kill_command
    mov r2, #4
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    /* Self ForceKill must never return to this userspace instruction. */
    DEBUG_WRITE self_forcekill_returned_message, self_forcekill_returned_message_end

    /* Keep the final lifecycle literals close to the code using them. */
    b .Lhalt
    .ltorg
.Lhalt:
    b .Lhalt

.Lwrite_failed:
    b .Lhalt
.Lfmap_failed:
    DEBUG_WRITE fmap_error_message, fmap_error_message_end
    b .Lhalt
.Lfmap_stack_failed:
    DEBUG_WRITE fmap_stack_error_message, fmap_stack_error_message_end
    b .Lhalt
.Lproc_missing:
    DEBUG_WRITE proc_missing_message, proc_missing_message_end
    b .Lhalt
.Lproc_open_failed:
    DEBUG_WRITE proc_open_error_message, proc_open_error_message_end
    b .Lhalt
.Lproc_config_failed:
    DEBUG_WRITE proc_config_error_message, proc_config_error_message_end
    b .Lhalt
.Lproc_start_failed:
    DEBUG_WRITE proc_start_error_message, proc_start_error_message_end
    b .Lhalt
.Lcrt0_stack_failed:
    DEBUG_WRITE crt0_stack_error_message, crt0_stack_error_message_end
    b .Lhalt
.Lcrt0_timeout:
    DEBUG_WRITE crt0_timeout_message, crt0_timeout_message_end
    b .Lhalt
.Lworker_failed:
    DEBUG_WRITE worker_failed_message, worker_failed_message_end
    b .Lhalt
.Lforcekill_failed:
    DEBUG_WRITE forcekill_failed_message, forcekill_failed_message_end
    b .Lhalt
.Lclose_failed:
    DEBUG_WRITE close_failed_message, close_failed_message_end
    b .Lhalt
.Lrestart_unexpected:
    DEBUG_WRITE restart_unexpected_message, restart_unexpected_message_end
    b .Lhalt
.Ldead_stop_unexpected:
    DEBUG_WRITE dead_stop_unexpected_message, dead_stop_unexpected_message_end
    b .Lhalt
.Lclosed_handle_unexpected:
    DEBUG_WRITE closed_handle_unexpected_message, closed_handle_unexpected_message_end
    b .Lhalt
.Lcreate_failpoint_unexpected:
    DEBUG_WRITE create_failpoint_unexpected_message, create_failpoint_unexpected_message_end
    b .Lhalt
.Lcreate_handle_rollback_unexpected:
    DEBUG_WRITE create_handle_rollback_unexpected_message, create_handle_rollback_unexpected_message_end
    b .Lhalt
.Lcreate_openat_handle_rollback_unexpected:
    DEBUG_WRITE create_openat_handle_rollback_unexpected_message, create_openat_handle_rollback_unexpected_message_end
    b .Lhalt
.Lconfig_failpoint_unexpected:
    DEBUG_WRITE config_failpoint_unexpected_message, config_failpoint_unexpected_message_end
    b .Lhalt
.Lconfig_invalid_unexpected:
    DEBUG_WRITE config_invalid_unexpected_message, config_invalid_unexpected_message_end
    b .Lhalt

    /* Error-reporting paths above all branch away before this final pool. */
    .ltorg
.align 3
bootstrap_stack_map:
    .word 0
    .word 0x00010000
    .word 0x00060002             /* PROT_READ | PROT_WRITE | MAP_PRIVATE */
    .word 0
worker_stack_map:
    .word 0
    .word 0x00010000
    .word 0x00060002
    .word 0

.align 2
empty_path:
    .byte 0
cur_context_path:
    .ascii "cur-context"
new_context_path:
    .ascii "new-context"
addrspace_path:
    .ascii "addrspace"
current_addrspace_path:
    .ascii "current-addrspace"
start_path:
    .ascii "start"
status_path:
    .ascii "status"
test_fail_context_after_init_path:
    .ascii "test-fail-context-after-init"
test_fail_context_after_init_path_end:
test_fail_context_after_addrspace_path:
    .ascii "test-fail-context-after-address-space"
test_fail_context_after_addrspace_path_end:
test_fail_context_after_registry_path:
    .ascii "test-fail-context-after-registry"
test_fail_context_after_registry_path_end:
test_fail_context_handle_publish_path:
    .ascii "test-fail-context-handle-publish"
test_fail_context_handle_publish_path_end:
test_fail_addrspace_config_path:
    .ascii "test-fail-address-space-config"
test_fail_addrspace_config_path_end:

.align 2
force_kill_command:
    .word 0xffffffff             /* ContextVerb::ForceKill */
stop_command:
    .word 1                      /* ContextVerb::Stop */
start_payload:
    .word 1
worker_addrspace_config:
    .word 4                      /* A's addrspace descriptor */
    .word 0                      /* B's stack pointer, filled at runtime */
    .word 0                      /* B's instruction pointer, filled at runtime */
invalid_addrspace_config:
    .word 2                      /* A's cur-context handle, deliberately wrong */
    .word 0
    .word 0
worker_stack_top:
    .word 0
worker_counter:
    .word 0
worker_cycle_count:
    .word 0

/* Minimal test bridge for relibc_start_v1(sp, main), not the full redox-rt. */
.align 2
.global relibc_start_v1
.type relibc_start_v1, %function
relibc_start_v1:
    push {r4-r6, lr}            /* 16 bytes keeps AAPCS32 SP 8-byte aligned */
    mov r4, r0                  /* original initial-stack pointer */
    mov r5, r1                  /* C main function pointer */

    tst r4, #7
    bne .Lcrt0_bridge_failed
    ldr r0, [r4]
    cmp r0, #1
    bne .Lcrt0_bridge_failed
    ldr r1, [r4, #4]
    ldr r2, =crt0_argv0
    cmp r1, r2
    bne .Lcrt0_bridge_failed
    ldr r0, [r4, #8]
    cmp r0, #0
    bne .Lcrt0_bridge_failed
    ldr r0, [r4, #12]
    cmp r0, #0
    bne .Lcrt0_bridge_failed
    ldr r0, [r4, #16]
    cmp r0, #0                  /* AT_NULL */
    bne .Lcrt0_bridge_failed
    ldr r0, [r4, #20]
    cmp r0, #0
    bne .Lcrt0_bridge_failed

    ldr r0, [r4]                /* argc */
    add r1, r4, #4              /* argv */
    add r2, r4, #12             /* envp */
    blx r5
    ldr r1, =crt0_main_return
    str r0, [r1]
    ldr r1, =crt0_complete
    ldr r2, =0xC370C0DE
    str r2, [r1]
    b .Lcrt0_bridge_heartbeat

.Lcrt0_bridge_failed:
    ldr r1, =crt0_complete
    ldr r2, =0xBAD0C0DE
    str r2, [r1]

.Lcrt0_bridge_heartbeat:
    ldr r0, =crt0_heartbeat
    ldr r1, [r0]
    add r1, r1, #1
    str r1, [r0]
    ldr r7, =158                /* SYS_YIELD */
    svc #0
    b .Lcrt0_bridge_heartbeat
.size relibc_start_v1, . - relibc_start_v1

.global main
.type main, %function
main:
    push {r4, lr}               /* preserve callee-saved r4; keep SP 8-byte aligned */
    cmp r0, #1
    bne .Lcrt0_main_failed
    ldr r3, [r1]
    ldr r4, =crt0_argv0
    cmp r3, r4
    bne .Lcrt0_main_failed
    ldr r3, [r1, #4]
    cmp r3, #0
    bne .Lcrt0_main_failed
    ldr r3, [r2]
    cmp r3, #0
    bne .Lcrt0_main_failed
    mov r0, #0x37
    pop {r4, pc}
.Lcrt0_main_failed:
    mvn r0, #0
    pop {r4, pc}
.size main, . - main

.align 2
crt0_initial_sp:
    .word 0
crt0_main_return:
    .word 0
crt0_complete:
    .word 0
crt0_heartbeat:
    .word 0
crt0_argv0:
    .asciz "crt0-smoke"

/* B runs in A's shared address space, with its own stack, yielding per update. */
.align 2
worker_entry:
    ldr r4, =worker_counter
.Lworker_loop:
    ldr r5, [r4]
    add r5, r5, #1
    str r5, [r4]
    ldr r7, =158                /* SYS_YIELD */
    svc #0
    b .Lworker_loop

entry_message:
    .ascii "ARMV7: USERSPACE ENTRY SVC WRITE PASSED\r\n"
entry_message_end:
fmap_message:
    .ascii "ARMV7: USERSPACE SVC FMAP STACK PASSED\r\n"
fmap_message_end:
fmap_stack_message:
    .ascii "ARMV7: USERSPACE FMAP STACK ACCESS PASSED\r\n"
fmap_stack_message_end:
crt0_stack_message:
    .ascii "ARMV7: RELIBC AARCH32 CRT0 C-ABI STACK PASSED\\r\\n"
crt0_stack_message_end:
crt0_child_reaped_message:
    .ascii "ARMV7: RELIBC CRT0 CHILD REAPED\\r\\n"
crt0_child_reaped_message_end:
crt0_stack_error_message:
    .ascii "ARMV7: RELIBC AARCH32 CRT0 INITIAL STACK FAILED\\r\\n"
crt0_stack_error_message_end:
crt0_timeout_message:
    .ascii "ARMV7: RELIBC CRT0 CHILD START TIMEOUT\\r\\n"
crt0_timeout_message_end:
fmap_stack_error_message:
    .ascii "ARMV7: USERSPACE FMAP STACK ACCESS FAILED\r\n"
fmap_stack_error_message_end:
fmap_error_message:
    .ascii "ARMV7: USERSPACE SVC FMAP FAILED\r\n"
fmap_error_message_end:
proc_missing_message:
    .ascii "ARMV7: USERSPACE PROC SCHEME MISSING\r\n"
proc_missing_message_end:
proc_open_error_message:
    .ascii "ARMV7: USERSPACE PROC OPEN FAILED\r\n"
proc_open_error_message_end:
proc_config_error_message:
    .ascii "ARMV7: USERSPACE PROC CONTEXT CONFIG FAILED\r\n"
proc_config_error_message_end:
proc_start_error_message:
    .ascii "ARMV7: USERSPACE PROC CONTEXT START FAILED\r\n"
proc_start_error_message_end:
worker_failed_message:
    .ascii "ARMV7: USERSPACE PROC WORKER DID NOT ADVANCE\r\n"
worker_failed_message_end:
forcekill_failed_message:
    .ascii "ARMV7: USERSPACE PROC FORCEKILL FAILED\r\n"
forcekill_failed_message_end:
close_failed_message:
    .ascii "ARMV7: USERSPACE PROC HANDLE CLOSE FAILED\r\n"
close_failed_message_end:
proc_open_message:
    .ascii "ARMV7: USERSPACE PROC OPEN PASSED\r\n"
proc_open_message_end:
context_create_after_init_message:
    .ascii "ARMV7: USERSPACE CONTEXT CREATE AFTER INIT FAILPOINT PASSED\r\n"
context_create_after_init_message_end:
context_create_after_addrspace_message:
    .ascii "ARMV7: USERSPACE CONTEXT CREATE AFTER ADDRSPACE FAILPOINT PASSED\r\n"
context_create_after_addrspace_message_end:
context_create_after_registry_message:
    .ascii "ARMV7: USERSPACE CONTEXT CREATE AFTER REGISTRY FAILPOINT PASSED\r\n"
context_create_after_registry_message_end:
context_handle_publish_message:
    .ascii "ARMV7: USERSPACE CONTEXT HANDLE PUBLISH FAILPOINT PASSED\r\n"
context_handle_publish_message_end:
create_handle_rollback_message:
    .ascii "ARMV7: USERSPACE PROC CREATE HANDLE ROLLBACK PASSED\r\n"
create_handle_rollback_message_end:
create_openat_handle_rollback_message:
    .ascii "ARMV7: USERSPACE PROC CREATE OPENAT ROLLBACK PASSED\r\n"
create_openat_handle_rollback_message_end:
config_failpoint_message:
    .ascii "ARMV7: USERSPACE PROC ADDRSPACE CLONE FAILURE PASSED\r\n"
config_failpoint_message_end:
config_invalid_message:
    .ascii "ARMV7: USERSPACE PROC ADDRSPACE INVALID SOURCE PASSED\r\n"
config_invalid_message_end:
config_cleanup_message:
    .ascii "ARMV7: USERSPACE PROC CONFIG FAILURE CLEANUP PASSED\r\n"
config_cleanup_message_end:
create_failpoint_unexpected_message:
    .ascii "ARMV7: USERSPACE PROC CREATE FAILPOINT RETURNED WRONG RESULT\r\n"
create_failpoint_unexpected_message_end:
create_handle_rollback_unexpected_message:
    .ascii "ARMV7: USERSPACE PROC CREATE HANDLE ROLLBACK FAILED\r\n"
create_handle_rollback_unexpected_message_end:
create_openat_handle_rollback_unexpected_message:
    .ascii "ARMV7: USERSPACE PROC CREATE OPENAT ROLLBACK FAILED\r\n"
create_openat_handle_rollback_unexpected_message_end:
config_failpoint_unexpected_message:
    .ascii "ARMV7: USERSPACE PROC ADDRSPACE CLONE FAILPOINT RETURNED WRONG RESULT\r\n"
config_failpoint_unexpected_message_end:
config_invalid_unexpected_message:
    .ascii "ARMV7: USERSPACE PROC ADDRSPACE INVALID SOURCE RETURNED WRONG RESULT\r\n"
config_invalid_unexpected_message_end:
worker_started_message:
    .ascii "ARMV7: USERSPACE PROC CONTEXT B STARTED\r\n"
worker_started_message_end:
worker_progress_message:
    .ascii "ARMV7: USERSPACE PROC CONTEXT B COUNTER ADVANCED\r\n"
worker_progress_message_end:
forcekill_requested_message:
    .ascii "ARMV7: USERSPACE PROC CONTEXT B FORCEKILL REQUESTED\r\n"
forcekill_requested_message_end:
counter_frozen_message:
    .ascii "ARMV7: USERSPACE PROC CONTEXT B COUNTER FROZEN\r\n"
counter_frozen_message_end:
restart_rejected_message:
    .ascii "ARMV7: DEAD CONTEXT RESTART REJECTED\r\n"
restart_rejected_message_end:
dead_stop_rejected_message:
    .ascii "ARMV7: UNPRIVILEGED PROC STOP DENIED\r\n"
dead_stop_rejected_message_end:
closed_handle_rejected_message:
    .ascii "ARMV7: CLOSED PROC HANDLE REJECTED\r\n"
closed_handle_rejected_message_end:
restart_unexpected_message:
    .ascii "ARMV7: DEAD CONTEXT RESTART UNEXPECTEDLY SUCCEEDED\r\n"
restart_unexpected_message_end:
dead_stop_unexpected_message:
    .ascii "ARMV7: UNPRIVILEGED PROC STOP RETURNED WRONG RESULT\r\n"
dead_stop_unexpected_message_end:
closed_handle_unexpected_message:
    .ascii "ARMV7: CLOSED PROC HANDLE UNEXPECTEDLY WORKED\r\n"
closed_handle_unexpected_message_end:
worker_ctx_closed_message:
    .ascii "ARMV7: USERSPACE PROC CONTEXT B HANDLES CLOSED\r\n"
worker_ctx_closed_message_end:
context_a_handles_closed_message:
    .ascii "ARMV7: USERSPACE PROC CONTEXT A HANDLES CLOSED\r\n"
context_a_handles_closed_message_end:
context_a_forcekill_requested_message:
    .ascii "ARMV7: USERSPACE PROC CONTEXT A FORCEKILL REQUESTED\r\n"
context_a_forcekill_requested_message_end:
self_forcekill_returned_message:
    .ascii "ARMV7: USERSPACE PROC CONTEXT A FORCEKILL RETURNED\r\n"
self_forcekill_returned_message_end:

.ltorg
