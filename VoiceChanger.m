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

/* Effect modes. Keep in sync with vc_mode_name(). */
enum {
    VC_OFF = 0,
    VC_DEEP,      /* pitch x0.75 */
    VC_LOW,       /* pitch x0.60 */
    VC_HIGH,      /* pitch x1.35 */
    VC_CHIPMUNK,  /* pitch x1.70 */
    VC_ROBOT,     /* ring modulation */
    VC_ECHO,      /* feedback delay */
    VC_MODE_COUNT
};

typedef struct VCState VCState;

/* Not real-time safe: allocates. Call from a normal thread or on first use. */
VCState *vc_create(float sample_rate);
void vc_destroy(VCState *s);

/* Safe to call from any thread; applied at the start of the next vc_process(). */
void vc_set_mode(VCState *s, int mode);
int vc_get_mode(const VCState *s);
const char *vc_mode_name(int mode);
float vc_sample_rate(const VCState *s);

/* Real-time safe: no allocation, no locks. Processes `frames` mono float samples in place.
   frames may be any value >= 0. */
void vc_process(VCState *s, float *buf, int frames);

#ifdef __cplusplus
}
#endif


/* ===== vc_dsp.c ===== */
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define VC_TWO_PI 6.28318530717958647692f
#define VC_PI 3.14159265358979323846f

struct VCState {
    float sample_rate;
    volatile int requested_mode;
    int applied_mode;

    /* pitch shifter: two crossfaded read taps on a circular buffer */
    float *pbuf;
    int pmask;          /* buffer length - 1 (length is a power of two) */
    int pwrite;
    float window;       /* window length in samples */
    float delay;        /* current delay of tap 1, in [0, window) */

    /* ring modulator */
    float rm_phase;

    /* echo */
    float *ebuf;
    int elen;
    int epos;
};

static int next_pow2(int v) {
    int p = 1;
    while (p < v) p <<= 1;
    return p;
}

VCState *vc_create(float sample_rate) {
    if (!(sample_rate >= 8000.0f && sample_rate <= 192000.0f)) return NULL;
    VCState *s = (VCState *)calloc(1, sizeof(VCState));
    if (!s) return NULL;
    s->sample_rate = sample_rate;

    s->window = 0.040f * sample_rate;
    int plen = next_pow2((int)(s->window * 2.0f) + 8);
    s->pbuf = (float *)calloc((size_t)plen, sizeof(float));
    s->pmask = plen - 1;

    s->elen = (int)(0.22f * sample_rate);
    if (s->elen < 1) s->elen = 1;
    s->ebuf = (float *)calloc((size_t)s->elen, sizeof(float));

    if (!s->pbuf || !s->ebuf) {
        vc_destroy(s);
        return NULL;
    }
    return s;
}

void vc_destroy(VCState *s) {
    if (!s) return;
    free(s->pbuf);
    free(s->ebuf);
    free(s);
}

void vc_set_mode(VCState *s, int mode) {
    if (!s) return;
    if (mode < 0 || mode >= VC_MODE_COUNT) mode = VC_OFF;
    s->requested_mode = mode;
}

int vc_get_mode(const VCState *s) { return s ? s->requested_mode : VC_OFF; }

float vc_sample_rate(const VCState *s) { return s ? s->sample_rate : 0.0f; }

const char *vc_mode_name(int mode) {
    switch (mode) {
        case VC_OFF: return "Off";
        case VC_DEEP: return "Deep";
        case VC_LOW: return "Very deep";
        case VC_HIGH: return "High";
        case VC_CHIPMUNK: return "Chipmunk";
        case VC_ROBOT: return "Robot";
        case VC_ECHO: return "Echo";
    }
    return "?";
}

static float pitch_ratio(int mode) {
    switch (mode) {
        case VC_DEEP: return 0.75f;
        case VC_LOW: return 0.60f;
        case VC_HIGH: return 1.35f;
        case VC_CHIPMUNK: return 1.70f;
    }
    return 1.0f;
}

static void reset_state(VCState *s) {
    memset(s->pbuf, 0, (size_t)(s->pmask + 1) * sizeof(float));
    memset(s->ebuf, 0, (size_t)s->elen * sizeof(float));
    s->pwrite = 0;
    s->delay = 0.0f;
    s->rm_phase = 0.0f;
    s->epos = 0;
}

static inline float read_interp(const float *buf, int mask, int write, float delay) {
    float pos = (float)write - delay;
    float fl = floorf(pos);
    int i0 = ((int)fl) & mask;
    int i1 = (i0 + 1) & mask;
    float frac = pos - fl;
    return buf[i0] + (buf[i1] - buf[i0]) * frac;
}

static void process_pitch(VCState *s, float *x, int n, float ratio) {
    const float W = s->window;
    const float step = 1.0f - ratio; /* delay drift per sample */
    for (int i = 0; i < n; i++) {
        s->pbuf[s->pwrite & s->pmask] = x[i];

        float d1 = s->delay;
        float d2 = d1 + W * 0.5f;
        if (d2 >= W) d2 -= W;

        /* equal-power-ish crossfade: sin^2 + cos^2 = 1, each tap is silent at its wrap point */
        float w1 = sinf(VC_PI * d1 / W);
        float w2 = sinf(VC_PI * d2 / W);
        w1 *= w1;
        w2 *= w2;

        float y = w1 * read_interp(s->pbuf, s->pmask, s->pwrite, d1) +
                  w2 * read_interp(s->pbuf, s->pmask, s->pwrite, d2);
        x[i] = y;

        s->delay += step;
        if (s->delay >= W) s->delay -= W;
        if (s->delay < 0.0f) s->delay += W;
        s->pwrite = (s->pwrite + 1) & s->pmask;
    }
}

static void process_robot(VCState *s, float *x, int n) {
    const float inc = VC_TWO_PI * 45.0f / s->sample_rate;
    for (int i = 0; i < n; i++) {
        float m = sinf(s->rm_phase);
        s->rm_phase += inc;
        if (s->rm_phase >= VC_TWO_PI) s->rm_phase -= VC_TWO_PI;
        float y = x[i] * m * 1.6f;
        x[i] = y > 1.0f ? 1.0f : (y < -1.0f ? -1.0f : y);
    }
}

static void process_echo(VCState *s, float *x, int n) {
    const float feedback = 0.38f;
    const float wet = 0.45f;
    for (int i = 0; i < n; i++) {
        float delayed = s->ebuf[s->epos];
        float dry = x[i];
        s->ebuf[s->epos] = dry + delayed * feedback;
        s->epos++;
        if (s->epos >= s->elen) s->epos = 0;
        float y = dry + delayed * wet;
        x[i] = y > 1.0f ? 1.0f : (y < -1.0f ? -1.0f : y);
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

    switch (mode) {
        case VC_DEEP:
        case VC_LOW:
        case VC_HIGH:
        case VC_CHIPMUNK:
            process_pitch(s, buf, frames, pitch_ratio(mode));
            break;
        case VC_ROBOT:
            process_robot(s, buf, frames);
            break;
        case VC_ECHO:
            process_echo(s, buf, frames);
            break;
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

void vc_hook_set_mode(int mode);
int vc_hook_get_mode(void);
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
static NSString *const kXKey = @"VoiceChanger.x";
static NSString *const kYKey = @"VoiceChanger.y";
static NSString *const kCollapsedKey = @"VoiceChanger.collapsed";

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
}

- (void)clampIntoScreen {
    CGRect bounds = self.window.bounds;
    CGRect f = self.pill.frame;
    f.origin.x = MIN(MAX(f.origin.x, 4), MAX(bounds.size.width - f.size.width - 4, 4));
    f.origin.y = MIN(MAX(f.origin.y, 40), MAX(bounds.size.height - f.size.height - 20, 40));
    self.pill.frame = f;
}

- (void)onTap:(UITapGestureRecognizer *)g {
    if (self.collapsed) {
        self.collapsed = NO;
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:kCollapsedKey];
        [self refresh];
        [self clampIntoScreen];
        return;
    }
    int next = (vc_hook_get_mode() + 1) % VC_MODE_COUNT;
    vc_hook_set_mode(next);
    [NSUserDefaults.standardUserDefaults setInteger:next forKey:kModeKey];
    [self refresh];
    [self clampIntoScreen];
}

- (void)onDoubleTap:(UITapGestureRecognizer *)g {
    self.collapsed = !self.collapsed;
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

        NSInteger saved = [NSUserDefaults.standardUserDefaults integerForKey:kModeKey];
        if (saved > 0 && saved < VC_MODE_COUNT) vc_hook_set_mode((int)saved);

        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *n) {
            [[VCController shared] installIfNeeded];
        }];
    }
}
