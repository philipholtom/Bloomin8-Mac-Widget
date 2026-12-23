// A small wrapper over the ONNX Runtime C library for running face models.
// The library itself is loaded at run time (dlopen), not linked, so the app
// still starts where it isn't available (Intel Macs, older macOS) and simply
// reports that face features are unavailable.
#ifndef FACE_RUNTIME_H
#define FACE_RUNTIME_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct FRModel FRModel;

/// One output tensor, copied out of the runtime. Free with fr_free_outputs.
typedef struct {
    char name[64];
    float *data;
    size_t count;
    int64_t shape[8];
    size_t rank;
} FROutput;

/// Permanently denies this process all network access (the system enforces it
/// until the process exits). Returns 0 on success.
int fr_block_network(char *err, size_t err_len);
/// Checks, by trying, that this process can no longer use the network.
/// Sends nothing either way. Returns 1 if blocked.
int fr_network_is_blocked(void);

/// Loads the ONNX Runtime library at `dylib_path` and turns its telemetry
/// off. Safe to call more than once. Returns 0 on success.
int fr_load(const char *dylib_path, char *err, size_t err_len);

/// Opens a model file. NULL on failure (with `err` set).
FRModel *fr_open(const char *model_path, int threads, char *err, size_t err_len);
void fr_close(FRModel *model);

size_t fr_input_count(const FRModel *model);
size_t fr_output_count(const FRModel *model);
/// Name and shape of input `index` (-1 in `shape` means a free dimension).
int fr_input_info(const FRModel *model, size_t index, char *name, size_t name_len,
                  int64_t *shape, size_t shape_cap, size_t *rank);
int fr_output_name(const FRModel *model, size_t index, char *name, size_t name_len);

/// Runs a model that has one float32 input. Fills up to `output_cap` outputs
/// and sets `output_count`. Returns 0 on success.
int fr_run(FRModel *model, const float *input, const int64_t *shape, size_t rank,
           FROutput *outputs, size_t output_cap, size_t *output_count,
           char *err, size_t err_len);
void fr_free_outputs(FROutput *outputs, size_t count);

#ifdef __cplusplus
}
#endif
#endif
