/* Guest threads on host pthreads. Each guest thread owns a FreeBSD-style TCB
 * (variant II: static TLS below the TCB). The loader rewrites the eboot's
 * `mov rax, fs:[0]` into `mov rax, gs:[0]`, so GS base = guest TCB while glibc
 * keeps FS. Priorities and affinity are recorded; VW_PS4_SCHEDULING=1 also applies them, as
 * the PS4's strict priority scheduler would: each of the 7 game cores is one host CPU and the
 * PS4 priority (256 highest .. 767 lowest) maps to the host thread priority, so threads a game
 * pins to one core with different priorities do not interleave (a game may rely on that
 * instead of locking).
 * Windows: GS is the TEB and cannot be moved. The guest TCB lives in a TLS slot of the TEB
 * instead, and the loader rewrites the load to `mov rax, gs:[0x1480+8*slot]` (TlsSlots),
 * the same 9-byte instruction with another displacement. */
#define _GNU_SOURCE
#include "runtime.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include <sched.h>
#include <setjmp.h>
#include <errno.h>
#include <unistd.h>
#ifdef _WIN32
#include <windows.h>
#else
#include <sys/syscall.h>
#include <sys/mman.h>
#include <asm/prctl.h>
#endif
#define ERR(n) ((int32_t)(UINT32_C(0x80020000)|(n)))
#define ATTR_MAGIC UINT32_C(0x41545452)
#define STACK_MARGIN (256*1024)
#define MIN_STACK (64*1024)
#define DEFAULT_STACK (1024*1024)
#define DEFAULT_PRIO 700

typedef void *(ABI *GuestEntry)(void *);
typedef struct ThreadAttr {
    uint32_t magic;
    int detached, policy, prio, inherit;
    uint64_t stack, guard, affinity;
    void *stack_addr; /* the running thread's stack, for attributes read from one */
    struct ThreadAttr *next;
} ThreadAttr;
typedef struct GuestThread {
    /* Guest-visible TCB is allocated separately; this is the ScePthread handle. */
    uint64_t *tcb;
    unsigned char *tls_block;
    pthread_t host;
    GuestEntry entry;
    void *argument, *result;
    ThreadAttr attr;
    char name[32];
    int detached, finished, joined, host_owned;
    int32_t id; /* scePthreadGetthreadid */
    int sched_prio; /* the creator's priority when the attribute inherits it, else 0 */
#ifdef _WIN32
    vw_jmp_buf exit_jump; /* no SEH unwinding through guest frames */
#else
    jmp_buf exit_jump;
#endif
    struct GuestThread *next;
} GuestThread;

static pthread_mutex_t lock=PTHREAD_MUTEX_INITIALIZER;
static ThreadAttr *attributes;
static GuestThread *threads;
static _Thread_local GuestThread *current;
static _Thread_local int32_t guest_errno;
static const unsigned char *tls_template;
static uint64_t tls_filesz, tls_memsz, tls_align=16;

/* Calls from the F1 debug window's Lua (gpu/shim/vw_lua.cpp) into game code. They run on a game
 * thread, not on the present thread: game code expects a game thread's TLS, and must not run
 * beside the game's own update (a call that creates a unit would race the unit lists). The pad
 * read (runtime_pad.c) drains them, one call per read. */
typedef ABI uint64_t (*GuestCall)(uint64_t,uint64_t,uint64_t,uint64_t,uint64_t,uint64_t);
enum { CALL_SLOTS=8, CALL_FREE=0, CALL_QUEUED, CALL_RUNNING, CALL_DONE };
static struct { int ticket, state; uint64_t fn, args[6], result; char thread[32]; } calls[CALL_SLOTS];
static int next_call_ticket=1;
static pthread_mutex_t call_lock=PTHREAD_MUTEX_INITIALIZER;

/* Queues fn(args[0..5]); returns a ticket, or -1 when the queue is full. A finished call nobody
 * collected (its script was reloaded) gives up its slot. */
int runtime_guest_call_submit(uint64_t fn, const uint64_t args[6]) {
    int ticket=-1, slot=-1;
    pthread_mutex_lock(&call_lock);
    for (int i=0; i<CALL_SLOTS && slot<0; i++) if (calls[i].state==CALL_FREE) slot=i;
    for (int i=0; i<CALL_SLOTS && slot<0; i++) if (calls[i].state==CALL_DONE) slot=i;
    if (slot>=0) {
        calls[slot].ticket=ticket=next_call_ticket++;
        calls[slot].fn=fn;
        memcpy(calls[slot].args,args,sizeof(calls[slot].args));
        calls[slot].state=CALL_QUEUED;
    }
    pthread_mutex_unlock(&call_lock);
    return ticket;
}

/* 1: done (result and the name of the thread it ran on are filled in, the ticket is used up);
 * 0: not yet; -1: unknown ticket. */
int runtime_guest_call_poll(int ticket, uint64_t *result, char *thread, size_t size) {
    int r=-1;
    pthread_mutex_lock(&call_lock);
    for (int i=0; i<CALL_SLOTS; i++) {
        if (calls[i].state==CALL_FREE || calls[i].ticket!=ticket) continue;
        r=0;
        if (calls[i].state==CALL_DONE) {
            if (result) *result=calls[i].result;
            if (thread && size) snprintf(thread,size,"%s",calls[i].thread);
            calls[i].state=CALL_FREE;
            r=1;
        }
        break;
    }
    pthread_mutex_unlock(&call_lock);
    return r;
}

void runtime_guest_calls_drain(void) {
    static int logged;
    int slot=-1;
    uint64_t fn=0, a[6];
    pthread_mutex_lock(&call_lock);
    for (int i=0; i<CALL_SLOTS && slot<0; i++) {
        if (calls[i].state!=CALL_QUEUED) continue;
        slot=i; fn=calls[i].fn; memcpy(a,calls[i].args,sizeof(a));
        calls[i].state=CALL_RUNNING;
    }
    pthread_mutex_unlock(&call_lock);
    if (slot<0) return;
    const char *name=current && current->name[0] ? current->name : "(not a game thread)";
    if (!logged) { logged=1; printf("Runtime: F1 window calls into the game run on thread %s\n",name); fflush(stdout); }
    uint64_t r=((GuestCall)(uintptr_t)fn)(a[0],a[1],a[2],a[3],a[4],a[5]);
    pthread_mutex_lock(&call_lock);
    calls[slot].result=r;
    snprintf(calls[slot].thread,sizeof(calls[slot].thread),"%s",name);
    calls[slot].state=CALL_DONE;
    pthread_mutex_unlock(&call_lock);
}
static size_t created, joined_count, exited;

void runtime_set_main_tls(const void *data,uint64_t filesz,uint64_t memsz,uint64_t align) {
    tls_template=data; tls_filesz=filesz; tls_memsz=memsz; tls_align=align ? align : 16;
}
static uint64_t tls_offset(void) { return (tls_memsz+tls_align-1)&~(tls_align-1); }
#ifdef _WIN32
/* TEB TlsSlots[64] start at gs:0x1480; slots 64+ live elsewhere and cannot be used. */
static DWORD tls_slot=TLS_OUT_OF_INDEXES;
uint32_t runtime_thread_tcb_offset(void) {
    if (tls_slot==TLS_OUT_OF_INDEXES) {
        tls_slot=TlsAlloc();
        if (tls_slot>=64) { fprintf(stderr,"STOP: no TEB TLS slot below 64 (got %lu)\n",tls_slot); exit(21); }
    }
    return 0x1480+8*(uint32_t)tls_slot;
}
static void set_gs(void *base) {
    runtime_thread_tcb_offset();
    if (!TlsSetValue(tls_slot,base)) { fprintf(stderr,"STOP: TlsSetValue failed (%lu)\n",GetLastError()); exit(21); }
}
#define tls_block_alloc(size) _aligned_malloc(size,64)
#else
static void set_gs(void *base) {
    if (syscall(SYS_arch_prctl,ARCH_SET_GS,(unsigned long)base)) { perror("STOP: arch_prctl(ARCH_SET_GS)"); exit(21); }
}
#define tls_block_alloc(size) aligned_alloc(64,size)
#endif
/* Build TCB/static TLS for the calling host thread and point GS at it. */
static void attach(GuestThread *t) {
    uint64_t offset=tls_offset();
    size_t total=offset+256;
    unsigned char *block=tls_block_alloc((total+63)&~(size_t)63);
    if (!block) { fputs("Cannot allocate guest TLS\n",stderr); exit(1); }
    memset(block,0,total);
    if (tls_filesz) memcpy(block,tls_template,tls_filesz);
    uint64_t *tcb=(uint64_t *)(block+offset);
    static uint64_t dtv[3];
    tcb[0]=(uint64_t)(uintptr_t)tcb;         /* tcb_self */
    tcb[1]=(uint64_t)(uintptr_t)dtv;         /* tcb_dtv (static module only) */
    tcb[2]=(uint64_t)(uintptr_t)t;           /* tcb_thread */
    t->tls_block=block; t->tcb=tcb;
    static int32_t next_id=1;
    t->id=__atomic_fetch_add(&next_id,1,__ATOMIC_RELAXED);
    set_gs(tcb);
    current=t;
}
static GuestThread *new_thread(void) {
    GuestThread *t=calloc(1,sizeof(*t));
    if (!t) return NULL;
    t->attr=(ThreadAttr){.magic=ATTR_MAGIC,.policy=1,.prio=DEFAULT_PRIO,.stack=DEFAULT_STACK,.affinity=0x7f};
    return t;
}
static void publish(GuestThread *t) {
    pthread_mutex_lock(&lock); t->next=threads; threads=t; pthread_mutex_unlock(&lock);
}
/* Host threads that call into guest code without being created by the guest
 * (the main thread, test threads) get a record on first use. */
GuestThread *runtime_thread_current(void) {
    if (current) return current;
    GuestThread *t=new_thread();
    if (!t) { fputs("Cannot allocate guest thread\n",stderr); exit(1); }
    t->host=pthread_self(); t->host_owned=1;
    snprintf(t->name,sizeof(t->name),"host");
    attach(t); publish(t);
    return t;
}
/* Host threads that call guest code (HLE decoders invoking guest callbacks) need
 * a TCB/TLS like guest threads; the record lives until process exit. */
void runtime_thread_attach_host(const char *name) {
    GuestThread *t=runtime_thread_current();
    snprintf(t->name,sizeof(t->name),"%s",name ? name : "host");
}
void runtime_thread_attach_main(void) {
    GuestThread *t=runtime_thread_current();
    snprintf(t->name,sizeof(t->name),"main");
}
/* Id and name of the calling guest thread (diagnostics in the GPU library); -1 and "" for a
 * thread without a record, which is not given one here. */
int runtime_thread_current_info(char *name, size_t size) {
    if (size) name[0]=0;
    if (!current) return -1;
    if (size) snprintf(name,size,"%s prio %d aff %#llx",current->name,current->attr.prio,
                       (unsigned long long)current->attr.affinity);
    return current->id;
}
static GuestThread *find_thread(void *handle) {
    GuestThread *found=NULL;
    pthread_mutex_lock(&lock);
    for (GuestThread *t=threads;t;t=t->next) if (t==handle) { found=t; break; }
    pthread_mutex_unlock(&lock);
    return found;
}
static ThreadAttr *find_attr(ThreadAttr **slot) {
    if (!slot || !*slot) return NULL;
    ThreadAttr *found=NULL;
    pthread_mutex_lock(&lock);
    for (ThreadAttr *a=attributes;a;a=a->next) if (a==*slot && a->magic==ATTR_MAGIC) { found=a; break; }
    pthread_mutex_unlock(&lock);
    return found;
}

static ABI void *thread_self(void) { return runtime_thread_current(); }
static ABI int32_t *guest_error(void) { return &guest_errno; }
int32_t *runtime_errno(void) { return &guest_errno; }

static ABI int32_t attr_init(ThreadAttr **out) {
    if (!out) return ERR(22);
    ThreadAttr *a=calloc(1,sizeof(*a));
    if (!a) return ERR(12);
    *a=(ThreadAttr){.magic=ATTR_MAGIC,.policy=1,.prio=DEFAULT_PRIO,.inherit=4,.stack=DEFAULT_STACK,.guard=4096,.affinity=0x7f};
    pthread_mutex_lock(&lock); a->next=attributes; attributes=a; pthread_mutex_unlock(&lock);
    *out=a; return 0;
}
static ABI int32_t attr_destroy(ThreadAttr **slot) {
    ThreadAttr *a=find_attr(slot);
    if (!a) return ERR(22);
    pthread_mutex_lock(&lock);
    ThreadAttr **link=&attributes;
    while (*link!=a) link=&(*link)->next;
    *link=a->next; a->magic=0;
    pthread_mutex_unlock(&lock);
    free(a); *slot=NULL; return 0;
}
static ABI int32_t attr_get(void *thread,ThreadAttr **out) {
    ThreadAttr *a=find_attr(out);
    if (!a || !thread) return ERR(22);
    GuestThread *t=find_thread(thread);
    if (!t) return ERR(3);
    ThreadAttr *next=a->next;
    *a=t->attr; a->magic=ATTR_MAGIC; a->next=next;
    a->detached=t->detached;
#ifndef _WIN32
    pthread_attr_t host;
    if (!pthread_getattr_np(t->host,&host)) {
        size_t size=0;
        pthread_attr_getstack(&host,&a->stack_addr,&size);
        if (size) a->stack=size;
        pthread_attr_destroy(&host);
    }
#endif
    return 0;
}
static ABI int32_t attr_get_stack_range(ThreadAttr **slot,void **addr,uint64_t *size) {
    ThreadAttr *a=find_attr(slot);
    if (!a || !addr || !size) return ERR(22);
    *addr=a->stack_addr; *size=a->stack; return 0;
}
static ABI int32_t thread_get_id(void) { return runtime_thread_current()->id; }
static ABI int32_t attr_set_stack(ThreadAttr **slot,uint64_t size) {
    ThreadAttr *a=find_attr(slot);
    if (!a || size<16384) return ERR(22);
    a->stack=size; return 0;
}
static ABI int32_t attr_get_stack(ThreadAttr **slot,uint64_t *size) {
    ThreadAttr *a=find_attr(slot);
    if (!a || !size) return ERR(22);
    *size=a->stack; return 0;
}
static ABI int32_t attr_set_detach(ThreadAttr **slot,int state) {
    ThreadAttr *a=find_attr(slot);
    if (!a || (state!=0 && state!=1)) return ERR(22);
    a->detached=state; return 0;
}
static ABI int32_t attr_get_detach(ThreadAttr **slot,int *state) {
    ThreadAttr *a=find_attr(slot);
    if (!a || !state) return ERR(22);
    *state=a->detached; return 0;
}
static ABI int32_t attr_set_policy(ThreadAttr **slot,int policy) {
    ThreadAttr *a=find_attr(slot);
    if (!a || policy<1 || policy>3) return ERR(22);
    a->policy=policy; return 0;
}
static ABI int32_t attr_set_inherit(ThreadAttr **slot,int inherit) {
    ThreadAttr *a=find_attr(slot);
    if (!a || (inherit!=0 && inherit!=4)) return ERR(22);
    a->inherit=inherit; return 0;
}
static ABI int32_t attr_set_param(ThreadAttr **slot,const int *param) {
    ThreadAttr *a=find_attr(slot);
    if (!a || !param) return ERR(22);
    a->prio=*param; return 0;
}
static ABI int32_t attr_get_param(ThreadAttr **slot,int *param) {
    ThreadAttr *a=find_attr(slot);
    if (!a || !param) return ERR(22);
    *param=a->prio; return 0;
}
static ABI int32_t attr_set_affinity(ThreadAttr **slot,uint64_t mask) {
    ThreadAttr *a=find_attr(slot);
    if (!a) return ERR(22);
    a->affinity=mask; return 0;
}
static ABI int32_t attr_affinity(ThreadAttr **slot,uint64_t *mask) {
    ThreadAttr *a=find_attr(slot);
    if (!a || !mask) return ERR(22);
    *mask=a->affinity; return 0;
}
static ABI int32_t attr_set_guard(ThreadAttr **slot,uint64_t size) {
    ThreadAttr *a=find_attr(slot);
    if (!a) return ERR(22);
    a->guard=size; return 0;
}

/* Linux thread names hold 15 characters; longer ones would be rejected. */
static void set_host_name(const char *name) {
    char host[16]={0};
    memcpy(host,name,strnlen(name,sizeof(host)-1));
    pthread_setname_np(pthread_self(),host);
}
#ifdef _WIN32
#define exit_setjmp(t) vw_setjmp((t)->exit_jump)
#define exit_longjmp(t) vw_longjmp((t)->exit_jump,1)
#else
#define exit_setjmp(t) setjmp((t)->exit_jump)
#define exit_longjmp(t) longjmp((t)->exit_jump,1)
#endif
/* _sceKernelSetThreadDtors: newer SDK libcs register their thread-local destructor routine;
 * the kernel calls it as each thread finishes. */
typedef ABI void (*GuestDtors)(void);
static GuestDtors thread_dtors;
static ABI int32_t set_thread_dtors(GuestDtors dtors) { thread_dtors=dtors; return 0; }
/* The thread-atexit bookkeeping of the same libcs: nothing to account for here. */
static ABI int32_t thread_atexit_ok(void) { return 0; }
/* ---- PS4 scheduling (VW_PS4_SCHEDULING=1) ---- */
static int scheduling_enabled(void) {
    static int enabled=-1;
    if (enabled<0) { const char *v=getenv("VW_PS4_SCHEDULING"); enabled=v && *v=='1'; }
    return enabled;
}
/* The priority a thread runs at: its attribute's, or its creator's when inherited. */
static int effective_prio(const GuestThread *t) { return t->sched_prio ? t->sched_prio : t->attr.prio; }
static long host_cpus(void) {
#ifdef _WIN32
    long cpus=(long)GetActiveProcessorCount(ALL_PROCESSOR_GROUPS);
#else
    long cpus=sysconf(_SC_NPROCESSORS_ONLN);
#endif
    return cpus>64 ? 64 : cpus;
}
/* PS4 core i (bit i, cores 0-6) runs on host CPU i*N/7. */
static uint64_t host_mask(uint64_t mask) {
    const long cpus=host_cpus();
    mask&=0x7f;
    if (cpus<7 || !mask) return 0;
    uint64_t host=0;
    for (int core=0;core<7;++core) if (mask>>core&1) host|=UINT64_C(1)<<(core*cpus/7);
    return host;
}
static void apply_scheduling(GuestThread *t,int self) {
    if (!scheduling_enabled()) return;
    const uint64_t mask=host_mask(t->attr.affinity);
    const int prio=effective_prio(t);
#ifdef _WIN32
    HANDLE h=self ? GetCurrentThread() : (HANDLE)pthread_gethandle(t->host);
    if (!h) return;
    if (mask && !SetThreadAffinityMask(h,(DWORD_PTR)mask))
        printf("Runtime: thread '%s': host affinity %#llx not applied\n",t->name,(unsigned long long)mask);
    const int level=prio<=300 ? THREAD_PRIORITY_HIGHEST : prio<=500 ? THREAD_PRIORITY_ABOVE_NORMAL :
                    prio<=700 ? THREAD_PRIORITY_NORMAL : prio<=740 ? THREAD_PRIORITY_BELOW_NORMAL :
                    THREAD_PRIORITY_LOWEST;
    if (!SetThreadPriority(h,level)) printf("Runtime: thread '%s': host priority not applied\n",t->name);
#else
    if (mask) {
        cpu_set_t set; CPU_ZERO(&set);
        for (int cpu=0;cpu<64;++cpu) if (mask>>cpu&1) CPU_SET(cpu,&set);
        pthread_setaffinity_np(self ? pthread_self() : t->host,sizeof(set),&set);
    }
    (void)prio; /* Linux: real-time priorities need privileges; affinity only */
#endif
}
static int sched_logs;
static void log_scheduling(const GuestThread *t,const char *what) {
    if (__atomic_fetch_add(&sched_logs,1,__ATOMIC_RELAXED)>=200) return;
    printf("Runtime: thread '%s' (id %d) %s: prio %d%s, policy %d, affinity %#llx\n",t->name,t->id,what,
           effective_prio(t),t->sched_prio ? " (inherited)" : "",t->attr.policy,(unsigned long long)t->attr.affinity);
}
static void *host_start(void *p) {
    GuestThread *t=p;
    attach(t);
    apply_scheduling(t,1);
    set_host_name(t->name);
    if (!exit_setjmp(t)) t->result=t->entry(t->argument);
    if (thread_dtors) thread_dtors();
    runtime_thread_keys_cleanup();
    pthread_mutex_lock(&lock); t->finished=1; ++exited; pthread_mutex_unlock(&lock);
    return t->result;
}
static int32_t create(GuestThread **out,ThreadAttr **attr_slot,GuestEntry entry,void *argument,const char *name) {
    if (!out || !entry) return ERR(22);
    ThreadAttr *a=NULL;
    if (attr_slot && !(a=find_attr(attr_slot))) return ERR(22);
    GuestThread *t=new_thread();
    if (!t) return ERR(12);
    if (a) { t->attr=*a; t->attr.next=NULL; }
    t->entry=entry; t->argument=argument; t->detached=t->attr.detached;
    /* PTHREAD_INHERIT_SCHED (4): the new thread runs at its creator's priority. */
    if (t->attr.inherit==4 && current) t->sched_prio=effective_prio(current);
    snprintf(t->name,sizeof(t->name),"%s",name ? name : "guest");
    pthread_attr_t host;
    pthread_attr_init(&host);
    uint64_t stack=t->attr.stack<MIN_STACK ? MIN_STACK : t->attr.stack;
    /* Stacks below 1 TiB as on PS4; guest code may pack stack addresses. */
    size_t stack_bytes=(size_t)stack+STACK_MARGIN;
#ifdef _WIN32
    /* Windows places the stack itself (low: no high-entropy ASLR) and commits all of it:
     * guest code has no stack probes and would step over the guard page. */
    pthread_attr_setstacksize(&host,stack_bytes);
#else
    void *stack_memory=runtime_low_map(stack_bytes,PROT_READ|PROT_WRITE);
    if (stack_memory) pthread_attr_setstack(&host,stack_memory,stack_bytes);
    else pthread_attr_setstacksize(&host,stack_bytes);
#endif
    publish(t);
    /* Publish the handle before the thread can run and inspect itself. */
    *out=t;
    int e=pthread_create(&t->host,&host,host_start,t);
    pthread_attr_destroy(&host);
    if (e) { fprintf(stderr,"STOP: host pthread_create failed: %d\n",e); exit(21); }
    if (t->detached) pthread_detach(t->host);
    pthread_mutex_lock(&lock); ++created; pthread_mutex_unlock(&lock);
    printf("Runtime: guest thread '%s' created (stack=%llu, prio=%d)\n",t->name,(unsigned long long)stack,t->attr.prio);
    log_scheduling(t,"scheduling");
    return 0;
}
static ABI int32_t thread_create(GuestThread **out,ThreadAttr **attr,GuestEntry entry,void *argument,const char *name) {
    return create(out,attr,entry,argument,name);
}
static ABI int32_t thread_join(GuestThread *t,void **result) {
    if (!find_thread(t) || t->host_owned) return ERR(3);
    if (t==current) return ERR(11);
    if (t->detached || t->joined) return ERR(22);
    t->joined=1;
    void *value=NULL;
    int e=pthread_join(t->host,&value);
    if (e) { fprintf(stderr,"STOP: host pthread_join failed: %d\n",e); exit(21); }
    if (result) *result=t->result;
    pthread_mutex_lock(&lock); ++joined_count; pthread_mutex_unlock(&lock);
    return 0;
}
static ABI int32_t thread_detach(GuestThread *t) {
    if (!find_thread(t)) return ERR(3);
    if (t->detached) return ERR(22);
    t->detached=1;
    if (!t->host_owned) pthread_detach(t->host);
    return 0;
}
static ABI __attribute__((noreturn)) void thread_exit(void *value) {
    GuestThread *t=runtime_thread_current();
    if (t->host_owned) { fputs("STOP: pthread_exit on host-owned/main thread\n",stderr); exit(21); }
    t->result=value;
    /* No host unwinder: guest frames have no registered FDEs. */
    exit_longjmp(t);
}
static ABI int32_t thread_yield(void) { sched_yield(); return 0; }
static ABI int32_t thread_get_prio(GuestThread *t,int *prio) {
    if (!find_thread(t)) return ERR(3);
    if (!prio) return ERR(22);
    *prio=t->attr.prio; return 0;
}
static ABI int32_t thread_set_prio(GuestThread *t,int prio) {
    if (!find_thread(t)) return ERR(3);
    t->attr.prio=prio; t->sched_prio=0;
    log_scheduling(t,"priority set");
    apply_scheduling(t,t==current);
    return 0;
}
static ABI int32_t thread_set_affinity(GuestThread *t,uint64_t mask) {
    if (!find_thread(t)) return ERR(3);
    t->attr.affinity=mask;
    log_scheduling(t,"affinity set");
    apply_scheduling(t,t==current);
    return 0;
}
static ABI int32_t thread_get_affinity(GuestThread *t,uint64_t *mask) {
    if (!find_thread(t)) return ERR(3);
    if (!mask) return ERR(22);
    *mask=t->attr.affinity; return 0;
}
static ABI int32_t thread_rename(GuestThread *t,const char *name) {
    if (!find_thread(t)) return ERR(3);
    if (!name) return ERR(22);
    snprintf(t->name,sizeof(t->name),"%s",name);
    if (t==current) set_host_name(t->name);
    return 0;
}
static ABI int32_t thread_equal(GuestThread *a,GuestThread *b) { return a==b; }
static ABI int32_t thread_get_name(GuestThread *t,char *name) {
    if (!find_thread(t)) return ERR(3);
    if (!name) return ERR(22);
    memcpy(name,t->name,sizeof(t->name));
    return 0;
}

/* POSIX (libScePosix) variants return positive errno values. */
static int32_t posix(int32_t r) { return r ? (int32_t)((uint32_t)r&0xffff) : 0; }
static ABI int32_t posix_attr_init(ThreadAttr **a) { return posix(attr_init(a)); }
static ABI int32_t posix_attr_destroy(ThreadAttr **a) { return posix(attr_destroy(a)); }
static ABI int32_t posix_attr_set_detach(ThreadAttr **a,int s) { return posix(attr_set_detach(a,s)); }
static ABI int32_t posix_attr_set_stack(ThreadAttr **a,uint64_t s) { return posix(attr_set_stack(a,s)); }
static ABI int32_t posix_attr_set_param(ThreadAttr **a,const int *p) { return posix(attr_set_param(a,p)); }
static ABI int32_t posix_create(GuestThread **t,ThreadAttr **a,GuestEntry e,void *arg) { return posix(create(t,a,e,arg,"posix")); }
static ABI int32_t posix_create_name(GuestThread **t,ThreadAttr **a,GuestEntry e,void *arg,const char *name) { return posix(create(t,a,e,arg,name)); }
static ABI int32_t posix_join(GuestThread *t,void **r) { return posix(thread_join(t,r)); }

uintptr_t runtime_thread_resolve(const char *name) {
    static const struct { const char *nid; void *fn; } table[]={
        {"aI+OeCz8xrQ#libkernel",thread_self}, {"EotR8a3ASf4#libkernel",thread_self},
        {"9BcDykPmo1I#libkernel",guest_error},
        {"nsYoNRywwNg#libkernel",attr_init}, {"62KCwEMmzcM#libkernel",attr_destroy},
        {"x1X76arYMxU#libkernel",attr_get}, {"8+s5BzZjxSg#libkernel",attr_affinity},
        {"UTXzJbWhhTE#libkernel",attr_set_stack}, {"-Wreprtu0Qs#libkernel",attr_set_detach},
        {"4+h9EzwKF4I#libkernel",attr_set_policy}, {"DzES9hQF4f4#libkernel",attr_set_param},
        {"3qxgM4ezETA#libkernel",attr_set_affinity}, {"eXbUSpEaTsA#libkernel",attr_set_inherit},
        {"JaRMy+QcpeU#libkernel",attr_get_detach}, {"-fA+7ZlGDQs#libkernel",attr_get_stack},
        {"FXPWHNk8Of0#libkernel",attr_get_param}, {"El+cQ20DynU#libkernel",attr_set_guard},
        {"6UgtwV+0zb4#libkernel",thread_create}, {"onNY9Byn-W8#libkernel",thread_join},
        {"4qGrR6eoP9Y#libkernel",thread_detach}, {"3kg7rT0NQIs#libkernel",thread_exit},
        {"T72hz6ffq08#libkernel",thread_yield}, {"1tKyG7RlMJo#libkernel",thread_get_prio},
        {"W0Hpm2X0uPE#libkernel",thread_set_prio}, {"bt3CTBKmGyI#libkernel",thread_set_affinity}, {"rcrVFJsQWRY#libkernel",thread_get_affinity},
        {"GBUY7ywdULE#libkernel",thread_rename}, {"3PtV6p3QNX4#libkernel",thread_equal},
        {"wtkt-teR1so#libkernel",posix_attr_init}, {"zHchY8ft5pk#libkernel",posix_attr_destroy},
        {"E+tyo3lp5Lw#libkernel",posix_attr_set_detach}, {"2Q0z6rnBrTE#libkernel",posix_attr_set_stack},
        {"euKRgm0Vn2M#libkernel",posix_attr_set_param}, {"OxhIB8LB-PQ#libkernel",posix_create},
        {"Jmi+9w9u0E4#libkernel",posix_create_name}, {"h9CcP3J0oVM#libkernel",posix_join},
        {"FJrT5LuUBAU#libkernel",thread_exit}, {"How7B8Oet6k#libkernel",thread_get_name},
        {"rNhWz+lvOMU#libkernel",set_thread_dtors}, {"-quPa4SEJUw#libkernel",attr_get_stack_range},
        {"EI-5-jlq2dE#libkernel",thread_get_id}, {"pB-yGZ2nQ9o#libkernel",thread_atexit_ok},
        {"WhCc1w3EhSI#libkernel",thread_atexit_ok}, {"Tz4RNUCBbGI#libkernel",thread_atexit_ok},
        {"8OnWXlgQlvo#libkernel",thread_atexit_ok},
    };
    for (size_t i=0;i<sizeof(table)/sizeof(*table);++i)
        if (!strcmp(name,table[i].nid)) return (uintptr_t)table[i].fn;
    return 0;
}
#ifdef _WIN32
/* VW_HANG_DUMP: where every live guest thread is (rip + frame-pointer chain). */
void runtime_thread_dump(void) {
    pthread_mutex_lock(&lock);
    fputs("Thread dump:\n",stderr);
    for (GuestThread *t=threads;t;t=t->next) {
        if (t->finished || pthread_equal(t->host,pthread_self())) continue;
        HANDLE h=pthread_gethandle(t->host);
        if (!h || SuspendThread(h)==(DWORD)-1) continue;
        CONTEXT c={.ContextFlags=CONTEXT_FULL};
        char where[MAX_PATH+64];
        if (GetThreadContext(h,&c)) {
            runtime_describe_address(where,sizeof(where),(uintptr_t)c.Rip);
            fprintf(stderr,"  [%s] %s\n",t->name,where);
            /* Host frames (ntdll, winpthreads, runtime) have unwind data; guest frames do
             * not, so the walk continues along the frame-pointer chain from there. */
            for (int depth=0;depth<16;++depth) {
                DWORD64 base=0;
                PRUNTIME_FUNCTION entry=RtlLookupFunctionEntry(c.Rip,&base,NULL);
                if (!entry) break;
                void *data=NULL; DWORD64 frame=0;
                RtlVirtualUnwind(UNW_FLAG_NHANDLER,base,c.Rip,entry,&c,&data,&frame,NULL);
                if (!c.Rip) break;
                runtime_describe_address(where,sizeof(where),(uintptr_t)c.Rip);
                fprintf(stderr,"      ~%d %s\n",depth,where);
            }
            uintptr_t rbp=(uintptr_t)c.Rbp;
            for (int depth=0;depth<12 && rbp;++depth) {
                uintptr_t frame[2]; SIZE_T got=0;
                if (!ReadProcessMemory(GetCurrentProcess(),(void *)rbp,frame,sizeof(frame),&got) || got!=sizeof(frame) || frame[0]<=rbp) break;
                runtime_describe_address(where,sizeof(where),frame[1]);
                fprintf(stderr,"      #%d %s\n",depth,where);
                rbp=frame[0];
            }
        }
        ResumeThread(h);
    }
    pthread_mutex_unlock(&lock);
    fflush(stderr);
}
#endif
void runtime_thread_report(void) {
    pthread_mutex_lock(&lock);
    printf("Runtime: guest threads created=%zu, exited=%zu, joined=%zu\n",created,exited,joined_count);
    pthread_mutex_unlock(&lock);
}

