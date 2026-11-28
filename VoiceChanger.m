/* VoiceChanger: single-file build of the Discord iOS voice changer.
   Contains fishhook (BSD, Copyright (c) 2013 Facebook, Inc.), the DSP, the AudioUnitRender hook and the floating UI. */
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <AudioToolbox/AudioToolbox.h>

/* ===== fishhook.h ===== */
// Copyright (c) 2013, Facebook, Inc.
// All rights reserved.
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are met:
//   * Redistributions of source code must retain the above copyright notice,
//     this list of conditions and the following disclaimer.
//   * Redistributions in binary form must reproduce the above copyright notice,
//     this list of conditions and the following disclaimer in the documentation
//     and/or other materials provided with the distribution.
//   * Neither the name Facebook nor the names of its contributors may be used to
//     endorse or promote products derived from this software without specific
//     prior written permission.
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
// AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
// IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
// DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
// FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
// DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
// SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
// CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
// OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

#ifndef fishhook_h
#define fishhook_h

#include <stddef.h>
#include <stdint.h>

#if !defined(FISHHOOK_EXPORT)
#define FISHHOOK_VISIBILITY __attribute__((visibility("hidden")))
#else
#define FISHHOOK_VISIBILITY __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif //__cplusplus

/*
 * A structure representing a particular intended rebinding from a symbol
 * name to its replacement
 */
struct rebinding {
  const char *name;
  void *replacement;
  void **replaced;
};

/*
 * For each rebinding in rebindings, rebinds references to external, indirect
 * symbols with the specified name to instead point at replacement for each
 * image in the calling process as well as for all future images that are loaded
 * by the process. If rebind_functions is called more than once, the symbols to
 * rebind are added to the existing list of rebindings, and if a given symbol
 * is rebound more than once, the later rebinding will take precedence.
 */
FISHHOOK_VISIBILITY
int rebind_symbols(struct rebinding rebindings[], size_t rebindings_nel);

/*
 * Rebinds as above, but only in the specified image. The header should point
 * to the mach-o header, the slide should be the slide offset. Others as above.
 */
FISHHOOK_VISIBILITY
int rebind_symbols_image(void *header,
                         intptr_t slide,
                         struct rebinding rebindings[],
                         size_t rebindings_nel);

#ifdef __cplusplus
}
#endif //__cplusplus

#endif //fishhook_h

/* ===== fishhook.c ===== */
// Copyright (c) 2013, Facebook, Inc.
// All rights reserved.
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are met:
//   * Redistributions of source code must retain the above copyright notice,
//     this list of conditions and the following disclaimer.
//   * Redistributions in binary form must reproduce the above copyright notice,
//     this list of conditions and the following disclaimer in the documentation
//     and/or other materials provided with the distribution.
//   * Neither the name Facebook nor the names of its contributors may be used to
//     endorse or promote products derived from this software without specific
//     prior written permission.
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
// AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
// IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
// DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
// FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
// DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
// SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
// CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
// OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
#include <dlfcn.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/types.h>
#include <mach/mach.h>
#include <mach/vm_map.h>
#include <mach/vm_region.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>

#ifdef __LP64__
typedef struct mach_header_64 mach_header_t;
typedef struct segment_command_64 segment_command_t;
typedef struct section_64 section_t;
typedef struct nlist_64 nlist_t;
#define LC_SEGMENT_ARCH_DEPENDENT LC_SEGMENT_64
#else
typedef struct mach_header mach_header_t;
typedef struct segment_command segment_command_t;
typedef struct section section_t;
typedef struct nlist nlist_t;
#define LC_SEGMENT_ARCH_DEPENDENT LC_SEGMENT
#endif

#ifndef SEG_DATA_CONST
#define SEG_DATA_CONST  "__DATA_CONST"
#endif

struct rebindings_entry {
  struct rebinding *rebindings;
  size_t rebindings_nel;
  struct rebindings_entry *next;
};

static struct rebindings_entry *_rebindings_head;

static int prepend_rebindings(struct rebindings_entry **rebindings_head,
                              struct rebinding rebindings[],
                              size_t nel) {
  struct rebindings_entry *new_entry = (struct rebindings_entry *) malloc(sizeof(struct rebindings_entry));
  if (!new_entry) {
    return -1;
  }
  new_entry->rebindings = (struct rebinding *) malloc(sizeof(struct rebinding) * nel);
  if (!new_entry->rebindings) {
    free(new_entry);
    return -1;
  }
  memcpy(new_entry->rebindings, rebindings, sizeof(struct rebinding) * nel);
  new_entry->rebindings_nel = nel;
  new_entry->next = *rebindings_head;
  *rebindings_head = new_entry;
  return 0;
}

#if 0
static int get_protection(void *addr, vm_prot_t *prot, vm_prot_t *max_prot) {
  mach_port_t task = mach_task_self();
  vm_size_t size = 0;
  vm_address_t address = (vm_address_t)addr;
  memory_object_name_t object;
#ifdef __LP64__
  mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
  vm_region_basic_info_data_64_t info;
  kern_return_t info_ret = vm_region_64(
      task, &address, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_64_t)&info, &count, &object);
#else
  mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT;
  vm_region_basic_info_data_t info;
  kern_return_t info_ret = vm_region(task, &address, &size, VM_REGION_BASIC_INFO, (vm_region_info_t)&info, &count, &object);
#endif
  if (info_ret == KERN_SUCCESS) {
    if (prot != NULL)
      *prot = info.protection;

    if (max_prot != NULL)
      *max_prot = info.max_protection;

    return 0;
  }

  return -1;
}
#endif

static void perform_rebinding_with_section(struct rebindings_entry *rebindings,
                                           section_t *section,
                                           intptr_t slide,
                                           nlist_t *symtab,
                                           char *strtab,
                                           uint32_t *indirect_symtab) {
  uint32_t *indirect_symbol_indices = indirect_symtab + section->reserved1;
  void **indirect_symbol_bindings = (void **)((uintptr_t)slide + section->addr);

  for (uint i = 0; i < section->size / sizeof(void *); i++) {
    uint32_t symtab_index = indirect_symbol_indices[i];
    if (symtab_index == INDIRECT_SYMBOL_ABS || symtab_index == INDIRECT_SYMBOL_LOCAL ||
        symtab_index == (INDIRECT_SYMBOL_LOCAL   | INDIRECT_SYMBOL_ABS)) {
      continue;
    }
    uint32_t strtab_offset = symtab[symtab_index].n_un.n_strx;
    char *symbol_name = strtab + strtab_offset;
    bool symbol_name_longer_than_1 = symbol_name[0] && symbol_name[1];
    struct rebindings_entry *cur = rebindings;
    while (cur) {
      for (uint j = 0; j < cur->rebindings_nel; j++) {
        if (symbol_name_longer_than_1 && strcmp(&symbol_name[1], cur->rebindings[j].name) == 0) {
          kern_return_t err;

          if (cur->rebindings[j].replaced != NULL && indirect_symbol_bindings[i] != cur->rebindings[j].replacement)
            *(cur->rebindings[j].replaced) = indirect_symbol_bindings[i];

          /**
           * 1. Moved the vm protection modifying codes to here to reduce the
           *    changing scope.
           * 2. Adding VM_PROT_WRITE mode unconditionally because vm_region
           *    API on some iOS/Mac reports mismatch vm protection attributes.
           * -- Lianfu Hao Jun 16th, 2021
           **/
          err = vm_protect (mach_task_self (), (uintptr_t)indirect_symbol_bindings, section->size, 0, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
          if (err == KERN_SUCCESS) {
            /**
             * Once we failed to change the vm protection, we
             * MUST NOT continue the following write actions!
             * iOS 15 has corrected the const segments prot.
             * -- Lionfore Hao Jun 11th, 2021
             **/
            indirect_symbol_bindings[i] = cur->rebindings[j].replacement;
          }
          goto symbol_loop;
        }
      }
      cur = cur->next;
    }
  symbol_loop:;
  }
}

static void rebind_symbols_for_image(struct rebindings_entry *rebindings,
                                     const struct mach_header *header,
                                     intptr_t slide) {
  Dl_info info;
  if (dladdr(header, &info) == 0) {
    return;
  }

  segment_command_t *cur_seg_cmd;
  segment_command_t *linkedit_segment = NULL;
  struct symtab_command* symtab_cmd = NULL;
  struct dysymtab_command* dysymtab_cmd = NULL;

  uintptr_t cur = (uintptr_t)header + sizeof(mach_header_t);
  for (uint i = 0; i < header->ncmds; i++, cur += cur_seg_cmd->cmdsize) {
    cur_seg_cmd = (segment_command_t *)cur;
    if (cur_seg_cmd->cmd == LC_SEGMENT_ARCH_DEPENDENT) {
      if (strcmp(cur_seg_cmd->segname, SEG_LINKEDIT) == 0) {
        linkedit_segment = cur_seg_cmd;
      }
    } else if (cur_seg_cmd->cmd == LC_SYMTAB) {
      symtab_cmd = (struct symtab_command*)cur_seg_cmd;
    } else if (cur_seg_cmd->cmd == LC_DYSYMTAB) {
      dysymtab_cmd = (struct dysymtab_command*)cur_seg_cmd;
    }
  }

  if (!symtab_cmd || !dysymtab_cmd || !linkedit_segment ||
      !dysymtab_cmd->nindirectsyms) {
    return;
  }

  // Find base symbol/string table addresses
  uintptr_t linkedit_base = (uintptr_t)slide + linkedit_segment->vmaddr - linkedit_segment->fileoff;
  nlist_t *symtab = (nlist_t *)(linkedit_base + symtab_cmd->symoff);
  char *strtab = (char *)(linkedit_base + symtab_cmd->stroff);

  // Get indirect symbol table (array of uint32_t indices into symbol table)
  uint32_t *indirect_symtab = (uint32_t *)(linkedit_base + dysymtab_cmd->indirectsymoff);

  cur = (uintptr_t)header + sizeof(mach_header_t);
  for (uint i = 0; i < header->ncmds; i++, cur += cur_seg_cmd->cmdsize) {
    cur_seg_cmd = (segment_command_t *)cur;
    if (cur_seg_cmd->cmd == LC_SEGMENT_ARCH_DEPENDENT) {
      if (strcmp(cur_seg_cmd->segname, SEG_DATA) != 0 &&
          strcmp(cur_seg_cmd->segname, SEG_DATA_CONST) != 0) {
        continue;
      }
      for (uint j = 0; j < cur_seg_cmd->nsects; j++) {
        section_t *sect =
          (section_t *)(cur + sizeof(segment_command_t)) + j;
        if ((sect->flags & SECTION_TYPE) == S_LAZY_SYMBOL_POINTERS) {
          perform_rebinding_with_section(rebindings, sect, slide, symtab, strtab, indirect_symtab);
        }
        if ((sect->flags & SECTION_TYPE) == S_NON_LAZY_SYMBOL_POINTERS) {
          perform_rebinding_with_section(rebindings, sect, slide, symtab, strtab, indirect_symtab);
        }
      }
    }
  }
}

static void _rebind_symbols_for_image(const struct mach_header *header,
                                      intptr_t slide) {
    rebind_symbols_for_image(_rebindings_head, header, slide);
}

int rebind_symbols_image(void *header,
                         intptr_t slide,
                         struct rebinding rebindings[],
                         size_t rebindings_nel) {
    struct rebindings_entry *rebindings_head = NULL;
    int retval = prepend_rebindings(&rebindings_head, rebindings, rebindings_nel);
    rebind_symbols_for_image(rebindings_head, (const struct mach_header *) header, slide);
    if (rebindings_head) {
      free(rebindings_head->rebindings);
    }
    free(rebindings_head);
    return retval;
}

int rebind_symbols(struct rebinding rebindings[], size_t rebindings_nel) {
  int retval = prepend_rebindings(&_rebindings_head, rebindings, rebindings_nel);
  if (retval < 0) {
    return retval;
  }
  // If this was the first call, register callback for image additions (which is also invoked for
  // existing images, otherwise, just run on existing images
  if (!_rebindings_head->next) {
    _dyld_register_func_for_add_image(_rebind_symbols_for_image);
  } else {
    uint32_t c = _dyld_image_count();
    for (uint32_t i = 0; i < c; i++) {
      _rebind_symbols_for_image(_dyld_get_image_header(i), _dyld_get_image_vmaddr_slide(i));
    }
  }
  return retval;
}

/* ===== vc_dsp.h ===== */

#ifdef __cplusplus
extern "C" {
#endif

/* Voice presets. Keep in sync with vc_mode_name() and vc_mode_default_deepness(). */
enum {
    VC_OFF = 0,
    VC_CHILD,
    VC_MID,
    VC_GROWN,
    VC_DEEP,
    VC_DUCK,
    VC_MODE_COUNT
};

typedef struct VCState VCState;

/* Not real-time safe: allocates. */
VCState *vc_create(float sample_rate);
void vc_destroy(VCState *s);

/* Safe to call from any thread; applied at the start of the next vc_process(). */
void vc_set_mode(VCState *s, int mode);
int vc_get_mode(const VCState *s);

/* Deepness in semitones: +12 = one octave deeper, -12 = one octave higher, 0 = unchanged.
   Clamped to [-12, +12]. Changing it does not reset the effect. */
void vc_set_deepness(VCState *s, float deepness);
float vc_get_deepness(const VCState *s);

const char *vc_mode_name(int mode);
float vc_mode_default_deepness(int mode);
float vc_sample_rate(const VCState *s);

/* Real-time safe: no allocation, no locks. Processes `frames` mono float samples in place. */
void vc_process(VCState *s, float *buf, int frames);

#ifdef __cplusplus
}
#endif


/* ===== vc_dsp.c ===== */
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define VC_TWO_PI 6.28318530717958647692
#define VC_IN_SIZE 16384   /* input ring, power of two */
#define VC_S_SIZE 8192     /* stretched-signal ring, power of two */

/*
 * Pitch shifting = WSOLA time stretch by the pitch ratio, then resampling by the same ratio.
 * Grains are placed where they best continue the previous grain (waveform similarity), which keeps
 * voiced speech free of the warbling a plain crossfaded delay line produces. Pitch and formants move
 * together, which is what makes a higher voice sound smaller and a lower voice sound bigger.
 */

struct VCState {
    float sample_rate;
    volatile int requested_mode;
    volatile float requested_deepness;
    int applied_mode;

    int Hs;      /* synthesis hop */
    int L;       /* grain length = 2 * Hs */
    int Delta;   /* search tolerance either side of the nominal start */
    float *win;  /* L samples, periodic Hann */

    float *in;
    long long wpos;        /* input samples written so far */
    float *S;
    long long s_done;      /* stretched samples that are complete */
    double readpos;        /* read position in the stretched signal */
    double nominal;        /* nominal input start of the next grain */
    long long prev_start;
    int have_prev;
    int primed;

    /* duck colouring */
    double bp_x1, bp_x2, bp_y1, bp_y2;
    double bp_b0, bp_a1, bp_a2;
    double am_phase;
};

static float vc_clampf(float v, float lo, float hi) { return v < lo ? lo : (v > hi ? hi : v); }

VCState *vc_create(float sample_rate) {
    if (!(sample_rate >= 8000.0f && sample_rate <= 192000.0f)) return NULL;
    VCState *s = (VCState *)calloc(1, sizeof(VCState));
    if (!s) return NULL;
    s->sample_rate = sample_rate;
    s->Hs = (int)(0.010 * sample_rate + 0.5);
    s->L = 2 * s->Hs;
    s->Delta = (int)(0.006 * sample_rate + 0.5);

    s->win = (float *)malloc(sizeof(float) * (size_t)s->L);
    s->in = (float *)calloc(VC_IN_SIZE, sizeof(float));
    s->S = (float *)calloc(VC_S_SIZE, sizeof(float));
    if (!s->win || !s->in || !s->S) {
        vc_destroy(s);
        return NULL;
    }
    for (int i = 0; i < s->L; i++) s->win[i] = (float)(0.5 - 0.5 * cos(VC_TWO_PI * (double)i / (double)s->L));

    /* nasal band for the duck voice: RBJ band-pass, 1.5 kHz, Q 1.2 */
    double w0 = VC_TWO_PI * 1500.0 / (double)sample_rate;
    double alpha = sin(w0) / (2.0 * 1.2);
    double a0 = 1.0 + alpha;
    s->bp_b0 = alpha / a0;
    s->bp_a1 = (-2.0 * cos(w0)) / a0;
    s->bp_a2 = (1.0 - alpha) / a0;
    return s;
}

void vc_destroy(VCState *s) {
    if (!s) return;
    free(s->win);
    free(s->in);
    free(s->S);
    free(s);
}

const char *vc_mode_name(int mode) {
    switch (mode) {
        case VC_OFF: return "Off";
        case VC_CHILD: return "Child";
        case VC_MID: return "Mid";
        case VC_GROWN: return "Grown";
        case VC_DEEP: return "Deep grown";
        case VC_DUCK: return "Duck";
    }
    return "?";
}

float vc_mode_default_deepness(int mode) {
    switch (mode) {
        case VC_CHILD: return -7.0f;
        case VC_MID: return 2.0f;
        case VC_GROWN: return 5.0f;
        case VC_DEEP: return 8.0f;
        case VC_DUCK: return -4.0f;
    }
    return 0.0f;
}

void vc_set_mode(VCState *s, int mode) {
    if (!s) return;
    if (mode < 0 || mode >= VC_MODE_COUNT) mode = VC_OFF;
    s->requested_mode = mode;
}

int vc_get_mode(const VCState *s) { return s ? s->requested_mode : VC_OFF; }

void vc_set_deepness(VCState *s, float deepness) {
    if (!s) return;
    if (!(deepness == deepness)) deepness = 0.0f; /* NaN */
    s->requested_deepness = vc_clampf(deepness, -12.0f, 12.0f);
}

float vc_get_deepness(const VCState *s) { return s ? s->requested_deepness : 0.0f; }

float vc_sample_rate(const VCState *s) { return s ? s->sample_rate : 0.0f; }

static void reset_state(VCState *s) {
    memset(s->in, 0, sizeof(float) * VC_IN_SIZE);
    memset(s->S, 0, sizeof(float) * VC_S_SIZE);
    s->wpos = 0;
    s->s_done = 0;
    s->readpos = 0.0;
    s->nominal = (double)s->Delta;
    s->prev_start = 0;
    s->have_prev = 0;
    s->primed = 0;
    s->bp_x1 = s->bp_x2 = s->bp_y1 = s->bp_y2 = 0.0;
    s->am_phase = 0.0;
}

static inline float in_at(const VCState *s, long long i) { return s->in[(int)(i & (VC_IN_SIZE - 1))]; }

/* Similarity of the Hs samples at c with the template at t (every second sample, energy normalised). */
static float similarity(const VCState *s, long long c, long long t) {
    float dot = 0.0f, e = 1e-9f;
    const int n = s->Hs;
    for (int i = 0; i < n; i += 2) {
        float a = in_at(s, c + i);
        float b = in_at(s, t + i);
        dot += a * b;
        e += a * a;
    }
    return dot / sqrtf(e);
}

/* Place one grain if enough input has arrived. Returns 1 on success. */
static int try_grain(VCState *s, double ratio) {
    const int Hs = s->Hs, L = s->L, D = s->Delta;
    long long nom = (long long)(s->nominal + 0.5);
    long long lo = nom - D, hi = nom + D;
    if (s->wpos < hi + L + 1) return 0;
    if (lo < 0) lo = 0;

    long long start = nom;
    if (s->have_prev) {
        long long t = s->prev_start + Hs;
        long long best = lo;
        float best_score = -1e30f;
        for (long long c = lo; c <= hi; c += 4) {
            float sc = similarity(s, c, t);
            if (sc > best_score) { best_score = sc; best = c; }
        }
        long long r0 = best - 3 < lo ? lo : best - 3;
        long long r1 = best + 3 > hi ? hi : best + 3;
        for (long long c = r0; c <= r1; c++) {
            float sc = similarity(s, c, t);
            if (sc > best_score) { best_score = sc; best = c; }
        }
        start = best;
    } else if (start < 0) {
        start = 0;
    }

    for (int i = 0; i < L; i++) {
        float g = in_at(s, start + i) * s->win[i];
        int idx = (int)((s->s_done + i) & (VC_S_SIZE - 1));
        if (i < Hs) s->S[idx] += g;
        else s->S[idx] = g;
    }
    s->s_done += Hs;
    s->prev_start = start;
    s->have_prev = 1;
    s->nominal += (double)Hs / ratio;
    return 1;
}

static inline float stretched(const VCState *s, long long i) {
    if (i < 0) i = 0;
    return s->S[(int)(i & (VC_S_SIZE - 1))];
}

/* One output sample for one input sample. */
static float pitch_step(VCState *s, float x, double ratio) {
    /* guard: if the oldest input we may still need is about to be overwritten, resynchronise */
    if (s->wpos - ((long long)s->nominal - s->Delta) > VC_IN_SIZE - 4 * s->L) {
        s->nominal = (double)(s->wpos + s->Delta);
        s->have_prev = 0;
    }
    s->in[(int)(s->wpos & (VC_IN_SIZE - 1))] = x;
    s->wpos++;

    if (!s->primed) {
        while (try_grain(s, ratio)) {
            if (s->s_done >= s->L + 8) { s->primed = 1; break; }
        }
        if (!s->primed) return 0.0f;
    }

    long long i1 = (long long)floor(s->readpos);
    while (s->s_done < i1 + 3) {
        if (!try_grain(s, ratio)) break;
    }
    if (s->s_done < i1 + 3) return 0.0f; /* underrun: wait for more input */

    float fr = (float)(s->readpos - (double)i1);
    float p0 = stretched(s, i1 - 1), p1 = stretched(s, i1), p2 = stretched(s, i1 + 1), p3 = stretched(s, i1 + 2);
    /* Catmull-Rom */
    float y = p1 + 0.5f * fr * (p2 - p0 + fr * (2.0f * p0 - 5.0f * p1 + 4.0f * p2 - p3 + fr * (3.0f * (p1 - p2) + p3 - p0)));
    s->readpos += ratio;
    return y;
}

static void duck_colour(VCState *s, float *x, int n) {
    const double am_inc = VC_TWO_PI * 55.0 / (double)s->sample_rate;
    for (int i = 0; i < n; i++) {
        double in = x[i];
        double bp = s->bp_b0 * in - s->bp_b0 * s->bp_x2 - s->bp_a1 * s->bp_y1 - s->bp_a2 * s->bp_y2;
        s->bp_x2 = s->bp_x1; s->bp_x1 = in;
        s->bp_y2 = s->bp_y1; s->bp_y1 = bp;
        double y = 0.45 * in + 1.2 * bp;
        double g = 1.0 - 0.45 * (0.5 - 0.5 * cos(s->am_phase));
        s->am_phase += am_inc;
        if (s->am_phase >= VC_TWO_PI) s->am_phase -= VC_TWO_PI;
        x[i] = (float)tanh(1.5 * y * g);
    }
}

void vc_process(VCState *s, float *buf, int frames) {
    if (!s || !buf || frames <= 0) return;

    int mode = s->requested_mode;
    if (mode != s->applied_mode) {
        reset_state(s);
        s->applied_mode = mode;
    }
    if (mode == VC_OFF) return;

    /* deepness d (semitones deeper) -> pitch ratio 2^(-d/12) */
    double ratio = pow(2.0, -(double)s->requested_deepness / 12.0);

    for (int i = 0; i < frames; i++) buf[i] = pitch_step(s, buf[i], ratio);

    if (mode == VC_DUCK) duck_colour(s, buf, frames);
}

/* ===== vc_hook.h ===== */

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    unsigned long long calls;      /* capture renders seen (input bus) */
    unsigned long long processed;  /* renders actually run through the effect */
    unsigned long long unsupported;/* renders skipped because of an unsupported format */
    unsigned int sample_rate;
    unsigned int channels;
    unsigned int bits;
    int is_float;
    int interleaved;
} VCStats;

/* Rebinds AudioUnitRender in every loaded image. Call once, as early as possible. */
void vc_hook_install(void);

void vc_hook_set_mode(int mode);
int vc_hook_get_mode(void);
/* Semitones deeper (+) or higher (-), clamped to [-12, 12]. */
void vc_hook_set_deepness(float deepness);
float vc_hook_get_deepness(void);
void vc_hook_get_stats(VCStats *out);

#ifdef __cplusplus
}
#endif


/* ===== vc_hook.c ===== */
#include <stdint.h>
#include <string.h>
#define VC_MAX_UNITS 4
#define VC_CHUNK 4096

typedef OSStatus (*RenderFn)(AudioUnit, AudioUnitRenderActionFlags *, const AudioTimeStamp *, UInt32, UInt32, AudioBufferList *);

static RenderFn g_orig_render = NULL;
static volatile int g_mode = 0;
static volatile float g_deep = 0.0f;

/* Only the audio thread touches everything below. */
static VCState *g_state = NULL;
static unsigned int g_state_rate = 0;
static float g_scratch[VC_CHUNK];

static struct {
    AudioUnit unit;
    AudioStreamBasicDescription fmt;
} g_units[VC_MAX_UNITS];
static int g_unit_count = 0;

static volatile unsigned long long g_calls = 0;
static volatile unsigned long long g_processed = 0;
static volatile unsigned long long g_unsupported = 0;
static AudioStreamBasicDescription g_last_fmt;
static volatile int g_have_fmt = 0;

static int query_format(AudioUnit unit, AudioStreamBasicDescription *out) {
    UInt32 size = sizeof(*out);
    memset(out, 0, sizeof(*out));
    return AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, out, &size) == noErr;
}

static AudioStreamBasicDescription *cached_format(AudioUnit unit, int refresh) {
    for (int i = 0; i < g_unit_count; i++) {
        if (g_units[i].unit == unit) {
            if (refresh && !query_format(unit, &g_units[i].fmt)) return NULL;
            return &g_units[i].fmt;
        }
    }
    int slot = g_unit_count < VC_MAX_UNITS ? g_unit_count++ : 0;
    g_units[slot].unit = unit;
    if (!query_format(unit, &g_units[slot].fmt)) {
        g_units[slot].unit = NULL;
        return NULL;
    }
    return &g_units[slot].fmt;
}

static int format_matches_buffers(const AudioStreamBasicDescription *f, const AudioBufferList *io, UInt32 frames) {
    if (io->mNumberBuffers == 0 || frames == 0) return 0;
    if (f->mFormatFlags & kAudioFormatFlagIsNonInterleaved) {
        if (f->mBytesPerFrame == 0) return 0;
        return io->mBuffers[0].mDataByteSize >= frames * f->mBytesPerFrame;
    }
    return f->mBytesPerFrame != 0 && io->mBuffers[0].mDataByteSize >= frames * f->mBytesPerFrame;
}

static inline int16_t to_s16(float v) {
    if (v > 1.0f) v = 1.0f;
    if (v < -1.0f) v = -1.0f;
    float r = v * 32767.0f;
    return (int16_t)(r >= 0.0f ? r + 0.5f : r - 0.5f);
}

/* Returns 1 if the buffers were processed. */
static int process_buffers(const AudioStreamBasicDescription *f, AudioBufferList *io, UInt32 frames) {
    if (f->mFormatID != kAudioFormatLinearPCM) return 0;

    int is_float = (f->mFormatFlags & kAudioFormatFlagIsFloat) && f->mBitsPerChannel == 32;
    int is_s16 = (f->mFormatFlags & kAudioFormatFlagIsSignedInteger) && f->mBitsPerChannel == 16;
    if (!is_float && !is_s16) return 0;

    int non_interleaved = (f->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    UInt32 channels = non_interleaved ? io->mNumberBuffers : f->mChannelsPerFrame;
    if (channels == 0 || channels > 8) return 0;
    if (!format_matches_buffers(f, io, frames)) return 0;

    for (UInt32 b = 0; b < (non_interleaved ? channels : 1); b++) {
        if (io->mBuffers[b].mData == NULL) return 0;
    }

    unsigned int rate = (unsigned int)(f->mSampleRate + 0.5);
    if (g_state == NULL || g_state_rate != rate) {
        VCState *fresh = vc_create((float)rate);
        if (!fresh) return 0;
        vc_destroy(g_state);
        g_state = fresh;
        g_state_rate = rate;
    }
    vc_set_mode(g_state, g_mode);
    vc_set_deepness(g_state, g_deep);

    UInt32 off = 0;
    while (off < frames) {
        UInt32 n = frames - off;
        if (n > VC_CHUNK) n = VC_CHUNK;

        if (non_interleaved) {
            if (is_float) {
                const float *src = (const float *)io->mBuffers[0].mData + off;
                for (UInt32 i = 0; i < n; i++) g_scratch[i] = src[i];
            } else {
                const int16_t *src = (const int16_t *)io->mBuffers[0].mData + off;
                for (UInt32 i = 0; i < n; i++) g_scratch[i] = (float)src[i] * (1.0f / 32768.0f);
            }
        } else {
            if (is_float) {
                const float *src = (const float *)io->mBuffers[0].mData + (size_t)off * channels;
                for (UInt32 i = 0; i < n; i++) g_scratch[i] = src[(size_t)i * channels];
            } else {
                const int16_t *src = (const int16_t *)io->mBuffers[0].mData + (size_t)off * channels;
                for (UInt32 i = 0; i < n; i++) g_scratch[i] = (float)src[(size_t)i * channels] * (1.0f / 32768.0f);
            }
        }

        vc_process(g_state, g_scratch, (int)n);

        if (non_interleaved) {
            for (UInt32 b = 0; b < channels; b++) {
                if (io->mBuffers[b].mData == NULL || io->mBuffers[b].mDataByteSize < (off + n) * f->mBytesPerFrame) continue;
                if (is_float) {
                    float *dst = (float *)io->mBuffers[b].mData + off;
                    for (UInt32 i = 0; i < n; i++) dst[i] = g_scratch[i];
                } else {
                    int16_t *dst = (int16_t *)io->mBuffers[b].mData + off;
                    for (UInt32 i = 0; i < n; i++) dst[i] = to_s16(g_scratch[i]);
                }
            }
        } else {
            if (is_float) {
                float *dst = (float *)io->mBuffers[0].mData + (size_t)off * channels;
                for (UInt32 i = 0; i < n; i++)
                    for (UInt32 c = 0; c < channels; c++) dst[(size_t)i * channels + c] = g_scratch[i];
            } else {
                int16_t *dst = (int16_t *)io->mBuffers[0].mData + (size_t)off * channels;
                for (UInt32 i = 0; i < n; i++) {
                    int16_t v = to_s16(g_scratch[i]);
                    for (UInt32 c = 0; c < channels; c++) dst[(size_t)i * channels + c] = v;
                }
            }
        }
        off += n;
    }
    return 1;
}

static OSStatus hook_AudioUnitRender(AudioUnit unit, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *io) {
    OSStatus st = g_orig_render(unit, flags, ts, bus, frames, io);
    if (st != noErr || bus != 1 || io == NULL || frames == 0) return st;

    g_calls++;
    AudioStreamBasicDescription *f = cached_format(unit, 0);
    if (f != NULL && !format_matches_buffers(f, io, frames)) f = cached_format(unit, 1);
    if (f == NULL) {
        g_unsupported++;
        return st;
    }
    g_last_fmt = *f;
    g_have_fmt = 1;

    if (g_mode == 0) return st;
    if (process_buffers(f, io, frames)) g_processed++;
    else g_unsupported++;
    return st;
}

void vc_hook_install(void) {
    static int installed = 0;
    if (installed) return;
    installed = 1;
    struct rebinding r;
    r.name = "AudioUnitRender";
    r.replacement = (void *)hook_AudioUnitRender;
    r.replaced = (void **)&g_orig_render;
    rebind_symbols(&r, 1);
}

void vc_hook_set_mode(int mode) {
    if (mode < 0 || mode >= VC_MODE_COUNT) mode = 0;
    g_mode = mode;
}

int vc_hook_get_mode(void) { return g_mode; }

void vc_hook_set_deepness(float deepness) {
    if (!(deepness == deepness)) deepness = 0.0f;
    if (deepness > 12.0f) deepness = 12.0f;
    if (deepness < -12.0f) deepness = -12.0f;
    g_deep = deepness;
}

float vc_hook_get_deepness(void) { return g_deep; }

void vc_hook_get_stats(VCStats *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->calls = g_calls;
    out->processed = g_processed;
    out->unsupported = g_unsupported;
    if (g_have_fmt) {
        out->sample_rate = (unsigned int)(g_last_fmt.mSampleRate + 0.5);
        out->channels = g_last_fmt.mChannelsPerFrame;
        out->bits = g_last_fmt.mBitsPerChannel;
        out->is_float = (g_last_fmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
        out->interleaved = (g_last_fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0;
    }
}

/* ===== vc_ui.m ===== */
static NSString *const kModeKey = @"VoiceChanger.mode";
static NSString *const kDeepKey = @"VoiceChanger.deepness";
static NSString *const kXKey = @"VoiceChanger.x";
static NSString *const kYKey = @"VoiceChanger.y";
static NSString *const kCollapsedKey = @"VoiceChanger.collapsed";

static const CGFloat kPanelWidth = 258;

@interface VCWindow : UIWindow
@end

@implementation VCWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self || hit == self.rootViewController.view) return nil;
    return hit;
}
@end

@interface VCController : NSObject
@property (nonatomic, strong) VCWindow *window;
@property (nonatomic, strong) UILabel *pill;
@property (nonatomic, strong) UILabel *info;
@property (nonatomic, strong) UIView *panel;
@property (nonatomic, strong) UILabel *deepLabel;
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) NSMutableArray<UIButton *> *chips;
@property (nonatomic, assign) BOOL collapsed;
+ (instancetype)shared;
- (void)installIfNeeded;
@end

@implementation VCController

+ (instancetype)shared {
    static VCController *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [VCController new]; });
    return c;
}

- (UIWindowScene *)activeScene {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class] && scene.activationState == UISceneActivationStateForegroundActive) {
            return (UIWindowScene *)scene;
        }
    }
    return nil;
}

- (NSString *)deepnessText:(float)d {
    int v = (int)lroundf(d);
    if (v == 0) return @"Deepness: normal";
    if (v > 0) return [NSString stringWithFormat:@"Deepness: +%d (deeper)", v];
    return [NSString stringWithFormat:@"Deepness: %d (higher)", v];
}

- (void)buildPanelInto:(UIView *)host {
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, kPanelWidth, 150)];
    panel.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.92];
    panel.layer.cornerRadius = 14;
    panel.layer.masksToBounds = YES;
    panel.hidden = YES;

    self.chips = [NSMutableArray array];
    CGFloat cw = 76, ch = 32, gap = 6, x0 = 8, y0 = 8;
    for (int m = 0; m < VC_MODE_COUNT; m++) {
        int row = m / 3, col = m % 3;
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.frame = CGRectMake(x0 + col * (cw + gap), y0 + row * (ch + gap), cw, ch);
        b.tag = m;
        [b setTitle:[NSString stringWithUTF8String:vc_mode_name(m)] forState:UIControlStateNormal];
        [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:12];
        b.titleLabel.adjustsFontSizeToFitWidth = YES;
        b.layer.cornerRadius = 9;
        b.layer.masksToBounds = YES;
        [b addTarget:self action:@selector(onPreset:) forControlEvents:UIControlEventTouchUpInside];
        [panel addSubview:b];
        [self.chips addObject:b];
    }

    CGFloat y = y0 + 2 * (ch + gap) + 4;
    UILabel *dl = [[UILabel alloc] initWithFrame:CGRectMake(x0, y, kPanelWidth - 2 * x0, 18)];
    dl.textColor = UIColor.whiteColor;
    dl.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [panel addSubview:dl];
    self.deepLabel = dl;

    UISlider *sl = [[UISlider alloc] initWithFrame:CGRectMake(x0, y + 20, kPanelWidth - 2 * x0, 30)];
    sl.minimumValue = -12;
    sl.maximumValue = 12;
    sl.continuous = YES;
    [sl addTarget:self action:@selector(onSlider:) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:sl];
    self.slider = sl;

    UILabel *hi = [[UILabel alloc] initWithFrame:CGRectMake(x0, y + 50, 100, 14)];
    hi.text = @"higher / child";
    hi.textColor = [UIColor colorWithWhite:0.7 alpha:1];
    hi.font = [UIFont systemFontOfSize:10];
    [panel addSubview:hi];
    UILabel *lo = [[UILabel alloc] initWithFrame:CGRectMake(kPanelWidth - x0 - 100, y + 50, 100, 14)];
    lo.text = @"deeper";
    lo.textAlignment = NSTextAlignmentRight;
    lo.textColor = [UIColor colorWithWhite:0.7 alpha:1];
    lo.font = [UIFont systemFontOfSize:10];
    [panel addSubview:lo];

    CGRect f = panel.frame;
    f.size.height = y + 70;
    panel.frame = f;

    [host addSubview:panel];
    self.panel = panel;
}

- (void)installIfNeeded {
    if (self.window) return;
    UIWindowScene *scene = [self activeScene];
    if (!scene) return;

    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    self.collapsed = [d boolForKey:kCollapsedKey];

    VCWindow *w = [[VCWindow alloc] initWithWindowScene:scene];
    w.windowLevel = UIWindowLevelAlert + 100;
    w.backgroundColor = UIColor.clearColor;
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.clearColor;
    w.rootViewController = root;

    [self buildPanelInto:root.view];

    UILabel *pill = [[UILabel alloc] initWithFrame:CGRectZero];
    pill.textColor = UIColor.whiteColor;
    pill.textAlignment = NSTextAlignmentCenter;
    pill.font = [UIFont boldSystemFontOfSize:12];
    pill.layer.cornerRadius = 15;
    pill.layer.masksToBounds = YES;
    pill.userInteractionEnabled = YES;

    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onDoubleTap:)];
    doubleTap.numberOfTapsRequired = 2;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTap:)];
    [tap requireGestureRecognizerToFail:doubleTap];
    UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLongPress:)];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [pill addGestureRecognizer:doubleTap];
    [pill addGestureRecognizer:tap];
    [pill addGestureRecognizer:press];
    [pill addGestureRecognizer:pan];
    [root.view addSubview:pill];

    UILabel *info = [[UILabel alloc] initWithFrame:CGRectZero];
    info.textColor = UIColor.whiteColor;
    info.font = [UIFont systemFontOfSize:11];
    info.numberOfLines = 0;
    info.backgroundColor = [UIColor colorWithWhite:0 alpha:0.8];
    info.layer.cornerRadius = 8;
    info.layer.masksToBounds = YES;
    info.hidden = YES;
    info.userInteractionEnabled = NO;
    [root.view addSubview:info];

    self.window = w;
    self.pill = pill;
    self.info = info;

    CGFloat x = [d objectForKey:kXKey] ? [d floatForKey:kXKey] : 12;
    CGFloat y = [d objectForKey:kYKey] ? [d floatForKey:kYKey] : 120;
    pill.frame = CGRectMake(x, y, 90, 30);
    [self refresh];
    [self clampIntoScreen];
    w.hidden = NO;
}

- (void)refresh {
    int mode = vc_hook_get_mode();
    BOOL on = mode != VC_OFF;
    CGPoint origin = self.pill.frame.origin;
    if (self.collapsed) {
        self.pill.text = @"";
        self.pill.frame = CGRectMake(origin.x, origin.y, 30, 30);
    } else {
        self.pill.text = [NSString stringWithFormat:@"Voice: %s", vc_mode_name(mode)];
        [self.pill sizeToFit];
        CGFloat w = MAX(self.pill.frame.size.width + 24, 90);
        self.pill.frame = CGRectMake(origin.x, origin.y, w, 30);
    }
    self.pill.backgroundColor = on ? [UIColor colorWithRed:0.35 green:0.40 blue:0.95 alpha:0.92] : [UIColor colorWithWhite:0.1 alpha:0.75];

    for (UIButton *b in self.chips) {
        BOOL sel = (b.tag == mode);
        b.backgroundColor = sel ? [UIColor colorWithRed:0.35 green:0.40 blue:0.95 alpha:1] : [UIColor colorWithWhite:0.22 alpha:1];
    }
    self.slider.value = vc_hook_get_deepness();
    self.deepLabel.text = [self deepnessText:vc_hook_get_deepness()];
}

- (void)placePanel {
    CGRect bounds = self.window.bounds;
    CGRect pf = self.pill.frame;
    CGRect f = self.panel.frame;
    f.origin.x = MIN(MAX(pf.origin.x, 4), MAX(bounds.size.width - f.size.width - 4, 4));
    CGFloat below = CGRectGetMaxY(pf) + 6;
    if (below + f.size.height > bounds.size.height - 10) below = MAX(pf.origin.y - f.size.height - 6, 30);
    f.origin.y = below;
    self.panel.frame = f;
}

- (void)clampIntoScreen {
    CGRect bounds = self.window.bounds;
    CGRect f = self.pill.frame;
    f.origin.x = MIN(MAX(f.origin.x, 4), MAX(bounds.size.width - f.size.width - 4, 4));
    f.origin.y = MIN(MAX(f.origin.y, 40), MAX(bounds.size.height - f.size.height - 20, 40));
    self.pill.frame = f;
    [self placePanel];
}

- (void)saveSettings {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setInteger:vc_hook_get_mode() forKey:kModeKey];
    [d setFloat:vc_hook_get_deepness() forKey:kDeepKey];
}

- (void)onPreset:(UIButton *)b {
    int mode = (int)b.tag;
    vc_hook_set_mode(mode);
    vc_hook_set_deepness(vc_mode_default_deepness(mode));
    [self saveSettings];
    [self refresh];
    [self clampIntoScreen];
}

- (void)onSlider:(UISlider *)s {
    vc_hook_set_deepness(s.value);
    self.deepLabel.text = [self deepnessText:s.value];
    [self saveSettings];
}

- (void)onTap:(UITapGestureRecognizer *)g {
    if (self.collapsed) {
        self.collapsed = NO;
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:kCollapsedKey];
        [self refresh];
        [self clampIntoScreen];
        return;
    }
    self.panel.hidden = !self.panel.hidden;
    [self placePanel];
}

- (void)onDoubleTap:(UITapGestureRecognizer *)g {
    self.collapsed = !self.collapsed;
    self.panel.hidden = YES;
    [NSUserDefaults.standardUserDefaults setBool:self.collapsed forKey:kCollapsedKey];
    [self refresh];
    [self clampIntoScreen];
}

- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    VCStats s;
    vc_hook_get_stats(&s);
    NSString *fmt = s.sample_rate ? [NSString stringWithFormat:@"%u Hz, %u ch, %u-bit %@, %@", s.sample_rate, s.channels, s.bits, s.is_float ? @"float" : @"int", s.interleaved ? @"interleaved" : @"planar"] : @"no mic data seen yet";
    self.info.text = [NSString stringWithFormat:@"  Mic renders: %llu\n  Processed: %llu\n  Skipped: %llu\n  %@  ", s.calls, s.processed, s.unsupported, fmt];
    CGSize size = [self.info sizeThatFits:CGSizeMake(260, 200)];
    CGRect pf = self.pill.frame;
    self.info.frame = CGRectMake(pf.origin.x, CGRectGetMaxY(pf) + 6, MIN(size.width + 8, 280), size.height + 10);
    self.info.hidden = NO;
    self.panel.hidden = YES;
    UILabel *label = self.info;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ label.hidden = YES; });
}

- (void)onPan:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:self.window];
    CGRect f = self.pill.frame;
    f.origin.x += t.x;
    f.origin.y += t.y;
    self.pill.frame = f;
    [g setTranslation:CGPointZero inView:self.window];
    self.info.hidden = YES;
    [self placePanel];
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        [self clampIntoScreen];
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        [d setFloat:self.pill.frame.origin.x forKey:kXKey];
        [d setFloat:self.pill.frame.origin.y forKey:kYKey];
    }
}

@end

__attribute__((constructor))
static void voicechanger_init(void) {
    @autoreleasepool {
        vc_hook_install();

        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        NSInteger saved = [d integerForKey:kModeKey];
        if (saved > 0 && saved < VC_MODE_COUNT) {
            vc_hook_set_mode((int)saved);
            vc_hook_set_deepness([d objectForKey:kDeepKey] ? [d floatForKey:kDeepKey] : vc_mode_default_deepness((int)saved));
        }

        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *n) {
            [[VCController shared] installIfNeeded];
        }];
    }
}
