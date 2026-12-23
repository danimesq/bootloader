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

/* Trace one ProcScheme dup_into with source, path, destination, raw result and errno. */
.macro TRACE_PROC_OPEN source, path, path_end, destination
    push {r4-r8,lr}
    mov r4, \source
    mov r5, \destination
    ldr r6, =\path
    mov r0, r4
    mov r1, r6
    ldr r2, =\path_end
    sub r2, r2, r6
    mov r3, r5
    ldr r7, =0x201003dc
    svc #0
    mov r8, r0
    DEBUG_WRITE proc_open_trace_prefix, proc_open_trace_prefix_end
    DEBUG_WRITE \path, \path_end
    DEBUG_WRITE proc_open_trace_source, proc_open_trace_source_end
    DEBUG_WRITE proc_open_trace_hex_prefix, proc_open_trace_hex_prefix_end
    mov r0, r4
    bl .Ltrace_hex32
    DEBUG_WRITE proc_open_trace_destination, proc_open_trace_destination_end
    DEBUG_WRITE proc_open_trace_hex_prefix, proc_open_trace_hex_prefix_end
    mov r0, r5
    bl .Ltrace_hex32
    DEBUG_WRITE proc_open_trace_result, proc_open_trace_result_end
    DEBUG_WRITE proc_open_trace_hex_prefix, proc_open_trace_hex_prefix_end
    mov r0, r8
    bl .Ltrace_hex32
    cmp r8, #0
    bge .Lproc_open_trace_no_errno\@
    DEBUG_WRITE proc_open_trace_errno, proc_open_trace_errno_end
    DEBUG_WRITE proc_open_trace_hex_prefix, proc_open_trace_hex_prefix_end
    rsb r0, r8, #0
    bl .Ltrace_hex32
.Lproc_open_trace_no_errno\@:
    DEBUG_WRITE proc_open_trace_newline, proc_open_trace_newline_end
    mov r0, r8
    pop {r4-r8,lr}
    b .Lproc_open_trace_pool_after\@
    .ltorg
.Lproc_open_trace_pool_after\@:
.endm

/* Arm and consume one ProcScheme context-creation failpoint. */
.macro EXPECT_CONTEXT_CREATE_FAILURE path, path_end, marker, marker_end
    TRACE_PROC_OPEN r10, \path, \path_end, #10
    cmp r0, #0
    blt .Lproc_open_failed
    mov r0, #10
    ldr r7, =0x20000006         /* SYS_CLOSE */
    svc #0
    cmp r0, #0
    blt .Lclose_failed

    TRACE_PROC_OPEN r10, new_context_path, new_context_path_end, #11
    cmn r0, #12                 /* -ENOMEM: injected creation failure */
    bne .Lcreate_failpoint_unexpected
    DEBUG_WRITE \marker, \marker_end
.endm

.macro ARM_ADDRSPACE_CONFIG_FAILURE
    TRACE_PROC_OPEN r10, test_fail_addrspace_config_path, test_fail_addrspace_config_path_end, #10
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
    ldr r1, =proc_root_fd
    str r10, [r1]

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
    TRACE_PROC_OPEN r10, cur_context_path, cur_context_path_end, #2
    cmp r0, #0
    blt .Lproc_open_failed

    /* Obtain A's address-space handle as fd 4. */
    TRACE_PROC_OPEN #2, addrspace_path, addrspace_path_end, #4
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

    TRACE_PROC_OPEN r10, new_context_path, new_context_path_end, #3
    cmp r0, #0
    blt .Lproc_open_failed

    TRACE_PROC_OPEN #3, current_addrspace_path, current_addrspace_path_end, #5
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
     * Start a second context through the production Relibc CRT0 and runtime.
     * The child's filetable is explicitly joined to A's table before its
     * thread and filetable capabilities are opened.
     */
    TRACE_PROC_OPEN r10, new_context_path, new_context_path_end, #3
    cmp r0, #0
    blt .Lproc_open_failed

    /* Open A's thread-0 and a filetable handle tied to A's real table. */
    TRACE_PROC_OPEN #2, thread_zero_path, thread_zero_path_end, #8
    cmp r0, #0
    blt .Lproc_open_failed

    TRACE_PROC_OPEN #8, filetable_binary_path, filetable_binary_path_end, #10
    cmp r0, #0
    blt .Lproc_open_failed

    /*
     * Point B at A's existing FileTable handle, not a copied filetable.
     * current-filetable changes B's Context.files to the same Arc as A.
     */
    TRACE_PROC_OPEN #3, current_filetable_path, current_filetable_path_end, #13
    cmp r0, #0
    blt .Lproc_open_failed

    ldr r1, =shared_filetable_fd
    mov r2, #10
    str r2, [r1]
    mov r0, #13
    ldr r1, =shared_filetable_fd
    mov r2, #4
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    cmp r0, #0
    blt .Lproc_config_failed
    mov r0, #13
    ldr r7, =0x20000006         /* SYS_CLOSE */
    svc #0
    cmp r0, #0
    blt .Lproc_config_failed

    /* Open B's current addrspace, status and start handles. */
    TRACE_PROC_OPEN #3, current_addrspace_path, current_addrspace_path_end, #5
    cmp r0, #0
    blt .Lproc_open_failed

    TRACE_PROC_OPEN #3, status_path, status_path_end, #7
    cmp r0, #0
    blt .Lproc_open_failed

    TRACE_PROC_OPEN #3, start_path, start_path_end, #6
    cmp r0, #0
    blt .Lproc_open_failed

    /*
     * Put the child thread and its filetable-binary sync descriptor straight
     * into the upper table. relibc_start_v1 can then adopt both capabilities
     * before FILETABLE has been initialized.
     */
    ldr r3, =upper_thread_fd
    ldr r3, [r3]
    TRACE_PROC_OPEN #3, thread_zero_path, thread_zero_path_end, r3
    cmp r0, #0
    blt .Lproc_open_failed

    ldr r0, =upper_thread_fd
    ldr r0, [r0]
    ldr r3, =upper_filetable_fd
    ldr r3, [r3]
    TRACE_PROC_OPEN r0, filetable_binary_path, filetable_binary_path_end, r3
    cmp r0, #0
    blt .Lproc_open_failed

    /*
     * Build argc/argv/envp followed by the real ELF auxv. Both capability
     * descriptors are upper-table handles belonging to B's shared filetable.
     */
    ldr r0, =worker_stack_top
    ldr r0, [r0]
    sub r0, r0, #128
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

    mov r1, #3                  /* AT_PHDR */
    ldr r2, =__phdr_start
    str r1, [r0, #16]
    str r2, [r0, #20]
    mov r1, #4                  /* AT_PHENT */
    ldr r2, =__ehdr_start
    ldrh r2, [r2, #42]          /* Elf32_Ehdr.e_phentsize */
    str r1, [r0, #24]
    str r2, [r0, #28]
    mov r1, #5                  /* AT_PHNUM */
    ldr r2, =__ehdr_start
    ldrh r2, [r2, #44]          /* Elf32_Ehdr.e_phnum */
    str r1, [r0, #32]
    str r2, [r0, #36]
    mov r1, #6                  /* AT_PAGESZ */
    ldr r2, =4096
    str r1, [r0, #40]
    str r2, [r0, #44]
    mov r1, #9                  /* AT_ENTRY */
    ldr r2, =_start
    str r1, [r0, #48]
    str r2, [r0, #52]
    mov r1, #34                 /* AT_REDOX_INHERITED_SIGIGNMASK */
    mov r2, #0
    str r1, [r0, #56]
    str r2, [r0, #60]
    mov r1, #36                 /* AT_REDOX_INHERITED_SIGPROCMASK */
    str r1, [r0, #64]
    str r2, [r0, #68]
    mov r1, #40                 /* AT_REDOX_UMASK */
    mov r2, #18
    str r1, [r0, #72]
    str r2, [r0, #76]
    mov r1, #42                 /* AT_REDOX_THR_FD */
    ldr r2, =upper_thread_fd
    ldr r2, [r2]
    str r1, [r0, #80]
    str r2, [r0, #84]
    mov r1, #45                 /* AT_REDOX_FILETABLE_FD */
    ldr r2, =upper_filetable_fd
    ldr r2, [r2]
    str r1, [r0, #88]
    str r2, [r0, #92]
    mov r1, #0                  /* AT_NULL */
    str r1, [r0, #96]
    str r1, [r0, #100]

    /* Configure B's address space, SP and the real archive-provided _start. */
    ldr r1, =worker_addrspace_config
    mov r2, #4                  /* A's shared address-space descriptor */
    str r2, [r1]
    ldr r2, =crt0_initial_sp
    ldr r2, [r2]
    str r2, [r1, #4]
    ldr r2, =_start
    str r2, [r1, #8]

    mov r0, #5
    ldr r1, =worker_addrspace_config
    mov r2, #12
    ldr r7, =0x21000004         /* SYS_WRITE: prepare the register switch */
    svc #0
    cmp r0, #0
    blt .Lproc_config_failed
    mov r0, #5
    ldr r7, =0x20000006         /* SYS_CLOSE commits the staged state */
    svc #0
    cmp r0, #0
    blt .Lproc_config_failed

    mov r0, #6
    ldr r1, =start_payload
    mov r2, #4
    ldr r7, =0x21000004         /* SYS_WRITE: start B at production _start */
    svc #0
    cmp r0, #0
    blt .Lproc_start_failed
    mov r0, #6
    ldr r7, =0x20000006
    svc #0
    cmp r0, #0
    blt .Lproc_start_failed

    /* Wait for the real relibc_start_v1 -> ld_so::init -> __tls_get_addr path. */
    mov r8, #0
.Lrelibc_tls_wait:
    ldr r0, =armv7_relibc_tls_result
    ldr r1, [r0]
    ldr r2, =0xC0DEF00D
    cmp r1, r2
    beq .Lrelibc_tls_passed
    ldr r2, =0xFFFF0000
    and r2, r1, r2
    ldr r3, =0xBAD00000
    cmp r2, r3
    beq .Lrelibc_tls_failed
    add r8, r8, #1
    ldr r2, =1000000
    cmp r8, r2
    bhs .Lrelibc_tls_timeout
    ldr r7, =158                /* SYS_YIELD */
    svc #0
    b .Lrelibc_tls_wait

.Lrelibc_tls_passed:
    DEBUG_WRITE relibc_tls_success_message, relibc_tls_success_message_end
    b .Lrelibc_tls_forcekill

.Lrelibc_tls_failed:
    DEBUG_WRITE relibc_tls_failure_message, relibc_tls_failure_message_end
    b .Lrelibc_tls_forcekill

.Lrelibc_tls_timeout:
    DEBUG_WRITE relibc_tls_timeout_message, relibc_tls_timeout_message_end
    b .Lrelibc_tls_forcekill

.Lrelibc_tls_forcekill:
    /* The C payload updates a heartbeat while alive; ForceKill must freeze it. */
    mov r0, #7
    ldr r1, =force_kill_command
    mov r2, #4
    ldr r7, =0x21000004         /* SYS_WRITE: ContextVerb::ForceKill */
    svc #0
    cmp r0, #0
    blt .Lforcekill_failed

    ldr r0, =armv7_relibc_tls_heartbeat
    ldr r9, [r0]
    mov r8, #0
.Lrelibc_tls_freeze:
    ldr r7, =158                /* SYS_YIELD */
    svc #0
    ldr r0, =armv7_relibc_tls_heartbeat
    ldr r1, [r0]
    cmp r1, r9
    beq .Lrelibc_tls_stable
    mov r9, r1
    mov r8, #0
    b .Lrelibc_tls_freeze
.Lrelibc_tls_stable:
    add r8, r8, #1
    cmp r8, #64
    blo .Lrelibc_tls_freeze

    /* Reap the child and release its shared-table handles. */
    mov r0, #7
    ldr r7, =0x20000006         /* close B status handle */
    svc #0
    cmp r0, #0
    blt .Lclose_failed

    ldr r0, =upper_filetable_fd
    ldr r0, [r0]
    ldr r7, =0x20000006         /* close B's upper filetable-binary handle */
    svc #0
    cmp r0, #0
    blt .Lclose_failed

    ldr r0, =upper_thread_fd
    ldr r0, [r0]
    ldr r7, =0x20000006         /* close B's upper thread-0 handle */
    svc #0
    cmp r0, #0
    blt .Lclose_failed

    mov r0, #10
    ldr r7, =0x20000006         /* close A's filetable-binary handle */
    svc #0
    cmp r0, #0
    blt .Lclose_failed

    mov r0, #8
    ldr r7, =0x20000006         /* close A's thread-0 handle */
    svc #0
    cmp r0, #0
    blt .Lclose_failed

    mov r0, #3
    ldr r7, =0x20000006         /* drop B's final Proc context handle */
    svc #0
    cmp r0, #0
    blt .Lclose_failed
    DEBUG_WRITE crt0_child_reaped_message, crt0_child_reaped_message_end

    /* Pool the address-space failure test literals before the worker loop. */
    b .Lcreate_worker
    .ltorg
.Lcreate_worker:
    /* Create the next B; fd 3 is reused only after the prior B is destroyed. */
    TRACE_PROC_OPEN r10, new_context_path, new_context_path_end, #3
    cmp r0, #0
    blt .Lproc_open_failed
    DEBUG_WRITE proc_open_message, proc_open_message_end

    /* Open B's deferred current-addrspace switch handle as fd 5. */
    TRACE_PROC_OPEN #3, current_addrspace_path, current_addrspace_path_end, #5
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
    TRACE_PROC_OPEN #3, start_path, start_path_end, #6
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
    TRACE_PROC_OPEN #3, status_path, status_path_end, #7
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
    TRACE_PROC_OPEN #3, start_path, start_path_end, #8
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
     * Exercise the production CurrentAddrSpaceExec ABI in the live context.
     * Keep a second OpenViaDup capability so the original cur-context handle
     * can be closed before the address-space switch.
     */
    mov r0, #2
    ldr r1, =open_via_dup_path
    mov r2, #12
    mov r3, #9
    ldr r7, =0x201003dc         /* SYS_DUP_INTO */
    svc #0
    cmp r0, #0
    blt .Lexec_open_via_dup_failed
    DEBUG_WRITE exec_open_via_dup_message, exec_open_via_dup_message_end

    /*
     * Keep the status capability outside the worker's shared-filetable slots.
     * The two-Context worker reuses fd 5 for current-addrspace.
     */
    mov r0, #9
    ldr r1, =status_path
    mov r2, #6
    mov r3, #19
    ldr r7, =0x201003dc
    svc #0
    cmp r0, #0
    blt .Lexec_status_open_failed
    DEBUG_WRITE exec_status_open_message, exec_status_open_message_end

    mov r0, #9
    ldr r1, =filetable_binary_path
    mov r2, #16
    mov r3, #7
    ldr r7, =0x201003dc
    svc #0
    cmp r0, #0
    blt .Lexec_filetable_open_failed
    DEBUG_WRITE exec_filetable_open_message, exec_filetable_open_message_end

    mov r0, #9
    ldr r1, =current_addrspace_exec_path
    mov r2, #22
    mov r3, #8
    ldr r7, =0x201003dc
    svc #0
    cmp r0, #0
    blt .Lexec_addrspace_open_failed
    DEBUG_WRITE exec_addrspace_open_message, exec_addrspace_open_message_end

    /* Obtain another handle to A's live address space for the exec request. */
    mov r0, #9
    ldr r1, =addrspace_path
    mov r2, #9
    mov r3, #6
    ldr r7, =0x201003dc
    svc #0
    cmp r0, #0
    blt .Lexec_addrspace_create_failed
    DEBUG_WRITE exec_addrspace_handle_message, exec_addrspace_handle_message_end

    /*
     * Derive a distinct, empty address space from the live address-space
     * capability. ProcScheme::kdup("empty") creates a new AddrSpaceWrapper
     * owned by this exact context.
     */
    mov r0, #6
    ldr r1, =addrspace_empty_path
    mov r2, #5
    mov r3, #11
    ldr r7, =0x201003dc         /* SYS_DUP_INTO */
    svc #0
    cmp r0, #0
    blt .Lexec_empty_addrspace_failed
    DEBUG_WRITE exec_empty_addrspace_message, exec_empty_addrspace_message_end

    /*
     * Negative capability checks use the same real exec selection handle.
     * Rejected requests must leave it usable for the final successful exec.
     */
    ldr r0, =exec_auxv_proc_fd_value
    mvn r1, #0
    str r1, [r0]
    mov r0, #8
    ldr r1, =exec_stack_request
    ldr r2, =EXEC_STACK_REQUEST_SIZE
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    cmn r0, #9                  /* -EBADF */
    bne .Lexec_bad_capability_result
    DEBUG_WRITE exec_reject_proc_fd_message, exec_reject_proc_fd_message_end
    ldr r0, =exec_auxv_proc_fd_value
    str r10, [r0]

    ldr r0, =exec_auxv_filetable_fd_value
    mvn r1, #0
    str r1, [r0]
    mov r0, #8
    ldr r1, =exec_stack_request
    ldr r2, =EXEC_STACK_REQUEST_SIZE
    ldr r7, =0x21000004
    svc #0
    cmn r0, #9                  /* -EBADF */
    bne .Lexec_bad_capability_result
    DEBUG_WRITE exec_reject_filetable_fd_message, exec_reject_filetable_fd_message_end
    ldr r0, =exec_auxv_filetable_fd_value
    mov r1, #7
    str r1, [r0]

    /* A live thread capability owned by another context must also be rejected. */
    TRACE_PROC_OPEN r10, new_context_path, new_context_path_end, #10
    cmp r0, #0
    blt .Lproc_open_failed
    ldr r0, =exec_auxv_thread_fd_value
    mov r1, #10
    str r1, [r0]
    mov r0, #8
    ldr r1, =exec_stack_request
    ldr r2, =EXEC_STACK_REQUEST_SIZE
    ldr r7, =0x21000004
    svc #0
    cmn r0, #9                  /* -EBADF */
    bne .Lexec_bad_capability_result
    mov r0, #10
    ldr r7, =0x20000006         /* SYS_CLOSE: drop the unstarted foreign context */
    svc #0
    cmp r0, #0
    blt .Lclose_failed
    DEBUG_WRITE exec_reject_foreign_thread_message, exec_reject_foreign_thread_message_end
    ldr r0, =exec_auxv_thread_fd_value
    mov r1, #9
    str r1, [r0]

    /* Close the original handles; fd 9 remains the live thread capability. */
    mov r0, #2
    ldr r7, =0x20000006         /* SYS_CLOSE */
    svc #0
    cmp r0, #0
    blt .Lclose_failed
    mov r0, #4
    ldr r7, =0x20000006
    svc #0
    cmp r0, #0
    blt .Lclose_failed
    DEBUG_WRITE context_a_handles_closed_message, context_a_handles_closed_message_end

    /*
     * Prepare one private RW scratch page in the OLD active address space.
     * The fixture bytes are copied there while this context can still access
     * its original mappings.
     */
    mov r0, #6
    ldr r1, =exec_source_scratch_mmap
    mov r2, #24
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    ldr r1, =0x71000000
    cmp r0, r1
    bne .Lexec_mmap_failed

    ldr r1, =exec_fixture_start
    ldr r2, =EXEC_FIXTURE_SIZE
    cmp r2, #0x1000
    bhi .Lexec_code_too_big
    ldr r3, =0x71000000
.Lexec_copy_fixture:
    cmp r2, #0
    beq .Lexec_fixture_copied
    ldrb r5, [r1], #1
    strb r5, [r3], #1
    subs r2, r2, #1
    bne .Lexec_copy_fixture
.Lexec_fixture_copied:

    /*
     * Transfer the owned private page into the independent empty address
     * space. The kernel rejects the operation with EBUSY if source and
     * destination are the same AddrSpaceWrapper.
     */
    mov r0, #11
    ldr r1, =exec_target_addrspace_transfer
    mov r2, #24
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    ldr r1, =0x70000000
    cmp r0, r1
    bne .Lexec_transfer_failed
    DEBUG_WRITE exec_image_transferred_message, exec_image_transferred_message_end

    /* The transferred grant is private/owned, so RW -> RX is permitted. */
    mov r0, #11
    ldr r1, =exec_new_addrspace_mprotect
    mov r2, #16
    ldr r7, =0x21000004
    svc #0
    cmp r0, #16
    bne .Lexec_protect_failed

    /*
     * Keep the source address-space handle fd 6 alive for the second Context.
     * Its preallocated replacement page must be included in the frame baseline
     * before the exec writer begins mapping its stack.
     */
    mov r0, #6
    ldr r1, =exec_race_source_mmap
    mov r2, #24
    ldr r7, =0x21000004
    svc #0
    ldr r1, =0x71001000
    cmp r0, r1
    bne .Lexec_race_failed
    ldr r1, =0x71001000
    ldr r2, =0x5a5aa5a5
    str r2, [r1]

    /* proc_fd comes from the real kernel Proc authority descriptor. */
    ldr r0, =exec_auxv_proc_fd_value
    str r10, [r0]

    /*
     * Simulate a second writer observing the in-progress state. It must be
     * rejected with EBUSY, after which the test restores the idle state.
     */
    TRACE_PROC_OPEN r10, test_mark_exec_handle_in_progress_path, test_mark_exec_handle_in_progress_path_end, #12
    cmp r0, #0
    blt .Lproc_open_failed
    mov r0, #12
    ldr r7, =0x20000006         /* SYS_CLOSE */
    svc #0
    cmp r0, #0
    blt .Lclose_failed

    mov r0, #8
    ldr r1, =exec_stack_request
    ldr r2, =EXEC_STACK_REQUEST_SIZE
    ldr r7, =0x21000004
    svc #0
    cmn r0, #16                 /* -EBUSY */
    bne .Lexec_handle_busy_failed
    DEBUG_WRITE exec_handle_busy_message, exec_handle_busy_message_end

    TRACE_PROC_OPEN r10, test_release_exec_handle_in_progress_path, test_release_exec_handle_in_progress_path_end, #12
    cmp r0, #0
    blt .Lproc_open_failed
    mov r0, #12
    ldr r7, =0x20000006
    svc #0
    cmp r0, #0
    blt .Lclose_failed
    DEBUG_WRITE exec_handle_restored_message, exec_handle_restored_message_end

    /*
     * Fail the real exec-stack data-frame allocator after one successful
     * allocation. The first stack page must be unmapped and its frame returned.
     */
    TRACE_PROC_OPEN r10, test_fail_exec_stack_frame_after_one_path, test_fail_exec_stack_frame_after_one_path_end, #12
    cmp r0, #0
    blt .Lproc_open_failed
    mov r0, #12
    ldr r7, =0x20000006         /* SYS_CLOSE */
    svc #0
    cmp r0, #0
    blt .Lclose_failed

    mov r0, #8
    ldr r1, =exec_stack_request
    ldr r2, =EXEC_STACK_REQUEST_SIZE
    ldr r7, =0x21000004
    svc #0
    cmn r0, #12                 /* -ENOMEM after one real data-frame allocation */
    bne .Lexec_stack_rollback_failed
    DEBUG_WRITE exec_stack_frame_failure_message, exec_stack_frame_failure_message_end

    mov r0, #11
    ldr r1, =exec_stack_prefix_probe_mmap
    mov r2, #24
    ldr r7, =0x21000004
    svc #0
    ldr r1, =0x7ffe0000
    cmp r0, r1
    bne .Lexec_stack_rollback_failed
    mov r0, #11
    ldr r1, =exec_stack_prefix_probe_munmap
    mov r2, #12
    ldr r7, =0x21000004
    svc #0
    cmp r0, #12
    bne .Lexec_stack_rollback_failed
    DEBUG_WRITE exec_stack_frame_rollback_message, exec_stack_frame_rollback_message_end

    /*
     * Two-Context exec publication/rollback race. B shares A's filetable and
     * source address space, waits until A has mapped the new stack, then
     * unmaps that range and transfers a preallocated distinct grant into it.
     */
    ldr r0, =exec_race_worker_done
    mov r1, #0
    str r1, [r0]
    ldr r0, =exec_race_worker_heartbeat
    str r1, [r0]

    TRACE_PROC_OPEN r10, test_arm_exec_publish_pause_path, test_arm_exec_publish_pause_path_end, #12
    cmp r0, #0
    blt .Lproc_open_failed
    mov r0, #12
    ldr r7, =0x20000006
    svc #0
    cmp r0, #0
    blt .Lclose_failed

    DEBUG_WRITE exec_publish_failpoint_open_begin_message, exec_publish_failpoint_open_begin_message_end
    TRACE_PROC_OPEN r10, test_fail_exec_publish_path, test_fail_exec_publish_path_end, #12
    cmp r0, #0
    blt .Lproc_open_failed
    DEBUG_WRITE exec_publish_failpoint_open_done_message, exec_publish_failpoint_open_done_message_end
    mov r0, #12
    ldr r7, =0x20000006
    svc #0
    cmp r0, #0
    blt .Lclose_failed

    TRACE_PROC_OPEN r10, new_context_path, new_context_path_end, #3
    cmp r0, #0
    blt .Lproc_open_failed

    /* Match the existing CRT0 worker setup: share filetable before addrspace. */
    TRACE_PROC_OPEN #3, current_filetable_path, current_filetable_path_end, #15
    cmp r0, #0
    blt .Lproc_open_failed
    ldr r1, =shared_filetable_fd
    mov r2, #7                  /* A's filetable-binary descriptor */
    str r2, [r1]
    mov r0, #15
    ldr r1, =shared_filetable_fd
    mov r2, #4
    ldr r7, =0x21000004
    svc #0
    cmp r0, #0
    blt .Lproc_config_failed
    mov r0, #15
    ldr r7, =0x20000006
    svc #0
    cmp r0, #0
    blt .Lclose_failed

    TRACE_PROC_OPEN #3, current_addrspace_path, current_addrspace_path_end, #5
    cmp r0, #0
    blt .Lproc_open_failed
    ldr r1, =worker_addrspace_config
    mov r2, #6                  /* A's retained source AddrSpace handle */
    str r2, [r1]
    ldr r2, =worker_stack_top
    ldr r2, [r2]
    str r2, [r1, #4]
    ldr r2, =exec_race_worker_entry
    str r2, [r1, #8]
    mov r0, #5
    ldr r1, =worker_addrspace_config
    mov r2, #12
    ldr r7, =0x21000004
    svc #0
    cmp r0, #0
    blt .Lproc_config_failed
    mov r0, #5
    ldr r7, =0x20000006
    svc #0
    cmp r0, #0
    blt .Lclose_failed

    TRACE_PROC_OPEN #3, status_path, status_path_end, #17
    cmp r0, #0
    blt .Lproc_open_failed
    TRACE_PROC_OPEN #3, start_path, start_path_end, #16
    cmp r0, #0
    blt .Lproc_open_failed
    mov r0, #16
    ldr r1, =start_payload
    mov r2, #4
    ldr r7, =0x21000004
    svc #0
    cmp r0, #0
    blt .Lproc_start_failed
    mov r0, #16
    ldr r7, =0x20000006
    svc #0
    cmp r0, #0
    blt .Lclose_failed

    /* A's exec writer reaches the rendezvous after mapping the complete stack. */
    mov r0, #8
    ldr r1, =exec_stack_request
    ldr r2, =EXEC_STACK_REQUEST_SIZE
    ldr r7, =0x21000004
    svc #0
    cmn r0, #12                 /* injected publication failure => -ENOMEM */
    bne .Lexec_race_failed
    DEBUG_WRITE exec_stack_publish_failure_message, exec_stack_publish_failure_message_end

.Lexec_race_wait_worker:
    ldr r0, =exec_race_worker_done
    ldr r1, [r0]
    cmp r1, #1
    beq .Lexec_race_worker_done
    cmp r1, #2
    beq .Lexec_race_failed
    ldr r7, =158                /* SYS_YIELD */
    svc #0
    b .Lexec_race_wait_worker

.Lexec_race_worker_done:
    /* Read the kernel's post-rollback grant/frame/Arc snapshot. */
    TRACE_PROC_OPEN r10, test_read_exec_rollback_stats_path, test_read_exec_rollback_stats_path_end, #12
    cmp r0, #0
    blt .Lproc_open_failed
    mov r0, #12
    ldr r1, =exec_rollback_stats
    mov r2, #60
    mov r3, #0                  /* SYS_READ2 explicit offset: start of snapshot */
    mvn r4, #0                  /* use the descriptor's stored read flags */
    ldr r7, =0x22000023         /* SYS_READ2: FILE | MSLICE | 35 */
    svc #0
    /* Preserve and print the actual read result before checking the ABI length. */
    mov r8, r0
    DEBUG_WRITE exec_stack_stats_read_return_prefix, exec_stack_stats_read_return_prefix_end
    mov r0, r8
    bl .Ltrace_hex32
    DEBUG_WRITE proc_open_trace_newline, proc_open_trace_newline_end
    mov r0, r8
    cmp r0, #60
    bne .Lexec_race_failed
    DEBUG_WRITE exec_stack_stats_read_message, exec_stack_stats_read_message_end

    ldr r4, =exec_rollback_stats
    ldr r1, [r4, #0]
    ldr r2, =0x45585354         /* kernel snapshot signature */
    cmp r1, r2
    bne .Lexec_race_failed
    DEBUG_WRITE exec_stack_stats_magic_message, exec_stack_stats_magic_message_end
    /*
     * B unmapped only page 0, then installed the replacement. Rollback must
     * release exactly the remaining 15 exec-owned data frames while leaving
     * the replacement frame and its still-populated leaf page table allocated.
     */
    ldr r1, [r4, #48]           /* free frames immediately before rollback */
    add r1, r1, #15
    ldr r2, [r4, #12]           /* free frames after rollback */
    cmp r1, r2
    bne .Lexec_race_failed
    DEBUG_WRITE exec_stack_stats_free_message, exec_stack_stats_free_message_end
    ldr r1, [r4, #52]           /* used frames immediately before rollback */
    sub r1, r1, #15
    ldr r2, [r4, #16]           /* used frames after rollback */
    cmp r1, r2
    bne .Lexec_race_failed
    DEBUG_WRITE exec_stack_stats_used_message, exec_stack_stats_used_message_end
    ldr r1, [r4, #56]           /* 15 original grants plus replacement */
    cmp r1, #16
    bne .Lexec_race_failed
    DEBUG_WRITE exec_stack_stats_pre_overlap_message, exec_stack_stats_pre_overlap_message_end
    ldr r1, [r4, #20]           /* same destination AddrSpace Arc references */
    cmp r1, #3
    bne .Lexec_race_failed
    DEBUG_WRITE exec_stack_stats_arc_message, exec_stack_stats_arc_message_end
    ldr r1, [r4, #24]           /* grant_present */
    cmp r1, #1
    bne .Lexec_race_failed
    DEBUG_WRITE exec_stack_stats_grant_message, exec_stack_stats_grant_message_end
    ldr r1, [r4, #28]           /* grant_base */
    ldr r2, =0x7ffe0000
    cmp r1, r2
    bne .Lexec_race_failed
    DEBUG_WRITE exec_stack_stats_base_message, exec_stack_stats_base_message_end
    ldr r1, [r4, #32]           /* replacement grant is not a contiguous stack grant */
    cmp r1, #0
    bne .Lexec_race_failed
    DEBUG_WRITE exec_stack_stats_provider_message, exec_stack_stats_provider_message_end
    ldr r1, [r4, #36]           /* replacement physical frame differs from stack frame */
    cmp r1, #0
    bne .Lexec_race_failed
    DEBUG_WRITE exec_stack_stats_frame_message, exec_stack_stats_frame_message_end
    ldr r1, [r4, #40]           /* one grant overlaps the stack span */
    cmp r1, #1
    bne .Lexec_race_failed
    DEBUG_WRITE exec_stack_stats_overlap_message, exec_stack_stats_overlap_message_end
    ldr r1, [r4, #44]           /* replacement physical frame remains mapped */
    mvn r2, #0
    cmp r1, r2
    beq .Lexec_race_failed
    DEBUG_WRITE exec_stack_stats_live_frame_message, exec_stack_stats_live_frame_message_end
    DEBUG_WRITE exec_stack_replacement_preserved_message, exec_stack_replacement_preserved_message_end
    DEBUG_WRITE exec_stack_ownership_accounting_message, exec_stack_ownership_accounting_message_end

    /* The ordinary fixed-NOREPLACE mapping must see the replacement as occupied. */
    mov r0, #13
    ldr r1, =exec_race_replacement_probe_mmap
    mov r2, #24
    ldr r7, =0x21000004
    svc #0
    cmn r0, #17                 /* -EEXIST */
    bne .Lexec_race_failed

    /* Remove the replacement and release the worker's retained Arc handle. */
    mov r0, #13
    ldr r1, =exec_race_replacement_cleanup_munmap
    mov r2, #12
    ldr r7, =0x21000004
    svc #0
    cmp r0, #12
    bne .Lexec_race_failed
    mov r0, #13
    ldr r7, =0x20000006
    svc #0
    cmp r0, #0
    blt .Lclose_failed
    mov r0, #12
    ldr r7, =0x20000006
    svc #0
    cmp r0, #0
    blt .Lclose_failed

    /* ForceKill B after release, prove its heartbeat freezes, and reap it. */
.Lexec_race_wait_heartbeat:
    ldr r0, =exec_race_worker_heartbeat
    ldr r1, [r0]
    cmp r1, #0
    bne .Lexec_race_heartbeat_started
    ldr r7, =158
    svc #0
    b .Lexec_race_wait_heartbeat
.Lexec_race_heartbeat_started:
    mov r9, r1
    mov r8, #0
    mov r0, #17
    ldr r1, =force_kill_command
    mov r2, #4
    ldr r7, =0x21000004
    svc #0
    cmp r0, #0
    blt .Lforcekill_failed
.Lexec_race_heartbeat_freeze:
    ldr r7, =158
    svc #0
    ldr r0, =exec_race_worker_heartbeat
    ldr r1, [r0]
    cmp r1, r9
    beq .Lexec_race_heartbeat_stable
    mov r9, r1
    mov r8, #0
    b .Lexec_race_heartbeat_freeze
.Lexec_race_heartbeat_stable:
    add r8, r8, #1
    cmp r8, #64
    blo .Lexec_race_heartbeat_freeze
    mov r0, #17
    ldr r7, =0x20000006
    svc #0
    cmp r0, #0
    blt .Lclose_failed
    mov r0, #3
    ldr r7, =0x20000006
    svc #0
    cmp r0, #0
    blt .Lclose_failed
    DEBUG_WRITE exec_stack_race_worker_reaped_message, exec_stack_race_worker_reaped_message_end

    /* A no longer needs the old source address-space handle. */
    DEBUG_WRITE exec_race_source_close_begin_message, exec_race_source_close_begin_message_end
    mov r0, #6
    ldr r7, =0x20000006
    svc #0
    mov r8, r0
    DEBUG_WRITE exec_race_source_close_result_prefix, exec_race_source_close_result_prefix_end
    mov r0, r8
    bl .Ltrace_hex32
    DEBUG_WRITE proc_open_trace_newline, proc_open_trace_newline_end
    mov r0, r8
    cmp r0, #0
    blt .Lclose_failed
    DEBUG_WRITE exec_race_source_close_done_message, exec_race_source_close_done_message_end

    /*
     * GNU as emits the pending address literals at .ltorg. The parent runs
     * straight into the next block, so branch around that pool explicitly.
     */
    b .Lafter_exec_race_literal_pool
    .ltorg
.Lafter_exec_race_literal_pool:

    /*
     * Fail publication after all stack pages have been mapped. The kernel
     * must unmap the complete stack and restore the exec handle for retry.
     */
    DEBUG_WRITE exec_publish_retry_open_begin_message, exec_publish_retry_open_begin_message_end
    TRACE_PROC_OPEN r10, test_fail_exec_publish_path, test_fail_exec_publish_path_end, #12
    cmp r0, #0
    blt .Lproc_open_failed
    DEBUG_WRITE exec_publish_retry_open_done_message, exec_publish_retry_open_done_message_end
    mov r0, #12
    ldr r7, =0x20000006
    svc #0
    mov r8, r0
    DEBUG_WRITE exec_publish_retry_close_result_prefix, exec_publish_retry_close_result_prefix_end
    mov r0, r8
    bl .Ltrace_hex32
    DEBUG_WRITE proc_open_trace_newline, proc_open_trace_newline_end
    mov r0, r8
    cmp r0, #0
    blt .Lclose_failed
    DEBUG_WRITE exec_publish_retry_close_done_message, exec_publish_retry_close_done_message_end

    DEBUG_WRITE exec_publish_retry_write_begin_message, exec_publish_retry_write_begin_message_end
    mov r0, #8
    ldr r1, =exec_stack_request
    ldr r2, =EXEC_STACK_REQUEST_SIZE
    ldr r7, =0x21000004
    svc #0
    mov r8, r0
    DEBUG_WRITE exec_publish_retry_write_result_prefix, exec_publish_retry_write_result_prefix_end
    mov r0, r8
    bl .Ltrace_hex32
    DEBUG_WRITE proc_open_trace_newline, proc_open_trace_newline_end
    mov r0, r8
    cmn r0, #12                 /* injected publication failure */
    bne .Lexec_stack_rollback_failed
    DEBUG_WRITE exec_stack_publish_failure_message, exec_stack_publish_failure_message_end

    mov r0, #11
    ldr r1, =exec_stack_prefix_probe_mmap
    mov r2, #24
    ldr r7, =0x21000004
    svc #0
    ldr r1, =0x7ffe0000
    cmp r0, r1
    bne .Lexec_stack_rollback_failed
    mov r0, #11
    ldr r1, =exec_stack_prefix_probe_munmap
    mov r2, #12
    ldr r7, =0x21000004
    svc #0
    cmp r0, #12
    bne .Lexec_stack_rollback_failed
    DEBUG_WRITE exec_stack_publish_rollback_message, exec_stack_publish_rollback_message_end

    /*
     * Force a mid-range collision: the kernel should map the first stack page,
     * reject the preoccupied second page, and roll back the first page.
     */
    mov r0, #11
    ldr r1, =exec_stack_conflict_mmap
    mov r2, #24
    ldr r7, =0x21000004         /* SYS_WRITE: pre-map stack page 2 */
    svc #0
    ldr r1, =0x7ffe1000
    cmp r0, r1
    bne .Lexec_stack_rollback_failed

    mov r0, #8
    ldr r1, =exec_stack_request
    ldr r2, =EXEC_STACK_REQUEST_SIZE
    ldr r7, =0x21000004         /* SYS_WRITE: expected EEXIST on stack page 2 */
    svc #0
    cmn r0, #17                 /* -EEXIST */
    bne .Lexec_stack_rollback_failed
    DEBUG_WRITE exec_stack_collision_message, exec_stack_collision_message_end

    /* Re-map page 1 with NOREPLACE to prove the failed exec released it. */
    mov r0, #11
    ldr r1, =exec_stack_prefix_probe_mmap
    mov r2, #24
    ldr r7, =0x21000004
    svc #0
    ldr r1, =0x7ffe0000
    cmp r0, r1
    bne .Lexec_stack_rollback_failed

    mov r0, #11
    ldr r1, =exec_stack_prefix_probe_munmap
    mov r2, #12
    ldr r7, =0x21000004
    svc #0
    cmp r0, #12
    bne .Lexec_stack_rollback_failed

    /* Remove the deliberate collision, then retry the exact same exec request. */
    mov r0, #11
    ldr r1, =exec_stack_conflict_munmap
    mov r2, #12
    ldr r7, =0x21000004
    svc #0
    cmp r0, #12
    bne .Lexec_stack_rollback_failed
    DEBUG_WRITE exec_stack_rollback_message, exec_stack_rollback_message_end

    mov r0, #8
    ldr r1, =exec_stack_request
    ldr r2, =EXEC_STACK_REQUEST_SIZE
    ldr r7, =0x21000004         /* SYS_WRITE: retry argc/argv/envp/auxv */
    svc #0
    ldr r1, =EXEC_STACK_REQUEST_SIZE
    cmp r0, r1
    bne .Lexec_request_failed
    DEBUG_WRITE exec_stack_retry_message, exec_stack_retry_message_end

    /* The exec selection owns its Arc now; close the temporary target FD. */
    mov r0, #11
    ldr r7, =0x20000006         /* SYS_CLOSE */
    svc #0
    cmp r0, #0
    blt .Lclose_failed

    /* Closing this handle installs the new address space and SP/IP. */
    mov r0, #8
    ldr r7, =0x20000006         /* SYS_CLOSE */
    svc #0
    /* A successful close must enter exec_fixture_entry at 0x70000000. */
    b .Lexec_close_returned

.Lexec_open_via_dup_failed:
    DEBUG_WRITE exec_open_via_dup_error, exec_open_via_dup_error_end
    b .Lhalt
.Lexec_status_open_failed:
    DEBUG_WRITE exec_status_open_error, exec_status_open_error_end
    b .Lhalt
.Lexec_filetable_open_failed:
    DEBUG_WRITE exec_filetable_open_error, exec_filetable_open_error_end
    b .Lhalt
.Lexec_addrspace_open_failed:
    DEBUG_WRITE exec_addrspace_open_error, exec_addrspace_open_error_end
    b .Lhalt
.Lexec_addrspace_create_failed:
    DEBUG_WRITE exec_addrspace_create_error, exec_addrspace_create_error_end
    b .Lhalt
.Lexec_empty_addrspace_failed:
    DEBUG_WRITE exec_empty_addrspace_error, exec_empty_addrspace_error_end
    b .Lhalt
.Lexec_bad_capability_result:
    DEBUG_WRITE exec_bad_capability_error_message, exec_bad_capability_error_message_end
    b .Lhalt
.Lexec_mmap_failed:
    DEBUG_WRITE exec_mmap_error_message, exec_mmap_error_message_end
    b .Lhalt
.Lexec_code_too_big:
    DEBUG_WRITE exec_code_too_big_error_message, exec_code_too_big_error_message_end
    b .Lhalt
.Lexec_protect_failed:
    DEBUG_WRITE exec_protect_error_message, exec_protect_error_message_end
    b .Lhalt
.Lexec_transfer_failed:
    DEBUG_WRITE exec_transfer_error_message, exec_transfer_error_message_end
    b .Lhalt
.Lexec_request_failed:
    DEBUG_WRITE exec_request_error_message, exec_request_error_message_end
    b .Lhalt
 .Lexec_stack_rollback_failed:
    DEBUG_WRITE exec_stack_rollback_error_message, exec_stack_rollback_error_message_end
    b .Lhalt
.Lexec_race_failed:
    DEBUG_WRITE exec_stack_race_failed_message, exec_stack_race_failed_message_end
    b .Lhalt
.Lexec_handle_busy_failed:
    DEBUG_WRITE exec_handle_busy_error_message, exec_handle_busy_error_message_end
    b .Lhalt
.Lexec_close_returned:
    DEBUG_WRITE exec_close_returned_error_message, exec_close_returned_error_message_end
    b .Lhalt

    /* Keep the final lifecycle literals close to the code using them. */
    b .Lhalt
    .ltorg
.Lhalt:
    b .Lhalt

.Lwrite_failed:
    b .Lhalt

/* Print one 32-bit value as eight lowercase hexadecimal digits. */
.Ltrace_hex32:
    push {r1-r3,r7,r12,lr}
    mov r3, r0
    ldr r1, =proc_open_trace_hex
    mov r2, #8
.Ltrace_hex32_loop:
    mov r0, r3, lsr #28
    cmp r0, #9
    addls r0, r0, #48
    addhi r0, r0, #87
    strb r0, [r1], #1
    mov r3, r3, lsl #4
    subs r2, r2, #1
    bne .Ltrace_hex32_loop
    mov r0, #1
    ldr r1, =proc_open_trace_hex
    mov r2, #8
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    pop {r1-r3,r7,r12,lr}
    bx lr
    b .Ltrace_hex32_pool_after
    .ltorg
.Ltrace_hex32_pool_after:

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
cur_context_path_end:
new_context_path:
    .ascii "new-context"
new_context_path_end:
thread_zero_path:
    .ascii "thread-0"
thread_zero_path_end:
current_filetable_path:
    .ascii "current-filetable"
current_filetable_path_end:
addrspace_path:
    .ascii "addrspace"
addrspace_path_end:
addrspace_empty_path:
    .ascii "empty"
current_addrspace_path:
    .ascii "current-addrspace"
current_addrspace_path_end:
start_path:
    .ascii "start"
start_path_end:
status_path:
    .ascii "status"
status_path_end:
open_via_dup_path:
    .ascii "open_via_dup"
filetable_binary_path:
    .ascii "filetable-binary"
filetable_binary_path_end:
current_addrspace_exec_path:
    .ascii "current-addrspace-exec"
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
test_fail_exec_stack_frame_after_one_path:
    .ascii "test-fail-exec-stack-frame-after-one"
test_fail_exec_stack_frame_after_one_path_end:
test_fail_exec_publish_path:
    .ascii "test-fail-exec-publish"
test_fail_exec_publish_path_end:
test_mark_exec_handle_in_progress_path:
    .ascii "test-mark-exec-handle-in-progress"
test_mark_exec_handle_in_progress_path_end:
test_release_exec_handle_in_progress_path:
    .ascii "test-release-exec-handle-in-progress"
test_release_exec_handle_in_progress_path_end:
test_arm_exec_publish_pause_path:
    .ascii "test-arm-exec-publish-pause"
test_arm_exec_publish_pause_path_end:
test_wait_exec_publish_pause_path:
    .ascii "test-wait-exec-publish-pause"
test_wait_exec_publish_pause_path_end:
test_release_exec_publish_pause_path:
    .ascii "test-release-exec-publish-pause"
test_release_exec_publish_pause_path_end:
test_read_exec_rollback_stats_path:
    .ascii "test-read-exec-rollback-stats"
test_read_exec_rollback_stats_path_end:
test_retain_addrspace_path:
    .ascii "test-retain"
test_retain_addrspace_path_end:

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
shared_filetable_fd:
    .word 0
upper_thread_fd:
    .word 0x4000000B             /* UPPER_FDTBL_TAG | 11 */
upper_filetable_fd:
    .word 0x4000000C             /* UPPER_FDTBL_TAG | 12 */
worker_counter:
    .word 0
worker_cycle_count:
    .word 0
proc_root_fd:
    .word 0
exec_race_worker_done:
    .word 0
exec_race_worker_heartbeat:
    .word 0
exec_rollback_stats:
    .space 60

.align 2
crt0_initial_sp:
    .word 0
crt0_argv0:
    .asciz "relibc-tls-smoke"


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

    /* Keep worker_entry's literal references within ARM's PC-relative range. */
    .ltorg

/*
 * Second schedulable kernel Context for the exec publication/rollback race.
 * It shares the parent's filetable and source address space.
 */
.align 2
exec_race_worker_entry:
    ldr r10, =proc_root_fd
    ldr r10, [r10]
    TRACE_PROC_OPEN r10, test_wait_exec_publish_pause_path, test_wait_exec_publish_pause_path_end, #18
    cmp r0, #0
    blt .Lexec_race_worker_failed
    mov r0, #18
    ldr r7, =0x20000006
    svc #0
    cmp r0, #0
    blt .Lexec_race_worker_failed

    /* Retain the exact inactive destination AddrSpace Arc, not a new empty AS. */
    mov r0, #11
    ldr r1, =test_retain_addrspace_path
    mov r2, #11
    mov r3, #13
    ldr r7, =0x201003dc         /* SYS_DUP_INTO */
    svc #0
    cmp r0, #0
    blt .Lexec_race_worker_failed

    mov r0, #13
    ldr r1, =exec_race_stack_unmap
    mov r2, #12
    ldr r7, =0x21000004
    svc #0
    cmp r0, #12
    bne .Lexec_race_worker_failed

    mov r0, #13
    ldr r1, =exec_race_target_transfer
    mov r2, #24
    ldr r7, =0x21000004
    svc #0
    ldr r1, =0x7ffe0000
    cmp r0, r1
    bne .Lexec_race_worker_failed

    TRACE_PROC_OPEN r10, test_release_exec_publish_pause_path, test_release_exec_publish_pause_path_end, #18
    cmp r0, #0
    blt .Lexec_race_worker_failed
    mov r0, #18
    ldr r7, =0x20000006
    svc #0
    cmp r0, #0
    blt .Lexec_race_worker_failed

    ldr r0, =exec_race_worker_done
    mov r1, #1
    str r1, [r0]
    ldr r4, =exec_race_worker_heartbeat
.Lexec_race_worker_loop:
    ldr r5, [r4]
    add r5, r5, #1
    str r5, [r4]
    ldr r7, =158
    svc #0
    b .Lexec_race_worker_loop

.Lexec_race_worker_failed:
    /* Never leave the writer parked at the rendezvous after setup failure. */
    TRACE_PROC_OPEN r10, test_release_exec_publish_pause_path, test_release_exec_publish_pause_path_end, #18
    mov r0, #18
    ldr r7, =0x20000006
    svc #0
    ldr r0, =exec_race_worker_done
    mov r1, #2
    str r1, [r0]
.Lexec_race_worker_failed_loop:
    ldr r7, =158
    svc #0
    b .Lexec_race_worker_failed_loop

    .ltorg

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
    .ascii "ARMV7: RELIBC AARCH32 CRT0 C-ABI STACK PASSED\r\n"
crt0_stack_message_end:
crt0_child_reaped_message:
    .ascii "ARMV7: RELIBC CRT0 CHILD REAPED\r\n"
crt0_child_reaped_message_end:
relibc_tls_success_message:
    .ascii "ARMV7: PRODUCTION RELIBC TLS DTV PASSED\r\n"
relibc_tls_success_message_end:
relibc_tls_failure_message:
    .ascii "ARMV7: PRODUCTION RELIBC TLS DTV FAILED\r\n"
relibc_tls_failure_message_end:
relibc_tls_timeout_message:
    .ascii "ARMV7: PRODUCTION RELIBC TLS DTV TIMEOUT\r\n"
relibc_tls_timeout_message_end:
crt0_stack_error_message:
    .ascii "ARMV7: RELIBC AARCH32 CRT0 INITIAL STACK FAILED\r\n"
crt0_stack_error_message_end:
crt0_timeout_message:
    .ascii "ARMV7: RELIBC CRT0 CHILD START TIMEOUT\r\n"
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
proc_open_trace_prefix:
    .ascii "ARMV7: PROC OPEN path="
proc_open_trace_prefix_end:
proc_open_trace_source:
    .ascii " src="
proc_open_trace_source_end:
proc_open_trace_destination:
    .ascii " dst="
proc_open_trace_destination_end:
proc_open_trace_result:
    .ascii " ret="
proc_open_trace_result_end:
proc_open_trace_errno:
    .ascii " errno="
proc_open_trace_errno_end:
proc_open_trace_hex_prefix:
    .ascii "0x"
proc_open_trace_hex_prefix_end:
proc_open_trace_newline:
    .ascii "\r\n"
proc_open_trace_newline_end:
.align 2
proc_open_trace_hex:
    .space 8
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
exec_reject_proc_fd_message:
    .ascii "ARMV7: CURRENT-ADDRSPACE-EXEC REJECTED STALE PROC FD\r\n"
exec_reject_proc_fd_message_end:
exec_reject_filetable_fd_message:
    .ascii "ARMV7: CURRENT-ADDRSPACE-EXEC REJECTED STALE FILETABLE FD\r\n"
exec_reject_filetable_fd_message_end:
exec_reject_foreign_thread_message:
    .ascii "ARMV7: CURRENT-ADDRSPACE-EXEC REJECTED FOREIGN THREAD FD\r\n"
exec_reject_foreign_thread_message_end:
exec_bad_capability_error_message:
    .ascii "ARMV7: CURRENT-ADDRSPACE-EXEC INVALID CAPABILITY ACCEPTANCE\r\n"
exec_bad_capability_error_message_end:
exec_mmap_error_message:
    .ascii "ARMV7: CURRENT-ADDRSPACE-EXEC REMOTE MMAP FAILED\r\n"
exec_mmap_error_message_end:
exec_fmap_error_message:
    .ascii "ARMV7: CURRENT-ADDRSPACE-EXEC REMOTE FMAP FAILED\r\n"
exec_fmap_error_message_end:
exec_code_too_big_error_message:
    .ascii "ARMV7: CURRENT-ADDRSPACE-EXEC FIXTURE EXCEEDS ONE PAGE\r\n"
exec_code_too_big_error_message_end:
exec_protect_error_message:
    .ascii "ARMV7: CURRENT-ADDRSPACE-EXEC REMOTE MPROTECT FAILED\r\n"
exec_protect_error_message_end:
exec_request_error_message:
    .ascii "ARMV7: CURRENT-ADDRSPACE-EXEC STACK REQUEST FAILED\r\n"
exec_request_error_message_end:
exec_close_returned_error_message:
    .ascii "ARMV7: CURRENT-ADDRSPACE-EXEC SWITCH DID NOT OCCUR\r\n"
exec_close_returned_error_message_end:
exec_open_via_dup_message:
    .ascii "ARMV7: EXEC TEST OPEN_VIA_DUP READY\r\n"
exec_open_via_dup_message_end:
exec_status_open_message:
    .ascii "ARMV7: EXEC TEST STATUS READY\r\n"
exec_status_open_message_end:
exec_filetable_open_message:
    .ascii "ARMV7: EXEC TEST FILETABLE READY\r\n"
exec_filetable_open_message_end:
exec_addrspace_open_message:
    .ascii "ARMV7: EXEC TEST EXEC HANDLE READY\r\n"
exec_addrspace_open_message_end:
exec_addrspace_handle_message:
    .ascii "ARMV7: EXEC TEST ADDRESS SPACE HANDLE READY\r\n"
exec_addrspace_handle_message_end:
exec_open_via_dup_error:
    .ascii "ARMV7: EXEC TEST OPEN_VIA_DUP FAILED\r\n"
exec_open_via_dup_error_end:
exec_status_open_error:
    .ascii "ARMV7: EXEC TEST STATUS OPEN FAILED\r\n"
exec_status_open_error_end:
exec_filetable_open_error:
    .ascii "ARMV7: EXEC TEST FILETABLE OPEN FAILED\r\n"
exec_filetable_open_error_end:
exec_addrspace_open_error:
    .ascii "ARMV7: EXEC TEST EXEC HANDLE OPEN FAILED\r\n"
exec_addrspace_open_error_end:
exec_addrspace_create_error:
    .ascii "ARMV7: EXEC TEST ADDRESS SPACE HANDLE OPEN FAILED\r\n"
exec_addrspace_create_error_end:
exec_empty_addrspace_message:
    .ascii "ARMV7: EXEC TEST EMPTY ADDRESS SPACE READY\r\n"
exec_empty_addrspace_message_end:
exec_empty_addrspace_error:
    .ascii "ARMV7: EXEC TEST EMPTY ADDRESS SPACE OPEN FAILED\r\n"
exec_empty_addrspace_error_end:
exec_transfer_error_message:
    .ascii "ARMV7: CURRENT-ADDRSPACE-EXEC IMAGE PAGE TRANSFER FAILED\r\n"
exec_transfer_error_message_end:
exec_image_transferred_message:
    .ascii "ARMV7: CURRENT-ADDRSPACE-EXEC IMAGE PAGE TRANSFERRED\r\n"
exec_image_transferred_message_end:
exec_stack_collision_message:
    .ascii "ARMV7: EXEC STACK MID-RANGE COLLISION REJECTED\r\n"
exec_stack_collision_message_end:
exec_stack_rollback_message:
    .ascii "ARMV7: EXEC STACK PREFIX ROLLBACK VERIFIED\r\n"
exec_stack_rollback_message_end:
exec_stack_retry_message:
    .ascii "ARMV7: EXEC STACK RETRY AFTER ROLLBACK PASSED\r\n"
exec_stack_retry_message_end:
exec_stack_frame_failure_message:
    .ascii "ARMV7: EXEC STACK FRAME ALLOCATION FAILURE REJECTED\r\n"
exec_stack_frame_failure_message_end:
exec_stack_frame_rollback_message:
    .ascii "ARMV7: EXEC STACK FRAME ROLLBACK VERIFIED\r\n"
exec_stack_frame_rollback_message_end:
exec_stack_publish_failure_message:
    .ascii "ARMV7: EXEC STACK PUBLISH FAILURE REJECTED\r\n"
exec_stack_publish_failure_message_end:
exec_stack_publish_rollback_message:
    .ascii "ARMV7: EXEC STACK PUBLISH ROLLBACK VERIFIED\r\n"
exec_stack_publish_rollback_message_end:
exec_stack_replacement_preserved_message:
    .ascii "ARMV7: EXEC STACK REPLACEMENT PRESERVED AFTER ROLLBACK\r\n"
exec_stack_replacement_preserved_message_end:
exec_stack_stats_read_message:
    .ascii "ARMV7: EXEC STACK SNAPSHOT READ PASSED\r\n"
exec_stack_stats_read_message_end:
exec_stack_stats_read_return_prefix:
    .ascii "ARMV7: EXEC STACK SNAPSHOT READ RETURNED="
exec_stack_stats_read_return_prefix_end:
exec_stack_stats_magic_message:
    .ascii "ARMV7: EXEC STACK SNAPSHOT SIGNATURE PASSED\r\n"
exec_stack_stats_magic_message_end:
exec_stack_stats_free_message:
    .ascii "ARMV7: EXEC STACK SELECTIVE FREE-FRAME DELTA PASSED\r\n"
exec_stack_stats_free_message_end:
exec_stack_stats_used_message:
    .ascii "ARMV7: EXEC STACK SELECTIVE USED-FRAME DELTA PASSED\r\n"
exec_stack_stats_used_message_end:
exec_stack_stats_pre_overlap_message:
    .ascii "ARMV7: EXEC STACK PRE-ROLLBACK GRANT COUNT PASSED\r\n"
exec_stack_stats_pre_overlap_message_end:
exec_stack_stats_arc_message:
    .ascii "ARMV7: EXEC STACK DESTINATION ARC COUNT PASSED\r\n"
exec_stack_stats_arc_message_end:
exec_stack_stats_grant_message:
    .ascii "ARMV7: EXEC STACK REPLACEMENT GRANT PRESENT\r\n"
exec_stack_stats_grant_message_end:
exec_stack_stats_base_message:
    .ascii "ARMV7: EXEC STACK REPLACEMENT GRANT BASE PASSED\r\n"
exec_stack_stats_base_message_end:
exec_stack_stats_provider_message:
    .ascii "ARMV7: EXEC STACK REPLACEMENT PROVIDER PASSED\r\n"
exec_stack_stats_provider_message_end:
exec_stack_stats_frame_message:
    .ascii "ARMV7: EXEC STACK REPLACEMENT FRAME IDENTITY PASSED\r\n"
exec_stack_stats_frame_message_end:
exec_stack_stats_overlap_message:
    .ascii "ARMV7: EXEC STACK POST-ROLLBACK GRANT COUNT PASSED\r\n"
exec_stack_stats_overlap_message_end:
exec_stack_stats_live_frame_message:
    .ascii "ARMV7: EXEC STACK REPLACEMENT FRAME STILL MAPPED\r\n"
exec_stack_stats_live_frame_message_end:
exec_stack_ownership_accounting_message:
    .ascii "ARMV7: EXEC STACK GRANTS FRAMES ARC COUNTS PASSED\r\n"
exec_stack_ownership_accounting_message_end:
exec_stack_race_worker_reaped_message:
    .ascii "ARMV7: EXEC STACK RACE WORKER REAPED\r\n"
exec_stack_race_worker_reaped_message_end:
exec_race_source_close_begin_message:
    .ascii "ARMV7: EXEC RACE SOURCE ADDRSPACE CLOSE BEGIN\r\n"
exec_race_source_close_begin_message_end:
exec_race_source_close_result_prefix:
    .ascii "ARMV7: EXEC RACE SOURCE ADDRSPACE CLOSE RETURNED="
exec_race_source_close_result_prefix_end:
exec_race_source_close_done_message:
    .ascii "ARMV7: EXEC RACE SOURCE ADDRSPACE CLOSE PASSED\r\n"
exec_race_source_close_done_message_end:
exec_publish_failpoint_open_begin_message:
    .ascii "ARMV7: EXEC PUBLISH FAILPOINT OPEN BEGIN\r\n"
exec_publish_failpoint_open_begin_message_end:
exec_publish_failpoint_open_done_message:
    .ascii "ARMV7: EXEC PUBLISH FAILPOINT OPEN PASSED\r\n"
exec_publish_failpoint_open_done_message_end:
exec_publish_retry_open_begin_message:
    .ascii "ARMV7: EXEC PUBLISH RETRY OPEN BEGIN\r\n"
exec_publish_retry_open_begin_message_end:
exec_publish_retry_open_done_message:
    .ascii "ARMV7: EXEC PUBLISH RETRY OPEN PASSED\r\n"
exec_publish_retry_open_done_message_end:
exec_publish_retry_close_result_prefix:
    .ascii "ARMV7: EXEC PUBLISH RETRY CLOSE RETURNED="
exec_publish_retry_close_result_prefix_end:
exec_publish_retry_close_done_message:
    .ascii "ARMV7: EXEC PUBLISH RETRY CLOSE PASSED\r\n"
exec_publish_retry_close_done_message_end:
exec_publish_retry_write_begin_message:
    .ascii "ARMV7: EXEC PUBLISH RETRY WRITE BEGIN\r\n"
exec_publish_retry_write_begin_message_end:
exec_publish_retry_write_result_prefix:
    .ascii "ARMV7: EXEC PUBLISH RETRY WRITE RETURNED="
exec_publish_retry_write_result_prefix_end:
exec_handle_busy_message:
    .ascii "ARMV7: EXEC HANDLE BUSY WRITE REJECTED\r\n"
exec_handle_busy_message_end:
exec_handle_restored_message:
    .ascii "ARMV7: EXEC HANDLE RESTORED AFTER BUSY PROBE\r\n"
exec_handle_restored_message_end:
exec_handle_busy_error_message:
    .ascii "ARMV7: EXEC HANDLE BUSY PROBE FAILED\r\n"
exec_handle_busy_error_message_end:
exec_stack_rollback_error_message:
    .ascii "ARMV7: EXEC STACK PARTIAL MAPPING ROLLBACK FAILED\r\n"
exec_stack_rollback_error_message_end:
exec_stack_race_failed_message:
    .ascii "ARMV7: EXEC STACK REPLACEMENT ROLLBACK REGRESSION FAILED\r\n"
exec_stack_race_failed_message_end:

.align 2
exec_source_scratch_mmap:
    .word 0                      /* ADDRSPACE_OP_MMAP */
    .word 0xffffffff             /* anonymous mapping in source address space */
    .word 0                      /* file offset */
    .word 0x71000000             /* source scratch virtual address */
    .word 0x1000
    .word 0x0006000e             /* PROT_READ|WRITE|MAP_PRIVATE|FIXED_NOREPLACE */
exec_target_addrspace_transfer:
    .word 3                      /* ADDRSPACE_OP_TRANSFER */
    .word 6                      /* source address-space fd */
    .word 0x71000000             /* source scratch virtual address */
    .word 0x70000000             /* child virtual address */
    .word 0x1000
    .word 0x0006000e             /* PROT_READ|WRITE|MAP_PRIVATE|FIXED_NOREPLACE */
exec_new_addrspace_mprotect:
    .word 2                      /* ADDRSPACE_OP_MPROTECT */
    .word 0x70000000
    .word 0x1000
    .word 0x00050000             /* PROT_READ|PROT_EXEC */

.align 2
exec_stack_conflict_mmap:
    .word 0                      /* ADDRSPACE_OP_MMAP */
    .word 0xffffffff             /* anonymous mapping in target address space */
    .word 0
    .word 0x7ffe1000             /* second page of requested exec stack */
    .word 0x1000
    .word 0x0006000e             /* PROT_READ|WRITE|MAP_PRIVATE|FIXED_NOREPLACE */
exec_stack_prefix_probe_mmap:
    .word 0
    .word 0xffffffff
    .word 0
    .word 0x7ffe0000             /* first page must have been rolled back */
    .word 0x1000
    .word 0x0006000e
exec_stack_prefix_probe_munmap:
    .word 1                      /* ADDRSPACE_OP_MUNMAP */
    .word 0x7ffe0000
    .word 0x1000
exec_stack_conflict_munmap:
    .word 1                      /* ADDRSPACE_OP_MUNMAP */
    .word 0x7ffe1000
    .word 0x1000

.align 2
exec_race_source_mmap:
    .word 0                      /* ADDRSPACE_OP_MMAP */
    .word 0xffffffff
    .word 0
    .word 0x71001000
    .word 0x1000
    .word 0x0006000e             /* PROT_READ|WRITE|MAP_PRIVATE|FIXED_NOREPLACE */
exec_race_stack_unmap:
    .word 1                      /* ADDRSPACE_OP_MUNMAP */
    .word 0x7ffe0000
    .word 0x1000
exec_race_target_transfer:
    .word 3                      /* ADDRSPACE_OP_TRANSFER */
    .word 6                      /* A's live source address-space handle */
    .word 0x71001000
    .word 0x7ffe0000
    .word 0x1000
    .word 0x0006000e
exec_race_replacement_probe_mmap:
    .word 0
    .word 0xffffffff
    .word 0
    .word 0x7ffe0000
    .word 0x1000
    .word 0x0006000e
exec_race_replacement_cleanup_munmap:
    .word 1
    .word 0x7ffe0000
    .word 0x1000

.align 2
exec_stack_request:
    .word 0x53584452             /* EXEC_STACK_MAGIC: "RDXS" */
    .word 1                      /* EXEC_STACK_VERSION */
    .word 0                      /* flags */
    .word 0                      /* reserved */
    .word 11                     /* addrspace_fd: independent empty address space */
    .word 0x70000000             /* entry */
    .word 0x7fff0000             /* stack_top */
    .word 0x00010000             /* stack_size */
    .word 2                      /* argc */
    .word 28                     /* argv_size */
    .word 1                      /* envc */
    .word 15                     /* env_size */
    .word 9                      /* auxc */
    .word 0                      /* cwd_size */
    .word 6, 4096                /* AT_PAGESZ */
    .word 34, 0                  /* inherited SIGIGNMASK */
    .word 36, 0                  /* inherited SIGPROCMASK */
    .word 40, 18                 /* umask 022 */
    .word 41
exec_auxv_proc_fd_value:
    .word 0                      /* filled from r10 */
    .word 42
exec_auxv_thread_fd_value:
    .word 9
    .word 43, 0xffffffff         /* no namespace descriptor */
    .word 44, 0xffffffff         /* no cwd descriptor */
    .word 45
exec_auxv_filetable_fd_value:
    .word 7
    .asciz "exec-abi-smoke"
    .asciz "argument-one"
    .asciz "EXEC_FIXTURE=1"
exec_stack_request_end:
.equ EXEC_STACK_REQUEST_SIZE, exec_stack_request_end - exec_stack_request

.ltorg

.section .text.exec_fixture, "ax", %progbits
.align 2

.macro EXEC_CHECK_BYTE base, offset, value
    ldrb r5, [\base, #\offset]
    cmp r5, #\value
    bne .Lexec_fixture_failed
.endm

.macro EXEC_CHECK_STACK_WORD offset, value
    ldr r5, [sp, #\offset]
    ldr r6, =\value
    cmp r5, r6
    bne .Lexec_fixture_failed
.endm

/* Stage markers local to the copied, position-independent child image. */
.macro EXEC_STAGE start, finish
    /*
     * Preserve the child's argv/envp pointers across the diagnostic write.
     * Keep the temporary push AAPCS32-aligned (16 bytes).
     */
    push {r1-r4}
    adr r3, 1f
    ldr r4, [r3]
    add r1, r3, r4
    ldr r2, [r3, #4]
    mov r0, #1
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    pop {r1-r4}
    b 2f
1:
    .word \start - 1b
    .word \finish - \start
2:
.endm

.global exec_fixture_start
.global exec_fixture_end
.type exec_fixture_start, %function
exec_fixture_start:
exec_fixture_entry:
    /* The kernel-built stack is the only input to this new image. */
    tst sp, #7
    bne .Lexec_fixture_failed
    ldr r0, [sp]
    cmp r0, #2
    bne .Lexec_fixture_failed
    ldr r0, [sp, #12]
    cmp r0, #0
    bne .Lexec_fixture_failed
    ldr r0, [sp, #20]
    cmp r0, #0
    bne .Lexec_fixture_failed
    EXEC_STAGE exec_stage_vectors, exec_stage_vectors_end

    /* All string pointers must point into the mapped user stack. */
    ldr r1, [sp, #4]
    ldr r6, =0x7ffe0000
    cmp r1, r6
    blo .Lexec_fixture_failed
    ldr r6, =0x7fff0000
    cmp r1, r6
    bhs .Lexec_fixture_failed
    ldr r2, [sp, #8]
    ldr r6, =0x7ffe0000
    cmp r2, r6
    blo .Lexec_fixture_failed
    ldr r6, =0x7fff0000
    cmp r2, r6
    bhs .Lexec_fixture_failed
    ldr r3, [sp, #16]
    ldr r6, =0x7ffe0000
    cmp r3, r6
    blo .Lexec_fixture_failed
    ldr r6, =0x7fff0000
    cmp r3, r6
    bhs .Lexec_fixture_failed
    EXEC_STAGE exec_stage_pointers, exec_stage_pointers_end

    /* argv[0] = "exec-abi-smoke". */
    EXEC_CHECK_BYTE r1, 0, 0x65
    EXEC_CHECK_BYTE r1, 1, 0x78
    EXEC_CHECK_BYTE r1, 2, 0x65
    EXEC_CHECK_BYTE r1, 3, 0x63
    EXEC_CHECK_BYTE r1, 4, 0x2d
    EXEC_CHECK_BYTE r1, 5, 0x61
    EXEC_CHECK_BYTE r1, 6, 0x62
    EXEC_CHECK_BYTE r1, 7, 0x69
    EXEC_CHECK_BYTE r1, 8, 0x2d
    EXEC_CHECK_BYTE r1, 9, 0x73
    EXEC_CHECK_BYTE r1, 10, 0x6d
    EXEC_CHECK_BYTE r1, 11, 0x6f
    EXEC_CHECK_BYTE r1, 12, 0x6b
    EXEC_CHECK_BYTE r1, 13, 0x65
    EXEC_CHECK_BYTE r1, 14, 0

    /* argv[1] = "argument-one". */
    EXEC_CHECK_BYTE r2, 0, 0x61
    EXEC_CHECK_BYTE r2, 1, 0x72
    EXEC_CHECK_BYTE r2, 2, 0x67
    EXEC_CHECK_BYTE r2, 3, 0x75
    EXEC_CHECK_BYTE r2, 4, 0x6d
    EXEC_CHECK_BYTE r2, 5, 0x65
    EXEC_CHECK_BYTE r2, 6, 0x6e
    EXEC_CHECK_BYTE r2, 7, 0x74
    EXEC_CHECK_BYTE r2, 8, 0x2d
    EXEC_CHECK_BYTE r2, 9, 0x6f
    EXEC_CHECK_BYTE r2, 10, 0x6e
    EXEC_CHECK_BYTE r2, 11, 0x65
    EXEC_CHECK_BYTE r2, 12, 0
    EXEC_STAGE exec_stage_argv, exec_stage_argv_end

    /* envp[0] = "EXEC_FIXTURE=1". */
    EXEC_CHECK_BYTE r3, 0, 0x45
    EXEC_CHECK_BYTE r3, 1, 0x58
    EXEC_CHECK_BYTE r3, 2, 0x45
    EXEC_CHECK_BYTE r3, 3, 0x43
    EXEC_CHECK_BYTE r3, 4, 0x5f
    EXEC_CHECK_BYTE r3, 5, 0x46
    EXEC_CHECK_BYTE r3, 6, 0x49
    EXEC_CHECK_BYTE r3, 7, 0x58
    EXEC_CHECK_BYTE r3, 8, 0x54
    EXEC_CHECK_BYTE r3, 9, 0x55
    EXEC_CHECK_BYTE r3, 10, 0x52
    EXEC_CHECK_BYTE r3, 11, 0x45
    EXEC_CHECK_BYTE r3, 12, 0x3d
    EXEC_CHECK_BYTE r3, 13, 0x31
    EXEC_CHECK_BYTE r3, 14, 0
    EXEC_STAGE exec_stage_env, exec_stage_env_end

    /* Check the complete auxv, including all inherited capabilities. */
    EXEC_CHECK_STACK_WORD 24, 6
    EXEC_CHECK_STACK_WORD 28, 4096
    EXEC_CHECK_STACK_WORD 32, 34
    EXEC_CHECK_STACK_WORD 36, 0
    EXEC_CHECK_STACK_WORD 40, 36
    EXEC_CHECK_STACK_WORD 44, 0
    EXEC_CHECK_STACK_WORD 48, 40
    EXEC_CHECK_STACK_WORD 52, 18
    EXEC_STAGE exec_stage_auxv_state, exec_stage_auxv_state_end
    EXEC_CHECK_STACK_WORD 56, 41
    ldr r5, [sp, #60]
    mvn r6, #0
    cmp r5, r6
    beq .Lexec_fixture_failed
    EXEC_CHECK_STACK_WORD 64, 42
    EXEC_CHECK_STACK_WORD 68, 9
    EXEC_STAGE exec_stage_capabilities, exec_stage_capabilities_end
    EXEC_CHECK_STACK_WORD 72, 43
    EXEC_CHECK_STACK_WORD 76, 0xffffffff
    EXEC_CHECK_STACK_WORD 80, 44
    EXEC_CHECK_STACK_WORD 84, 0xffffffff
    EXEC_CHECK_STACK_WORD 88, 45
    EXEC_CHECK_STACK_WORD 92, 7
    EXEC_CHECK_STACK_WORD 96, 0
    EXEC_CHECK_STACK_WORD 100, 0
    EXEC_STAGE exec_stage_auxv_end, exec_stage_auxv_end_end

    /* Report success through the inherited debug descriptor. */
    EXEC_STAGE exec_fixture_success_message, exec_fixture_success_message_end
    ldr r3, =EXEC_FIXTURE_SUCCESS_MESSAGE_SIZE
    cmp r0, r3
    bne .Lexec_fixture_failed

    EXEC_STAGE exec_fixture_forcekill_message, exec_fixture_forcekill_message_end

    /*
     * fd 19 is the status capability reserved outside the worker's shared
     * descriptor slots. A successful self-ForceKill never returns.
     */
    mov r0, #19
    adr r1, exec_fixture_forcekill_command
    mov r2, #4
    ldr r7, =0x21000004
    svc #0

    EXEC_STAGE exec_fixture_forcekill_returned_message, exec_fixture_forcekill_returned_message_end
    b .Lexec_fixture_halt

.Lexec_fixture_failed:
    EXEC_STAGE exec_fixture_failed_message, exec_fixture_failed_message_end
.Lexec_fixture_halt:
    b .Lexec_fixture_halt

.align 2
exec_stage_vectors:
    .ascii "ARMV7: EXEC CHILD STAGE VECTORS PASSED\r\n"
exec_stage_vectors_end:
exec_stage_pointers:
    .ascii "ARMV7: EXEC CHILD STAGE POINTERS PASSED\r\n"
exec_stage_pointers_end:
exec_stage_argv:
    .ascii "ARMV7: EXEC CHILD STAGE ARGV PASSED\r\n"
exec_stage_argv_end:
exec_stage_env:
    .ascii "ARMV7: EXEC CHILD STAGE ENVP PASSED\r\n"
exec_stage_env_end:
exec_stage_auxv_state:
    .ascii "ARMV7: EXEC CHILD STAGE AUXV STATE PASSED\r\n"
exec_stage_auxv_state_end:
exec_stage_capabilities:
    .ascii "ARMV7: EXEC CHILD STAGE CAPABILITIES PASSED\r\n"
exec_stage_capabilities_end:
exec_stage_auxv_end:
    .ascii "ARMV7: EXEC CHILD STAGE AUXV TERMINATOR PASSED\r\n"
exec_stage_auxv_end_end:
exec_fixture_success_message:
    .ascii "ARMV7: CURRENT-ADDRSPACE-EXEC ABI STARTUP STACK PASSED\r\n"
exec_fixture_success_message_end:
exec_fixture_failed_message:
    .ascii "ARMV7: CURRENT-ADDRSPACE-EXEC ABI STARTUP STACK FAILED\r\n"
exec_fixture_failed_message_end:
exec_fixture_forcekill_message:
    .ascii "ARMV7: USERSPACE PROC CONTEXT A FORCEKILL REQUESTED\r\n"
exec_fixture_forcekill_message_end:
exec_fixture_forcekill_returned_message:
    .ascii "ARMV7: USERSPACE PROC CONTEXT A FORCEKILL RETURNED\r\n"
exec_fixture_forcekill_returned_message_end:
.align 2
exec_fixture_forcekill_command:
    .word 0xffffffff             /* ContextVerb::ForceKill */
    .ltorg
exec_fixture_end:
.equ EXEC_FIXTURE_SUCCESS_MESSAGE_SIZE, exec_fixture_success_message_end - exec_fixture_success_message
.equ EXEC_FIXTURE_FAILED_MESSAGE_SIZE, exec_fixture_failed_message_end - exec_fixture_failed_message
.equ EXEC_FIXTURE_FORCEKILL_MESSAGE_SIZE, exec_fixture_forcekill_message_end - exec_fixture_forcekill_message
.equ EXEC_FIXTURE_FORCEKILL_RETURNED_MESSAGE_SIZE, exec_fixture_forcekill_returned_message_end - exec_fixture_forcekill_returned_message
.equ EXEC_FIXTURE_SIZE, exec_fixture_end - exec_fixture_start
.size exec_fixture_start, exec_fixture_end - exec_fixture_start
