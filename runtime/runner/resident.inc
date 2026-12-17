/* Shared implementation for NDJSON and native plans. Included by opennpu_chain.c
 * to reuse the exact audit parser, program verifier, memory ABI and board guards. */
#include "opennpu_hal.h"
#include <signal.h>
#ifdef OPENNPU_USE_EVP
#include <openssl/evp.h>
#endif

#define RES_MAX_LINE (1024U * 1024U)
#define RES_ID 192
#define RES_MAX_RUNS 1000000U
#define JSON_BOOL(x) ((x) ? "true" : "false")

/* Defer cancellation until the current bounded HAL transaction has returned.
 * Never let a default-terminating signal abandon an armed DMA. */
static volatile sig_atomic_t resident_stop_requested;

static void resident_request_stop(int signo) {
    (void)signo;
    resident_stop_requested = 1;
}

typedef struct {
    char keys[20][48];
    const char *val[20];
    size_t n;
} object_t;

/* Validate complete tokens before consuming any effects. Never match fields
 * by substring (e.g. a nested tag must not override the outer tag). */
static const char *field(const object_t *obj, const char *key) {
    for (size_t i=0; i<obj->n; i++)
        if (!strcmp(obj->keys[i],key)) return obj->val[i];
    return NULL;
}

static bool object(const char **cursor, object_t *obj) {
    const char *p=*cursor;
    skip_ws(&p);
    if (*p++!='{') return false;
    obj->n=0;
    for (;;) {
        skip_ws(&p);
        size_t n=obj->n;
        if (n==20 || !parse_json_string(&p,obj->keys[n],sizeof obj->keys[n]) ||
            field(obj,obj->keys[n])) return false;
        skip_ws(&p);
        if (*p++!=':') return false;
        skip_ws(&p);
        obj->val[obj->n++]=p;
        if (!skip_json_value(&p,1)) return false;
        skip_ws(&p);
        if (*p=='}') break;
        if (*p++!=',') return false;
    }
    *cursor=p+1;
    return true;
}

static bool document(const char *p, object_t *obj) {
    if (!object(&p,obj)) return false;
    skip_ws(&p);
    return !*p;
}

static bool string_field(const object_t *j,const char *key,char *dst,size_t cap) {
    const char *v=field(j,key);
    return v && parse_json_string(&v,dst,cap) && dst[0];
}

static bool number(const object_t *j,const char *key,uint64_t fallback,
                   uint64_t max,uint64_t *out) {
    const char *v=field(j,key);
    *out=fallback;
    return (!v || parse_json_u64_token(&v,out)) && *out<=max;
}

static bool boolean(const object_t *j,const char *key,bool fallback,bool *out) {
    const char *v=field(j,key);
    if (!v) *out=fallback;
    else if (!strncmp(v,"true",4)) *out=true;
    else if (!strncmp(v,"false",5)) *out=false;
    else return false;
    return true;
}

static const char *array_field(const object_t *j,const char *key) {
    const char *p=field(j,key);
    if (!p || *p++!='[') return NULL;
    skip_ws(&p);
    return p;
}

static bool array_next(const char **p, object_t *item) {
    if (!object(p,item)) return false;
    skip_ws(p);
    if (**p==',') { (*p)++; skip_ws(p); }
    return true;
}

static bool stage_name(const object_t *obj,char id[RES_ID]) {
    return string_field(obj,"stage_id",id,RES_ID) &&
           strspn(id,"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-/:@+")==strlen(id);
}

static double now_ms(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC,&t)!=0) return 0;
    return t.tv_sec*1000.0+t.tv_nsec/1e6;
}

static bool resident_hash(const uint8_t *data,size_t n,char hex[65]) {
#ifdef OPENNPU_USE_EVP
    uint8_t buf[EVP_MAX_MD_SIZE];
    unsigned len=0;
    if (!EVP_Digest(data,n,buf,&len,EVP_sha256(),NULL) || len!=32) return false;
    for (unsigned i=0;i<len;i++) snprintf(hex+i*2,3,"%02x",buf[i]);
#else
    opennpu_sha256_hex(data,n,hex);
#endif
    return true;
}

typedef struct resident_stage {
    char id[RES_ID], task_sha[65], image[PATH_MAX], task[PATH_MAX];
    task_meta_t meta;
    u64_span_t cmd[512];
    uint32_t ncmd, ro;
    hw_ctx_t mem; /* owns a private mem fd and slot mappings, never owns UIO */
    uint64_t touch, runs;
    bool pinned; /* outputs needed by this or a later consumer */
    struct resident_stage *next;
} stage_t;

typedef struct {
    const run_opts_t *opt;
    hw_ctx_t board;
    char boot_id[64], base[PATH_MAX];
    int lock;
    bool stopped, poisoned, planned;
    stage_t *stages;
    double mhz;
    uint64_t used, peak, budget, clock, hits, misses, evictions, cycles, loads, runs;
    uint64_t upload, dirty, download, unloads;
    uint64_t sync_to_device, sync_to_cpu;
} cache_t;

static bool path_field(cache_t *c,const object_t *j,const char *key,char out[PATH_MAX]) {
    char s[PATH_MAX];
    if (!string_field(j,key,s,sizeof s) || strpbrk(s,"\r\n")) return false;
    int n=snprintf(out,PATH_MAX,"%s%s",s[0]=='/' ? "" : c->base,s);
    return n>0 && n<PATH_MAX;
}

static stage_t *lookup(cache_t *c,const char *id) {
    for (stage_t *s=c->stages;s;s=s->next)
        if (!strcmp(s->id,id)) return s;
    return NULL;
}

static bool release_stage(cache_t *c,stage_t *s) {
    if (!s || !s->mem.dma_quiescent || c->poisoned) return false;
    stage_t **p=&c->stages;
    while (*p && *p!=s) p=&(*p)->next;
    if (!*p) return false;
    *p=s->next;
    c->used-=s->mem.slots.count*OPENNPU_SEG_SIZE;
    bool ok=hw_close(&s->mem);
    free(s);
    if (!ok) c->poisoned=true;
    return ok;
}

static bool unload_all(cache_t *c) {
    while (c->stages)
        if (!release_stage(c,c->stages)) return false;
    return true;
}

/* The client knows the remaining graph. Recompute the pin set on each
 * load and validate its cost before any destructive eviction. */
static bool pin_producers(cache_t *c,const object_t *req,uint64_t bytes) {
    for (stage_t *s=c->stages;s;s=s->next) s->pinned=c->planned;
    if (field(req,"pinned_stages")) {
        const char *p=array_field(req,"pinned_stages");
        if (!p) return false;
        while (*p!=']') {
            char id[RES_ID];
            if (!parse_json_string(&p,id,sizeof id)) return false;
            stage_t *s=lookup(c,id);
            if (!s || !s->runs) return false;
            s->pinned=true;
            skip_ws(&p);
            if (*p==',') {
                p++;
                skip_ws(&p);
            } else if (*p!=']') return false;
        }
    }
    for (stage_t *s=c->stages;s;s=s->next)
        if (s->pinned) bytes+=s->mem.slots.count*OPENNPU_SEG_SIZE;
    if (bytes<=c->budget) return true;
    fprintf(stderr,"live stages require --max-resident-mb of at least %" PRIu64 " MiB\n",bytes>>20);
    return false;
}

static bool make_room(cache_t *c,uint64_t bytes) {
    while (c->used+bytes>c->budget) {
        if (c->planned) return false; /* native plan pins all dependencies */
        stage_t *old=NULL;
        for (stage_t *s=c->stages;s;s=s->next)
            if (!s->pinned && (!old || s->touch<old->touch)) old=s;
        if (!release_stage(c,old)) return false;
        c->evictions++;
    }
    return true;
}

static bool sync_range(cache_t *c,hw_ctx_t *mem,uint64_t addr,uint64_t bytes,uint32_t dir) {
    while (bytes) {
        uint32_t off=addr&OPENNPU_SEG_MASK;
        uint32_t len=(uint32_t)(OPENNPU_SEG_SIZE-off);
        if (len>bytes) len=(uint32_t)bytes;
        if (hw_sync_slot(mem,(uint32_t)(addr>>OPENNPU_SEG_SHIFT),dir,off,len)) return false;
        if (dir==OPENNPU_SYNC_TO_DEVICE) c->sync_to_device++;
        else if (dir==OPENNPU_SYNC_TO_CPU) c->sync_to_cpu++;
        else return false;
        addr+=len;
        bytes-=len;
    }
    return true;
}

static bool allocate_stage(cache_t *c,stage_t *s,uint32_t count,uint8_t **image) {
    hw_ctx_t *h=&s->mem;
    struct opennpu_alloc_req req={.num_slots=count,.ro_slots=s->ro,.pa_w=c->opt->pa_w};
    if (h->mock) {
        /* In mock mode the verified input buffer is itself the backing store.
         * The final slot's unused padding is never addressable by a patch. */
        h->m_arena_sz=s->meta.image_bytes;
        h->m_arena=*image;
        *image=NULL;
        h->slots.count=count;
        h->slots.pa_w=req.pa_w;
    } else {
        h->mem_fd=open(c->opt->mem_dev_path,O_RDWR|O_CLOEXEC);
        if (h->mem_fd<0 || ioctl(h->mem_fd,OPENNPU_MEM_IOC_ALLOC,&req)) return false;
        h->mem_allocated=true;
        if (req.allocated_slots!=count || ioctl(h->mem_fd,OPENNPU_MEM_IOC_GET_SLOTS,&h->slots) ||
            h->slots.count!=count || h->slots.pa_w!=req.pa_w) return false;
    }
    for (uint32_t i=0;i<count;i++) {
        struct opennpu_slot_info *slot=&h->slots.slots[i];
        if (h->mock) {
            slot->phys_addr=HIGH_DDR_BASE+((c->loads%128)*256+i)*OPENNPU_SEG_SIZE;
            slot->slot_idx=i;
            slot->flags=(i<s->ro) ? OPENNPU_SLOT_FLAG_RO : 0;
            slot->dma_addr=slot->phys_addr;
            slot->pool_kind=OPENNPU_POOL_HIGH_DDR;
        } else {
            h->slot_maps[i]=mmap(NULL,OPENNPU_SEG_SIZE,PROT_READ|PROT_WRITE,MAP_SHARED,
                                 h->mem_fd,(off_t)(i*OPENNPU_SEG_SIZE));
            if (h->slot_maps[i]==MAP_FAILED) return false;
        }
        if (slot->slot_idx!=i || !!(slot->flags&OPENNPU_SLOT_FLAG_RO)!=(i<s->ro) ||
            (slot->phys_addr&OPENNPU_SEG_MASK) || slot->phys_addr>=(1ULL<<req.pa_w)) return false;
    }
    return (h->mock || write_arena_range(h,0,*image,s->meta.image_bytes)) &&
           sync_range(c,h,0,s->meta.image_bytes,OPENNPU_SYNC_TO_DEVICE);
}

static bool load_stage(cache_t *c,const object_t *req,FILE *out) {
    double start=now_ms();
    char id[RES_ID], sha[65], task_sha[65]="", image[PATH_MAX], task[PATH_MAX];
    uint64_t ro;
    if (!stage_name(req,id) || !path_field(c,req,"image_path",image) ||
        !path_field(c,req,"task_json",task) ||
        !string_field(req,"expected_image_sha256",sha,sizeof sha) || !is_valid_sha256_hex(sha) ||
        (field(req,"expected_task_sha256") &&
         (!string_field(req,"expected_task_sha256",task_sha,sizeof task_sha) ||
          !is_valid_sha256_hex(task_sha))) ||
        !number(req,"ro_slots",0,OPENNPU_MAX_SLOTS,&ro)) return false;
    stage_t *s=lookup(c,id);
    bool hit=s!=NULL;
    if (hit) {
        if (strcmp(s->meta.image_sha256,sha) || strcmp(task_sha,s->task_sha) || (field(req,"ro_slots") && s->ro!=ro) ||
            strcmp(image,s->image) || strcmp(task,s->task)) return false;
        if (!pin_producers(c,req,0)) return false;
        c->hits++;
    } else {
        c->misses++;
        s=calloc(1,sizeof *s);
        if (!s) return false;
        strcpy(s->id,id);
        strcpy(s->image,image);
        strcpy(s->task,task);
        strcpy(s->task_sha,task_sha);
        s->ro=(uint32_t)ro;
        s->mem.mock=c->opt->mock;
        s->mem.backend=OPENNPU_MEM_BACKEND_DRIVER;
        s->mem.uio_fd=s->mem.udma_fd=s->mem.mem_fd=-1;
        s->mem.dma_quiescent=true;
        uint8_t *buf=NULL;
        size_t len=0;
        char got[65], cmd_hash[65];
        uint32_t limit=0;
        uint64_t poison=0;
        task_meta_t *m=&s->meta;
        bool ok=parse_task_json_verified(task,*task_sha ? task_sha : NULL,m) &&
                !strcmp(sha,m->image_sha256) && m->image_bytes<=MAX_IMG_FILE_BYTES;
        uint32_t count=(uint32_t)((m->image_bytes+OPENNPU_SEG_MASK)>>OPENNPU_SEG_SHIFT);
        uint64_t bytes=count*OPENNPU_SEG_SIZE;
        ok=ok && pin_producers(c,req,bytes) &&
           check_os_mem_watermark(1,m->image_bytes,NULL,c->opt->mock) &&
           read_entire_file_bounded(image,m->image_bytes,&buf,&len) && len==m->image_bytes &&
           resident_hash(buf,len,got) && !strcmp(sha,got) &&
           analyze_program_binary(buf,len,m,&limit,s->cmd,512,&s->ncmd,cmd_hash,false,0,&poison) &&
           (!field(req,"ro_slots") || ro==limit) && make_room(c,bytes) &&
           check_os_mem_watermark(count,0,NULL,c->opt->mock);
        s->ro=limit;
        if (ok) ok=allocate_stage(c,s,count,&buf);
        free(buf);
        if (!ok) {
            if (!hw_close(&s->mem)) c->poisoned=true;
            free(s);
            return false;
        }
        s->next=c->stages;
        c->stages=s;
        c->loads++;
        c->used+=bytes;
        c->upload+=len;
        if (c->used>c->peak) c->peak=c->used;
    }
    s->touch=++c->clock;
    if (out) fprintf(out,"{\"ok\":true,\"stage_id\":\"%s\",\"already_loaded\":%s,"
        "\"slots\":%u,\"image_bytes\":%" PRIu64 ",\"sha256\":\"%s\",\"load_ms\":%.4f}",
        id,JSON_BOOL(hit),s->mem.slots.count,s->meta.image_bytes,sha,now_ms()-start);
    return true;
}

/* A plan may consume a slice of an earlier stage's synced output. Files and
 * edges use exactly the same patch validation, including reserved commands. */
static bool apply_patches(cache_t *c,stage_t *s,const object_t *j) {
    if (!field(j,"patches")) return true;
    const char *a=array_field(j,"patches");
    if (!a) return false;
    u64_span_t spans[MAX_INPUT_ALLOWLIST];
    uint8_t *data[MAX_INPUT_ALLOWLIST]={0};
    bool ok=false;
    uint32_t cnt=0;
    while (*a!=']') {
        object_t item;
        uint64_t off,n;
        if (cnt>=MAX_INPUT_ALLOWLIST || !array_next(&a,&item) ||
            !number(&item,"offset",UINT64_MAX,s->meta.image_bytes,&off) ||
            !number(&item,"bytes",0,s->meta.image_bytes-off,&n) || !n ||
            span_intersects_any(off,off+n,s->cmd,s->ncmd) ||
            span_intersects_any(off,off+n,spans,cnt)) goto done;
        bool allowed=false;
        for (uint32_t i=0;i<s->meta.num_allowed_inputs;i++) {
            input_span_t x=s->meta.allowed_inputs[i];
            if (x.addr<=off && n<=x.bytes && off-x.addr<=x.bytes-n) allowed=true;
        }
        if (!allowed) goto done;
        spans[cnt]=(u64_span_t){off,off+n};
        if (field(&item,"from_stage")) {
            char id[RES_ID];
            if (field(&item,"path") || !string_field(&item,"from_stage",id,sizeof id)) goto done;
            stage_t *src=lookup(c,id);
            uint64_t at;
            if (!src || !src->runs ||
                !number(&item,"from_offset",0,src->meta.output_bytes,&at) ||
                n>src->meta.output_bytes-at) goto done;
            data[cnt]=malloc(n);
            if (!data[cnt] || !read_arena_range(&src->mem,src->meta.output_off+at,data[cnt],n)) goto done;
        } else {
            char path[PATH_MAX];
            size_t got=0;
            if (!path_field(c,&item,"path",path) ||
                !read_entire_file_bounded(path,n,&data[cnt],&got) || got!=n) goto done;
        }
        cnt++;
    }
    /* Do not leave a half-patched stage usable after a failed sync. */
    for (uint32_t i=0;i<cnt;i++) {
        uint64_t off=spans[i].start,n=spans[i].end-off;
        /* Initial upload and each earlier dispatch leave inputs owned by
         * the device. Reclaim the whole patch (including split slots) before
         * touching it and publish the same range before DMA_BEGIN. */
        if (!sync_range(c,&s->mem,off,n,OPENNPU_SYNC_TO_CPU) ||
            !write_arena_range(&s->mem,off,data[i],n) ||
            !sync_range(c,&s->mem,off,n,OPENNPU_SYNC_TO_DEVICE)) {
            c->poisoned=true;
            goto done;
        }
        c->dirty+=n;
    }
    ok=true;
done:
    for (uint32_t i=0;i<MAX_INPUT_ALLOWLIST;i++) free(data[i]);
    return ok;
}

static bool save_bytes(const char *path,const void *data,size_t len,bool durable) {
    char tmp[PATH_MAX];
    int n=snprintf(tmp,sizeof tmp,"%s.part.XXXXXX",path);
    if (n<0 || (size_t)n>=sizeof tmp) return false;
    int fd=mkstemp(tmp);
    if (fd<0) return false;
    bool ok=write_all_fd(fd,data,len) && (!durable || !fsync(fd));
    if (close(fd)) ok=false;
    if (!ok || rename(tmp,path)) { unlink(tmp); return false; }
    return !durable || fsync_parent_dir(path);
}

static bool run_stage(cache_t *c,const object_t *req,FILE *out) {
    double start=now_ms();
    char id[RES_ID],path[PATH_MAX]="";
    if (!stage_name(req,id)) return false;
    stage_t *s=lookup(c,id);
    if (!s) return false;
    const task_meta_t *m=&s->meta;
    uint64_t tag;
    bool power,send_inline;
    if (resident_stop_requested ||
        !number(req,"tag",m->task_tag,UINT16_MAX,&tag) ||
        !boolean(req,"power",!c->opt->no_power,&power) ||
        !boolean(req,"inline",false,&send_inline) ||
        (send_inline && m->output_bytes>RES_MAX_LINE) ||
        (field(req,"output_path") && !path_field(c,req,"output_path",path)) ||
        (!c->planned && !*path && !send_inline) ||
        opennpu_hal_check_clean_idle(&c->board.hal) || !apply_patches(c,s,req)) return false;

    /* Previous runs synchronize output to CPU. Return it to device ownership
     * before a resident stage reuses the output range. Do this before arming
     * the persistent quarantine marker because no DMA lease exists yet. */
    if (!sync_range(c,&s->mem,m->output_off,m->output_bytes,OPENNPU_SYNC_TO_DEVICE))
        return false;

    c->board.mem_fd=s->mem.mem_fd;
    if (opennpu_hal_program_mmu_ctx(&c->board.hal,&s->mem.slots,c->opt->ctx_id,c->opt->pa_w,true)) {
        c->board.mem_fd=-1;
        return false;
    }
    c->board.mem_fd=-1;
    if (!c->opt->mock && !quarantine_marker_arm(NULL,s->image,c->boot_id)) return false;

    sigset_t dispatch_signals, old_signals;
    sigemptyset(&dispatch_signals);
    sigaddset(&dispatch_signals,SIGINT);
    sigaddset(&dispatch_signals,SIGTERM);
    sigaddset(&dispatch_signals,SIGHUP);
    sigaddset(&dispatch_signals,SIGQUIT);
    if (sigprocmask(SIG_BLOCK,&dispatch_signals,&old_signals)) {
        c->board.mem_fd=-1;
        if (!c->opt->mock && !quarantine_marker_clear(NULL)) c->poisoned=true;
        return false;
    }
    sigset_t pending;
    bool cancelled=resident_stop_requested || sigpending(&pending)!=0 ||
                   sigismember(&pending,SIGINT) || sigismember(&pending,SIGTERM) ||
                   sigismember(&pending,SIGHUP) || sigismember(&pending,SIGQUIT);
    if (cancelled) {
        (void)sigprocmask(SIG_SETMASK,&old_signals,NULL);
        if (!c->opt->mock && !quarantine_marker_clear(NULL)) c->poisoned=true;
        return false;
    }
    /* Create the optional sampler only after blocking termination signals so
     * its thread inherits the same mask. Otherwise process-directed TERM may
     * land on the sampler and bypass this worker's cooperative drain. */
    opennpu_pwr_ctx_t *sampler=NULL;
    opennpu_pwr_config_t cfg={.sysfs_root=c->opt->ina226_root,.sample_interval_us=2000U,
                           .allow_empty_rails=true};
    bool measuring=power && !c->opt->mock && opennpu_pwr_create(&cfg,&sampler)==OPENNPU_PWR_OK &&
                   sampler && opennpu_pwr_start(sampler)==OPENNPU_PWR_OK;
    opennpu_hal_task_t task={.table_addr=(uint32_t)m->table_off,.page_count=(uint32_t)m->pages,
                          .tag=(uint32_t)tag};
    opennpu_hal_result_t r={0};
    c->board.mem_fd=s->mem.mem_fd;
    int rc=opennpu_hal_dispatch_once(&c->board.hal,&task,&r);
    c->board.mem_fd=-1;
    s->mem.dma_quiescent=r.quiescent;
    opennpu_pwr_result_t pr={0};
    bool measured=measuring && opennpu_pwr_stop(sampler,&pr)==OPENNPU_PWR_OK;
    if (sampler) (void)opennpu_pwr_close(sampler);
    int restore_signals=sigprocmask(SIG_SETMASK,&old_signals,NULL);
    if (restore_signals) {
        if (!r.quiescent || c->board.hal.quarantined ||
            (!c->opt->mock && !quarantine_marker_clear(NULL))) c->poisoned=true;
        return false;
    }
    if (!measured || !isfinite(pr.avg_mw) || !isfinite(pr.energy_mj) || !isfinite(pr.covered_s))
        memset(&pr,0,sizeof pr);
    bool qualified=!c->opt->mock && measured && !pr.degraded && pr.rail_count==18 && pr.sample_count>=2 &&
                   !pr.failed_reads && pr.covered_s>0 && pr.avg_mw>0 && pr.energy_mj>0;
    if (!r.quiescent || c->board.hal.quarantined ||
        (!c->opt->mock && !quarantine_marker_clear(NULL))) {
        c->poisoned=true;
        return false;
    }
    s->runs=0;
    if (rc || UINT64_MAX-c->cycles<r.cycles || r.done_tag!=tag || r.done_status || r.first_err_diag || r.mmu_fault_status) {
        fprintf(stderr,"dispatch %s rc=%d status=%08x diag=%08x fault=%08x\n",
                s->id,rc,r.status,r.first_err_diag,r.mmu_fault_status);
        return false;
    }
    if (s->mem.mock) memset(s->mem.m_arena+m->output_off,0,m->output_bytes);
    if (!sync_range(c,&s->mem,m->output_off,m->output_bytes,OPENNPU_SYNC_TO_CPU)) return false;
    c->download+=m->output_bytes;
    uint8_t *buf=malloc(m->output_bytes);
    char sha[65];
    if (!buf || !read_arena_range(&s->mem,m->output_off,buf,m->output_bytes) ||
        !resident_hash(buf,m->output_bytes,sha) ||
        (*path && !save_bytes(path,buf,m->output_bytes,c->planned))) {
        free(buf);
        return false;
    }
    s->touch=++c->clock;
    s->runs++;
    c->runs++;
    c->cycles+=r.cycles;
    char watts[32]="null", energy[32]="null";
    if (qualified) {
        snprintf(watts,sizeof watts,"%.12g",pr.avg_mw/1000);
        snprintf(energy,sizeof energy,"%.12g",pr.energy_mj);
    }
    fprintf(out,"{\"ok\":true,\"stage_id\":\"%s\",\"mock\":%s,\"n_ports\":%u,\"n_ctx\":4,"
        "\"pa_w\":%u,\"quiescent\":true,\"done_tag\":%u,\"cycles\":%" PRIu64 ","
        "\"fetch_bytes\":%" PRIu64 ",\"done_status\":\"0x%08x\",\"first_err_diag\":\"0x%08x\","
        "\"mmu_fault_status\":\"0x%08x\",\"output_sha256\":\"%s\",\"output_bytes\":%" PRIu64 ","
        "\"hw_ms\":%.6f,\"dispatch_wall_ms\":%.6f,\"power_w\":%s,\"energy_mj\":%s,"
        "\"power_qualified\":%s,\"power_degraded\":%s,\"power_sample_count\":%" PRIu64 ","
        "\"power_missing_samples\":%" PRIu64 ",\"power_duration_s\":%.6f,\"power_rail_count\":%zu",
        s->id,JSON_BOOL(c->opt->mock),c->opt->expected_ports,c->opt->pa_w,r.done_tag,
        r.cycles,r.fetch_bytes,r.done_status,r.first_err_diag,r.mmu_fault_status,sha,m->output_bytes,
        r.cycles/(c->mhz*1000.0),now_ms()-start,watts,energy,
        JSON_BOOL(qualified),JSON_BOOL(!qualified),(uint64_t)pr.sample_count,
        (uint64_t)pr.failed_reads,pr.covered_s,(size_t)pr.rail_count);
    if (send_inline) {
        fputs(",\"output_hex\":\"",out);
        for (size_t i=0;i<m->output_bytes;i++) fprintf(out,"%02x",buf[i]);
        fputc('"',out);
    }
    fputc('}',out);
    free(buf);
    return !ferror(out);
}

static void stats(cache_t *c,FILE *out) {
    fprintf(out,"{\"ok\":true,\"hits\":%" PRIu64 ",\"misses\":%" PRIu64
            ",\"loads\":%" PRIu64 ",\"evictions\":%" PRIu64 ",\"dispatches\":%" PRIu64
            ",\"total_cycles\":%" PRIu64 ",\"resident_bytes\":%" PRIu64
            ",\"peak_resident_bytes\":%" PRIu64 ",\"upload_bytes\":%" PRIu64
            ",\"dirty_bytes\":%" PRIu64 ",\"download_bytes\":%" PRIu64
            ",\"unload_all_count\":%" PRIu64 ",\"sync_to_device_calls\":%" PRIu64
            ",\"sync_to_cpu_calls\":%" PRIu64 ",\"quarantined\":%s}",
            c->hits,c->misses,c->loads,c->evictions,c->runs,c->cycles,c->used,c->peak,
            c->upload,c->dirty,c->download,c->unloads,c->sync_to_device,c->sync_to_cpu,
            JSON_BOOL(c->poisoned));
}

static bool command(cache_t *c,const char *line) {
    object_t req;
    char op[32],id[RES_ID];
    if (!document(line,&req) || !string_field(&req,"cmd",op,sizeof op)) return false;
    if (!strcmp(op,"stats")) { stats(c,stdout); return true; }
    if (!strcmp(op,"quit")) c->stopped=true;
    if (c->poisoned) return false;
    if (!strcmp(op,"load_stage")) return load_stage(c,&req,stdout);
    if (!strcmp(op,"run_stage")) return run_stage(c,&req,stdout);
    if (!strcmp(op,"unload_stage")) {
        if (!stage_name(&req,id) || !release_stage(c,lookup(c,id))) return false;
    } else if (c->stopped || !strcmp(op,"unload_all")) {
        if (!unload_all(c)) return false;
        c->unloads++;
    } else return false;
    fputs("{\"ok\":true}",stdout);
    return true;
}

static bool serve(cache_t *c) {
    char *line=malloc(RES_MAX_LINE+1);
    if (!line) return false;
    while (!c->stopped && !resident_stop_requested) {
        size_t n=0;
        bool bad=false;
        int ch;
        while ((ch=fgetc(stdin))!=EOF && ch!='\n') {
            if (!ch || n==RES_MAX_LINE) bad=true;
            else line[n++]=(char)ch;
        }
        if (resident_stop_requested) {
            clearerr(stdin);
            break;
        }
        if (ch==EOF && !n && !bad) break;
        line[n]=0;
        if (bad || !command(c,line))
            fprintf(stdout,"{\"ok\":false,\"error\":\"%s\"}",c->poisoned ?
                    "DMA or cache state uncertain, worker quarantined" :
                    "invalid request, unavailable stage or failed verification/dispatch");
        fputc('\n',stdout);
        if (fflush(stdout)) break;
    }
    free(line);
    return !ferror(stdin) && !ferror(stdout) && !c->poisoned;
}

/* Native schema: stages[] are load_stage bodies. Repeat steps[] in order,
 * resolving all relative files against the plan, never against the caller. */
static bool run_plan(cache_t *c,const char *path,FILE *out) {
    uint8_t *raw=NULL;
    size_t len=0;
    if (!read_entire_file_bounded(path,RES_MAX_LINE,&raw,&len)) return false;
    char *text=malloc(len+1);
    if (!text) { free(raw); return false; }
    memcpy(text,raw,len);
    text[len]=0;
    free(raw);
    bool ok=false;
    object_t plan;
    uint64_t loops;
    const char *slash=strrchr(path,'/');
    if (slash) {
        size_t size=(size_t)(slash-path)+1;
        if (size>=sizeof c->base) goto done;
        memcpy(c->base,path,size);
        c->base[size]=0;
    }
    if (strlen(text)!=len || !document(text,&plan) ||
        !number(&plan,"repeat",1,RES_MAX_RUNS,&loops) || !loops) goto done;
    const char *stages=array_field(&plan,"stages"), *steps=array_field(&plan,"steps");
    if (!stages || !steps || *stages==']' || *steps==']') goto done;
    while (*stages!=']') {
        object_t stage;
        if (!array_next(&stages,&stage) || !load_stage(c,&stage,NULL)) goto done;
    }
    fprintf(out,"{\"mode\":\"run-chain\",\"mock\":%s,\"freq_mhz\":%.6f,\"steps\":[",
            JSON_BOOL(c->opt->mock),c->mhz);
    for (uint64_t i=0;i<loops;i++) {
        const char *at=steps;
        while (*at!=']') {
            object_t step;
            uint64_t repeat;
            if (!array_next(&at,&step) ||
                !number(&step,"repeat",1,RES_MAX_RUNS-c->runs,&repeat) || !repeat) goto done;
            while (repeat--) {
                if (c->runs) fputc(',',out);
                if (!run_stage(c,&step,out)) goto done;
            }
        }
    }
    fputs("],\"stats\":",out);
    stats(c,out);
    fputs(",\"ok\":true}\n",out);
    ok=!ferror(out);
done:
    free(text);
    return ok;
}

static bool plan_receipt(cache_t *c,const char *plan,const char *path) {
    char tmp[PATH_MAX];
    int n=snprintf(tmp,sizeof tmp,"%s.part.XXXXXX",path);
    if (n<0 || (size_t)n>=sizeof tmp) return false;
    int fd=mkstemp(tmp);
    if (fd<0) return false;
    FILE *out=fdopen(fd,"w");
    if (!out) { close(fd); unlink(tmp); return false; }
    bool ok=run_plan(c,plan,out) && unload_all(c) && !fflush(out) && !fsync(fd);
    if (fclose(out)) ok=false;
    if (!ok || rename(tmp,path)) { unlink(tmp); return false; }
    return fsync_parent_dir(path);
}

static int resident_cli(const run_opts_t *o,const char *plan,double mhz,uint32_t mb) {
    if (mb<16 || mb>2688 || mhz<1 || mhz>1000 || (plan && !o->json_out) ||
        o->backend!=OPENNPU_MEM_BACKEND_DRIVER || o->pa_w!=40 ||
        (o->expected_ports!=4 && o->expected_ports!=6) ||
        o->quarantine_path || o->lock_path || o->meminfo_path ||
        (!o->mock && (o->expected_ports!=6 || o->mock_inject_done_status ||
         o->mock_inject_err_diag || o->mock_inject_mmu_status || o->mock_inject_core_status)))
        return 2;
    cache_t *c=calloc(1,sizeof *c);
    if (!c) return 1;
    c->opt=o;
    c->lock=-1;
    c->planned=plan!=NULL;
    c->mhz=mhz;
    c->budget=(uint64_t)mb<<20;
    resident_stop_requested=0;
    struct sigaction action, old_int, old_term, old_hup, ignore_pipe, old_pipe;
    memset(&action,0,sizeof action);
    action.sa_handler=resident_request_stop;
    sigemptyset(&action.sa_mask);
    sigaddset(&action.sa_mask,SIGQUIT);
    memset(&ignore_pipe,0,sizeof ignore_pipe);
    ignore_pipe.sa_handler=SIG_IGN;
    sigemptyset(&ignore_pipe.sa_mask);
    if (sigaction(SIGINT,&action,&old_int)) { free(c); return 1; }
    if (sigaction(SIGTERM,&action,&old_term)) {
        (void)sigaction(SIGINT,&old_int,NULL); free(c); return 1;
    }
    if (sigaction(SIGHUP,&action,&old_hup)) {
        (void)sigaction(SIGTERM,&old_term,NULL);
        (void)sigaction(SIGINT,&old_int,NULL); free(c); return 1;
    }
    struct sigaction old_quit;
    if (sigaction(SIGQUIT,&action,&old_quit)) {
        (void)sigaction(SIGHUP,&old_hup,NULL);
        (void)sigaction(SIGTERM,&old_term,NULL);
        (void)sigaction(SIGINT,&old_int,NULL); free(c); return 1;
    }
    if (sigaction(SIGPIPE,&ignore_pipe,&old_pipe)) {
        (void)sigaction(SIGQUIT,&old_quit,NULL);
        (void)sigaction(SIGHUP,&old_hup,NULL);
        (void)sigaction(SIGTERM,&old_term,NULL);
        (void)sigaction(SIGINT,&old_int,NULL); free(c); return 1;
    }
    hw_ctx_t *h=&c->board;
    h->mock=o->mock;
    h->mock_ports=o->mock_ports;
    h->backend=o->backend;
    h->dma_quiescent=true;
    h->uio_fd=h->udma_fd=h->mem_fd=-1;
    bool ok=false;
    if (!o->mock) {
        c->lock=board_lock_acquire(NULL);
        if (c->lock<0 || quarantine_marker_blocks_dispatch(NULL) ||
            !read_kernel_boot_id(false,NULL,c->boot_id)) goto done;
    }
    if (!hw_open_uio(h,o->uio_path) ||
        opennpu_hal_verify_identity(&h->hal,o->expected_ports,o->pa_w) ||
        opennpu_hal_check_clean_idle(&h->hal)) goto done;
    if (o->mock) {
        if (getenv("OPENNPU_MOCK_SYNC_TRACE")) h->hal.trace_phase=mock_dma_trace;
        h->mock_hw.inject_done=o->mock_inject_done_status;
        h->mock_hw.inject_diag=o->mock_inject_err_diag;
        if (o->mock_inject_core_status) h->mock_hw.status=o->mock_inject_core_status;
        if (o->mock_inject_mmu_status) h->mock_hw.mmu_status=o->mock_inject_mmu_status;
    }
    ok=plan ? plan_receipt(c,plan,o->json_out) : serve(c);
done:
    /* On an uncertain dispatch leave the armed mem fd to the driver's
     * quarantine-on-release path. Never issue FREE or disarm on exit. */
    if (!unload_all(c)) {
        ok=false;
        while (c->stages) {
            stage_t *s=c->stages;
            c->stages=s->next;
            (void)hw_close(&s->mem);
            free(s);
        }
    }
    if (!hw_close(h)) ok=false;
    board_lock_release(c->lock);
    free(c);
    (void)sigaction(SIGINT,&old_int,NULL);
    (void)sigaction(SIGTERM,&old_term,NULL);
    (void)sigaction(SIGHUP,&old_hup,NULL);
    (void)sigaction(SIGQUIT,&old_quit,NULL);
    (void)sigaction(SIGPIPE,&old_pipe,NULL);
    return ok ? 0 : 1;
}
