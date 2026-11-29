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

typedef struct VCState VCState;

/* Not real-time safe: allocates. */
VCState *vc_create(float sample_rate);
void vc_destroy(VCState *s);

/* All setters are safe to call from any thread; they apply at the start of the next vc_process(). */
void vc_set_enabled(VCState *s, int on);
int vc_get_enabled(const VCState *s);

/* Pitch in semitones: +12 = one octave higher, -12 = one octave lower. Clamped to [-12, +12]. */
void vc_set_pitch(VCState *s, float semitones);
float vc_get_pitch(const VCState *s);

/* Formant (voice size) in semitones: + = smaller vocal tract (child-like), - = bigger (deep, grown).
   Independent of pitch. Clamped to [-12, +12]. */
void vc_set_formant(VCState *s, float semitones);
float vc_get_formant(const VCState *s);

void vc_set_duck(VCState *s, int on);
int vc_get_duck(const VCState *s);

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
#define VC_PI 3.14159265358979323846
#define VC_IN_SIZE 16384   /* pitch stage input ring, power of two */
#define VC_S_SIZE 8192     /* pitch stage stretched-signal ring, power of two */
#define VC_NFFT_MAX 1024   /* formant stage FFT size limit */
#define VC_RING 1024       /* formant stage input ring, power of two */
#define VC_OLA 1024        /* formant stage overlap-add ring, power of two */
#define VC_DH 512          /* decimator history ring, power of two */
#define VC_UH 64           /* interpolator history ring, power of two */
#define VC_OF 32           /* output fifo, power of two */
#define VC_WORK_RATE 16000.0

/*
 * Signal path (all at a "working" rate near 16 kHz, host rate / integer D):
 *
 *   mic -> decimate -> formant stage -> pitch stage -> (duck colour) -> interpolate -> out
 *
 * Pitch stage: WSOLA time stretch by the pitch ratio, then resampling by the same ratio. This moves
 * pitch AND formants by that ratio.
 *
 * Formant stage: short-time spectrum, smooth spectral envelope by cepstral liftering (the formants), envelope
 * resampled along frequency by g = formant ratio / pitch ratio and applied as a smooth gain, so the harmonics
 * (pitch) stay where they are and only the resonances move. After the pitch stage moves everything by the pitch
 * ratio, the net formant move is exactly the formant ratio, whatever the pitch ratio is. That is what lets
 * pitch and voice size be set independently.
 */

struct VCState {
    float sample_rate;
    volatile int req_on;
    volatile int req_duck;
    volatile float req_pitch;
    volatile float req_formant;
    int applied_on;

    /* rate conversion */
    int D;
    float irate;
    int ntap;
    float *fir;
    float dh[VC_DH];
    int dpos;
    int dphase;
    float uh[VC_UH];
    int upos;
    float ofifo[VC_OF];
    int oh, ot;

    /* pitch stage */
    int Hs, L, Delta;
    float *win;
    float *in;
    long long wpos;
    float *S;
    long long s_done;
    double readpos;
    double nominal;
    long long prev_start;
    int have_prev;
    int primed;

    /* formant stage */
    int fN, fW, fH, fQ;   /* FFT size, window length, hop (= window / 4), lifter length */
    float *fwin;
    float fx[VC_RING];
    float ola[VC_OLA];
    long long fn;
    double *fcos, *fsin;  /* twiddles, fN / 2 */
    int *fbrev;
    double *wr, *wi, *xr, *xi, *ls, *gn;

    /* duck colouring */
    double bp_x1, bp_x2, bp_y1, bp_y2;
    double bp_b0, bp_a1, bp_a2;
    double am_phase, am_inc;
};

static float vc_clampf(float v, float lo, float hi) { return v < lo ? lo : (v > hi ? hi : v); }

VCState *vc_create(float sample_rate) {
    if (!(sample_rate >= 8000.0f && sample_rate <= 192000.0f)) return NULL;
    VCState *s = (VCState *)calloc(1, sizeof(VCState));
    if (!s) return NULL;
    s->sample_rate = sample_rate;

    int D = (int)floor((double)sample_rate / VC_WORK_RATE + 0.5);
    if (D < 1) D = 1;
    if (D > 12) D = 12;
    s->D = D;
    s->irate = sample_rate / (float)D;
    double ir = (double)s->irate;

    /* anti-alias / anti-image low-pass: Blackman-windowed sinc, unity DC gain */
    s->ntap = D == 1 ? 1 : 32 * D + 1;
    s->fir = (float *)malloc(sizeof(float) * (size_t)s->ntap);

    /* pitch stage */
    s->Hs = (int)(0.010 * ir + 0.5);
    s->L = 2 * s->Hs;
    s->Delta = (int)(0.006 * ir + 0.5);
    s->win = (float *)malloc(sizeof(float) * (size_t)s->L);
    s->in = (float *)calloc(VC_IN_SIZE, sizeof(float));
    s->S = (float *)calloc(VC_S_SIZE, sizeof(float));

    /* formant stage */
    s->fH = (int)(0.005 * ir + 0.5);
    if (s->fH < 8) s->fH = 8;
    s->fW = 4 * s->fH;
    s->fN = 512;
    while (s->fN < (s->fW * 14) / 10) s->fN <<= 1;
    s->fQ = (int)(0.0025 * ir + 0.5);
    if (s->fQ < 8) s->fQ = 8;
    s->fwin = (float *)malloc(sizeof(float) * (size_t)s->fW);
    int ok = s->fN <= VC_NFFT_MAX && s->fW + s->fH + 2 <= VC_RING && s->fW + s->fH + 2 <= VC_OLA && s->fQ < s->fN / 2;
    if (ok) {
        int N = s->fN;
        s->fcos = (double *)malloc(sizeof(double) * (size_t)(N / 2));
        s->fsin = (double *)malloc(sizeof(double) * (size_t)(N / 2));
        s->fbrev = (int *)malloc(sizeof(int) * (size_t)N);
        double *wk = (double *)malloc(sizeof(double) * (size_t)N * 6);
        if (s->fcos && s->fsin && s->fbrev && wk) {
            s->wr = wk; s->wi = wk + N; s->xr = wk + 2 * N; s->xi = wk + 3 * N; s->ls = wk + 4 * N; s->gn = wk + 5 * N;
            for (int k = 0; k < N / 2; k++) {
                s->fcos[k] = cos(VC_TWO_PI * (double)k / (double)N);
                s->fsin[k] = sin(VC_TWO_PI * (double)k / (double)N);
            }
            int bits = 0;
            while ((1 << bits) < N) bits++;
            for (int i = 0; i < N; i++) {
                int r = 0;
                for (int b = 0; b < bits; b++) if (i & (1 << b)) r |= 1 << (bits - 1 - b);
                s->fbrev[i] = r;
            }
        } else {
            free(wk);
            ok = 0;
        }
    }
    if (!ok) { vc_destroy(s); return NULL; }

    if (!s->fir || !s->win || !s->in || !s->S || !s->fwin) {
        vc_destroy(s);
        return NULL;
    }

    if (D == 1) {
        s->fir[0] = 1.0f;
    } else {
        double fc = 0.43 * ir / (double)sample_rate; /* cycles per host sample */
        double c = 0.5 * (double)(s->ntap - 1), sum = 0.0;
        double *tmp = (double *)malloc(sizeof(double) * (size_t)s->ntap);
        if (!tmp) { vc_destroy(s); return NULL; }
        for (int k = 0; k < s->ntap; k++) {
            double x = (double)k - c;
            double sinc = x == 0.0 ? 2.0 * fc : sin(VC_TWO_PI * fc * x) / (VC_PI * x);
            double w = 0.42 - 0.5 * cos(VC_TWO_PI * k / (double)(s->ntap - 1)) + 0.08 * cos(2.0 * VC_TWO_PI * k / (double)(s->ntap - 1));
            tmp[k] = sinc * w;
            sum += tmp[k];
        }
        for (int k = 0; k < s->ntap; k++) s->fir[k] = (float)(tmp[k] / sum);
        free(tmp);
    }

    for (int i = 0; i < s->L; i++) s->win[i] = (float)(0.5 - 0.5 * cos(VC_TWO_PI * (double)i / (double)s->L));
    for (int i = 0; i < s->fW; i++) s->fwin[i] = (float)(0.5 - 0.5 * cos(VC_TWO_PI * (double)i / (double)s->fW));

    /* nasal band for the duck voice: RBJ band-pass, 1.5 kHz, Q 1.2 */
    double w0 = VC_TWO_PI * 1500.0 / ir;
    double alpha = sin(w0) / (2.0 * 1.2);
    double a0 = 1.0 + alpha;
    s->bp_b0 = alpha / a0;
    s->bp_a1 = (-2.0 * cos(w0)) / a0;
    s->bp_a2 = (1.0 - alpha) / a0;
    s->am_inc = VC_TWO_PI * 55.0 / ir;
    return s;
}

void vc_destroy(VCState *s) {
    if (!s) return;
    free(s->fir);
    free(s->win);
    free(s->in);
    free(s->S);
    free(s->fwin);
    free(s->fcos);
    free(s->fsin);
    free(s->fbrev);
    free(s->wr); /* start of the shared work block */
    free(s);
}

void vc_set_enabled(VCState *s, int on) { if (s) s->req_on = on ? 1 : 0; }
int vc_get_enabled(const VCState *s) { return s ? s->req_on : 0; }

void vc_set_pitch(VCState *s, float v) {
    if (!s) return;
    if (!(v == v)) v = 0.0f;
    s->req_pitch = vc_clampf(v, -12.0f, 12.0f);
}
float vc_get_pitch(const VCState *s) { return s ? s->req_pitch : 0.0f; }

void vc_set_formant(VCState *s, float v) {
    if (!s) return;
    if (!(v == v)) v = 0.0f;
    s->req_formant = vc_clampf(v, -12.0f, 12.0f);
}
float vc_get_formant(const VCState *s) { return s ? s->req_formant : 0.0f; }

void vc_set_duck(VCState *s, int on) { if (s) s->req_duck = on ? 1 : 0; }
int vc_get_duck(const VCState *s) { return s ? s->req_duck : 0; }

float vc_sample_rate(const VCState *s) { return s ? s->sample_rate : 0.0f; }

static void reset_state(VCState *s) {
    memset(s->dh, 0, sizeof s->dh);
    memset(s->uh, 0, sizeof s->uh);
    memset(s->ofifo, 0, sizeof s->ofifo);
    s->dpos = 0;
    s->dphase = 0;
    s->upos = 0;
    s->oh = 0;
    s->ot = s->D - 1; /* D-1 samples of silence pre-filled */

    memset(s->in, 0, sizeof(float) * VC_IN_SIZE);
    memset(s->S, 0, sizeof(float) * VC_S_SIZE);
    s->wpos = 0;
    s->s_done = 0;
    s->readpos = 0.0;
    s->nominal = (double)s->Delta;
    s->prev_start = 0;
    s->have_prev = 0;
    s->primed = 0;

    memset(s->fx, 0, sizeof s->fx);
    memset(s->ola, 0, sizeof s->ola);
    s->fn = 0;

    s->bp_x1 = s->bp_x2 = s->bp_y1 = s->bp_y2 = 0.0;
    s->am_phase = 0.0;
}

/* ---------------------------------------------------------------- pitch stage */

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

/* ---------------------------------------------------------------- formant stage */

static void vc_fft(const VCState *s, double *re, double *im, int inverse) {
    const int N = s->fN;
    for (int i = 0; i < N; i++) {
        int j = s->fbrev[i];
        if (j > i) {
            double tr = re[i]; re[i] = re[j]; re[j] = tr;
            double ti = im[i]; im[i] = im[j]; im[j] = ti;
        }
    }
    for (int len = 2; len <= N; len <<= 1) {
        const int half = len >> 1, step = N / len;
        for (int i = 0; i < N; i += len) {
            for (int j = 0; j < half; j++) {
                double wr = s->fcos[j * step];
                double wi = inverse ? s->fsin[j * step] : -s->fsin[j * step];
                int a = i + j, b = a + half;
                double xr = re[b] * wr - im[b] * wi;
                double xi = re[b] * wi + im[b] * wr;
                re[b] = re[a] - xr; im[b] = im[a] - xi;
                re[a] += xr; im[a] += xi;
            }
        }
    }
    if (inverse) {
        const double sc = 1.0 / (double)N;
        for (int i = 0; i < N; i++) { re[i] *= sc; im[i] *= sc; }
    }
}

static void vc_process_frame(VCState *s, long long start, double g) {
    const int N = s->fN, W = s->fW, H = N / 2, Q = s->fQ;
    double *wr = s->wr, *wi = s->wi, *xr = s->xr, *xi = s->xi, *ls = s->ls, *gn = s->gn;

    for (int i = 0; i < N; i++) {
        wr[i] = i < W ? (double)s->fx[(int)((start + i) & (VC_RING - 1))] * (double)s->fwin[i] : 0.0;
        wi[i] = 0.0;
    }
    vc_fft(s, wr, wi, 0);
    for (int k = 0; k < N; k++) { xr[k] = wr[k]; xi[k] = wi[k]; }

    /* log magnitude (even in k) -> cepstrum */
    for (int k = 0; k <= H; k++) {
        double l = 0.5 * log(xr[k] * xr[k] + xi[k] * xi[k] + 1e-12);
        wr[k] = l;
        if (k > 0 && k < H) wr[N - k] = l;
        wi[k] = 0.0;
        if (k > 0 && k < H) wi[N - k] = 0.0;
    }
    vc_fft(s, wr, wi, 1);
    /* lifter: keep the slow part (the formants), taper the last quarter */
    for (int n = 0; n < N; n++) {
        int m = n < N - n ? n : N - n;
        double w;
        if (m > Q) w = 0.0;
        else if (m > (3 * Q) / 4) w = 0.5 * (1.0 + cos(VC_PI * (double)(m - (3 * Q) / 4) / (double)(Q - (3 * Q) / 4)));
        else w = 1.0;
        wr[n] *= w;
        wi[n] = 0.0;
    }
    vc_fft(s, wr, wi, 0);
    for (int k = 0; k <= H; k++) ls[k] = wr[k];

    /* envelope resampled along frequency by g, as a gain */
    double pin = 0.0, pout = 0.0;
    for (int k = 0; k <= H; k++) {
        double u = (double)k / g;
        if (u > (double)H) u = (double)H;
        int i0 = (int)u;
        int i1 = i0 + 1 > H ? H : i0 + 1;
        double fr = u - (double)i0;
        double dg = ls[i0] * (1.0 - fr) + ls[i1] * fr - ls[k];
        if (dg > 2.5) dg = 2.5;
        if (dg < -2.5) dg = -2.5;
        double gk = exp(dg);
        gn[k] = gk;
        double p = xr[k] * xr[k] + xi[k] * xi[k];
        pin += p;
        pout += p * gk * gk;
    }
    double lvl = 1.0;
    if (pout > 1e-18 && pin > 0.0) {
        lvl = sqrt(pin / pout);
        if (lvl < 0.25) lvl = 0.25;
        if (lvl > 4.0) lvl = 4.0;
    }
    for (int k = 0; k <= H; k++) {
        double gk = gn[k] * lvl;
        wr[k] = xr[k] * gk;
        wi[k] = xi[k] * gk;
        if (k > 0 && k < H) { wr[N - k] = wr[k]; wi[N - k] = -wi[k]; }
    }
    wi[0] = 0.0;
    wi[H] = 0.0;
    vc_fft(s, wr, wi, 1);
    for (int i = 0; i < W; i++) s->ola[(int)((start + i) & (VC_OLA - 1))] += (float)(wr[i] * (double)s->fwin[i]);
}

/* One sample in, one sample out, constant delay of one window. */
static float formant_step(VCState *s, float x, double g) {
    const long long n = s->fn;
    s->fx[(int)(n & (VC_RING - 1))] = x;
    s->fn++;
    if (s->fn >= s->fW && ((s->fn - s->fW) % s->fH) == 0) vc_process_frame(s, s->fn - s->fW, g);
    long long t = n - s->fW;
    if (t < 0) return 0.0f;
    int idx = (int)(t & (VC_OLA - 1));
    float y = s->ola[idx] * (1.0f / 1.5f); /* sum of squared Hann windows at 75% overlap */
    s->ola[idx] = 0.0f;
    return y;
}

/* ---------------------------------------------------------------- duck colour */

static float duck_sample(VCState *s, float x) {
    double in = x;
    double bp = s->bp_b0 * in - s->bp_b0 * s->bp_x2 - s->bp_a1 * s->bp_y1 - s->bp_a2 * s->bp_y2;
    s->bp_x2 = s->bp_x1; s->bp_x1 = in;
    s->bp_y2 = s->bp_y1; s->bp_y1 = bp;
    double y = 0.45 * in + 1.2 * bp;
    double g = 1.0 - 0.45 * (0.5 - 0.5 * cos(s->am_phase));
    s->am_phase += s->am_inc;
    if (s->am_phase >= VC_TWO_PI) s->am_phase -= VC_TWO_PI;
    return (float)tanh(1.5 * y * g);
}

/* ---------------------------------------------------------------- driver */

void vc_process(VCState *s, float *buf, int frames) {
    if (!s || !buf || frames <= 0) return;

    int on = s->req_on;
    if (on != s->applied_on) {
        reset_state(s);
        s->applied_on = on;
    }
    if (!on) return;

    const double pitch = (double)s->req_pitch;
    const double form = (double)s->req_formant;
    const int duck = s->req_duck;
    const double ratio = pow(2.0, pitch / 12.0);
    double g = pow(2.0, form / 12.0) / ratio;
    if (g < 0.35) g = 0.35;
    if (g > 2.8) g = 2.8;

    const int D = s->D, nt = s->ntap;
    for (int i = 0; i < frames; i++) {
        s->dh[s->dpos & (VC_DH - 1)] = buf[i];
        s->dpos++;
        if (++s->dphase == D) {
            s->dphase = 0;
            float xi;
            if (D == 1) {
                xi = buf[i];
            } else {
                float acc = 0.0f;
                for (int k = 0; k < nt; k++) acc += s->fir[k] * s->dh[(s->dpos - 1 - k) & (VC_DH - 1)];
                xi = acc;
            }
            float y = formant_step(s, xi, g);
            y = pitch_step(s, y, ratio);
            if (duck) y = duck_sample(s, y);

            if (D == 1) {
                s->ofifo[s->ot & (VC_OF - 1)] = y;
                s->ot++;
            } else {
                s->uh[s->upos & (VC_UH - 1)] = y;
                const int per = (nt - 1) / D + 1;
                for (int j = 0; j < D; j++) {
                    float acc = 0.0f;
                    for (int q = 0; q < per; q++) {
                        int k = j + q * D;
                        if (k >= nt) break;
                        acc += s->fir[k] * s->uh[(s->upos - q) & (VC_UH - 1)];
                    }
                    s->ofifo[s->ot & (VC_OF - 1)] = acc * (float)D;
                    s->ot++;
                }
                s->upos++;
            }
        }
        buf[i] = s->ofifo[s->oh & (VC_OF - 1)];
        s->oh++;
    }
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

void vc_hook_set_enabled(int on);
int vc_hook_get_enabled(void);
/* Semitones: + = higher pitch. Clamped to [-12, 12]. */
void vc_hook_set_pitch(float semitones);
float vc_hook_get_pitch(void);
/* Semitones: + = smaller voice (child-like), - = bigger/deeper. Independent of pitch. Clamped to [-12, 12]. */
void vc_hook_set_formant(float semitones);
float vc_hook_get_formant(void);
void vc_hook_set_duck(int on);
int vc_hook_get_duck(void);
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
static volatile int g_enabled = 0;
static volatile float g_pitch = 0.0f;
static volatile float g_formant = 0.0f;
static volatile int g_duck = 0;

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
    vc_set_enabled(g_state, g_enabled);
    vc_set_pitch(g_state, g_pitch);
    vc_set_formant(g_state, g_formant);
    vc_set_duck(g_state, g_duck);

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

    if (!g_enabled) return st;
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

void vc_hook_set_enabled(int on) { g_enabled = on ? 1 : 0; }
int vc_hook_get_enabled(void) { return g_enabled; }

static float clamp12(float v) {
    if (!(v == v)) return 0.0f;
    if (v > 12.0f) return 12.0f;
    if (v < -12.0f) return -12.0f;
    return v;
}

void vc_hook_set_pitch(float semitones) { g_pitch = clamp12(semitones); }
float vc_hook_get_pitch(void) { return g_pitch; }
void vc_hook_set_formant(float semitones) { g_formant = clamp12(semitones); }
float vc_hook_get_formant(void) { return g_formant; }
void vc_hook_set_duck(int on) { g_duck = on ? 1 : 0; }
int vc_hook_get_duck(void) { return g_duck; }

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
#import <Foundation/Foundation.h>
static NSString *const kOnKey = @"VoiceChanger.on";
static NSString *const kPitchKey = @"VoiceChanger.pitch";
static NSString *const kFormKey = @"VoiceChanger.formant";
static NSString *const kDuckKey = @"VoiceChanger.duck";
static NSString *const kXKey = @"VoiceChanger.x";
static NSString *const kYKey = @"VoiceChanger.y";
static NSString *const kCollapsedKey = @"VoiceChanger.collapsed";

static const CGFloat kPanelWidth = 272;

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
@property (nonatomic, strong) UISwitch *onSwitch;
@property (nonatomic, strong) UISwitch *duckSwitch;
@property (nonatomic, strong) UILabel *pitchLabel;
@property (nonatomic, strong) UILabel *formLabel;
@property (nonatomic, strong) UISlider *pitchSlider;
@property (nonatomic, strong) UISlider *formSlider;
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

- (NSString *)pitchText:(float)v {
    int r = (int)lroundf(v * 2.0f);
    if (r == 0) return @"Pitch: normal";
    return [NSString stringWithFormat:@"Pitch: %+.1f (%@)", r / 2.0f, r > 0 ? @"higher" : @"lower"];
}

- (NSString *)formText:(float)v {
    int r = (int)lroundf(v * 2.0f);
    if (r == 0) return @"Voice size: normal";
    return [NSString stringWithFormat:@"Voice size: %+.1f (%@)", r / 2.0f, r > 0 ? @"smaller" : @"bigger"];
}

- (UILabel *)makeLabelAt:(CGRect)f size:(CGFloat)size bold:(BOOL)bold color:(UIColor *)c {
    UILabel *l = [[UILabel alloc] initWithFrame:f];
    l.textColor = c;
    l.font = bold ? [UIFont systemFontOfSize:size weight:UIFontWeightSemibold] : [UIFont systemFontOfSize:size];
    return l;
}

- (UISlider *)makeSliderAt:(CGRect)f {
    UISlider *sl = [[UISlider alloc] initWithFrame:f];
    sl.minimumValue = -12;
    sl.maximumValue = 12;
    sl.continuous = YES;
    return sl;
}

- (void)buildPanelInto:(UIView *)host {
    const CGFloat x0 = 12, w = kPanelWidth - 2 * x0;
    UIColor *white = UIColor.whiteColor;
    UIColor *grey = [UIColor colorWithWhite:0.7 alpha:1];

    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, kPanelWidth, 220)];
    panel.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.92];
    panel.layer.cornerRadius = 14;
    panel.layer.masksToBounds = YES;
    panel.hidden = YES;

    CGFloat y = 10;
    UILabel *title = [self makeLabelAt:CGRectMake(x0, y, 150, 31) size:14 bold:YES color:white];
    title.text = @"Voice changer";
    [panel addSubview:title];
    UISwitch *sw = [[UISwitch alloc] init];
    sw.frame = CGRectMake(kPanelWidth - x0 - sw.frame.size.width, y, sw.frame.size.width, sw.frame.size.height);
    [sw addTarget:self action:@selector(onToggle:) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:sw];
    self.onSwitch = sw;

    y += 42;
    self.pitchLabel = [self makeLabelAt:CGRectMake(x0, y, w, 18) size:12 bold:YES color:white];
    [panel addSubview:self.pitchLabel];
    self.pitchSlider = [self makeSliderAt:CGRectMake(x0, y + 20, w, 30)];
    [self.pitchSlider addTarget:self action:@selector(onPitch:) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:self.pitchSlider];
    UILabel *l1 = [self makeLabelAt:CGRectMake(x0, y + 50, 100, 14) size:10 bold:NO color:grey];
    l1.text = @"lower";
    [panel addSubview:l1];
    UILabel *h1 = [self makeLabelAt:CGRectMake(kPanelWidth - x0 - 100, y + 50, 100, 14) size:10 bold:NO color:grey];
    h1.text = @"higher";
    h1.textAlignment = NSTextAlignmentRight;
    [panel addSubview:h1];

    y += 70;
    self.formLabel = [self makeLabelAt:CGRectMake(x0, y, w, 18) size:12 bold:YES color:white];
    [panel addSubview:self.formLabel];
    self.formSlider = [self makeSliderAt:CGRectMake(x0, y + 20, w, 30)];
    [self.formSlider addTarget:self action:@selector(onForm:) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:self.formSlider];
    UILabel *l2 = [self makeLabelAt:CGRectMake(x0, y + 50, 120, 14) size:10 bold:NO color:grey];
    l2.text = @"bigger / deeper";
    [panel addSubview:l2];
    UILabel *h2 = [self makeLabelAt:CGRectMake(kPanelWidth - x0 - 120, y + 50, 120, 14) size:10 bold:NO color:grey];
    h2.text = @"smaller / child";
    h2.textAlignment = NSTextAlignmentRight;
    [panel addSubview:h2];

    y += 74;
    UILabel *dl = [self makeLabelAt:CGRectMake(x0, y, 60, 31) size:12 bold:YES color:white];
    dl.text = @"Duck";
    [panel addSubview:dl];
    UISwitch *ds = [[UISwitch alloc] init];
    ds.frame = CGRectMake(x0 + 52, y, ds.frame.size.width, ds.frame.size.height);
    [ds addTarget:self action:@selector(onDuck:) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:ds];
    self.duckSwitch = ds;

    UIButton *reset = [UIButton buttonWithType:UIButtonTypeSystem];
    reset.frame = CGRectMake(kPanelWidth - x0 - 80, y, 80, 31);
    [reset setTitle:@"Reset" forState:UIControlStateNormal];
    [reset setTitleColor:white forState:UIControlStateNormal];
    reset.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    reset.backgroundColor = [UIColor colorWithWhite:0.22 alpha:1];
    reset.layer.cornerRadius = 9;
    reset.layer.masksToBounds = YES;
    [reset addTarget:self action:@selector(onReset:) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:reset];

    CGRect f = panel.frame;
    f.size.height = y + 31 + 12;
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
    pill.frame = CGRectMake(x, y, 110, 30);
    [self refresh];
    [self clampIntoScreen];
    w.hidden = NO;
}

- (void)refresh {
    BOOL on = vc_hook_get_enabled() != 0;
    float pitch = vc_hook_get_pitch(), form = vc_hook_get_formant();
    CGPoint origin = self.pill.frame.origin;
    if (self.collapsed) {
        self.pill.text = @"";
        self.pill.frame = CGRectMake(origin.x, origin.y, 30, 30);
    } else {
        if (on) {
            self.pill.text = [NSString stringWithFormat:@"Voice: %+.1f | %+.1f%@", pitch, form, vc_hook_get_duck() ? @" | duck" : @""];
        } else {
            self.pill.text = @"Voice: Off";
        }
        [self.pill sizeToFit];
        CGFloat w = MAX(self.pill.frame.size.width + 24, 90);
        self.pill.frame = CGRectMake(origin.x, origin.y, w, 30);
    }
    self.pill.backgroundColor = on ? [UIColor colorWithRed:0.35 green:0.40 blue:0.95 alpha:0.92] : [UIColor colorWithWhite:0.1 alpha:0.75];

    self.onSwitch.on = on;
    self.duckSwitch.on = vc_hook_get_duck() != 0;
    self.pitchSlider.value = pitch;
    self.formSlider.value = form;
    self.pitchLabel.text = [self pitchText:pitch];
    self.formLabel.text = [self formText:form];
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
    [d setBool:vc_hook_get_enabled() != 0 forKey:kOnKey];
    [d setFloat:vc_hook_get_pitch() forKey:kPitchKey];
    [d setFloat:vc_hook_get_formant() forKey:kFormKey];
    [d setBool:vc_hook_get_duck() != 0 forKey:kDuckKey];
}

- (void)onToggle:(UISwitch *)s {
    vc_hook_set_enabled(s.on ? 1 : 0);
    [self saveSettings];
    [self refresh];
    [self clampIntoScreen];
}

- (void)onDuck:(UISwitch *)s {
    vc_hook_set_duck(s.on ? 1 : 0);
    [self saveSettings];
    [self refresh];
    [self clampIntoScreen];
}

- (void)onPitch:(UISlider *)s {
    float v = roundf(s.value * 2.0f) / 2.0f;
    vc_hook_set_pitch(v);
    self.pitchLabel.text = [self pitchText:v];
    [self saveSettings];
}

- (void)onForm:(UISlider *)s {
    float v = roundf(s.value * 2.0f) / 2.0f;
    vc_hook_set_formant(v);
    self.formLabel.text = [self formText:v];
    [self saveSettings];
}

- (void)onReset:(UIButton *)b {
    vc_hook_set_pitch(0);
    vc_hook_set_formant(0);
    vc_hook_set_duck(0);
    [self saveSettings];
    [self refresh];
    [self clampIntoScreen];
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
        if ([d objectForKey:kPitchKey]) vc_hook_set_pitch([d floatForKey:kPitchKey]);
        if ([d objectForKey:kFormKey]) vc_hook_set_formant([d floatForKey:kFormKey]);
        vc_hook_set_duck([d boolForKey:kDuckKey] ? 1 : 0);
        vc_hook_set_enabled([d boolForKey:kOnKey] ? 1 : 0);

        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *n) {
            [[VCController shared] installIfNeeded];
        }];
    }
}
