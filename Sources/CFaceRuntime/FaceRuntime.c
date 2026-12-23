#include "FaceRuntime.h"
#include "onnxruntime_c_api.h"

#include <arpa/inet.h>
#include <dlfcn.h>
#include <netinet/in.h>
#include <sandbox.h>
#include <sys/socket.h>
#include <unistd.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const OrtApi *g_api = NULL;
static OrtEnv *g_env = NULL;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

struct FRModel {
    OrtSession *session;
    OrtAllocator *allocator;
    size_t inputs;
    size_t outputs;
    char **input_names;
    char **output_names;
};

static void set_err(char *err, size_t len, const char *message) {
    if (err && len) snprintf(err, len, "%s", message);
}

/// Copies a status's message into `err` and frees the status. Returns -1.
static int fail(OrtStatus *status, char *err, size_t len) {
    if (g_api && status) {
        set_err(err, len, g_api->GetErrorMessage(status));
        g_api->ReleaseStatus(status);
    }
    return -1;
}

int fr_load(const char *dylib_path, char *err, size_t err_len) {
    pthread_mutex_lock(&g_lock);
    int result = 0;
    if (!g_env) {
        void *handle = dlopen(dylib_path, RTLD_NOW | RTLD_LOCAL);
        if (!handle) {
            set_err(err, err_len, dlerror());
            result = -1;
        } else {
            const OrtApiBase *(*get_base)(void) = (const OrtApiBase *(*)(void))dlsym(handle, "OrtGetApiBase");
            const OrtApi *api = get_base ? get_base()->GetApi(ORT_API_VERSION) : NULL;
            if (!api) {
                set_err(err, err_len, "The ONNX Runtime library is a different version than the app expects.");
                result = -1;
            } else {
                OrtEnv *env = NULL;
                OrtStatus *status = api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "bloomin8-faces", &env);
                if (status) {
                    g_api = api;
                    result = fail(status, err, err_len);
                } else {
                    // No usage data may leave the Mac: turn the runtime's telemetry off straight away.
                    OrtStatus *off = api->DisableTelemetryEvents(env);
                    if (off) {
                        g_api = api;
                        result = fail(off, err, err_len);
                        api->ReleaseEnv(env);
                    } else {
                        g_api = api;
                        g_env = env;
                    }
                }
            }
        }
    }
    pthread_mutex_unlock(&g_lock);
    return result;
}

static char *copy_name(OrtAllocator *allocator, char *name) {
    char *copy = strdup(name);
    g_api->AllocatorFree(allocator, name);
    return copy;
}

FRModel *fr_open(const char *model_path, int threads, char *err, size_t err_len) {
    if (!g_env) { set_err(err, err_len, "The runtime isn't loaded."); return NULL; }
    FRModel *m = calloc(1, sizeof(FRModel));
    OrtSessionOptions *options = NULL;
    OrtStatus *status = g_api->CreateSessionOptions(&options);
    if (status) { fail(status, err, err_len); free(m); return NULL; }
    g_api->SetIntraOpNumThreads(options, threads > 0 ? threads : 2);
    g_api->SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL);
    status = g_api->CreateSession(g_env, model_path, options, &m->session);
    g_api->ReleaseSessionOptions(options);
    if (status) { fail(status, err, err_len); free(m); return NULL; }
    g_api->GetAllocatorWithDefaultOptions(&m->allocator);
    g_api->SessionGetInputCount(m->session, &m->inputs);
    g_api->SessionGetOutputCount(m->session, &m->outputs);
    m->input_names = calloc(m->inputs, sizeof(char *));
    m->output_names = calloc(m->outputs, sizeof(char *));
    for (size_t i = 0; i < m->inputs; i++) {
        char *name = NULL;
        if (!g_api->SessionGetInputName(m->session, i, m->allocator, &name)) m->input_names[i] = copy_name(m->allocator, name);
    }
    for (size_t i = 0; i < m->outputs; i++) {
        char *name = NULL;
        if (!g_api->SessionGetOutputName(m->session, i, m->allocator, &name)) m->output_names[i] = copy_name(m->allocator, name);
    }
    return m;
}

void fr_close(FRModel *m) {
    if (!m) return;
    for (size_t i = 0; i < m->inputs; i++) free(m->input_names[i]);
    for (size_t i = 0; i < m->outputs; i++) free(m->output_names[i]);
    free(m->input_names);
    free(m->output_names);
    if (m->session) g_api->ReleaseSession(m->session);
    free(m);
}

size_t fr_input_count(const FRModel *m) { return m ? m->inputs : 0; }
size_t fr_output_count(const FRModel *m) { return m ? m->outputs : 0; }

int fr_input_info(const FRModel *m, size_t index, char *name, size_t name_len,
                  int64_t *shape, size_t shape_cap, size_t *rank) {
    if (!m || index >= m->inputs) return -1;
    if (name && name_len) snprintf(name, name_len, "%s", m->input_names[index] ? m->input_names[index] : "");
    OrtTypeInfo *info = NULL;
    if (g_api->SessionGetInputTypeInfo(m->session, index, &info)) return -1;
    const OrtTensorTypeAndShapeInfo *tensor = NULL;
    if (g_api->CastTypeInfoToTensorInfo(info, &tensor) || !tensor) { g_api->ReleaseTypeInfo(info); return -1; }
    size_t dims = 0;
    g_api->GetDimensionsCount(tensor, &dims);
    if (rank) *rank = dims;
    if (shape && shape_cap) {
        int64_t buffer[16] = {0};
        if (dims <= 16) g_api->GetDimensions(tensor, buffer, dims);
        for (size_t i = 0; i < dims && i < shape_cap; i++) shape[i] = buffer[i];
    }
    g_api->ReleaseTypeInfo(info);
    return 0;
}

int fr_output_name(const FRModel *m, size_t index, char *name, size_t name_len) {
    if (!m || index >= m->outputs) return -1;
    snprintf(name, name_len, "%s", m->output_names[index] ? m->output_names[index] : "");
    return 0;
}

int fr_run(FRModel *m, const float *input, const int64_t *shape, size_t rank,
           FROutput *outputs, size_t output_cap, size_t *output_count,
           char *err, size_t err_len) {
    if (!m || m->inputs < 1 || m->outputs > output_cap) { set_err(err, err_len, "Bad model or output buffer."); return -1; }
    size_t elements = 1;
    for (size_t i = 0; i < rank; i++) elements *= (size_t)shape[i];

    OrtMemoryInfo *memory = NULL;
    OrtStatus *status = g_api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &memory);
    if (status) return fail(status, err, err_len);
    OrtValue *tensor = NULL;
    status = g_api->CreateTensorWithDataAsOrtValue(memory, (void *)input, elements * sizeof(float), shape, rank,
                                                   ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &tensor);
    g_api->ReleaseMemoryInfo(memory);
    if (status) return fail(status, err, err_len);

    OrtValue **results = calloc(m->outputs, sizeof(OrtValue *));
    const char *input_names[1] = { m->input_names[0] };
    status = g_api->Run(m->session, NULL, input_names, (const OrtValue *const *)&tensor, 1,
                        (const char *const *)m->output_names, m->outputs, results);
    g_api->ReleaseValue(tensor);
    if (status) { free(results); return fail(status, err, err_len); }

    int result = 0;
    for (size_t i = 0; i < m->outputs; i++) {
        FROutput *out = &outputs[i];
        memset(out, 0, sizeof(*out));
        snprintf(out->name, sizeof(out->name), "%s", m->output_names[i]);
        OrtTensorTypeAndShapeInfo *info = NULL;
        if (g_api->GetTensorTypeAndShape(results[i], &info)) { result = -1; continue; }
        size_t dims = 0, count = 0;
        g_api->GetDimensionsCount(info, &dims);
        g_api->GetTensorShapeElementCount(info, &count);
        int64_t buffer[16] = {0};
        if (dims <= 16) g_api->GetDimensions(info, buffer, dims);
        out->rank = dims < 8 ? dims : 8;
        for (size_t d = 0; d < out->rank; d++) out->shape[d] = buffer[d];
        g_api->ReleaseTensorTypeAndShapeInfo(info);
        float *data = NULL;
        if (g_api->GetTensorMutableData(results[i], (void **)&data) || !data) { result = -1; continue; }
        out->data = malloc(count * sizeof(float));
        memcpy(out->data, data, count * sizeof(float));
        out->count = count;
    }
    for (size_t i = 0; i < m->outputs; i++) g_api->ReleaseValue(results[i]);
    free(results);
    if (output_count) *output_count = m->outputs;
    if (result) set_err(err, err_len, "Couldn't read a model output.");
    return result;
}

void fr_free_outputs(FROutput *outputs, size_t count) {
    for (size_t i = 0; i < count; i++) { free(outputs[i].data); outputs[i].data = NULL; }
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
int fr_block_network(char *err, size_t err_len) {
    char *message = NULL;
    if (sandbox_init("no-network", SANDBOX_NAMED, &message) != 0) {
        set_err(err, err_len, message ? message : "sandbox_init failed");
        if (message) sandbox_free_error(message);
        return -1;
    }
    return 0;
}
#pragma clang diagnostic pop

int fr_network_is_blocked(void) {
    // A UDP connect() only records the peer address: it puts no packet on the
    // wire, but the sandbox still refuses it when networking is denied.
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return 1;
    struct sockaddr_in peer;
    memset(&peer, 0, sizeof(peer));
    peer.sin_family = AF_INET;
    peer.sin_port = htons(9);
    peer.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    int result = connect(fd, (struct sockaddr *)&peer, sizeof(peer));
    close(fd);
    return result != 0;
}
